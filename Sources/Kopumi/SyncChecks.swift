// Sync self-checks: shared protocol vectors, merge rules between two stores (part of --check),
// and `Kopumi --check-sync <relay URL>` for a real round trip through a relay.
import AppKit
import CryptoKit
import Foundation
import SQLite3

private let vectorsDir = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  .appending(path: "protocol/vectors")

func vector<T: Decodable>(_ name: String, _: T.Type) throws -> T {
  try JSONDecoder().decode(T.self, from: Data(contentsOf: vectorsDir.appending(path: name)))
}

private struct CryptoVector: Decodable {
  struct Rec: Decodable { let id, plaintext, sealed: String }
  struct Pair: Decodable { let link, relay, accountId: String }
  let accountKeyHex, encKeyHex, authToken: String
  let record: Rec
  let pairing: Pair
  struct ImageRec: Decodable {
    let id, sealed: String
    let thumbBytes, bytes: Int
  }
  let imageRecord: ImageRec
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
  /// T23: `code` null = not a one-time code.
  struct Otp: Decodable { let text: String, sourceApp, code: String? }
  let otp: [Otp]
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
  try checkMergeVectors()
  checkMigrationsFrozen()
  try checkSyncMerge()
  try checkHlc()
  try checkPinVsTouch()
  try checkAutoTitle()
  checkRemotePick()
  checkExplicitPick()  // T38 (ExplicitChecks.swift)
  try checkExplicitSend()
  checkPayloads()
  checkFreshPick()
  try checkFreshnessVectors()
  checkEchoRing()
  try checkSyncStatusReducer()
}

/// Cmd+V after a phone copy: newest fresh text from another device, never older than our own copy.
private func checkRemotePick() {
  func rec(_ id: String, _ dev: String, _ used: Int64, kind: String = "text", by: String? = nil)
    -> SyncRecord
  {
    SyncRecord(
      id: id, createdAt: used, updatedAt: used, lastUsedAt: used, deviceId: dev, kind: kind,
      text: "t", contentHash: id, pinned: false, deleted: false, lastUsedBy: by ?? dev)
  }
  let now: Int64 = 1_000_000_000
  func pick(_ rs: [SyncRecord], after: Int64 = 0) -> SyncRecord? {
    remotePick(rs, me: "mac", after: after, now: now, live: true)
  }
  var gone = rec("gone", "phone", now)
  gone.deleted = true
  let rs = [
    rec("old", "phone", now - 11 * 60_000), rec("a", "phone", now - 5_000),
    rec("b", "phone", now - 1_000),
    rec("mine", "mac", now), rec("img", "phone", now, kind: "image"),
    gone,
  ]
  let phone = Array(rs[0...2])
  precondition(
    pick(rs.filter { $0.id != "mine" })?.id
      == "img",
    "newest phone clip, images too")
  precondition(
    pick(phone, after: now - 2_000)?.id == "b",
    "after our copy")
  precondition(
    pick(phone, after: now - 500) == nil,
    "Mac copied later: keep it")
  // QA #12: our own clip copied again on the phone comes back newer: it goes on the pasteboard.
  precondition(
    pick([rec("mine", "mac", now, by: "phone")], after: now - 5_000)?
      .id
      == "mine", "re-copied elsewhere")
  // T10: a fresh record whose last use was here (only pinned on the phone) never echoes back.
  precondition(
    pick([rec("mine", "mac", now)], after: now - 5_000)
      == nil,
    "last used here")
  precondition(
    pick([rec("a", "phone", now, by: "mac")]) == nil,
    "phone's clip, last used here")
  // QA #17: a saved (downloaded) image isn't a copy.
  var saved = rec("dl", "phone", now, kind: "image")
  saved.sourceApp = "Saved image"
  precondition(
    pick([saved]) == nil,
    "saved images stay in history")
  // T00 H9: phone screenshots and Mac screenshot files only appeared: history only.
  for src in ["Screenshot", "com.apple.screenshot.launcher"] {
    saved.sourceApp = src
    precondition(
      pick([saved]) == nil,
      "\(src) stays in history")
  }
  saved.sourceApp = "com.apple.Preview"
  precondition(
    pick([saved])?.id == "dl",
    "a copied image goes on the pasteboard")
  precondition(pick([rs[0]]) == nil, "too old")
}

