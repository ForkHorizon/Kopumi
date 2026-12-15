// T00 trust hotfix self-checks (H1–H7), part of `Kopumi --check`. Sync ones (H8, H9) are in SyncChecks.swift.
import AppKit
import SQLite3

/// Keys typed behind a ⌘V go out after the paste, in the order typed; nothing armed = nothing sent.
func checkReplayQueue() {
  func names(_ steps: [ReplayQueue<String>.Step]) -> [String] {
    steps.map { if case .replay(let e) = $0 { "replay \(e)" } else { "post ⌘V" } }
  }
  var q = ReplayQueue<String>()
  precondition(q.flush().isEmpty && !q.armed, "idle queue sends nothing")
  q.arm("⏎ down")
  precondition(q.armed)
  precondition(!q.hold("⏎ up"), "room left")
  precondition(
    names(q.flush()) == ["post ⌘V", "replay ⏎ down", "replay ⏎ up"],
    "paste first, then keys in order")
  precondition(!q.armed && q.flush().isEmpty, "flushed once")
  q.arm("a")
  let full = (1..<ReplayQueue<String>.limit).map { q.hold("k\($0)") }
  precondition(
    full.last == true && full.dropLast().allSatisfy { !$0 }, "full at the cap: replay at once")
  precondition(names(q.flush()).count == 1 + ReplayQueue<String>.limit)
}

/// T00 H1: a second ⌘C that stores nothing never merges or touches the pasteboard; a pinned clip is
/// never merged; two fresh copies from the same app still merge.
@MainActor
func checkDoubleCopyGuard() throws {
  typealias C = Watcher.Captured
  let t: TimeInterval = 1000
  func cap(_ n: Int, _ id: String, _ at: TimeInterval, app: String? = "app", secret: Bool = false)
    -> C
  {
    C(changeCount: n, id: id, storedAt: at, sourceApp: app, sensitive: secret)
  }
  let first = cap(1, "a", t - 0.2)
  let second = cap(2, "b", t + 0.1)
  precondition(
    Watcher.doubleCopyPair([first, second], pressAt: t, changeCount: 2)! == ("a", "b"), "fresh pair"
  )
  precondition(
    Watcher.doubleCopyPair([cap(1, "x", t - 30), first], pressAt: t, changeCount: 1) == nil,
    "second press stored nothing")
  precondition(
    Watcher.doubleCopyPair([cap(1, "x", t - 30), second], pressAt: t, changeCount: 2) == nil,
    "first copy is old")
  precondition(
    Watcher.doubleCopyPair([first, cap(2, "b", t + 0.1, app: "other")], pressAt: t, changeCount: 2)
      == nil, "other app")
  precondition(
    Watcher.doubleCopyPair([first, cap(2, "b", t + 0.1, secret: true)], pressAt: t, changeCount: 2)
      == nil, "secret")
  precondition(
    Watcher.doubleCopyPair([first, second], pressAt: t, changeCount: 3) == nil,
    "pasteboard moved on")
  precondition(Watcher.doubleCopyPair([second], pressAt: t, changeCount: 2) == nil, "one copy")
}

/// T00 H1, store side: the merge itself, written through the Capturer (T02).
@MainActor
func checkDoubleCopyMerge() async throws {
  typealias C = Watcher.Captured
  let t: TimeInterval = 1000
  func cap(_ n: Int, _ id: String, _ at: TimeInterval) -> C {
    C(changeCount: n, id: id, storedAt: at, sourceApp: "app", sensitive: false)
  }
  try await withTempStores { store, capturer in
    let w = Watcher(store: store, capturer: capturer)
    let pb = NSPasteboard(name: .init("kopumi-check-double"))
    defer { pb.releaseGlobally() }
    let pinned = try store.upsert(textClip("pinned note"), now: 1)
    try store.setPinned(id: pinned, true, now: 2)
    let a = try store.upsert(textClip("older copy"), now: 3)
    pb.clearContents()
    pb.setString("untouched", forType: .string)
    let n = pb.changeCount
    // Second press stored nothing: the newest capture is from before it.
    w.captures = [cap(n - 1, pinned, t - 5), cap(n, a, t - 0.3)]
    await w.mergeLatest(pressAt: t, pb: pb)
    expect(try store.recent(limit: 9).count == 2, "store untouched")
    precondition(
      pb.changeCount == n && pb.string(forType: .string) == "untouched", "pasteboard untouched")
    // Copying the pinned text again: a pinned clip is never merged.
    w.captures = [cap(n - 1, a, t - 0.3), cap(n, pinned, t + 0.1)]
    await w.mergeLatest(pressAt: t, pb: pb)
    expect(try store.recent(limit: 9).count == 2 && pb.changeCount == n, "pinned never merged")
    // Two fresh copies from the same app, a pinned clip in the store: the two copies merge.
    let b = try store.upsert(textClip("newer copy"), now: 4)
    w.captures = [cap(n - 1, a, t - 0.3), cap(n, b, t + 0.1)]
    await w.mergeLatest(pressAt: t, pb: pb)
    precondition(
      pb.string(forType: .string) == "older copy\nnewer copy",
      "merged: \(pb.string(forType: .string) ?? "nil")")
    expect(try store.search("older newer", limit: 9).count == 1, "merged clip stored")
  }
}

