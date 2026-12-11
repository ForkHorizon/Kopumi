// Sync self-checks: shared protocol vectors, merge rules between two stores (part of --check),
// and `Kopumi --check-sync <relay URL>` for a real round trip through a relay.
import AppKit
import CryptoKit
import Foundation
import SQLite3

private let vectorsDir = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .appending(path: "protocol/vectors")

private func vector<T: Decodable>(_ name: String, _: T.Type) throws -> T {
  try JSONDecoder().decode(T.self, from: Data(contentsOf: vectorsDir.appending(path: name)))
}

private struct CryptoVector: Decodable {
  struct Rec: Decodable { let id, plaintext, sealed: String }
  struct Pair: Decodable { let link, relay, accountId: String }
  let accountKeyHex, encKeyHex, authToken: String
  let record: Rec
  let pairing: Pair
}

private struct ClassifyVector: Decodable {
  struct Kind: Decodable { let text, kind: String }
  /// A plain string, or `{ text, sourceApp?, secretKind? }` (T08).
  struct Item: Decodable {
    var text: String
    var sourceApp, secretKind, label: String?
    private enum Keys: String, CodingKey { case text, sourceApp, secretKind, label }
    init(from d: Decoder) throws {
      if let s = try? d.singleValueContainer().decode(String.self) {
        text = s
        return
      }
      let c = try d.container(keyedBy: Keys.self)
      text = try c.decode(String.self, forKey: .text)
      sourceApp = try c.decodeIfPresent(String.self, forKey: .sourceApp)
      secretKind = try c.decodeIfPresent(String.self, forKey: .secretKind)
      label = try c.decodeIfPresent(String.self, forKey: .label)
    }
  }
  let kinds: [Kind]
  let sensitive, notSensitive: [Item]
}

private func hex(_ s: String) -> Data {
  Data(
    stride(from: 0, to: s.count, by: 2).map { i in
      UInt8(s.dropFirst(i).prefix(2), radix: 16)!
    })
}

@MainActor
func checkSync() throws {
  try checkSyncVectors()
  try checkPackVectors()
  try checkSyncScenarioVectors()
  checkMigrationsFrozen()
  try checkSyncMerge()
  checkRemotePick()
  checkRetryPolicy()
}

/// T00 H8: which failures stop sync until the user acts, and the backoff.
private func checkRetryPolicy() {
  typealias P = RetryPolicy
  precondition(
    P.classify(401) == .terminal(.unpaired) && P.classify(410) == .terminal(.unpaired), "unpaired")
  precondition(P.classify(413) == .terminal(.accountFull), "account full")
  precondition(P.classify(413, blob: true) == .skipItem, "picture too big: skip it")
  precondition(P.classify(400, hasId: true) == .skipItem, "one bad record: skip it")
  for code in [400, 429, 500, 503, nil] {
    precondition(P.classify(code) == .transient, "transient \(code ?? 0)")
  }
  let plain = (0..<10).map { P.nextDelay(attempt: $0, jitter: 0) }
  precondition(plain == [2, 4, 8, 16, 32, 64, 128, 256, 300, 300], "backoff \(plain)")
  precondition(P.nextDelay(attempt: 10_000, jitter: 0) == 300, "no overflow")
  for a in 0..<12 {
    let base = min(2 * pow(2, Double(a)), 300)
    let (lo, hi) = (P.nextDelay(attempt: a, jitter: -1), P.nextDelay(attempt: a, jitter: 1))
    precondition(abs(lo - base * 0.7) < 1e-9 && abs(hi - base * 1.3) < 1e-9, "jitter bounds \(a)")
    let r = P.nextDelay(attempt: a, jitter: .random(in: -1...1))
    precondition(r >= base * 0.7 - 1e-9 && r <= base * 1.3 + 1e-9, "jitter in bounds")
  }
}