/// Readable relay errors, and what a picture or file sends.
private func checkPayloads() {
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
  for o in c.otp {
    let got = otpCode(o.text, sourceApp: o.sourceApp)
    precondition(got == o.code, "otp vector \(o.text.prefix(60)): \(got ?? "nil")")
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
  // T14: an image record with a sealed thumbnail and size in meta.
  let iv = v.imageRecord
  let img = try JSONDecoder().decode(SyncRecord.self, from: try a.open(iv.sealed, id: iv.id))
  let im = try JSONDecoder().decode([String: String].self, from: Data((img.meta ?? "").utf8))
  let thumb = Data(base64Encoded: im["thumb"] ?? "")
  precondition(
    img.kind == "image" && im["bytes"] == "\(iv.bytes)" && im["thumbMime"] == "image/jpeg"
      && thumb?.count == iv.thumbBytes && thumb!.count <= ImagePipeline.recordThumbBytes
      && ImagePipeline.thumbnail(thumb!, maxPixel: 256) != nil, "image record thumbnail")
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
func clip(_ t: String, secret: Bool = false) -> NewClip {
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
    let ok112 = try a.applyRemote(stale) == nil
    precondition(ok112, "older version changes nothing")

    try a.clearHistory(now: 30)
    try send(a, b, now: 31)
    let ok117 = try b.recent(limit: 9).isEmpty
    precondition(ok117, "delete synced")
    // Twins and local-only prune tombstones: protocol/vectors/sync-scenarios.json.
  }
}

/// T10: the clock is monotonic, capped at now + 10 min by a remote stamp, and survives a restart.
@MainActor
private func checkHlc() throws {
  let h = Hlc(0)
  precondition(
    h.next(100) == 100 && h.used(100) && h.next(100) == 101 && h.next(50) == 101, "monotonic")
  precondition(!h.used(99) && h.lastSeen == 100, "never back")
  h.observe(100 + 3 * 3_600_000, now: 200)
  precondition(h.lastSeen == 200 + Hlc.maxAhead, "a fast clock moves ours at most 10 min ahead")
  precondition(h.next(300) == 201 + Hlc.maxAhead, "stamps go on from the cap")
  precondition(clockSkewNote(3 * 3_600_000 + 60_000).contains("about 3 h ahead"), "skew note")

  let path = NSTemporaryDirectory() + "kopumi-hlc-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  var s: Store? = try Store(path: path, deviceId: "mac")
  let id = try s!.upsert(clip("stamped"), now: 1_000)
  let other = try Store(path: path, deviceId: "mac")  // the Capturer's connection: same clock
  precondition(other.hlc === s!.hlc, "one clock per database file")
  // A remote record from a phone 3 h ahead: the record keeps its stamp, our clock is capped.
  var phone = try s!.pendingSync(limit: 9)[0]
  phone.updatedAt = 2_000 + 3 * 3_600_000
  phone.lastUsedAt = phone.updatedAt
  phone.lastUsedBy = "phone"
  let applied = try s!.applyRemote(phone, now: 2_000) != nil
  let skew = try s!.kv(Store.clockSkewKey)
  precondition(applied && skew == String(3 * 3_600_000), "applied, skew noted")
  try other.touch(id: id, now: 2_100)  // an edit of that clip still goes above its stamp
  let touched = try s!.pendingSync(limit: 9)[0]
  precondition(touched.updatedAt == phone.updatedAt + 1 && touched.lastUsedBy == "mac", "edit wins")
  try other.upsert(clip("new"), now: 2_200)
  let fresh = try s!.pendingSync(limit: 9).first { $0.text == "new" }!
  precondition(fresh.updatedAt == 2_002 + Hlc.maxAhead, "a new clip: capped clock, not +3 h")
  s = nil
  _ = consume other  // both connections closed: a relaunch loads the clock from kv
  let relaunched = try Store(path: path, deviceId: "mac")
  precondition(relaunched.hlc.lastSeen == 2_002 + Hlc.maxAhead, "clock survives a restart")
  try relaunched.setPinned(id: id, true, now: 5)  // wall clock went back: still above
  let pinned = try relaunched.pendingSync(limit: 9).first { $0.id == id }!
  precondition(pinned.pinnedAt == phone.updatedAt + 2 && pinned.pinned, "after a restart")
}

/// T10 acceptance: pin on the Mac and a paste on the phone in the same second leave the clip pinned
/// on both (and the paste's last use), after at most 2 sync rounds. Two file stores, real methods.
@MainActor
private func checkPinVsTouch() throws {
  try withStores { mac, phone in
    let id = try mac.upsert(clip("pin me"), now: 1_000)
    try send(mac, phone, now: 1_001)
    try mac.setPinned(id: id, true, now: 5_000)
    try phone.touch(id: id, now: 5_000)  // same millisecond
    for round in 1...2 {
      try send(mac, phone, now: 6_000 + Int64(round) * 10)
      try send(phone, mac, now: 6_001 + Int64(round) * 10)
    }
    for s in [mac, phone] {
      let c = try s.clip(id: id)
      precondition(c?.pinned == true, "pin survived on \(s.deviceId)")
      let pending = try s.pendingSync(limit: 9)
      precondition(pending.isEmpty, "converged on \(s.deviceId): \(pending.map(\.id))")
    }
    let both = try [mac, phone].map { try $0.records(forCheck: id) }
    precondition(SyncRules.same(both[0], both[1]) && both[0].lastUsedBy == "dev-b", "same on both")
  }
}

/// T10: an auto title is stamped createdAt and goes out, but never overrides a user's title.
@MainActor
private func checkAutoTitle() throws {
  let s = try Store(path: ":memory:", deviceId: "mac")
  let id = try s.upsert(clip("titled"), now: 1_000)
  try s.markSynced(try s.pendingSync(limit: 9))
  try s.saveEnrichment(id: id, title: "Auto", ocr: nil, embedding: nil, now: 2_000)
  let a = try s.records(forCheck: id)
  precondition(
    a.title == "Auto" && a.titleSrc == "auto" && a.titleAt == a.createdAt && a.updatedAt >= 2_000,
    "auto title stamped")
  let out = try s.pendingSync(limit: 9).map(\.id)
  precondition(out == [id], "auto title goes out")
  try s.run(
    "UPDATE clips SET title='Mine', titleSrc='user', titleAt=3000, dirty=0 WHERE id=?", [id])
  try s.saveEnrichment(id: id, title: "Auto 2", ocr: nil, embedding: nil, now: 4_000)
  let b = try s.records(forCheck: id)
  let quiet = try s.pendingSync(limit: 9).isEmpty
  precondition(b.title == "Mine" && b.titleSrc == "user" && quiet, "a user title is kept")
}

/// Every Store migration that shipped, hashed: editing one fails here. A new migration appends
/// its hash (print it with the failing message).
private let frozenMigrations = [
  "2b06a3fb9c5356985df7f958466705ab787cbc16c8af62c0131b6836829659a4",  // v1 enrichment + FTS5
  "b1fa26379e433332b126f5147d6c57f1d9e89a316966be6360c9bdad10b83052",  // v2 sync
  "0d9e80fc06ad43a5280724a6b584865d81e7008ec56bc5dfffcb23a99750152c",  // v3 secrets out of FTS
  "cafa76d88f27e833a7cf9c5abeafae53f39489ef4df5a7df8e7f696d820bd49f",  // v4 secrets by title only
  "2b9698a1a40e6f5860b851c103d3db7f30bec0f55a842b020bd5ff9a7a6f2c79",  // v5 localOnly tombstones
  "78079b3f86aa57a545a67af1d5cfe5d2cf57c0ac6c2e991a1285a990d52db584",  // v6 unknown record fields
  "a8f2aa7528b7568bd35762115d9ea8216528328e2bcb5245a8a173cb3fdead1b",  // v7 per-field merge (T10)
  "c4b3ffdce2d4af49da80126b5f7d7d479bcc23ca5f4670be1a2235c1bd3bf4bc",  // v8 pixelKey (T13)
  "af9326a4e4685d3bf1c54d1de2f0e9525328c8f51c5f0ccadbf97c9d07760b5a",  // v9 paste learning (T24)
  "d22c8c5ecde9d0e5ff63a2ab91feefe26f254880ff5cc0061817bf11c50951d8",  // v10 searchText (T26)
  "e68b87609927d80b641887fabd8c7f33eee669b0b726743d2304e97f823bc6c4",  // v11 copiedAt (T27)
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
    let p = Sync.pack(recs, writer: "me") { String(repeating: "A", count: c.sizes[Int($0.id)!]) }
    precondition(
      p.batch.map { Int($0.id)! } == c.batch && p.tooBig.map { Int($0.id)! } == c.tooBig
        && p.envelopes.count == p.batch.count, "pack vector \(c.name)")
    // T10: the envelope names the writer (the relay's tie-break), not the clip's creator.
    precondition(p.envelopes.allSatisfy { $0["dev"] as? String == "me" }, "envelope dev")
  }
}

