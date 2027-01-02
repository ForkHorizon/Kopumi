// Store side of sync: the record format, the clock, local changes to push, and applying remote
// records (per-field merge + the same-content rule). Protocol: protocol/SYNC.md
import Foundation
import SQLite3
import Synchronization

/// Hybrid logical clock (T10): every local version stamp. Plain milliseconds (the relay needs a safe
/// JS integer), `next = max(now, lastSeen + 1)`; a remote stamp moves it at most `maxAhead` past now.
/// One per database file per process (the main and Capturer connections share it), saved in kv("hlc").
public final class Hlc: Sendable {
  public static let maxAhead: Int64 = 10 * 60_000
  private let last: Mutex<Int64>
  public init(_ lastSeen: Int64) { last = Mutex(lastSeen) }

  /// The next stamp. It is taken (`used`) once a row was written with it, so a write that changed
  /// nothing doesn't move the clock. ponytail: two connections may share one stamp; per-row versions
  /// still grow (`max(stamp, updatedAt + 1)`). Holding the lock across the write could deadlock them.
  public func next(_ now: Int64) -> Int64 { last.withLock { max(now, $0 + 1) } }
  /// Returns true if the clock moved.
  @discardableResult public func used(_ t: Int64) -> Bool {
    last.withLock {
      guard t > $0 else { return false }
      $0 = t
      return true
    }
  }
  /// A remote stamp, capped: a phone 3 h ahead can't drag this clock 3 h ahead.
  @discardableResult public func observe(_ ts: Int64, now: Int64) -> Bool {
    used(min(ts, now + Self.maxAhead))
  }
  public var lastSeen: Int64 { last.withLock { $0 } }

  private struct Ref { weak var hlc: Hlc? }
  private static let open = Mutex<[String: Ref]>([:])
  /// The clock of the database at `path`, loaded with `saved` if no connection has it open.
  static func shared(path: String, saved: () throws -> Int64) rethrows -> Hlc {
    if path == ":memory:" { return Hlc(try saved()) }  // each in-memory store is its own database
    if let h = open.withLock({ $0[path]?.hlc }) { return h }
    let h = Hlc(try saved())
    return open.withLock {
      if let other = $0[path]?.hlc { return other }
      $0[path] = Ref(hlc: h)
      return h
    }
  }
}

extension Store {
  private static let syncCols = """
    id, createdAt, updatedAt, lastUsedAt, deviceId, kind, sourceApp, text, title, meta,
    contentHash, pinned, derivedFrom, deleted, extra, pinnedAt, titleAt, titleSrc, lastUsedBy,
    name, nameAt, template, templateAt, sealed
    """

  /// Clips changed here since the last push. Secrets never leave the device; the deletion of one
  /// that came from another device does (a tombstone holds no content), so it goes there too.
  public func pendingSync(limit: Int) throws -> [SyncRecord] {
    try records(
      // T18: nothing inside an undo window goes out (Store.notPending).
      "WHERE dirty=1 AND (sensitive=0 OR (deleted=1 AND deviceId<>?))\(Self.notPending) ORDER BY updatedAt LIMIT ?",
      [deviceId, limit]
    ).map { $0.withoutLocalSource() }  // T33
  }

  public func record(id: String) throws -> SyncRecord? { try records("WHERE id=?", [id]).first }

  /// The clip that holds this record's content here: itself, or the same content under another id.
  public func liveId(of r: SyncRecord) throws -> String? {
    var id: String?
    try run(
      """
      SELECT id FROM clips WHERE deleted=0 AND (id=?1 OR contentHash IN (?2,?3)) ORDER BY id<>?1 LIMIT 1
      """, [r.id] + Self.storedHashes(r.contentHash)
    ) { id = String(cString: sqlite3_column_text($0, 0)) }
    return id
  }

  /// One row as a record, for checks.
  public func records(forCheck id: String) throws -> SyncRecord {
    try records("WHERE id=?", [id])[0]
  }

