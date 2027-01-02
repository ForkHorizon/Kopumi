// T47: a short name on a pin ("addr"), found first by typing it, and the template flag.
import Foundation

/// v14: `name` and when it was set. Not the title: that one is made by the enricher. A name an older
/// app received before this one stays in `extra` (T10) and moves to its column. A secret or a
/// tombstone never keeps one, whichever path made it.
let pinNameMigration = """
  ALTER TABLE clips ADD COLUMN name TEXT;
  ALTER TABLE clips ADD COLUMN nameAt INTEGER NOT NULL DEFAULT 0;
  CREATE INDEX clips_name ON clips(name) WHERE name IS NOT NULL;
  CREATE TRIGGER clips_name_gone AFTER UPDATE ON clips
    WHEN (new.sensitive=1 OR new.deleted=1) AND new.name IS NOT NULL BEGIN
    UPDATE clips SET name=NULL WHERE rowid=new.rowid;
  END;
  UPDATE clips SET name=json_extract(extra, '$.name'),
    nameAt=coalesce(CAST(json_extract(extra, '$.nameAt') AS INTEGER), 0),
    extra=nullif(json_remove(extra, '$.name', '$.nameAt'), '{}')
    WHERE extra LIKE '%"name%' AND json_valid(extra);
  """

/// v15: the template flag, the same way. `tpl:<clip>:<field>` in kv is what a template's fields were
/// last filled with, on this Mac only: it goes with the clip.
let templateMigration = """
  ALTER TABLE clips ADD COLUMN template INTEGER NOT NULL DEFAULT 0;
  ALTER TABLE clips ADD COLUMN templateAt INTEGER NOT NULL DEFAULT 0;
  CREATE TRIGGER clips_template_gone AFTER UPDATE ON clips
    WHEN (new.sensitive=1 OR new.deleted=1) AND new.template<>0 BEGIN
    UPDATE clips SET template=0 WHERE rowid=new.rowid;
  END;
  CREATE TRIGGER clips_tpl_gone AFTER UPDATE OF deleted, sensitive ON clips
    WHEN new.deleted=1 OR new.sensitive=1 BEGIN
    DELETE FROM kv WHERE key >= 'tpl:' || new.id || ':' AND key < 'tpl:' || new.id || ';';
  END;
  CREATE TRIGGER clips_tpl_dropped AFTER DELETE ON clips BEGIN
    DELETE FROM kv WHERE key >= 'tpl:' || old.id || ':' AND key < 'tpl:' || old.id || ';';
  END;
  UPDATE clips SET template=json_extract(extra, '$.template') IS 1,
    templateAt=coalesce(CAST(json_extract(extra, '$.templateAt') AS INTEGER), 0),
    extra=nullif(json_remove(extra, '$.template', '$.templateAt'), '{}')
    WHERE extra LIKE '%"template%' AND json_valid(extra);
  """