@MainActor func healthy(_ s: Sync) -> Bool {
  if case .healthy = s.state { true } else { false }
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
  precondition(healthy(a), "A: \(a.state)")
  let ok149 = try b.store.recent(limit: 9).map(\.id) == [id]
  precondition(ok149, "B got the clip: \(b.state)")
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
  try await settleBlobs(b)  // T14: pictures follow the sync run
  let got = try b.store.blobs(id: img)
  precondition(
    got.count == 1 && got[0].data == png && got[0].uti == "public.png",
    "B got the picture: \(b.state)")

  try await checkTextBeforePictures(a, b)
  try await checkCodeNeverSyncs(a, b)  // T23

  try await checkRelayHousekeeping(a, b, account)

  // QA #2: a clip too big for the relay stays on A; later clips still sync.
  let huge = try a.store.upsert(clip(String(repeating: "log line ", count: 60_000)))
  let after = try a.store.upsert(clip("after the huge one"))
  await a.syncNow()
  await b.syncNow()
  precondition(healthy(a), "A not wedged: \(a.state)")
  precondition(a.status.skippedTooLarge == 1, "counted: \(a.status.skippedTooLarge)")
  try a.store.touch(id: huge)  // pasted again: skipped again, still one clip
  await a.syncNow()
  precondition(a.status.skippedTooLarge == 1, "counted once: \(a.status.skippedTooLarge)")
  let bIds = try b.store.recent(limit: 50).map(\.id)
  precondition(
    bIds.contains(after) && !bIds.contains(huge), "B got the later clip, not the huge one")
  let stillPending = try a.store.pendingSync(limit: 50).map(\.id)
  precondition(!stillPending.contains(huge), "huge clip no longer retried")

  // QA relay reset: a cursor past the relay's end means it lost data; A starts over and re-sends.
  try a.store.setKV("cursor:" + account.id, "999999")
  await a.syncNow()
  precondition(healthy(a) && a.status.relayResetAt != nil, "A after reset: \(a.state)")
  let cur = Int64(try a.store.kv("cursor:" + account.id) ?? "") ?? -1
  precondition(cur > 0 && cur < 999_999, "cursor restarted: \(cur)")
  try b.store.clearHistory()
  await b.syncNow()
  await a.syncNow()
  // Everything B had is gone on A too; only the clip that never left A (too big) stays.
  let ok154 = try a.store.recent(limit: 9).map(\.id) == [huge]
  precondition(ok154, "A saw the delete")

  try await checkDeferredDelete(a, b)
  try await checkForgetRelay(a, b)  // T27
  try await checkLiveRelay(a, b)

  var req = URLRequest(url: account.base)
  req.httpMethod = "DELETE"
  req.setValue("Bearer \(account.authToken)", forHTTPHeaderField: "Authorization")
  _ = try await URLSession.shared.data(for: req)

  try await checkUnpairedRelay(b, account)
  print("relay sync passed:", relay.absoluteString)
}