/// Cmd+V after a phone copy: newest fresh text from another device, never older than our own copy.
private func checkRemotePick() {
  func rec(_ id: String, _ dev: String, _ used: Int64, kind: String = "text", deleted: Bool = false)
    -> SyncRecord
  {
    SyncRecord(
      id: id, createdAt: used, updatedAt: used, lastUsedAt: used, deviceId: dev, kind: kind,
      text: "t",
      contentHash: id, pinned: false, deleted: deleted)
  }
  let now: Int64 = 1_000_000_000
  let rs = [
    rec("old", "phone", now - 11 * 60_000), rec("a", "phone", now - 5_000),
    rec("b", "phone", now - 1_000),
    rec("mine", "mac", now), rec("img", "phone", now, kind: "image"),
    rec("gone", "phone", now, deleted: true),
  ]
  let phone = Array(rs[0...2])
  precondition(
    remotePick(rs.filter { $0.id != "mine" }, after: 0, now: now)?.id == "img",
    "newest phone clip, images too")
  precondition(remotePick(phone, after: now - 2_000, now: now)?.id == "b", "after our copy")
  precondition(remotePick(phone, after: now - 500, now: now) == nil, "Mac copied later: keep it")
  // QA #12: our own clip copied again on the phone comes back newer: it goes on the pasteboard.
  precondition(
    remotePick([rec("mine", "mac", now)], after: now - 5_000, now: now)?.id == "mine",
    "re-copied elsewhere")
  // QA #17: a saved (downloaded) image isn't a copy.
  var saved = rec("dl", "phone", now, kind: "image")
  saved.sourceApp = "Saved image"
  precondition(remotePick([saved], after: 0, now: now) == nil, "saved images stay in history")
  // T00 H9: phone screenshots and Mac screenshot files only appeared: history only.
  for src in ["Screenshot", "com.apple.screenshot.launcher"] {
    saved.sourceApp = src
    precondition(remotePick([saved], after: 0, now: now) == nil, "\(src) stays in history")
  }
  saved.sourceApp = "com.apple.Preview"
  precondition(
    remotePick([saved], after: 0, now: now)?.id == "dl", "a copied image goes on the pasteboard")
  precondition(
    Sync.relayError(413).contains("full") && Sync.relayError(410).contains("unpaired"),
    "readable errors")
  // A picture survives the trip: TIFF is re-encoded as PNG, PNG goes as is.
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  let png = rep.representation(using: .png, properties: [:])!
  precondition(
    imagePayload([("public.file-url", Data()), ("public.png", png)])?.mime == "image/png",
    "png as is")
  precondition(
    imagePayload([("public.tiff", rep.tiffRepresentation!)])?.mime == "image/png", "tiff to png")
  precondition(imagePayload([("public.utf8-plain-text", Data())]) == nil, "not an image")
  precondition(
    filePayload([("com.adobe.pdf", Data([1, 2]))])?.mime == "application/pdf", "pdf goes as is")
  precondition(filePayload([]) == nil, "no contents: path only")
  precondition(
    pictureData([("public.file-url", Data([1])), ("public.png", png)]) == png,
    "preview skips the file URL")
  precondition(remotePick([rs[0]], after: 0, now: now) == nil, "too old")
}