/// As stored: one line, at most 32 characters; nil when nothing is left.
public func pinName(_ raw: String?) -> String? {
  let s = (raw ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(32)
  return s.isEmpty ? nil : s.trimmingCharacters(in: .whitespaces)
}

extension Store {
  /// Names a clip, which also pins it (nil or blank: takes the name off, the pin stays); syncs. Never a
  /// secret: its name would say what it is.
  public func setName(id: String, _ name: String?, now: Int64 = nowMs()) throws {
    let name = pinName(name)
    try stamped(
      """
      UPDATE clips SET name=?2, nameAt=max(?1, updatedAt + 1),
        pinnedAt=CASE WHEN ?2 IS NULL OR pinned=1 THEN pinnedAt ELSE max(?1, updatedAt + 1) END,
        pinned=CASE WHEN ?2 IS NULL THEN pinned ELSE 1 END,
        updatedAt=max(?1, updatedAt + 1), dirty=1
      WHERE id=?3 AND deleted=0 AND sensitive=0 AND (name IS NOT ?2 OR (?2 IS NOT NULL AND pinned=0))
      """, [name, id], now: now)
  }

  /// Flags a clip as a template (`{…}` in it is filled in on a paste), which also pins it; syncs.
  public func setTemplate(id: String, _ on: Bool, now: Int64 = nowMs()) throws {
    try stamped(
      """
      UPDATE clips SET template=?2, templateAt=max(?1, updatedAt + 1),
        pinnedAt=CASE WHEN ?2=0 OR pinned=1 THEN pinnedAt ELSE max(?1, updatedAt + 1) END,
        pinned=max(pinned, ?2), updatedAt=max(?1, updatedAt + 1), dirty=1
      WHERE id=?3 AND deleted=0 AND sensitive=0 AND template<>?2
      """, [on, id], now: now)
  }

  /// T47: named pins for a search, best first. `;` lists them all, `;foo` those with foo in the name; a
  /// plain query only those it equals or (2+ characters) starts: exact, then the shortest name, then
  /// the last used.
  func namedPins(_ q: SearchQuery, now: Int64) throws -> [Clip] {
    let n = searchNorm(q.text)
    let f = try filterSQL(q, now: now)
    var conds = [Self.visible, "clips.name IS NOT NULL", "clips.pinned=1"] + f.conds
    var args: [Any?] = [now] + f.args
    if let k = q.kind {
      conds.append("clips.kind=?")
      args.append(k.rawValue)
    }
    var hits: [(clip: Clip, rank: Int, length: Int)] = []
    try run(
      """
      SELECT \(Self.cols) FROM clips WHERE \(conds.joined(separator: " AND "))
      ORDER BY clips.lastUsedAt DESC
      """, args
    ) {
      let c = self.clip($0)
      let name = searchNorm(c.name ?? "")
      let length = name.unicodeScalars.count
      if n.isEmpty || name == n {
        hits.append((c, 0, 0))
      } else if name.hasPrefix(n), q.named || n.unicodeScalars.count >= 2 {
        hits.append((c, 1, length))
      } else if q.named, name.contains(n) {
        hits.append((c, 2, length))
      }
    }
    // the sort isn't stable: the place in the list (last used first) settles ties
    return hits.enumerated().sorted {
      ($0.element.rank, $0.element.length, $0.offset)
        < ($1.element.rank, $1.element.length, $1.offset)
    }.map(\.element.clip)
  }
}

// MARK: Templates (Template.swift)

/// Where a template's field keeps what it was last filled with, on this device only.
public func templateKey(_ id: String, _ name: String) -> String { "tpl:\(id):\(name)" }

/// What `{clipboard}` stands for: the newest text of `clips` that is no secret and no template.
public func templateClipboard(_ clips: [Clip]) -> String? {
  clips.filter {
    !$0.sensitive && !$0.template && $0.kind != .image && $0.kind != .files
      && $0.text?.isEmpty == false
  }.max { $0.newAt < $1.newAt }?.text
}

extension Store {
  /// ⌘I: `text`, with a field in it, takes the place of clip `id` as a pinned template. Its own clip: a
  /// clip's text never changes (SYNC.md). `value`, what the field stood for, is offered first.
  public func makeTemplate(
    from c: Clip, text: String, field: String, value: String, now: Int64 = nowMs()
  ) throws -> String {
    let new = try upsert(
      NewClip(
        kind: classify(text).kind, text: text, sourceApp: c.sourceApp,
        contentHash: contentHash(prefix: "text", data: Data(text.utf8))), now: now)
    try setTemplate(id: new, true, now: now)
    if let name = c.name { try setName(id: new, name, now: now) }
    try copyTemplateValues(from: c.id, to: new)
    try saveTemplateValue(new, field, value)
    try delete(id: c.id, now: now)  // last: a crash before it leaves both, never neither
    return new
  }

  /// What the fields of `id` were last filled with, for the clip that takes its place.
  func copyTemplateValues(from id: String, to new: String) throws {
    let old = templateKey(id, "")
    try run(
      """
      INSERT OR REPLACE INTO kv(key, value) SELECT ?1 || substr(key, ?2), value FROM kv
        WHERE key >= ?3 AND key < ?4
      """, [templateKey(new, ""), old.count + 1, old, "tpl:\(id);"])
  }

  /// A value that looks like a secret isn't kept.
  public func saveTemplateValue(_ id: String, _ field: String, _ value: String) throws {
    try setKV(templateKey(id, field), isSensitive(value) ? nil : value)
  }
}