@MainActor
func settleBlobs(_ s: Sync) async throws {
  for _ in 0..<1200 where s.fetcher.busy { try await Task.sleep(for: .milliseconds(50)) }
  precondition(!s.fetcher.busy, "downloads settle")
}

/// T14: A copies a picture, then a URL. B's picture downloads are held (a test hook, released by
/// hand, so no timing is assumed): the URL is applied and onApplied fires before the picture lands;
/// then BlobFetcher brings it. The record carries the sealed thumbnail and size.
/// Holds B's downloads in checkTextBeforePictures (main-actor, so the fetch closure may read it).
@MainActor private final class Gate { var held = true }

@MainActor
private func checkTextBeforePictures(_ a: Sync, _ b: Sync) async throws {
  let pic = Watcher.imageClip(
    encoded(testImage(1200, 800, noise: true), .png), uti: "public.png", sourceApp: "x")!
  let picId = try a.store.upsert(pic)
  let urlId = try a.store.upsert(clip("https://example.com/after-the-picture"))
  await a.syncNow()
  let gate = Gate()
  let real = b.fetcher.fetch
  b.fetcher.fetch = { id, progress in
    while gate.held { try await Task.sleep(for: .milliseconds(20)) }
    try await real(id, progress)
  }
  defer { b.fetcher.fetch = real }
  var applied: [String] = []
  b.onApplied = { rs, _ in applied += rs.map(\.id) }
  defer { b.onApplied = { _, _ in } }
  await b.syncNow()
  precondition(healthy(b) && applied.contains(urlId), "B applied the URL: \(applied)")
  expect(try b.store.blobs(id: picId).isEmpty && b.fetcher.busy, "the picture still waits")
  let meta = try b.store.record(id: picId)?.meta ?? ""
  let m = try JSONDecoder().decode([String: String].self, from: Data(meta.utf8))
  precondition(
    m["bytes"] == "\(pic.blobs[0].data.count)" && m["thumb"] != nil
      && Data(base64Encoded: m["thumb"]!)!.count <= ImagePipeline.recordThumbBytes,
    "the record carries meta.thumb and meta.bytes")
  var landed: [String] = []
  b.fetcher.onBlob = { landed.append($0) }
  gate.held = false
  try await settleBlobs(b)
  precondition(landed == [picId], "then the picture lands: \(landed)")
  expect(try b.store.blobs(id: picId).first?.data == pic.blobs[0].data, "same bytes")
  b.fetcher.onBlob = { _ in }
}

