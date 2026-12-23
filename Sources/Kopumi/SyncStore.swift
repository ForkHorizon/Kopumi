// Store side of sync: the record format, the clock, local changes to push, and applying remote
// records (per-field merge + the same-content rule). Protocol: protocol/SYNC.md
import Foundation
import SQLite3
import Synchronization

/// Hybrid logical clock (T10): every local version stamp. Plain milliseconds (the relay needs a safe
/// JS integer), `next = max(now, lastSeen + 1)`; a remote stamp moves it at most `maxAhead` past now.
/// One per database file per process (the main and Capturer connections share it), saved in kv("hlc").
final class Hlc: Sendable {
  static let maxAhead: Int64 = 10 * 60_000
  private let last: Mutex<Int64>
  init(_ lastSeen: Int64) { last = Mutex(lastSeen) }

  /// The next stamp. It is taken (`used`) once a row was written with it, so a write that changed
  /// nothing doesn't move the clock. ponytail: two connections may share one stamp; per-row versions
  /// still grow (`max(stamp, updatedAt + 1)`). Holding the lock across the write could deadlock them.
  func next(_ now: Int64) -> Int64 { last.withLock { max(now, $0 + 1) } }
  /// Returns true if the clock moved.
  @discardableResult func used(_ t: Int64) -> Bool {
    last.withLock {
      guard t > $0 else { return false }
      $0 = t
      return true
    }
  }
  /// A remote stamp, capped: a phone 3 h ahead can't drag this clock 3 h ahead.
  @discardableResult func observe(_ ts: Int64, now: Int64) -> Bool {
    used(min(ts, now + Self.maxAhead))
  }
  var lastSeen: Int64 { last.withLock { $0 } }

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

/// Code point order (= UTF-8 byte order): the same on every platform, unlike locale or UTF-16 order.
func codePointLess(_ a: String, _ b: String) -> Bool {
  a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
}

/// Any JSON value: a record field this version doesn't know, kept as it came (T10).
enum AnyJSON: Codable, Equatable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([AnyJSON])
  case object([String: AnyJSON])

  init(from d: Decoder) throws {
    let c = try d.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let b = try? c.decode(Bool.self) {
      self = .bool(b)
    } else if let n = try? c.decode(Int64.self) {
      self = .int(n)
    } else if let n = try? c.decode(Double.self) {
      self = .double(n)
    } else if let s = try? c.decode(String.self) {
      self = .string(s)
    } else if let a = try? c.decode([AnyJSON].self) {
      self = .array(a)
    } else {
      self = .object(try c.decode([String: AnyJSON].self))
    }
  }

  func encode(to e: Encoder) throws {
    var c = e.singleValueContainer()
    switch self {
    case .null: try c.encodeNil()
    case .bool(let b): try c.encode(b)
    case .int(let n): try c.encode(n)
    case .double(let n): try c.encode(n)
    case .string(let s): try c.encode(s)
    case .array(let a): try c.encode(a)
    case .object(let o): try c.encode(o)
    }
  }
}

/// One clip as it travels between devices (encrypted). Missing optional fields mean null.
struct SyncRecord: Equatable {
  /// The record format this app writes. A record from a newer app keeps its higher `v`.
  static let version = 2
  var v = SyncRecord.version
  var id: String
  var createdAt: Int64
  var updatedAt: Int64
  var lastUsedAt: Int64
  var deviceId: String
  var kind: String
  var sourceApp: String?
  var text: String?
  var title: String?
  var meta: String?
  var contentHash: String
  var pinned: Bool
  var derivedFrom: String?
  var deleted: Bool
  /// Fields a newer app added: stored and sent back unchanged, so an older app never drops them.
  var extra: [String: AnyJSON] = [:]
  // v2 (T10). A v1 record reads as pinnedAt = titleAt = 0, titleSrc "auto" if titled, lastUsedBy = deviceId.
  var pinnedAt: Int64 = 0
  var titleAt: Int64 = 0
  /// "auto" (made on a device) or "user"; nil without a title.
  var titleSrc: String?
  /// The device that last copied or pasted the clip (deviceId is the one that made it).
  var lastUsedBy: String?