@MainActor
private func checkSyncVectors() throws {
  for v in try vector("hash.json", [[String: String]].self) {
    let got = Watcher.hash(v["prefix"]!, Data(v["text"]!.utf8))
    precondition(got == v["hash"], "hash vector \(v["text"]!.debugDescription)")
  }
  let c = try vector("classify.json", ClassifyVector.self)
  for k in c.kinds {
    precondition(classify(k.text).kind.rawValue == k.kind, "classify vector \(k.text)")
  }
  for s in c.sensitive {
    let kind = secretKind(s.text, sourceApp: s.sourceApp)
    precondition(kind != nil, "sensitive vector \(s.text)")
    precondition(s.secretKind == nil || kind == s.secretKind, "secret kind \(s.text): \(kind!)")
    // The masked label never holds the value (T08).
    let label = maskedLabel(s.text, sourceApp: s.sourceApp)
    let value = secretMatch(s.text, sourceApp: s.sourceApp)!.value
    precondition(s.label == nil || label == s.label, "label \(s.text): \(label)")
    precondition(!label.contains(value) && value.count > 4, "label shows the secret: \(label)")
  }
  for s in c.notSensitive {
    precondition(
      secretKind(s.text, sourceApp: s.sourceApp) == nil, "not-sensitive vector \(s.text)")
  }

  let v = try vector("crypto.json", CryptoVector.self)
  let a = SyncAccount(
    relay: URL(string: v.pairing.relay)!, id: v.pairing.accountId, key: hex(v.accountKeyHex))
  precondition(
    a.encKey.withUnsafeBytes { Data($0) } == hex(v.encKeyHex), "HKDF enc key")
  precondition(a.authToken == v.authToken, "HKDF auth token")
  precondition(a.link == v.pairing.link, "pairing link \(a.link)")
  precondition(SyncAccount(link: v.pairing.link) == a, "pairing link parse")
  precondition(SyncAccount(link: "kopumi://pair?r=x&a=nope&k=AA") == nil, "bad link")
  let opened = try a.open(v.record.sealed, id: v.record.id)
  precondition(String(data: opened, encoding: .utf8) == v.record.plaintext, "AES-GCM open")
  precondition((try? a.open(v.record.sealed, id: "other")) == nil, "AAD binds the id")
  let r = try JSONDecoder().decode(SyncRecord.self, from: opened)
  precondition(r.kind == "url" && r.meta == #"{"host":"example.com"}"#, "record decode")
  let again = try a.open(try a.seal(Data("x".utf8), id: "i"), id: "i")
  precondition(again == Data("x".utf8), "seal roundtrip")
}

@MainActor
private func withStores(_ body: (Store, Store) throws -> Void) throws {
  let dir = NSTemporaryDirectory() + "kopumi-sync-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try body(
    try Store(path: dir + "/a.sqlite", deviceId: "dev-a"),
    try Store(path: dir + "/b.sqlite", deviceId: "dev-b"))
}

/// Simulated relay: everything pending on `from` is applied on `to`.
@MainActor
private func send(_ from: Store, _ to: Store, now: Int64) throws {
  let batch = try from.pendingSync(limit: 1000)
  for r in batch { try to.applyRemote(r, now: now) }
  try from.markSynced(batch)
}

@MainActor
private func clip(_ t: String, secret: Bool = false) -> NewClip {
  NewClip(
    kind: .text, text: t, contentHash: Watcher.hash("text", Data(t.utf8)), sensitive: secret)
}

@MainActor
private func checkSyncMerge() throws {
  try withStores { a, b in
    let id = try a.upsert(clip("hello"), now: 10)
    try a.upsert(clip("sk-secret-never-syncs", secret: true), now: 11)
    try send(a, b, now: 12)
    let ok100 = try b.recent(limit: 9).map(\.id) == [id]
    precondition(ok100, "B received only the non-secret")
    let ok102 = try b.pendingSync(limit: 9).isEmpty
    precondition(ok102, "applied records aren't pushed back")

    try b.touch(id: id, now: 20)
    let newer = try b.pendingSync(limit: 9)
    try send(b, a, now: 21)
    let ok108 = try a.recent(limit: 9).first?.lastUsedAt == 20
    precondition(ok108, "touch synced")
    var stale = newer[0]
    stale.updatedAt = 15
    let ok112 = try a.applyRemote(stale)
    precondition(!ok112, "older version loses")

    try a.clearHistory(now: 30)
    try send(a, b, now: 31)
    let ok117 = try b.recent(limit: 9).isEmpty
    precondition(ok117, "delete synced")
    // Twins and local-only prune tombstones: protocol/vectors/sync-scenarios.json.
  }
}