  private func records(_ tail: String, _ args: [Any?]) throws -> [SyncRecord] {
    var out: [SyncRecord] = []
    try run("SELECT \(Self.syncCols) FROM clips \(tail)", args) { st in
      let c = self.content(st, text: 7, hash: 10, sealed: 23)
      var r = SyncRecord(
        id: self.text(st, 0)!, createdAt: sqlite3_column_int64(st, 1),
        updatedAt: sqlite3_column_int64(st, 2), lastUsedAt: sqlite3_column_int64(st, 3),
        deviceId: self.text(st, 4)!, kind: self.text(st, 5)!, sourceApp: self.text(st, 6),
        text: c.text, title: self.text(st, 8), meta: self.text(st, 9),
        contentHash: c.hash, pinned: sqlite3_column_int(st, 11) != 0,
        derivedFrom: self.text(st, 12), deleted: sqlite3_column_int(st, 13) != 0,
        pinnedAt: sqlite3_column_int64(st, 15), titleAt: sqlite3_column_int64(st, 16),
        titleSrc: self.text(st, 17), lastUsedBy: self.text(st, 18) ?? self.text(st, 4),
        name: self.text(st, 19), nameAt: sqlite3_column_int64(st, 20),
        template: sqlite3_column_int(st, 21) != 0, templateAt: sqlite3_column_int64(st, 22))
      r.setExtra(column: self.text(st, 14))
      out.append(r)
    }
    return out
  }

  /// Clears dirty for pushed rows, unless they changed again while the push was in flight.
  public func markSynced(_ records: [SyncRecord]) throws {
    for r in records {
      try run("UPDATE clips SET dirty=0 WHERE id=? AND updatedAt=?", [r.id, r.updatedAt])
    }
  }

  /// Everything goes up again (new account after "unpair all").
  // Skips tombstones: prune leaves local-only ones that must never reach other devices.
  public func markAllDirty() throws { try run("UPDATE clips SET dirty=1 WHERE deleted=0") }

  public static let clockSkewKey = "clockSkew"