  mutating func makeTombstone() {
    deleted = true
    text = nil
    title = nil
    meta = nil
    contentHash = "deleted:" + id
  }
}

extension SyncRecord: Codable {
  private struct Key: CodingKey {
    let stringValue: String
    init(_ s: String) { stringValue = s }
    init?(stringValue s: String) { stringValue = s }
    var intValue: Int? { nil }
    init?(intValue: Int) { nil }
  }
  static let known: Set<String> = [
    "v", "id", "createdAt", "updatedAt", "lastUsedAt", "lastUsedBy", "deviceId", "kind",
    "sourceApp",
    "text", "title", "titleAt", "titleSrc", "meta", "contentHash", "pinned", "pinnedAt",
    "derivedFrom",
    "deleted",
  ]

  init(from d: Decoder) throws {
    let c = try d.container(keyedBy: Key.self)
    func req<T: Decodable>(_ k: String) throws -> T { try c.decode(T.self, forKey: Key(k)) }
    func opt<T: Decodable>(_ k: String) throws -> T? {
      try c.decodeIfPresent(T.self, forKey: Key(k))
    }
    v = try opt("v") ?? 1
    id = try req("id")
    createdAt = try req("createdAt")
    updatedAt = try req("updatedAt")
    lastUsedAt = try req("lastUsedAt")
    deviceId = try req("deviceId")
    kind = try req("kind")
    sourceApp = try opt("sourceApp")
    text = try opt("text")
    title = try opt("title")
    meta = try opt("meta")
    contentHash = try req("contentHash")
    pinned = try req("pinned")
    derivedFrom = try opt("derivedFrom")
    deleted = try req("deleted")
    pinnedAt = try opt("pinnedAt") ?? 0
    titleAt = try opt("titleAt") ?? 0
    titleSrc = try opt("titleSrc") ?? (title == nil ? nil : "auto")
    lastUsedBy = try opt("lastUsedBy") ?? deviceId
    if deleted { makeTombstone() }
    for k in c.allKeys where !Self.known.contains(k.stringValue) {
      extra[k.stringValue] = try c.decode(AnyJSON.self, forKey: k)
    }
  }

  func encode(to e: Encoder) throws {
    var c = e.container(keyedBy: Key.self)
    for (k, x) in extra where !Self.known.contains(k) { try c.encode(x, forKey: Key(k)) }
    try c.encode(max(v, Self.version), forKey: Key("v"))  // never down-converted
    try c.encode(id, forKey: Key("id"))
    try c.encode(createdAt, forKey: Key("createdAt"))
    try c.encode(updatedAt, forKey: Key("updatedAt"))
    try c.encode(lastUsedAt, forKey: Key("lastUsedAt"))
    try c.encode(deviceId, forKey: Key("deviceId"))
    try c.encode(kind, forKey: Key("kind"))
    try c.encodeIfPresent(sourceApp, forKey: Key("sourceApp"))
    try c.encodeIfPresent(text, forKey: Key("text"))
    try c.encodeIfPresent(title, forKey: Key("title"))
    try c.encodeIfPresent(meta, forKey: Key("meta"))
    try c.encode(contentHash, forKey: Key("contentHash"))
    try c.encode(pinned, forKey: Key("pinned"))
    try c.encodeIfPresent(derivedFrom, forKey: Key("derivedFrom"))
    try c.encode(deleted, forKey: Key("deleted"))
    try c.encode(pinnedAt, forKey: Key("pinnedAt"))
    try c.encode(titleAt, forKey: Key("titleAt"))
    try c.encodeIfPresent(titleSrc, forKey: Key("titleSrc"))
    try c.encode(lastUsedBy ?? deviceId, forKey: Key("lastUsedBy"))
  }

  /// The `extra` column: unknown fields, plus `v` when it is newer than ours. Nil when empty.
  var extraColumn: String? {
    var x = extra
    if v > Self.version { x["v"] = .int(Int64(v)) }
    guard !x.isEmpty else { return nil }
    let e = JSONEncoder()
    e.outputFormatting = .sortedKeys
    return (try? e.encode(x)).flatMap { String(data: $0, encoding: .utf8) }
  }