/// Every Store migration that shipped, hashed: editing one fails here. A new migration appends
/// its hash (print it with the failing message).
private let frozenMigrations = [
  "2b06a3fb9c5356985df7f958466705ab787cbc16c8af62c0131b6836829659a4",  // v1 enrichment + FTS5
  "b1fa26379e433332b126f5147d6c57f1d9e89a316966be6360c9bdad10b83052",  // v2 sync
  "0d9e80fc06ad43a5280724a6b584865d81e7008ec56bc5dfffcb23a99750152c",  // v3 secrets out of FTS
  "cafa76d88f27e833a7cf9c5abeafae53f39489ef4df5a7df8e7f696d820bd49f",  // v4 secrets by title only
  "2b9698a1a40e6f5860b851c103d3db7f30bec0f55a842b020bd5ff9a7a6f2c79",  // v5 localOnly tombstones
  "78079b3f86aa57a545a67af1d5cfe5d2cf57c0ac6c2e991a1285a990d52db584",  // v6 extra (unknown record fields)
]

@MainActor
private func checkMigrationsFrozen() {
  let got = Store.migrations.map {
    SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  precondition(
    got == frozenMigrations,
    "Store.migrations changed: never edit a shipped one; a new one appends its hash. Now: \(got)")
}

private struct PackVector: Decodable {
  struct Case: Decodable {
    let name: String
    let sizes, batch, tooBig: [Int]
  }
  let maxSealedRecord, maxBatchBytes: Int
  let cases: [Case]
}

/// QA #2: a record too big for the relay stays local; a batch stays under the body limit.
private func checkPackVectors() throws {
  let v = try vector("pack.json", PackVector.self)
  precondition(
    Sync.maxSealedRecord == v.maxSealedRecord && Sync.maxBatchBytes == v.maxBatchBytes,
    "pack limits")
  for c in v.cases {
    let recs = c.sizes.indices.map {
      SyncRecord(
        id: "\($0)", createdAt: 0, updatedAt: 0, lastUsedAt: 0, deviceId: "mac", kind: "text",
        contentHash: "h\($0)", pinned: false, deleted: false)
    }
    let p = Sync.pack(recs) { String(repeating: "A", count: c.sizes[Int($0.id)!]) }
    precondition(
      p.batch.map { Int($0.id)! } == c.batch && p.tooBig.map { Int($0.id)! } == c.tooBig
        && p.envelopes.count == p.batch.count, "pack vector \(c.name)")
  }
}

/// One step or expectation value in protocol/vectors/sync-*.json (format in SYNC.md).
private enum JSONValue: Decodable, Equatable, CustomStringConvertible {
  case bool(Bool)
  case num(Int64)
  case str(String)
  case null
  init(from d: Decoder) throws {
    let c = try d.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let b = try? c.decode(Bool.self) {
      self = .bool(b)
    } else if let n = try? c.decode(Int64.self) {
      self = .num(n)
    } else {
      self = .str(try c.decode(String.self))
    }
  }
  var description: String {
    switch self {
    case .bool(let b): "\(b)"
    case .num(let n): "\(n)"
    case .str(let s): s.debugDescription
    case .null: "null"
    }
  }
}

private struct SyncVector: Decodable {
  struct Step: Decodable {
    let op: String
    var on, id, text, image, data, from, to: String?
    var now: Int64?
    var record: SyncRecord?
    var expectChanged, pinned: Bool?
    var maxItems: Int?
    var expectIds, ids, expectApplied: [String]?
    var expectJson: [String: [String: AnyJSON]]?
  }
  struct Expect: Decodable {
    var live, pending, blobs: [String]?
    var rows: [String: [String: JSONValue]]?
  }
  let name: String
  var pending: String?
  var platforms: [String]?
  let devices: [String]
  let steps: [Step]
  var exactRows: Bool?
  let expect: [String: Expect]
}

/// Shared sync scenarios and seeded fuzz sequences (protocol/vectors/sync-*.json, format in
/// SYNC.md) through the real Store methods, one in-memory store per device.
@MainActor
private func checkSyncScenarioVectors() throws {
  var ran = 0
  for file in ["sync-scenarios.json", "sync-fuzz.json"] {
    for v in try vector(file, [SyncVector].self) {
      if let task = v.pending {
        print("skipped sync vector \"\(v.name)\": pending \(task)")
      } else if let only = v.platforms, !only.contains("mac") {
        print("skipped sync vector \"\(v.name)\": \(only.joined(separator: ", ")) only")
      } else {
        try runSyncVector(v)
        ran += 1
      }
    }
  }
  precondition(ran >= 212, "sync vectors ran: \(ran)")
}

@MainActor
private func runSyncVector(_ v: SyncVector) throws {
  var stores: [String: Store] = [:]
  for d in v.devices { stores[d] = try Store(path: ":memory:", deviceId: d) }
  for (i, s) in v.steps.enumerated() {
    let ok = try runSyncStep(s, stores: stores, default: v.devices[0])
    precondition(ok == nil, "sync vector \"\(v.name)\": step \(i) \(s.op): \(ok ?? "")")
  }
  for (dev, e) in v.expect {
    if let bad = try syncMismatch(stores[dev]!, e, exactRows: v.exactRows == true) {
      preconditionFailure("sync vector \"\(v.name)\": \(dev) \(bad)")
    }
  }
}

/// Runs one step; returns what didn't match, or nil.
@MainActor
private func runSyncStep(_ s: SyncVector.Step, stores: [String: Store], default dev: String) throws
  -> String?
{
  let st = stores[s.on ?? dev]!
  let now = s.now ?? 0
  let id = s.id ?? ""
  switch s.op {
  case "upsertLocal":
    if let img = s.image {
      let d = Data(img.utf8)
      let c = NewClip(
        kind: .image, text: nil, contentHash: Watcher.hash("image", d), blobs: [("public.png", d)])
      try st.upsert(c, now: now, id: id)
    } else if let t = s.text {
      let c = NewClip(
        kind: classify(t).kind, text: t, contentHash: Watcher.hash("text", Data(t.utf8)),
        sensitive: isSensitive(t))
      try st.upsert(c, now: now, id: id)
    }
  case "applyRemote":
    guard let r = s.record else { return "no record" }
    let changed = try st.applyRemote(r, now: now)
    if let want = s.expectChanged, changed != want { return "changed \(changed)" }
  case "saveBlob": try st.saveBlob(id: id, uti: "public.data", data: Data((s.data ?? "").utf8))
  case "prune": try st.prune(maxItems: s.maxItems ?? 0, now: now)
  case "markAllDirty": try st.markAllDirty()
  case "pendingSync":
    let recs = try st.pendingSync(limit: 100_000)
    let got = recs.map(\.id).sorted()
    if got != (s.expectIds ?? []).sorted() { return "\(got)" }
    // The pushed JSON holds these fields (unknown ones included, T10).
    for (rid, want) in s.expectJson ?? [:] {
      guard let r = recs.first(where: { $0.id == rid }) else { return "no record \(rid)" }
      let json = try JSONDecoder().decode([String: AnyJSON].self, from: JSONEncoder().encode(r))
      for (k, w) in want where json[k] != w { return "\(rid) json \(k) = \(String(describing: json[k]))" }
    }
  case "ackSynced":
    let ids = Set(s.ids ?? [])
    try st.markSynced(try st.pendingSync(limit: 100_000).filter { ids.contains($0.id) })
  case "delete": try st.delete(id: id, now: now)
  case "setPinned": try st.setPinned(id: id, s.pinned ?? false, now: now)
  case "touch": try st.touch(id: id, now: now)
  case "clearHistory": try st.clearHistory(now: now)
  case "deliver":
    guard let from = stores[s.from ?? ""], let to = stores[s.to ?? ""] else { return "devices" }
    let batch = try from.pendingSync(limit: 100_000)
    var applied: [String] = []
    for r in batch where try to.applyRemote(r, now: now) { applied.append(r.id) }
    try from.markSynced(batch)
    if let want = s.expectApplied, applied.sorted() != want { return "applied \(applied.sorted())" }
  default: return "unknown op"
  }
  return nil
}

/// Compares one device's store with its `expect`; returns what differs, or nil.
@MainActor
private func syncMismatch(_ st: Store, _ e: SyncVector.Expect, exactRows: Bool) throws -> String? {
  var rows: [String: [String: JSONValue]] = [:]
  try st.run(
    "SELECT id, kind, deleted, pinned, text, sensitive, updatedAt, lastUsedAt, deviceId FROM clips"
  ) { q in
    let str = { (i: Int32) in st.text(q, i).map(JSONValue.str) ?? .null }
    let flag = { (i: Int32) in JSONValue.bool(sqlite3_column_int64(q, i) != 0) }
    let num = { (i: Int32) in JSONValue.num(sqlite3_column_int64(q, i)) }
    rows[st.text(q, 0) ?? ""] = [
      "kind": str(1), "deleted": flag(2), "pinned": flag(3), "text": str(4), "sensitive": flag(5),
      "updatedAt": num(6), "lastUsedAt": num(7), "deviceId": str(8),
    ]
  }
  if let want = e.live, case let got = try st.recent(limit: 100_000, now: 0).map(\.id), got != want
  {
    return "live \(got)"
  }
  if let want = e.pending, case let got = try st.pendingSync(limit: 100_000).map(\.id).sorted(),
    got != want
  {
    return "pending \(got)"
  }
  if let want = e.blobs {
    var got: [String] = []
    try st.run("SELECT DISTINCT clipId FROM blobs ORDER BY clipId") {
      got.append(st.text($0, 0) ?? "")
    }
    if got != want { return "blobs \(got)" }
  }
  let wantRows = e.rows ?? [:]
  if exactRows, Set(rows.keys) != Set(wantRows.keys) { return "row ids \(rows.keys.sorted())" }
  for (id, fields) in wantRows {
    for (k, want) in fields where rows[id]?[k] != want {
      return "\(id) \(k) = \(rows[id]?[k].map(\.description) ?? "(no row)"), want \(want)"
    }
  }
  return nil
}

/// Throwaway test accounts give their relay slot back.
func deleteAccount(_ account: SyncAccount) async {
  var req = URLRequest(url: account.base)
  req.httpMethod = "DELETE"
  req.setValue("Bearer \(account.authToken)", forHTTPHeaderField: "Authorization")
  _ = try? await URLSession.shared.data(for: req)
}

/// Two devices through a real relay: copy, receive, delete. Uses a throwaway account.
@MainActor
func checkSyncRelay(_ relay: URL) async throws {
  let account = SyncAccount.create(relay: relay)
  let dir = NSTemporaryDirectory() + "kopumi-relay-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let a = Sync(store: try Store(path: dir + "/a.sqlite", deviceId: "dev-a"), account: account)
  let b = Sync(store: try Store(path: dir + "/b.sqlite", deviceId: "dev-b"), account: account)

  let id = try a.store.upsert(clip("over the relay"))
  await a.syncNow()
  await b.syncNow()
  precondition(a.status.hasPrefix("Synced"), "A: \(a.status)")
  let ok149 = try b.store.recent(limit: 9).map(\.id) == [id]
  precondition(ok149, "B got the clip: \(b.status)")

  // An image travels with its picture (uploaded by A, downloaded by B).
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  let png = rep.representation(using: .png, properties: [:])!
  let img = try a.store.upsert(
    NewClip(
      kind: .image, text: nil, contentHash: Watcher.hash("image", png), blobs: [("public.png", png)]
    ))
  await a.syncNow()
  await b.syncNow()
  let got = try b.store.blobs(id: img)
  precondition(
    got.count == 1 && got[0].data == png && got[0].uti == "public.png",
    "B got the picture: \(b.status)")

  try await checkRelayHousekeeping(a, b, account)

  // QA #2: a clip too big for the relay stays on A; later clips still sync.
  let huge = try a.store.upsert(clip(String(repeating: "log line ", count: 60_000)))
  let after = try a.store.upsert(clip("after the huge one"))
  await a.syncNow()
  await b.syncNow()
  precondition(a.status.hasPrefix("Synced"), "A not wedged: \(a.status)")
  let bIds = try b.store.recent(limit: 50).map(\.id)
  precondition(
    bIds.contains(after) && !bIds.contains(huge), "B got the later clip, not the huge one")
  let stillPending = try a.store.pendingSync(limit: 50).map(\.id)
  precondition(!stillPending.contains(huge), "huge clip no longer retried")

  // QA relay reset: a cursor past the relay's end means it lost data; A starts over and re-sends.
  try a.store.setKV("cursor:" + account.id, "999999")
  await a.syncNow()
  precondition(a.status.hasPrefix("Synced"), "A after reset: \(a.status)")
  let cur = Int64(try a.store.kv("cursor:" + account.id) ?? "") ?? -1
  precondition(cur > 0 && cur < 999_999, "cursor restarted: \(cur)")
  try b.store.clearHistory()
  await b.syncNow()
  await a.syncNow()
  // Everything B had is gone on A too; only the clip that never left A (too big) stays.
  let ok154 = try a.store.recent(limit: 9).map(\.id) == [huge]
  precondition(ok154, "A saw the delete")

  var req = URLRequest(url: account.base)
  req.httpMethod = "DELETE"
  req.setValue("Bearer \(account.authToken)", forHTTPHeaderField: "Authorization")
  _ = try await URLSession.shared.data(for: req)

  // T00 H8: the account is gone (410): A stops for good, sends nothing more until Sync Now.
  try a.store.upsert(clip("after unpair"))
  await a.syncNow()
  precondition(a.blocked == .unpaired && a.status.hasPrefix("Unpaired"), "A blocked: \(a.status)")
  let sent = a.requests
  for _ in 0..<5 {
    precondition(!a.kick() && !a.kick(.fresh), "kick does nothing while blocked")
    a.reconnect()
    await a.syncNow()
  }
  try await Task.sleep(for: .seconds(1))
  precondition(a.requests == sent, "no request while blocked: \(a.requests - sent)")
  precondition(a.kick(.user) && a.blocked == nil, "Sync Now clears the block")
  try await Task.sleep(for: .seconds(1))
  precondition(a.blocked == .unpaired, "and blocks again if still unpaired")
  print("relay sync passed:", relay.absoluteString)
}

/// Cross-device check: pushes "from mac", prints the pairing link, then waits (≤ 3 min) for
/// another device on that link to push "from android". `Kopumi --check-sync-pair <relay URL>`
@MainActor
func checkSyncPair(_ relay: URL) async throws {
  let account = SyncAccount.create(relay: relay)
  let path = NSTemporaryDirectory() + "kopumi-pair-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let mac = Sync(store: try Store(path: path, deviceId: "dev-mac"), account: account)
  try mac.store.upsert(clip("from mac"))
  await mac.syncNow()
  print("LINK", account.link)
  fflush(stdout)
  for _ in 0..<180 {
    try await Task.sleep(for: .seconds(1))
    await mac.syncNow()
    let texts = try mac.store.recent(limit: 9).compactMap(\.text)
    if texts.contains("from android") {
      print("pair sync passed:", texts)
      await deleteAccount(account)
      return
    }
  }
  await deleteAccount(account)
  throw SyncError("no clip from the other device")
}