/// T00 H4: once a secret, always a secret; secrets stay out of the index and out of sync, also
/// after a relaunch (no reindex at launch since T02: the triggers alone keep the index honest).
@MainActor
func checkSecretFlagAndFTS() throws {
  let path = NSTemporaryDirectory() + "kopumi-secret-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let secret = "token sk-ant-api03-abcdefghijklmnopqrstuvwxyz"
  let token = "abcdefghijklmnopqrstuvwxyz"
  func hits(_ s: Store) throws -> Int {
    var n = -1
    try s.run("SELECT count(*) FROM clips_fts WHERE clips_fts MATCH ?", [token]) {
      n = Int(sqlite3_column_int($0, 0))
    }
    return n
  }
  func integrity(_ s: Store) throws {
    try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
  }
  var store: Store? = try Store(path: path, deviceId: "mac")
  let s = store!
  // Saved before the classifier knew the pattern: plain, indexed, pending.
  var c = NewClip(kind: .text, text: secret, contentHash: Watcher.hash("text", Data(secret.utf8)))
  let id = try s.upsert(c, now: 1)
  expect(try hits(s) == 1, "plain text is indexed")
  // Copied again now that it's a secret.
  c.sensitive = true
  try s.upsert(c, now: 2)
  expect(try s.clips(ids: [id], now: 0).first?.sensitive == true, "flag kept")
  expect(try hits(s) == 0, "secret left the index after upsert")
  expect(try s.pendingSync(limit: 9).allSatisfy { $0.id != id }, "secret never pushed")
  // A later copy the classifier doesn't flag (rules change): still a secret (MAX).
  c.sensitive = false
  try s.upsert(c, now: 3)
  expect(
    try s.clips(ids: [id], now: 0).first?.sensitive == true && hits(s) == 0, "MAX keeps the flag")
  // A record from a device that didn't flag it.
  let remote = SyncRecord(
    id: "01936c2e-7b1a-7c00-8000-000000000501", createdAt: 4, updatedAt: 4, lastUsedAt: 4,
    deviceId: "phone", kind: "text", text: "ghp_" + String(repeating: "c", count: 36),
    contentHash: "text:remote-secret", pinned: false, deleted: false)
  try s.applyRemote(remote, now: 4)
  expect(try s.clips(ids: [remote.id], now: 0).first?.sensitive == true, "remote secret flagged")
  expect(try s.pendingSync(limit: 9).isEmpty, "remote secret never pushed")
  // Deleting and expiring secrets keeps the index sound; ordinary text is still found.
  try s.upsert(textClip("plain words"), now: 5)
  try s.markSynced(try s.pendingSync(limit: 9))
  try s.delete(id: remote.id, now: 6)
  let gone = try s.pendingSync(limit: 9)
  precondition(
    gone.count == 1 && gone[0].id == remote.id && gone[0].deleted && gone[0].text == nil,
    "its deletion syncs")
  try s.prune(maxItems: 100, now: 6 + Store.sensitiveTTL + 1)
  try integrity(s)
  store = nil
  let reopened = try Store(path: path, deviceId: "mac")  // a relaunch
  expect(try hits(reopened) == 0, "secret not indexed after reopening")
  expect(try reopened.search("plain", limit: 9).count == 1, "plain text indexed after reopening")
  try integrity(reopened)

  // The twin rule never swaps a local secret for an unflagged copy: the kept row is flagged.
  try withTempStore { t in
    let text = "the diary entry nobody else may read"
    let local = try t.upsert(
      NewClip(
        kind: .text, text: text, contentHash: Watcher.hash("text", Data(text.utf8)), sensitive: true
      ), now: 10)
    let twin = SyncRecord(
      id: "00000000-0000-7000-8000-000000000001", createdAt: 11, updatedAt: 11, lastUsedAt: 11,
      deviceId: "phone", kind: "text", text: text,
      contentHash: Watcher.hash("text", Data(text.utf8)),
      pinned: false, deleted: false)
    try t.applyRemote(twin, now: 12)
    expect(try t.clips(ids: [twin.id], now: 0).first?.sensitive == true, "kept twin is flagged")
    expect(try t.clip(id: local) == nil, "local copy gave way")
    expect(try t.pendingSync(limit: 9).allSatisfy { $0.text == nil }, "no secret text pushed")
    expect(try t.search("diary", limit: 9).isEmpty, "not indexed")
  }
}

