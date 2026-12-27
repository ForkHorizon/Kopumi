// T43 checks: records that come with the socket's hint (SyncInline.swift). The rules and the local
// part are in --check; the round trip through a relay, with timings, in --check-sync.
import Foundation
import KopumiCore

private struct InlineVector: Decodable {
  let name, me, expect: String
  let cursor: Int64
  let running: Bool
}

@MainActor
func checkInline() throws {
  try checkInlineDecision()
  checkPushesFirst()
  try checkApplyInline()
  print("inline records passed")
}

/// protocol/vectors/inline.json: the same frames and answers as Kotlin.
private func checkInlineDecision() throws {
  let cases = try vector("inline.json", [InlineVector].self)
  let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appending(path: "../../protocol/vectors/inline.json")
  let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]] ?? []
  precondition(cases.count >= 11 && raw.count == cases.count)
  for (c, o) in zip(cases, raw) {
    let frame = String(
      decoding: try JSONSerialization.data(withJSONObject: o["frame"]!), as: UTF8.self)
    let rec = LiveHint.record(in: frame)
    let got = inlineDecision(
      cursor: c.cursor, recSeq: rec?.seq, recDev: rec?.dev, me: c.me, running: c.running)
    precondition(got.rawValue == c.expect, "inline vector \(c.name): \(got)")
  }
  let none = ["not json", "{\"join\":\"x\"}"].compactMap(LiveHint.record(in:))
  precondition(none.isEmpty, "no record in these")
}

private func checkPushesFirst() {
  let now: Int64 = 1_000_000
  var r = SyncRecord(id: "a", deviceId: "mac", at: now - 500, text: "t", contentHash: "text:t")
  (r.createdAt, r.kind) = (now - 500, "text")
  func first(_ rs: [SyncRecord]) -> Bool { pushesFirst(rs, me: "mac", now: now) }
  func changed(_ change: (inout SyncRecord) -> Void) -> [SyncRecord] {
    var c = r
    change(&c)
    return [c]
  }
  precondition(first([r]), "one new copy")
  precondition(!first([]) && !first([r, r]), "exactly one")
  precondition(!first(changed { $0.createdAt = now - 10_000 }), "an older clip copied again")
  precondition(!first(changed { $0.deviceId = "phone" }), "a clip from elsewhere")
  precondition(!first(changed { $0.kind = "image" }), "a picture uploads first")
  precondition(!first(changed { $0.kind = "files" }), "so does a file")
  precondition(!first(changed { $0.deleted = true }), "a deletion")
}

/// The frame the relay sends for `r`.
private func frame(
  _ r: SyncRecord, seq: Int64, dev: String, _ a: SyncAccount, data: String? = nil
) throws -> String {
  let sealed = try data ?? a.seal(JSONEncoder().encode(r), id: r.id)
  let rec: [String: Any] = [
    "seq": seq, "id": r.id, "ts": r.updatedAt, "dev": dev, "data": sealed,
  ]
  return String(
    decoding: try JSONSerialization.data(withJSONObject: ["seq": seq, "rec": rec]), as: UTF8.self)
}

/// No relay here: whatever is applied (or refused) sends nothing.
@MainActor
private func checkApplyInline() throws {
  let account = SyncAccount.create(relay: URL(string: "http://127.0.0.1:9")!)
  let phone = try Store(path: ":memory:", deviceId: "phone")
  let s = Sync(store: try Store(path: ":memory:", deviceId: "mac"), account: account)
  var applied: [(ids: [String], live: Bool)] = []
  s.onApplied = { rs, live in applied.append((rs.map(\.id), live)) }
  var way = SyncDirection.both
  s.direction = { way }
  let key = "cursor:" + account.id
  func made(_ text: String) throws -> SyncRecord {
    let id = try phone.upsert(clip(text))
    return try phone.record(id: id)!
  }
  func cursor() throws -> String? { try s.store.kv(key) }
  let one = try made("one")
  let good = try frame(one, seq: 1, dev: "phone", account)

  precondition(!s.applyInline(good, live: true), "never synced yet: pull")
  s.force(SyncStatus.reduce(s.status, .success, now: .now))
  let bad = try frame(one, seq: 1, dev: "phone", account, data: "AAAA")
  precondition(!s.applyInline(bad, live: true), "corrupt data: pull")
  let other = try frame(one, seq: 1, dev: "phone", .create(relay: account.relay))
  precondition(!s.applyInline(other, live: true), "another key: pull")
  let gap = try frame(one, seq: 2, dev: "phone", account)
  precondition(!s.applyInline(gap, live: true), "a gap")
  way = .send
  precondition(!s.applyInline(good, live: true), "only sends: applies nothing")
  way = .both
  let untouched = try cursor() == nil && s.store.recent(limit: 9).isEmpty && applied.isEmpty
  precondition(untouched, "refused frames change nothing")

  precondition(s.applyInline(good, live: true), "the next record")
  let here = try cursor() == "1" && s.store.record(id: one.id)?.text == "one"
  precondition(here && applied.count == 1 && applied[0] == ([one.id], true), "applied, live")

  // Our own write: nothing applied, the cursor moves on. Unless it isn't here: then pull.
  let mine = try s.store.record(id: s.store.upsert(clip("mine")))!
  try s.store.markSynced([mine])
  let echo = try frame(mine, seq: 2, dev: "mac", account)
  precondition(s.applyInline(echo, live: true), "own write")
  let ghost = try frame(try made("ghost"), seq: 3, dev: "mac", account)
  precondition(!s.applyInline(ghost, live: true), "an own write that isn't here")
  let moved = try cursor() == "2"
  precondition(moved && applied.count == 1 && s.requests == 0, "own write; no request at all")
}