/// Cross-device check: pushes "from mac", prints the pairing link, then waits (≤ 3 min) for
/// another device on that link to push "from android". `Kopumi --check-sync-pair <relay URL>`
@MainActor
func checkSyncPair(_ relay: URL) async throws {
  let account = SyncAccount.create(relay: relay)
  let path = NSTemporaryDirectory() + "kopumi-pair-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let mac = Sync(store: try Store(path: path, deviceId: "dev-mac"), account: account)
  var c = clip("from mac")  // T33: pin it on the phone; its source must survive the round trip
  c.meta = SourceContext(url: "https://github.com/a/b/pull/1", title: "PR").meta
  let id = try mac.store.upsert(c)
  await mac.syncNow()
  print("LINK", account.link)
  fflush(stdout)
  for _ in 0..<180 {
    try await Task.sleep(for: .seconds(1))
    await mac.syncNow()
    let texts = try mac.store.recent(limit: 9).compactMap(\.text)
    if texts.contains("from android") {
      let first = try mac.store.record(id: id)
      expect(first?.meta?.contains("srcTitle") == true, "the source stays: \(first?.meta ?? "nil")")
      print("pair sync passed:", texts, "pinned:", first?.pinned == true)
      await deleteAccount(account)
      return
    }
  }
  await deleteAccount(account)
  throw SyncError("no clip from the other device")
}