/// T00 H3: a pairing link (it holds the sync key) is a secret, Copy Link skips history, and links
/// saved before this fix are deleted on every device.
@MainActor
func checkPairingLinkSecret() throws {
  let link = SyncAccount.create(relay: URL(string: "https://relay.example.com")!).link
  precondition(isSensitive(link), "pairing link is a secret")
  let pb = NSPasteboard(name: .init("kopumi-check-link"))
  defer { pb.releaseGlobally() }
  copySecret(link, to: pb)
  precondition(pb.string(forType: .string) == link, "link copied")
  precondition(
    Watcher.capture(pb, sourceApp: "com.daliys.kopumi") == nil, "Copy Link skips history")

  // A v2 database (before T00) holding a link: the migration deletes it and syncs the deletion.
  let path = NSTemporaryDirectory() + "kopumi-link-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  var store: Store? = try Store(path: path, deviceId: "mac")
  let id = try store!.upsert(
    NewClip(kind: .text, text: link, contentHash: Watcher.hash("text", Data(link.utf8))))
  let keep = try store!.upsert(textClip("keep me"))
  // as stored before the fix
  try store!.run("UPDATE clips SET sensitive=0, expiresAt=NULL, dirty=0")
  try store!.run("UPDATE clips SET pinned=1, title='Old', lastUsedBy=NULL WHERE id=?", [keep])
  // v5 (T09), v6 and v7 (T10), v8 (T13) weren't there either
  try store!.run("DROP INDEX clips_pixel")
  for col in ["localOnly", "extra", "pinnedAt", "titleAt", "titleSrc", "lastUsedBy", "pixelKey"] {
    try store!.run("ALTER TABLE clips DROP COLUMN \(col)")
  }
  try store!.run("PRAGMA user_version = 2")
  store = nil
  let migrated = try Store(path: path, deviceId: "mac")
  expect(try migrated.clip(id: id) == nil && migrated.clip(id: keep) != nil, "link gone, rest kept")
  // T10 backfill: pins and titles as of before, the last use by the creator.
  let k = try migrated.records(forCheck: keep)
  precondition(
    k.pinned && k.pinnedAt == k.updatedAt && k.title == "Old" && k.titleSrc == "auto"
      && k.titleAt == k.createdAt && k.lastUsedBy == "mac", "v7 backfill")
  let pushed = try migrated.pendingSync(limit: 9)
  precondition(
    pushed.map(\.id) == [id] && pushed[0].deleted && pushed[0].text == nil, "deletion syncs")
  expect(try migrated.search("kopumi", limit: 9).isEmpty, "not searchable")
}

/// T00 H7: when meaning-based hits merge in, the highlighted clip stays highlighted.
@MainActor
func checkSelectionKept() {
  func c(_ id: String) -> Clip {
    Clip(id: id, kind: .text, text: id, title: nil, sourceApp: nil, sensitive: false, lastUsedAt: 0)
  }
  let keyword = [c("a"), c("b"), c("c")]
  let (clips, sel) = PanelModel.merged(keyword, [c("c"), c("d")], keep: "a")
  precondition(clips.first?.id == "c", "fusion re-sorts")
  precondition(clips[sel].id == "a", "highlight follows the clip, not the row")
  precondition(PanelModel.merged(keyword, [], keep: nil).1 == 0, "nothing highlighted: top")
}

/// T00 H5: a second action cancels the first, and the first's result never shows.
@MainActor
func checkActionCancel() async throws {
  let path = NSTemporaryDirectory() + "kopumi-action-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let model = PanelModel(store: try Store(path: path, deviceId: "mac"), embedder: Embedder())
  model.start(
    "first", describe: { _ in "error" },
    {
      try? await Task.sleep(for: .milliseconds(300))  // ignores cancellation on purpose
      return "first result"
    })
  model.start(
    "second", describe: { _ in "error" },
    {
      try await Task.sleep(for: .milliseconds(50))
      return "second result"
    })
  try await Task.sleep(for: .milliseconds(500))
  precondition(
    model.result == "second result" && model.running == nil,
    "only the newest action lands: \(model.result ?? "nil")")
}

/// precondition for conditions that call throwing code (its autoclosure can't throw).
func expect(_ ok: Bool, _ message: String) { precondition(ok, message) }
