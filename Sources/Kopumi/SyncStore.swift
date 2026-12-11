// Store side of sync: the record format, local changes to push, and applying remote records
// (last writer wins + the same-content rule). Protocol: protocol/SYNC.md
import Foundation
import SQLite3

/// Any JSON value: a record field this version doesn't know, kept as it came (T10).
enum AnyJSON: Codable, Equatable {
  case null, bool(Bool), int(Int64), double(Double), string(String), array([AnyJSON])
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
  static let version = 1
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

  /// (updatedAt, deviceId) order; the greater version wins everywhere.
  func isNewer(than ts: Int64, _ dev: String) -> Bool {
    updatedAt > ts || (updatedAt == ts && deviceId > dev)
  }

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
    "v", "id", "createdAt", "updatedAt", "lastUsedAt", "deviceId", "kind", "sourceApp", "text",
    "title", "meta", "contentHash", "pinned", "derivedFrom", "deleted",
  ]

  init(from d: Decoder) throws {
    let c = try d.container(keyedBy: Key.self)
    func req<T: Decodable>(_ k: String) throws -> T { try c.decode(T.self, forKey: Key(k)) }
    func opt<T: Decodable>(_ k: String) throws -> T? { try c.decodeIfPresent(T.self, forKey: Key(k)) }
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

extension Store {
  private static let syncCols = """
    id, createdAt, updatedAt, lastUsedAt, deviceId, kind, sourceApp, text, title, meta,
    contentHash, pinned, derivedFrom, deleted, extra
    """

  /// Clips changed here since the last push. Secrets never leave the device; the deletion of one
  /// that came from another device does (a tombstone holds no content), so it goes there too.
  func pendingSync(limit: Int) throws -> [SyncRecord] {
    var out: [SyncRecord] = []
    try run(
      """
      SELECT \(Self.syncCols) FROM clips WHERE dirty=1 AND (sensitive=0 OR (deleted=1 AND deviceId<>?))
      ORDER BY updatedAt LIMIT ?
      """,
      [deviceId, limit]
    ) { st in
      out.append(
        SyncRecord(
          id: self.text(st, 0)!, createdAt: sqlite3_column_int64(st, 1),
          updatedAt: sqlite3_column_int64(st, 2), lastUsedAt: sqlite3_column_int64(st, 3),
          deviceId: self.text(st, 4)!, kind: self.text(st, 5)!, sourceApp: self.text(st, 6),
          text: self.text(st, 7), title: self.text(st, 8), meta: self.text(st, 9),
          contentHash: self.text(st, 10)!, pinned: sqlite3_column_int(st, 11) != 0,
          derivedFrom: self.text(st, 12), deleted: sqlite3_column_int(st, 13) != 0))
      out[out.count - 1].setExtra(column: self.text(st, 14))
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

  /// Applies a record from another device. Returns true if anything changed here.
  @discardableResult
  func applyRemote(_ remote: SyncRecord, now: Int64 = nowMs()) throws -> Bool {
    var local: (ts: Int64, dev: String)?
    try run("SELECT updatedAt, deviceId FROM clips WHERE id=?", [remote.id]) {
      local = (sqlite3_column_int64($0, 0), self.text($0, 1)!)
    }
    if let local, !remote.isNewer(than: local.ts, local.dev) { return false }
    var r = remote
    if r.deleted { r.makeTombstone() }
    var dirty = false
    // Another device may not flag what this one does: a secret is stored as one and never pushed.
    // ⌘U "Not a secret" on this Mac holds for the copy coming back from another device too.
    let kind = r.text.flatMap { secretKind($0, sourceApp: r.sourceApp) }
    var secret = try kind != nil && kv(Store.notSecretKey(r.contentHash)) == nil
    // Take the write lock now: then busy_timeout waits for the other connection (a plain BEGIN that
    // reads first fails at once with "database is locked").
    try run("BEGIN IMMEDIATE")
    do {
      if !r.deleted {
        var twin: (id: String, ts: Int64, secret: Bool)?
        try run(
          "SELECT id, updatedAt, sensitive FROM clips WHERE contentHash=? AND id<>? AND deleted=0",
          [r.contentHash, r.id]
        ) {
          twin = (self.text($0, 0)!, sqlite3_column_int64($0, 1), sqlite3_column_int($0, 2) != 0)
        }
        // A local secret never gives way to an unflagged copy: whichever row stays is flagged.
        if twin?.secret == true { secret = true }
        if let twin {  // same content on both devices: the smaller id stays
          if twin.id < r.id {
            r.makeTombstone()
            r.updatedAt = max(now, r.updatedAt + 1)
            dirty = true
          } else {
            try tombstone(where: "id=?", [twin.id], now: max(now, twin.ts + 1))
          }
        }
      }
      try run(
        """
        INSERT INTO clips(\(Self.syncCols), sensitive, expiresAt, dirty)
          VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET
          sensitive=MAX(clips.sensitive, excluded.sensitive),
          expiresAt=CASE WHEN excluded.sensitive=1 AND clips.sensitive=0 THEN excluded.expiresAt
            ELSE clips.expiresAt END,
          createdAt=excluded.createdAt, updatedAt=excluded.updatedAt,
          lastUsedAt=excluded.lastUsedAt, deviceId=excluded.deviceId, kind=excluded.kind,
          sourceApp=excluded.sourceApp, text=excluded.text, title=excluded.title,
          meta=excluded.meta, contentHash=excluded.contentHash, pinned=excluded.pinned,
          derivedFrom=excluded.derivedFrom, deleted=excluded.deleted, extra=excluded.extra,
          dirty=excluded.dirty,
          localOnly=0,
          ocr=CASE WHEN clips.text IS excluded.text THEN clips.ocr ELSE NULL END,
          enrichedAt=CASE WHEN clips.text IS excluded.text THEN clips.enrichedAt ELSE NULL END
        """,
        [
          r.id, r.createdAt, r.updatedAt, r.lastUsedAt, r.deviceId, r.kind, r.sourceApp, r.text,
          // A secret is searchable by a synthetic title only (another device's title may quote it).
          secret && !r.deleted
            ? secretTitle(kind: kind, app: appDisplayName(r.sourceApp)) : r.title,
          r.meta, r.contentHash, r.pinned, r.derivedFrom, r.deleted, r.extraColumn,
          // A tombstone holds no secret and must reach the other devices.
          secret && !r.deleted, secret && !r.deleted ? now + Store.sensitiveTTL : nil, dirty,
        ])
      if secret { try run("DELETE FROM embeddings WHERE clipId=?", [r.id]) }
      if r.deleted {
        try run("DELETE FROM blobs WHERE clipId=?", [r.id])
        try run("DELETE FROM embeddings WHERE clipId=?", [r.id])
      }
      try run("COMMIT")
    } catch {
      try? run("ROLLBACK")
      throw error
    }
    return true
  }

  /// Images from other devices whose picture isn't here yet, newest first (the relay keeps them 7 days).
  func imagesMissingBlob(since: Int64, limit: Int) throws -> [String] {
    var ids: [String] = []
    try run(
      """
      SELECT id FROM clips WHERE kind='image' AND deleted=0 AND deviceId<>? AND lastUsedAt>?
        AND id NOT IN (SELECT clipId FROM blobs) ORDER BY lastUsedAt DESC LIMIT ?
      """, [deviceId, since, limit]
    ) { ids.append(self.text($0, 0)!) }
    return ids
  }

  func saveBlob(id: String, uti: String, data: Data) throws {
    try run("INSERT OR REPLACE INTO blobs(clipId, uti, data) VALUES(?,?,?)", [id, uti, data])
    try run("UPDATE clips SET enrichedAt=NULL WHERE id=?", [id])  // now its picture can be read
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

/// The clip to put on the pasteboard after a pull: the newest text copied on another device in
/// the last 5 minutes and after `after` (this Mac's own last copy, or the last one we put there).
/// Like Android's clipboardPick (plus images), so Cmd+V pastes what was just copied on the phone.
/// Records here are ones just applied from the relay, i.e. changed elsewhere: also a clip made on
/// this Mac and copied again on the phone (its deviceId is still this Mac's). Images that only
/// appeared (screenshots, downloads: `appearedSources`) aren't copies and stay in history.
func remotePick(_ records: [SyncRecord], after: Int64, now: Int64) -> SyncRecord? {
  records.filter {
    !$0.deleted && ($0.text != nil || $0.kind == "image") && $0.kind != "files"
      && !($0.kind == "image" && appearedSources.contains($0.sourceApp ?? ""))
      && $0.lastUsedAt > after && $0.lastUsedAt > now - 5 * 60_000
  }.max { $0.lastUsedAt < $1.lastUsedAt }
}

/// Image sources that mean "appeared on the device", not "copied" (same set as Android's SyncCore.kt).
let appearedSources: Set<String> = ["Screenshot", "Saved image", "com.apple.screenshot.launcher"]