  mutating func setExtra(column: String?) {
    guard let column,
      var x = try? JSONDecoder().decode([String: AnyJSON].self, from: Data(column.utf8))
    else { return }
    if case .int(let n)? = x.removeValue(forKey: "v") { v = max(v, Int(n)) }
    extra = x
  }
}

/// The per-field merge (T10, SYNC.md "Merge"), pure. Kotlin's SyncRules.merge and protocol/model.mjs
/// make the same decisions: any difference would restamp the same clip back and forth forever.
enum SyncRules {
  /// Compares tuples left to right (see codePointLess for strings).
  private static func greater(_ a: [Key], _ b: [Key]) -> Bool {
    for (x, y) in zip(a, b) where x != y { return x.less(than: y) == false }
    return false
  }
  enum Key: Equatable {
    case n(Int64)
    case s(String)
    func less(than o: Key) -> Bool {
      switch (self, o) {
      case (.n(let a), .n(let b)): a < b
      case (.s(let a), .s(let b)): codePointLess(a, b)
      default: false
      }
    }
  }
  private static func b(_ x: Bool) -> Key { .n(x ? 1 : 0) }

  /// Everything but `v` and `updatedAt`, which say nothing about the content.
  static func same(_ a: SyncRecord, _ b: SyncRecord) -> Bool {
    var a = a
    a.v = b.v
    a.updatedAt = b.updatedAt
    if a.lastUsedBy == nil { a.lastUsedBy = a.deviceId }
    var b = b
    if b.lastUsedBy == nil { b.lastUsedBy = b.deviceId }
    return a == b
  }

  /// Merges two versions of one clip. `updatedAt` is the greater one; `needsPush`: the result
  /// differs from `remote`, so it must be restamped and pushed (that's how both sides converge
  /// without changing the relay).
  static func merge(_ local: SyncRecord?, _ remote: SyncRecord) -> (
    record: SyncRecord, needsPush: Bool
  ) {
    var r = remote
    if r.deleted { r.makeTombstone() }
    guard let l = local else { return (r, false) }
    // Content is immutable: from the live side; two different live contents (never expected) by version.
    var m =
      l.deleted != r.deleted
      ? (l.deleted ? r : l)
      : greater([.n(r.updatedAt), .s(r.contentHash)], [.n(l.updatedAt), .s(l.contentHash)]) ? r : l
    m.v = max(l.v, r.v)
    m.updatedAt = max(l.updatedAt, r.updatedAt)
    func pick(_ key: (SyncRecord) -> [Key]) -> SyncRecord { greater(key(r), key(l)) ? r : l }
    let pin = pick { [.n($0.pinnedAt), b($0.pinned)] }
    (m.pinned, m.pinnedAt) = (pin.pinned, pin.pinnedAt)
    let t = pick {
      [
        b($0.titleSrc == "user"), .n($0.titleAt), b($0.title != nil), .s($0.title ?? ""),
        .s($0.titleSrc ?? ""),
      ]
    }
    (m.title, m.titleAt, m.titleSrc) = (t.title, t.titleAt, t.titleSrc)
    let u = pick {
      [
        .n($0.lastUsedAt), .s($0.lastUsedBy ?? $0.deviceId), b($0.sourceApp != nil),
        .s($0.sourceApp ?? ""),
      ]
    }
    (m.lastUsedAt, m.lastUsedBy, m.sourceApp) = (
      u.lastUsedAt, u.lastUsedBy ?? u.deviceId, u.sourceApp
    )
    // ponytail: unknown fields come whole from the newer side (a tie keeps ours: the restamp settles it).
    m.extra = r.updatedAt > l.updatedAt ? r.extra : l.extra
    if l.deleted || r.deleted { m.makeTombstone() }  // deleted is absorbing
    return (m, !same(m, r))
  }
}

extension Store {
  private static let syncCols = """
    id, createdAt, updatedAt, lastUsedAt, deviceId, kind, sourceApp, text, title, meta,
    contentHash, pinned, derivedFrom, deleted, extra, pinnedAt, titleAt, titleSrc, lastUsedBy
    """

