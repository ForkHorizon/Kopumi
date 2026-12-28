// The record as it travels between devices, and the per-field merge. Protocol: protocol/SYNC.md
import Foundation

/// Code point order (= UTF-8 byte order): the same on every platform, unlike locale or UTF-16 order.
func codePointLess(_ a: String, _ b: String) -> Bool {
  a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
}

/// Any JSON value: a record field this version doesn't know, kept as it came (T10).
public enum AnyJSON: Codable, Equatable, Sendable {
  case null
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)
  case array([AnyJSON])
  case object([String: AnyJSON])

  public init(from d: Decoder) throws {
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

  public func encode(to e: Encoder) throws {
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
public struct SyncRecord: Equatable, Sendable {
  /// The record format this app writes. A record from a newer app keeps its higher `v`.
  public static let version = 2
  var v = SyncRecord.version
  public var id: String
  public var createdAt: Int64
  public var updatedAt: Int64
  public var lastUsedAt: Int64
  public var deviceId: String
  public var kind: String
  public var sourceApp: String?
  public var text: String?
  public var title: String?
  public var meta: String?
  public var contentHash: String
  public var pinned: Bool
  public var derivedFrom: String?
  public var deleted: Bool
  /// Fields a newer app added: stored and sent back unchanged, so an older app never drops them.
  public var extra: [String: AnyJSON] = [:]
  // v2 (T10). A v1 record reads as pinnedAt = titleAt = 0, titleSrc "auto" if titled, lastUsedBy = deviceId.
  public var pinnedAt: Int64 = 0
  public var titleAt: Int64 = 0
  /// "auto" (made on a device) or "user"; nil without a title.
  public var titleSrc: String?
  /// The device that last copied or pasted the clip (deviceId is the one that made it).
  public var lastUsedBy: String?
  /// T38: when the user last sent this clip on purpose, and to which device (nil: any). They live in the
  /// `extra` column, where an app from before T38 already kept them.
  public var explicitAt: Int64?
  public var sendTo: String?
  /// T47: the user's name for a pin and the template flag, each with when it was set. Left out of the
  /// JSON when unset, so a record without them reads as before.
  public var name: String?
  public var nameAt: Int64 = 0
  public var template = false
  public var templateAt: Int64 = 0

  public mutating func makeTombstone() {
    deleted = true
    text = nil
    title = nil
    name = nil
    template = false
    meta = nil
    contentHash = "deleted:" + id
  }
}

// In an extension, so the generated initializer with every field stays, for reading rows.
extension SyncRecord {
  /// A live text clip first copied on `deviceId`.
  public init(id: String, deviceId: String, at: Int64, text: String? = nil, contentHash: String) {
    self = SyncRecord(
      id: id, createdAt: at, updatedAt: at, lastUsedAt: at, deviceId: deviceId, kind: "text",
      text: text, contentHash: contentHash, pinned: false, deleted: false)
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
    "deleted", "explicitAt", "sendTo", "name", "nameAt", "template", "templateAt",
  ]

  public init(from d: Decoder) throws {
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
    explicitAt = try opt("explicitAt")
    sendTo = try opt("sendTo")
    name = try opt("name")
    nameAt = try opt("nameAt") ?? 0
    template = try opt("template") ?? false
    templateAt = try opt("templateAt") ?? 0
    if deleted { makeTombstone() }
    for k in c.allKeys where !Self.known.contains(k.stringValue) {
      extra[k.stringValue] = try c.decode(AnyJSON.self, forKey: k)
    }
  }

  public func encode(to e: Encoder) throws {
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
    try c.encodeIfPresent(explicitAt, forKey: Key("explicitAt"))
    try c.encodeIfPresent(sendTo, forKey: Key("sendTo"))
    try c.encodeIfPresent(name, forKey: Key("name"))
    if nameAt != 0 { try c.encode(nameAt, forKey: Key("nameAt")) }
    if template { try c.encode(true, forKey: Key("template")) }
    if templateAt != 0 { try c.encode(templateAt, forKey: Key("templateAt")) }
  }

  /// The `extra` column: unknown fields, T38's two, plus `v` when it is newer than ours. Nil when empty.
  var extraColumn: String? {
    var x = extra
    if v > Self.version { x["v"] = .int(Int64(v)) }
    if let explicitAt { x["explicitAt"] = .int(explicitAt) }
    if let sendTo { x["sendTo"] = .string(sendTo) }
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
    if case .int(let n)? = x.removeValue(forKey: "explicitAt") { explicitAt = n }
    if case .string(let s)? = x.removeValue(forKey: "sendTo") { sendTo = s }
    extra = x
  }
}

/// The per-field merge (T10, SYNC.md "Merge"), pure. Kotlin's SyncRules.merge and protocol/model.mjs
/// make the same decisions: any difference would restamp the same clip back and forth forever.
public enum SyncRules: Sendable {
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
  public static func same(_ a: SyncRecord, _ b: SyncRecord) -> Bool {
    var a = a
    a.v = b.v
    a.updatedAt = b.updatedAt
    if a.lastUsedBy == nil { a.lastUsedBy = a.deviceId }
    var b = b
    if b.lastUsedBy == nil { b.lastUsedBy = b.deviceId }
    return a == b
  }

  /// T38: the later explicit send, with its target, wins.
  private static func sentKey(_ r: SyncRecord) -> [Key] {
    [b(r.explicitAt != nil), .n(r.explicitAt ?? 0), b(r.sendTo != nil), .s(r.sendTo ?? "")]
  }
  static func sentLater(_ a: SyncRecord, _ b: SyncRecord) -> Bool {
    greater(sentKey(a), sentKey(b))
  }

  /// Of two clips with the same content one stays: it takes what the other was given later, an explicit
  /// send (T38), a name or a template flag (T47, with its pin). True if it took anything.
  static func takeOver(_ to: inout SyncRecord, from: SyncRecord) -> Bool {
    let kept = to
    func later(_ key: (SyncRecord) -> [Key]) -> Bool { greater(key(from), key(kept)) }
    let sent = later(sentKey)
    let name = from.name != nil && later(nameKey)
    let flag = from.template && later(flagKey)
    if sent { (to.explicitAt, to.sendTo) = (from.explicitAt, from.sendTo) }
    if name || flag, from.pinned, later(pinKey) { (to.pinned, to.pinnedAt) = (true, from.pinnedAt) }
    if name { (to.name, to.nameAt) = (from.name, from.nameAt) }
    if flag { (to.template, to.templateAt) = (true, from.templateAt) }
    return sent || name || flag
  }

  private static func pinKey(_ r: SyncRecord) -> [Key] { [.n(r.pinnedAt), b(r.pinned)] }
  private static func nameKey(_ r: SyncRecord) -> [Key] {
    [.n(r.nameAt), b(r.name != nil), .s(r.name ?? "")]
  }
  private static func flagKey(_ r: SyncRecord) -> [Key] { [.n(r.templateAt), b(r.template)] }

  /// Merges two versions of one clip. `updatedAt` is the greater one; `needsPush`: the result
  /// differs from `remote`, so it must be restamped and pushed (that's how both sides converge
  /// without changing the relay).
  public static func merge(_ local: SyncRecord?, _ remote: SyncRecord) -> (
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
    let pin = pick(pinKey)
    (m.pinned, m.pinnedAt) = (pin.pinned, pin.pinnedAt)
    let n = pick(nameKey)  // T47
    (m.name, m.nameAt) = (n.name, n.nameAt)
    let f = pick(flagKey)
    (m.template, m.templateAt) = (f.template, f.templateAt)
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
    let e = pick(sentKey)
    (m.explicitAt, m.sendTo) = (e.explicitAt, e.sendTo)
    // ponytail: unknown fields come whole from the newer side (a tie keeps ours: the restamp settles it).
    m.extra = r.updatedAt > l.updatedAt ? r.extra : l.extra
    if l.deleted || r.deleted { m.makeTombstone() }  // deleted is absorbing
    return (m, !same(m, r))
  }
}