/// Through a real relay: B's socket is open, A copies. Applied without a request; then the same with
/// B one record behind, which must pull. Prints both times (compare them only with each other).
@MainActor
func checkInlineRelay(_ a: Sync, _ b: Sync, _ second: SyncAccount) async throws {
  var got: [String: Int64] = [:]
  b.onApplied = { rs, live in for r in rs where live { got[r.id] = nowMs() } }
  defer { b.onApplied = { _, _ in } }
  b.use(second, persist: false)
  a.start()  // A pushes first only with its socket up
  for s in [a, b] {
    try await waitUntil("connected") { s.socketConnected && healthy(s) && !s.running }
  }
  try await Task.sleep(for: .milliseconds(500))
  let key = "cursor:" + second.id
  var ms: (inline: [Int64], pull: [Int64]) = ([], [])
  for i in 0..<14 {
    let pull = i % 2 == 1
    let at = Int64(try b.store.kv(key) ?? "") ?? 0
    if pull { try b.store.setKV(key, String(at - 1)) }  // as if it missed one: a gap
    let before = b.requests
    let start = nowMs()
    let id = try a.store.upsert(clip("inline \(i)"))
    a.kick(.fresh, copied: true)
    try await waitUntil("clip \(i) arrives") { got[id] != nil && !b.running && !a.running }
    precondition((b.requests > before) == pull, "\(i): \(b.requests - before) requests")
    let cur = Int64(try b.store.kv(key) ?? "") ?? 0
    precondition(cur == at + 1, "the cursor follows: \(at) → \(cur)")
    if pull { ms.pull.append(got[id]! - start) } else { ms.inline.append(got[id]! - start) }
  }
  var load = [0.0]
  getloadavg(&load, 1)
  print(
    "copy → applied elsewhere, median of 7: inline \(ms.inline.sorted()[3]) ms, "
      + "pull \(ms.pull.sorted()[3]) ms (load \(Int(load[0])))")
  try await checkPushFirstRelay(a, b)
  // A hears its own writes: no loop.
  _ = try a.store.upsert(clip("own echo"))
  a.kick(.fresh, copied: true)
  try await Task.sleep(for: .seconds(1))
  let settled = a.requests
  try await Task.sleep(for: .seconds(1))
  precondition(a.requests == settled && healthy(a), "own echo doesn't loop")
  try await checkRelayBehind(a, b)
  let account = a.account
  a.use(nil, persist: false)
  b.use(nil, persist: false)
  a.use(account, persist: false)  // for the checks after this one, which don't need the socket
  try await waitUntil("A is back") { healthy(a) && !a.running }
}

/// The same text copied on both: A pushes its copy before it pulls B's, and both still end with one
/// clip, B's older one. At least 3 writes: both copies, then a deletion of A's (pulling first: 2).
@MainActor
private func checkPushFirstRelay(_ a: Sync, _ b: Sync) async throws {
  let key = "cursor:" + b.account!.id
  let start = Int64(try b.store.kv(key) ?? "") ?? 0
  let text = "copied on both"
  let older = try b.store.upsert(clip(text))
  a.direction = { .send }  // so B's copy waits at the relay instead of arriving at once
  await b.syncNow()
  try await Task.sleep(for: .milliseconds(300))
  try await waitUntil("A heard of it") { !a.running }
  a.direction = { .both }
  let newer = try a.store.upsert(clip(text))
  a.kick(.fresh, copied: true)
  try await waitUntil("both agree") {
    let end = Int64((try? b.store.kv(key)) ?? "") ?? 0
    return end >= start + 3 && !a.running && !b.running && !a.hasUnsent && !b.hasUnsent
  }
  for s in [a, b] {
    let kept = try s.store.record(id: older)?.deleted == false
    let gone = try s.store.record(id: newer)?.deleted != false
    precondition(older < newer && kept && gone, "one clip is left: B's")
  }
}

/// The relay lost its last record (a restored backup). The new copy must not go up before the pull:
/// its write would bring the relay level with A's cursor and hide the loss.
@MainActor
private func checkRelayBehind(_ a: Sync, _ b: Sync) async throws {
  try await waitUntil("idle") { !a.running && !b.running }
  let (seen, before) = (try a.cursor(a.account!), a.status.relayResetAt)
  try a.store.setKV("cursor:" + a.account!.id, String(seen + 1))
  let id = try a.store.upsert(clip("after the restore"))
  a.kick(.fresh, copied: true)
  try await waitUntil("A starts over") { a.status.relayResetAt != before && !a.running }
  try await waitUntil("B has it") { (try? b.store.record(id: id)) != nil && !b.running }
}

@MainActor
private func waitUntil(_ what: String, _ ok: () -> Bool) async throws {
  for _ in 0..<1500 where !ok() { try await Task.sleep(for: .milliseconds(10)) }
  precondition(ok(), "timed out: \(what)")
}