  /// Merges a record from another device into this one (SyncRules.merge, then the same-content
  /// rule). Returns the merged record if anything changed here, else nil. If it gave way to our own clip
  /// of the same content and that took its send over (T38, `takeSend`), returns our clip.
  @discardableResult
  public func applyRemote(_ remote: SyncRecord, now: Int64 = nowMs()) throws -> SyncRecord? {
    try observe(remote.updatedAt, now: now)
    // Another device may not flag what this one does: a secret is stored as one and never pushed.
    // ⌘U "Not a secret" on this Mac holds for the copy coming back from another device too.
    let kind =
      remote.deleted ? nil : remote.text.flatMap { secretKind($0, sourceApp: remote.sourceApp) }
    var secret = try kind != nil && kv(Store.notSecretKey(remote.contentHash)) == nil
    // Take the write lock now: then busy_timeout waits for the other connection (a plain BEGIN that
    // reads first fails at once with "database is locked").
    try run("BEGIN IMMEDIATE")
    do {
      var sensitive = false
      // A local-only (pruned) tombstone is this Mac's retention, not a deletion: the clip comes back.
      var local = try records("WHERE id=? AND localOnly=0", [remote.id]).first
      try run("SELECT sensitive FROM clips WHERE id=?", [remote.id]) {
        sensitive = sqlite3_column_int($0, 0) != 0
      }
      if var l = local, sensitive {
        // A secret's title here is a synthetic label that never syncs: it doesn't take part.
        (l.title, l.titleAt, l.titleSrc) = (remote.title, remote.titleAt, remote.titleSrc)
        (l.name, l.nameAt) = (remote.name, remote.nameAt)  // T47: nor does it keep these two
        (l.template, l.templateAt) = (remote.template, remote.templateAt)
        local = l
      }
      let remote = remote.keepingSource(of: local)  // T33
      var (r, push) = SyncRules.merge(local, remote)
      if let local, SyncRules.same(r, local) {
        // Nothing new here: only the version, and whether ours must still go out.
        let t = hlc.next(now)
        try run(
          """
          UPDATE clips SET updatedAt=CASE WHEN ?1 THEN max(?2, ?3 + 1) ELSE ?3 END, dirty=?1, extra=?5
            WHERE id=?4 AND (updatedAt<>?3 OR dirty<>?1 OR ?1 OR extra IS NOT ?5)
          """, [push, t, r.updatedAt, r.id, r.extraColumn])  // a newer v (in extra) is kept
        try run("COMMIT")
        if push, hlc.used(t) { try saveClock() }
        return nil
      }
      var absorbed: String?  // T27: the local twin this record replaces
      var picture: [Blob] = []  // and its picture or rich text
      var took: SyncRecord?
      let twin = r.deleted ? nil : try self.twin(of: r)
      // A local secret never gives way to an unflagged copy: whichever row stays is flagged.
      if twin?.secret == true { secret = true }
      if let twin {  // same content on both devices: the smaller id stays
        if !secret { took = try takeOver(&r, push: &push, twin: twin.id, now: now) }
        if twin.id < r.id {
          r.makeTombstone()
          push = true
        } else {
          picture = try inherited(r.id, from: twin, secret: secret)
          try tombstone(where: "id=?", [twin.id], now: now)
          absorbed = twin.id
        }
      }
      let t = hlc.next(now)
      if push { r.updatedAt = max(t, r.updatedAt + 1) }
      secret = secret || sensitive  // F12: a row that is a secret here stays one
      let exposed = try store(r, secret: secret, kind: kind, push: push, now: now)
      if let absorbed {  // our own copy of it may be newer than the other device's
        try run(
          """
          UPDATE clips SET copiedAt=max(copiedAt, coalesce((SELECT copiedAt FROM clips WHERE id=?), 0))
            WHERE id=?
          """, [absorbed, r.id])
        for b in picture { try saveBlob(id: r.id, uti: b.uti, data: b.data) }
      }
      try run("COMMIT")
      if exposed || (secret && absorbed != nil) { shredPlain() }
      if remote.deleted, r.deleted {  // F4
        dropUpgradeCopies(holding: r.id, hash: r.contentHash, or: local?.deleted == false)
      }
      if push, hlc.used(t) { try saveClock() }
      return took ?? r
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }

  /// A clock far ahead elsewhere: noted once for Sync settings; ours moves at most 10 min.
  private func observe(_ stamp: Int64, now: Int64) throws {
    if stamp - now > Hlc.maxAhead { try setKV(Self.clockSkewKey, String(stamp - now)) }
    if hlc.observe(stamp, now: now) { try saveClock() }
  }

  /// The other live clip here with the same content.
  private func twin(of r: SyncRecord) throws -> (id: String, secret: Bool)? {
    var twin: (id: String, secret: Bool)?
    try run(
      """
      SELECT id, sensitive FROM clips WHERE contentHash IN (?,?) AND id<>? AND deleted=0
        ORDER BY sensitive DESC LIMIT 1
      """, Self.storedHashes(r.contentHash) + [r.id]
    ) {
      twin = (self.text($0, 0)!, sqlite3_column_int($0, 1) != 0)
    }
    return twin
  }

  /// What `id` takes over from the local twin it replaces: its picture or rich text, if it has none
  /// (only this device may have the bytes). Nothing for a row that is a secret only now.
  private func inherited(_ id: String, from twin: (id: String, secret: Bool), secret: Bool) throws
    -> [Blob]
  {
    guard !secret || twin.secret, try blobs(id: id).isEmpty else { return [] }
    return try blobs(id: twin.id)
  }

  /// Writes a merged record (applyRemote's last step); a tombstone is never stored as a secret. True if
  /// a plain clip here became one (F12).
  private func store(_ r: SyncRecord, secret: Bool, kind: String?, push: Bool, now: Int64) throws
    -> Bool
  {
    let secret = secret && !r.deleted
    var exposed = false
    if secret {
      try run("SELECT 1 FROM clips WHERE id=? AND text IS NOT NULL", [r.id]) { _ in exposed = true }
    }
    // T18: a clip new here while a Clear History is pending is never swept into it (its rowid may
    // be a reused one at or below the clear's bound).
    if Self.hidden.withLock({ $0.clear != nil }) {
      var exists = false
      try run("SELECT 1 FROM clips WHERE id=? AND localOnly=0", [r.id]) { _ in exists = true }
      if !exists { Self.updateHidden { $0.clear?.keep.insert(r.id) } }
    }
    let (text, hash, sealed) = try sealed(r, secret: secret)
    try run(
      """
      INSERT INTO clips(\(Self.syncCols), sensitive, expiresAt, dirty, copiedAt)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET
        sensitive=MAX(clips.sensitive, excluded.sensitive),
        expiresAt=CASE WHEN excluded.sensitive=1 AND clips.sensitive=0 THEN excluded.expiresAt
          ELSE clips.expiresAt END,
        createdAt=excluded.createdAt, updatedAt=excluded.updatedAt,
        lastUsedAt=excluded.lastUsedAt, deviceId=excluded.deviceId, kind=excluded.kind,
        sourceApp=excluded.sourceApp, text=excluded.text, title=excluded.title,
        -- F12: without the key, what is sealed here stays as it is
        sealed=CASE WHEN excluded.sensitive=1 THEN coalesce(excluded.sealed, clips.sealed) END,
        contentHash=CASE WHEN excluded.sensitive=1 AND excluded.sealed IS NULL
          AND clips.sealed IS NOT NULL THEN clips.contentHash ELSE excluded.contentHash END,
        meta=excluded.meta, pinned=excluded.pinned,
        derivedFrom=excluded.derivedFrom, deleted=excluded.deleted, extra=excluded.extra,
        pinnedAt=excluded.pinnedAt, titleAt=excluded.titleAt, titleSrc=excluded.titleSrc,
        lastUsedBy=excluded.lastUsedBy, name=excluded.name, nameAt=excluded.nameAt,
        template=excluded.template, templateAt=excluded.templateAt,
        dirty=excluded.dirty, localOnly=0,
        ocr=CASE WHEN clips.text IS excluded.text THEN clips.ocr ELSE NULL END,
        enrichedAt=CASE WHEN clips.text IS excluded.text THEN clips.enrichedAt ELSE NULL END
      """,
      [
        r.id, r.createdAt, r.updatedAt, r.lastUsedAt, r.deviceId, r.kind, r.sourceApp, text,
        // A secret is searchable by a synthetic title only (another device's title may quote it).
        secret ? secretTitle(kind: kind, app: r.sourceApp.flatMap(AppNames.name)) : r.title,
        r.meta, hash, r.pinned, r.derivedFrom, r.deleted, r.extraColumn,
        r.pinnedAt, r.titleAt, r.titleSrc, r.lastUsedBy,
        secret ? nil : r.name, r.nameAt, r.template && !secret, r.templateAt,  // T47
        sealed,
        // A tombstone holds no secret and must reach the other devices.
        secret, secret ? now + Store.sensitiveTTL : nil, push,
        // T27: a clip new here counts as copied when the other device last used it (never ahead of
        // now); an update keeps the row's own copiedAt (not in ON CONFLICT: it never syncs).
        min(r.lastUsedAt, now),
      ])
    if secret { exposed = try sealSecrets(id: r.id, hash: r.contentHash) || exposed }
    try refreshSearchText(id: r.id)  // T26
    if r.deleted {
      try run("DELETE FROM blobs WHERE clipId=?", [r.id])
      try run("DELETE FROM embeddings WHERE clipId=?", [r.id])
    }
    return exposed
  }

  /// Saves the clock (kv "hlc"), never moving the saved value back (two connections share it).
  func saveClock() throws {
    try run(
      """
      INSERT INTO kv(key, value) VALUES('hlc', ?1) ON CONFLICT(key) DO UPDATE SET value=?1
        WHERE CAST(value AS INTEGER) < CAST(?1 AS INTEGER)
      """, [String(hlc.lastSeen)])
  }

  /// Images from other devices whose picture isn't here yet, newest first (the relay keeps them
  /// 7 days), with `meta.bytes` when the sender gave it (T14). `files`: single files too (T46).
  public func missingBlobs(since: Int64, limit: Int, files: Bool = false) throws -> [(
    id: String, lastUsedAt: Int64, bytes: Int?
  )] {
    var out: [(String, Int64, Int?)] = []
    try run(
      """
      SELECT id, lastUsedAt,
        CASE WHEN json_valid(meta) THEN CAST(json_extract(meta, '$.bytes') AS INTEGER) END FROM clips
        WHERE (kind='image' OR (? AND kind='files' AND meta LIKE '%"file"%'))
        AND deleted=0 AND deviceId<>? AND lastUsedAt>?
        AND id NOT IN (SELECT clipId FROM blobs) ORDER BY lastUsedAt DESC LIMIT ?
      """, [files ? 1 : 0, deviceId, since, limit]
    ) {
      out.append(
        (
          self.text($0, 0)!, sqlite3_column_int64($0, 1),
          sqlite3_column_type($0, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64($0, 2))
        ))
    }
    return out
  }

  /// A downloaded picture or file. Not for a clip deleted while it downloaded (no orphan blob), and no
  /// rich text for a secret (F12): false then.
  @discardableResult
  public func saveBlob(id: String, uti: String, data: Data) throws -> Bool {
    try run(
      """
      INSERT OR REPLACE INTO blobs(clipId, uti, data)
        SELECT ?1, ?2, ?3 WHERE EXISTS (SELECT 1 FROM clips WHERE id=?1 AND deleted=0
          AND (sensitive=0 OR \(Self.isText)=0))
      """, [id, uti, data])
    guard changes() > 0 else { return false }
    try run("UPDATE clips SET enrichedAt=NULL WHERE id=?", [id])  // now its picture can be read
    return true
  }

  public func deleteKV(prefix: String) throws {
    try run("DELETE FROM kv WHERE substr(key, 1, ?) = ?", [prefix.count, prefix])
  }

  public func kv(_ key: String) throws -> String? {
    var v: String?
    try run("SELECT value FROM kv WHERE key=?", [key]) { v = self.text($0, 0) }
    return v
  }

  public func setKV(_ key: String, _ value: String?) throws {
    if let value {
      try run("INSERT OR REPLACE INTO kv(key, value) VALUES(?,?)", [key, value])
    } else {
      try run("DELETE FROM kv WHERE key=?", [key])
    }
  }
}

extension Store {
  /// T11: a Universal Clipboard copy of a clip used in the last 2 min (`since`), e.g. one Kopumi just
  /// synced: never restamped or pushed, only labelled on this Mac (kv `via:<id>`, never synced, for
  /// T12). True if there was one.
  public func labelUniversalClipboard(contentHash: String, since: Int64) throws -> Bool {
    var id: String?
    try run(
      // by id: a hash would stay after the row is gone, and a secret may have it later (F12)
      "SELECT id FROM clips WHERE contentHash=? AND deleted=0 AND sensitive=0 AND lastUsedAt>? LIMIT 1",
      [contentHash, since]
    ) { id = self.text($0, 0) }
    if let id { try setKV("via:" + id, "universal-clipboard") }
    return id != nil
  }
}

/// The picture to upload next, of the waiting `rows` (oldest first): one that was just copied, else
/// the oldest. Over its limit the relay drops what went up first, so in a long queue (a new account)
/// the newest have to go up last.
public func nextPicture(_ rows: [SyncRecord], now: Int64 = nowMs()) -> SyncRecord? {
  rows.last { $0.updatedAt > now - 600_000 } ?? rows.first
}