  /// Clips changed here since the last push. Secrets never leave the device; the deletion of one
  /// that came from another device does (a tombstone holds no content), so it goes there too.
  func pendingSync(limit: Int) throws -> [SyncRecord] {
    try records(
      // T18: nothing inside an undo window goes out (Store.notPending).
      "WHERE dirty=1 AND (sensitive=0 OR (deleted=1 AND deviceId<>?))\(Self.notPending) ORDER BY updatedAt LIMIT ?",
      [deviceId, limit]
    ).map { $0.withoutLocalSource() }  // T33
  }

  func record(id: String) throws -> SyncRecord? { try records("WHERE id=?", [id]).first }

  /// One row as a record, for checks.
  func records(forCheck id: String) throws -> SyncRecord {
    try records("WHERE id=?", [id])[0]
  }

  private func records(_ tail: String, _ args: [Any?]) throws -> [SyncRecord] {
    var out: [SyncRecord] = []
    try run("SELECT \(Self.syncCols) FROM clips \(tail)", args) { st in
      var r = SyncRecord(
        id: self.text(st, 0)!, createdAt: sqlite3_column_int64(st, 1),
        updatedAt: sqlite3_column_int64(st, 2), lastUsedAt: sqlite3_column_int64(st, 3),
        deviceId: self.text(st, 4)!, kind: self.text(st, 5)!, sourceApp: self.text(st, 6),
        text: self.text(st, 7), title: self.text(st, 8), meta: self.text(st, 9),
        contentHash: self.text(st, 10)!, pinned: sqlite3_column_int(st, 11) != 0,
        derivedFrom: self.text(st, 12), deleted: sqlite3_column_int(st, 13) != 0,
        pinnedAt: sqlite3_column_int64(st, 15), titleAt: sqlite3_column_int64(st, 16),
        titleSrc: self.text(st, 17), lastUsedBy: self.text(st, 18) ?? self.text(st, 4))
      r.setExtra(column: self.text(st, 14))
      out.append(r)
    }
    return out
  }

  /// Clears dirty for pushed rows, unless they changed again while the push was in flight.
  func markSynced(_ records: [SyncRecord]) throws {
    for r in records {
      try run("UPDATE clips SET dirty=0 WHERE id=? AND updatedAt=?", [r.id, r.updatedAt])
    }
  }

  /// Everything goes up again (new account after "unpair all").
  // Skips tombstones: prune leaves local-only ones that must never reach other devices.
  func markAllDirty() throws { try run("UPDATE clips SET dirty=1 WHERE deleted=0") }

  static let clockSkewKey = "clockSkew"

  /// Merges a record from another device into this one (SyncRules.merge, then the same-content
  /// rule). Returns the merged record if anything changed here, else nil.
  @discardableResult
  func applyRemote(_ remote: SyncRecord, now: Int64 = nowMs()) throws -> SyncRecord? {
    // A clock far ahead elsewhere: noted once for Sync settings; ours moves at most 10 min.
    if remote.updatedAt - now > Hlc.maxAhead {
      try setKV(Self.clockSkewKey, String(remote.updatedAt - now))
    }
    if hlc.observe(remote.updatedAt, now: now) { try saveClock() }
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
      if !r.deleted {
        var twin: (id: String, secret: Bool)?
        try run(
          "SELECT id, sensitive FROM clips WHERE contentHash=? AND id<>? AND deleted=0",
          [r.contentHash, r.id]
        ) {
          twin = (self.text($0, 0)!, sqlite3_column_int($0, 1) != 0)
        }
        // A local secret never gives way to an unflagged copy: whichever row stays is flagged.
        if twin?.secret == true { secret = true }
        if let twin {  // same content on both devices: the smaller id stays
          if twin.id < r.id {
            r.makeTombstone()
            push = true
          } else {
            try tombstone(where: "id=?", [twin.id], now: now)
            absorbed = twin.id
          }
        }
      }
      let t = hlc.next(now)
      if push { r.updatedAt = max(t, r.updatedAt + 1) }
      try store(r, secret: secret, kind: kind, push: push, now: now)
      if let absorbed {  // our own copy of it may be newer than the other device's
        try run(
          """
          UPDATE clips SET copiedAt=max(copiedAt, coalesce((SELECT copiedAt FROM clips WHERE id=?), 0))
            WHERE id=?
          """, [absorbed, r.id])
      }
      try run("COMMIT")
      if push, hlc.used(t) { try saveClock() }
      return r
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }

  /// Writes a merged record (applyRemote's last step); a tombstone is never stored as a secret.
  private func store(_ r: SyncRecord, secret: Bool, kind: String?, push: Bool, now: Int64) throws {
    let secret = secret && !r.deleted
    // T18: a clip new here while a Clear History is pending is never swept into it (its rowid may
    // be a reused one at or below the clear's bound).
    if Self.hidden.withLock({ $0.clear != nil }) {
      var exists = false
      try run("SELECT 1 FROM clips WHERE id=? AND localOnly=0", [r.id]) { _ in exists = true }
      if !exists { Self.updateHidden { $0.clear?.keep.insert(r.id) } }
    }
    try run(
      """
      INSERT INTO clips(\(Self.syncCols), sensitive, expiresAt, dirty, copiedAt)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET
        sensitive=MAX(clips.sensitive, excluded.sensitive),
        expiresAt=CASE WHEN excluded.sensitive=1 AND clips.sensitive=0 THEN excluded.expiresAt
          ELSE clips.expiresAt END,
        createdAt=excluded.createdAt, updatedAt=excluded.updatedAt,
        lastUsedAt=excluded.lastUsedAt, deviceId=excluded.deviceId, kind=excluded.kind,
        sourceApp=excluded.sourceApp, text=excluded.text, title=excluded.title,
        meta=excluded.meta, contentHash=excluded.contentHash, pinned=excluded.pinned,
        derivedFrom=excluded.derivedFrom, deleted=excluded.deleted, extra=excluded.extra,
        pinnedAt=excluded.pinnedAt, titleAt=excluded.titleAt, titleSrc=excluded.titleSrc,
        lastUsedBy=excluded.lastUsedBy, dirty=excluded.dirty, localOnly=0,
        ocr=CASE WHEN clips.text IS excluded.text THEN clips.ocr ELSE NULL END,
        enrichedAt=CASE WHEN clips.text IS excluded.text THEN clips.enrichedAt ELSE NULL END
      """,
      [
        r.id, r.createdAt, r.updatedAt, r.lastUsedAt, r.deviceId, r.kind, r.sourceApp, r.text,
        // A secret is searchable by a synthetic title only (another device's title may quote it).
        secret ? secretTitle(kind: kind, app: appDisplayName(r.sourceApp)) : r.title,
        r.meta, r.contentHash, r.pinned, r.derivedFrom, r.deleted, r.extraColumn,
        r.pinnedAt, r.titleAt, r.titleSrc, r.lastUsedBy,
        // A tombstone holds no secret and must reach the other devices.
        secret, secret ? now + Store.sensitiveTTL : nil, push,
        // T27: a clip new here counts as copied when the other device last used it (never ahead of
        // now); an update keeps the row's own copiedAt (not in ON CONFLICT: it never syncs).
        min(r.lastUsedAt, now),
      ])
    if secret { try run("DELETE FROM embeddings WHERE clipId=?", [r.id]) }
    try refreshSearchText(id: r.id)  // T26
    if r.deleted {
      try run("DELETE FROM blobs WHERE clipId=?", [r.id])
      try run("DELETE FROM embeddings WHERE clipId=?", [r.id])
    }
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
  /// 7 days), with `meta.bytes` when the sender gave it (T14).
  func missingBlobs(since: Int64, limit: Int) throws -> [(
    id: String, lastUsedAt: Int64, bytes: Int?
  )] {
    var out: [(String, Int64, Int?)] = []
    try run(
      """
      SELECT id, lastUsedAt,
        CASE WHEN json_valid(meta) THEN CAST(json_extract(meta, '$.bytes') AS INTEGER) END FROM clips
        WHERE kind='image' AND deleted=0 AND deviceId<>? AND lastUsedAt>?
        AND id NOT IN (SELECT clipId FROM blobs) ORDER BY lastUsedAt DESC LIMIT ?
      """, [deviceId, since, limit]
    ) {
      out.append(
        (
          self.text($0, 0)!, sqlite3_column_int64($0, 1),
          sqlite3_column_type($0, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64($0, 2))
        ))
    }
    return out
  }

  /// A downloaded picture. Not for a clip deleted while it downloaded (no orphan blob): false then.
  @discardableResult
  func saveBlob(id: String, uti: String, data: Data) throws -> Bool {
    try run(
      """
      INSERT OR REPLACE INTO blobs(clipId, uti, data)
        SELECT ?1, ?2, ?3 WHERE EXISTS (SELECT 1 FROM clips WHERE id=?1 AND deleted=0)
      """, [id, uti, data])
    guard changes() > 0 else { return false }
    try run("UPDATE clips SET enrichedAt=NULL WHERE id=?", [id])  // now its picture can be read
    return true
  }

  func deleteKV(prefix: String) throws {
    try run("DELETE FROM kv WHERE substr(key, 1, ?) = ?", [prefix.count, prefix])
  }

  func kv(_ key: String) throws -> String? {
    var v: String?
    try run("SELECT value FROM kv WHERE key=?", [key]) { v = self.text($0, 0) }
    return v
  }

  func setKV(_ key: String, _ value: String?) throws {
    if let value {
      try run("INSERT OR REPLACE INTO kv(key, value) VALUES(?,?)", [key, value])
    } else {
      try run("DELETE FROM kv WHERE key=?", [key])
    }
  }
}

extension Store {
  /// T11: a Universal Clipboard copy of a clip used in the last 2 min (`since`), e.g. one Kopumi just
  /// synced: never restamped or pushed, only labelled on this Mac (kv `via:<hash>`, never synced, for
  /// T12). True if there was one.
  func labelUniversalClipboard(contentHash: String, since: Int64) throws -> Bool {
    var found = false
    try run(
      // never a secret: the key would keep a hash of it after the row is gone
      "SELECT 1 FROM clips WHERE contentHash=? AND deleted=0 AND sensitive=0 AND lastUsedAt>? LIMIT 1",
      [contentHash, since]
    ) { _ in found = true }
    if found { try setKV("via:" + contentHash, "universal-clipboard") }
    return found
  }
}

/// T11: may this pulled record replace the pasteboard? A copy last used on another device (`lastUsedBy`,
/// T10: never one only pinned or retitled elsewhere, but also a clip made here and copied again on the
/// phone, QA #12), after `after` (this Mac's own last copy, or the last one we put there), between 10 min
/// ahead and 2 min ago, pulled `live` (a WS hint, not a wake or periodic catch-up). Text or a copied
/// image; never files, nor images that only appeared (screenshots, downloads: `appearedSources`, H9).
func shouldApply(_ r: SyncRecord, me: String, after: Int64, now: Int64, live: Bool) -> Bool {
  let age = now - r.lastUsedAt
  return live && !r.deleted && (r.lastUsedBy ?? r.deviceId) != me
    && (r.text != nil || r.kind == "image") && r.kind != "files"
    && !(r.kind == "image" && appearedSources.contains(r.sourceApp ?? ""))
    && r.lastUsedAt > after && age >= -Freshness.futureMs && age <= Freshness.freshMs
}

/// The clip to put on the pasteboard after a pull: the newest one `shouldApply` takes. `records` are the
/// merged results of a pull (not the store's newest rows). Like Android's clipboardPick.
func remotePick(_ records: [SyncRecord], me: String, after: Int64, now: Int64, live: Bool)
  -> SyncRecord?
{
  records.filter { shouldApply($0, me: me, after: after, now: now, live: live) }
    .max { $0.lastUsedAt < $1.lastUsedAt }
}

/// Image sources that mean "appeared on the device", not "copied" (same set as Android's SyncCore.kt).
let appearedSources: Set<String> = ["Screenshot", "Saved image", "com.apple.screenshot.launcher"]
