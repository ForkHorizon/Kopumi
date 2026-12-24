// T38 checks: clips sent to this Mac on purpose (RemoteApply.swift). Part of --check.
import AppKit

private let phone = "phone"

private func sent(
  _ id: String, at: Int64?, text: String? = "t", kind: String = "text", to: String? = nil
) -> SyncRecord {
  var r = SyncRecord(
    id: id, createdAt: 1, updatedAt: at ?? 1, lastUsedAt: at ?? 1, deviceId: phone, kind: kind,
    text: text,
    contentHash: text.map { Watcher.hash("text", Data($0.utf8)) } ?? "image:" + id,
    pinned: false, deleted: false, lastUsedBy: phone)
  (r.explicitAt, r.sendTo) = (at, to)
  return r
}

/// The pure rule.
func checkExplicitPick() {
  let now: Int64 = 1_000_000_000
  func pick(_ rs: [SyncRecord], applied: Int64 = 0, localCopy: Int64 = 0) -> String? {
    explicitPick(rs, me: "mac", lastExplicitApplied: applied, localCopyAt: localCopy, now: now)?.id
  }
  let fresh = sent("a", at: now - 1_000)
  precondition(pick([fresh]) == "a", "fresh")
  precondition(pick([sent("a", at: nil)]) == nil, "a passive capture is not an explicit send")
  precondition(pick([sent("a", at: now - 120_000)]) == "a", "exactly 2 min")
  precondition(pick([sent("a", at: now - 120_001)]) == nil, "stale")
  precondition(pick([sent("a", at: now + 600_000)]) == "a", "a phone clock within the skew cap")
  precondition(pick([sent("a", at: now + 600_001)]) == nil, "further ahead")
  precondition(pick([fresh], applied: now - 1_000) == nil, "already applied (re-pull, edit, pin)")
  precondition(pick([fresh], applied: now - 1_001) == "a", "sent again")
  precondition(pick([fresh], localCopy: now - 5_000) == nil, "a local copy 5 s ago")
  precondition(pick([fresh], localCopy: now - 9_999) == nil, "just inside 10 s")
  precondition(pick([fresh], localCopy: now - 10_000) == "a", "a local copy 10 s ago")
  precondition(pick([sent("i", at: now, text: nil, kind: "image")]) == "i", "image without blob")
  precondition(pick([sent("f", at: now, text: "/x", kind: "files")]) == nil, "files")
  precondition(pick([sent("a", at: now, to: "mac")]) == "a", "for this Mac")
  precondition(pick([sent("a", at: now, to: "other-mac")]) == nil, "for another device")
  var gone = fresh
  gone.makeTombstone()
  precondition(pick([gone]) == nil, "deleted")
  precondition(pick([sent("b", at: now), fresh]) == "b", "the latest send")
}

/// Through a Store, as main.swift's onApplied: secrets, "Only show in Kopumi", one-shot, a twin.
@MainActor
func checkExplicitSend() throws {
  let suite = "kopumi-check-explicit-\(UUID())"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let store = try Store(path: ":memory:", deviceId: "mac")
  let now = nowMs()
  func apply(_ r: SyncRecord) throws -> [SyncRecord] { try store.applyRemote(r).map { [$0] } ?? [] }
  func decide(_ rs: [SyncRecord], replaces: Bool = true, localCopy: Int64 = 0) throws
    -> ExplicitSend?
  {
    try store.explicitSend(
      rs, lastApplied: 0, localCopyAt: localCopy, replaces: replaces, now: now)
  }
  let first = try apply(sent("b1", at: now, text: "hello"))
  precondition(first.first?.explicitAt == now, "the merged record keeps the stamp")
  expect(try decide(first) == .apply(first[0]), "applied")
  expect(try decide(first, replaces: false) == .show(first[0]), "\"Only show in Kopumi\"")
  expect(try decide(first, localCopy: now - 5_000) == .show(first[0]), "a fresh local copy")

  let key = try apply(sent("b2", at: now, text: "ghp_" + String(repeating: "a1B2", count: 9)))
  precondition(key.count == 1, "stored")
  expect(try decide(key) == nil, "a secret here is neither applied nor announced")

  // Refused as a secret, or for another device: the passive rule doesn't take it either.
  let other = try apply(sent("b3", at: now, text: "for the other Mac", to: "other-mac"))
  expect(try decide(other) == nil && other.count == 1, "not for this Mac")
  precondition(store.passive(key + other + first, now: now) == first, "refused sends stay out")
  precondition(
    store.passive(other, now: now + 120_001) == other, "an old stamp doesn't hide a later copy")

  // One-shot, by the remembered stamp; the passive rule stays off it too.
  precondition(
    takeExplicit(first, store: store, localCopyAt: now, defaults: defaults) == .show(first[0]),
    "announced over a fresh copy")
  precondition(
    takeExplicit(first, store: store, localCopyAt: 0, defaults: defaults) == nil, "only once")
  precondition(defaults.integer(forKey: "remoteCopied") == Int(now), "remotePick skips it")

  // The stamp survives an edit here (it lives in the extra column) and goes out again.
  try store.setPinned(id: "b1", true)
  let out = try store.pendingSync(limit: 10).first { $0.id == "b1" }
  precondition(out?.explicitAt == now && out?.extra.isEmpty == true, "kept, and not as unknown")

  // The same text is already here under a smaller id: the record gives way, our clip is applied.
  _ = try apply(sent("a0", at: nil, text: "already here"))
  let twin = try apply(sent("c0", at: now + 1, text: "already here"))
  precondition(twin.first?.id == "a0" && twin.first?.explicitAt == now + 1, "our own copy")
  expect(try decide(twin).map(\.record.id) == "a0", "applied by its content")
  expect(try store.record(id: "a0")?.explicitAt == now + 1, "stored, so it survives and goes out")
  let order = try store.pendingSync(limit: 10).map(\.id).filter { $0 == "a0" || $0 == "c0" }
  precondition(order == ["a0", "c0"], "the clip goes out before the tombstone")
  expect(try store.record(id: "c0")?.deleted == true, "the smaller id stays")
}
