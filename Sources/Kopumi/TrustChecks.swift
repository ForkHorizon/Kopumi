// T00 trust hotfix self-checks (H1–H7), part of `Kopumi --check`. Sync ones (H8, H9) are in SyncChecks.swift.
import AppKit
import KopumiCore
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

/// T00 H1 + T18: a second ⌘C that stores nothing never merges; nor a secret, an ignored app, a copy
/// whose app is no longer frontmost, or a pasteboard that moved on.
@MainActor
func checkDoubleCopyGuard() throws {
  typealias C = Watcher.Captured
  let t: TimeInterval = 1000
  func cap(_ n: Int, _ id: String, _ at: TimeInterval, app: String? = "app", secret: Bool = false)
    -> C
  {
    C(changeCount: n, id: id, storedAt: at, sourceApp: app, sensitive: secret)
  }
  func new(_ log: [C], _ count: Int, front: String? = "app") -> String? {
    Watcher.doubleCopyNew(log, pressAt: t, changeCount: count, frontmost: front)?.id
  }
  let first = cap(1, "a", t - 0.2)
  let second = cap(2, "b", t + 0.1)
  precondition(new([first, second], 2) == "b", "fresh copy")
  precondition(new([cap(1, "x", t - 30), first], 1) == nil, "second press stored nothing")
  precondition(new([first, second], 2, front: "other") == nil, "its app isn't frontmost")
  precondition(new([first, cap(2, "b", t + 0.1, secret: true)], 2) == nil, "secret")
  precondition(new([first, second], 3) == nil, "pasteboard moved on")
  precondition(new([], 2) == nil, "no copy")
  let pm = "com.1password.1password"
  precondition(new([cap(2, "b", t + 0.1, app: pm)], 2, front: pm) == nil, "ignored app")
  precondition(new([cap(2, "b", t + 0.1, app: nil)], 2, front: nil) == nil, "unknown app")
}

/// T00 H1 + T18, store side: the merge (smart joiner), held from sync while undoable; undo removes
/// it and restores the exact pasteboard items; a failed merge never touches the pasteboard.
@MainActor
func checkDoubleCopyMerge() async throws {
  typealias C = Watcher.Captured
  let t: TimeInterval = 1000
  func cap(_ n: Int, _ id: String, _ at: TimeInterval) -> C {
    C(changeCount: n, id: id, storedAt: at, sourceApp: "app", sensitive: false)
  }
  try await withTempStores { store, capturer in
    let w = Watcher(store: store, capturer: capturer)
    let undo = UndoCenter()
    var timers: [@MainActor () -> Void] = []
    undo.schedule = { _, work in timers.append(work) }
    undo.hud = { _, _, _ in }
    defer { undo.commitPending() }
    let pb = NSPasteboard(name: .init("kopumi-check-double-\(UUID())"))
    defer { pb.releaseGlobally() }
    let pinned = try store.upsert(textClip("pinned note"), now: 1)
    try store.setPinned(id: pinned, true, now: 2)
    let a = try store.upsert(textClip("older copy"), now: 3)
    let b = try store.upsert(textClip("newer copy"), now: 4)
    let custom = NSPasteboard.PasteboardType("com.example.rich")
    @MainActor func setBoard() -> Int {
      pb.clearContents()
      let item = NSPasteboardItem()
      item.setString("newer copy", forType: .string)
      item.setData(Data([1, 2, 3]), forType: custom)
      pb.writeObjects([item])
      return pb.changeCount
    }
    var n = setBoard()
    @MainActor func merge(_ caps: [C], front: String? = "app") async {
      w.captures = caps
      await w.mergeLatest(pressAt: t, pb: pb, frontmost: front, undo: undo)
    }
    @MainActor func untouched() -> Bool {
      pb.changeCount == n && pb.data(forType: custom) == Data([1, 2, 3])
    }
    await merge([cap(n, a, t - 0.3)])
    expect(try store.recent(limit: 9).count == 3 && untouched(), "second press stored nothing")
    await merge([cap(n, pinned, t + 0.1)])
    expect(try store.recent(limit: 9).count == 3 && untouched(), "pinned never merged")
    await merge([cap(n, b, t + 0.1)], front: "other")
    expect(try store.recent(limit: 9).count == 3 && untouched(), "app no longer frontmost")
    // A fresh copy: appended to the newest other clip, a space between two short phrases.
    await merge([cap(n, b, t + 0.1)])
    precondition(
      pb.string(forType: .string) == "older copy newer copy",
      "merged: \(pb.string(forType: .string) ?? "nil")")
    guard let m = try store.search("older newer", limit: 9).first else {
      preconditionFailure("merged clip stored")
    }
    expect(try store.pendingSync(limit: 99).allSatisfy { $0.id != m.id }, "merge held from sync")
    expect(undo.pending != nil, "merge undoable")
    // Undo: the merged clip goes (never pushed), the exact items come back, marked as ours.
    expect(undo.undo(), "undo ran")
    expect(try store.search("older newer", limit: 9).isEmpty, "merged clip removed")
    expect(try store.pendingSync(limit: 99).allSatisfy { $0.id != m.id }, "removal stays local")
    precondition(pb.string(forType: .string) == "newer copy", "text restored")
    precondition(pb.data(forType: custom) == Data([1, 2, 3]), "every type restored")
    precondition(Paster.lastWrite == pb.changeCount, "restore marked as Kopumi's own write")
    // Again, and let the window end: the merge is released to sync.
    n = setBoard()
    await merge([cap(n, b, t + 0.1)])
    guard let m2 = try store.search("older newer", limit: 9).first else {
      preconditionFailure("merged again")
    }
    for fire in timers { fire() }
    expect(undo.pending == nil, "committed on TTL")
    expect(try store.pendingSync(limit: 99).contains { $0.id == m2.id }, "pushed after commit")
    // Undo after a newer copy: the merge goes, the newer copy stays on the pasteboard.
    n = setBoard()
    try store.upsert(textClip("third one"), now: 5)
    let c = try store.search("third", limit: 1)[0].id
    await merge([cap(n, c, t + 0.1)])
    pb.clearContents()
    pb.setString("copied since", forType: .string)
    undo.undo()
    precondition(pb.string(forType: .string) == "copied since", "a newer copy wins over undo")
  }
  try await checkInterruptedMerge()
}

/// Something copied while the merge was being saved: never overwritten, and the merge syncs.
@MainActor
private func checkInterruptedMerge() async throws {
  try await withTempStores { store, capturer in
    let w = Watcher(store: store, capturer: capturer)
    let undo = UndoCenter()
    undo.schedule = { _, _ in }
    undo.hud = { _, _, _ in }
    let pb = NSPasteboard(name: .init("kopumi-check-interrupted-\(UUID())"))
    defer { pb.releaseGlobally() }
    try store.upsert(textClip("older copy"), now: 1)
    let b = try store.upsert(textClip("newer copy"), now: 2)
    pb.clearContents()
    pb.setString("newer copy", forType: .string)
    w.captures = [
      Watcher.Captured(
        changeCount: pb.changeCount, id: b, storedAt: 1000.1, sourceApp: "app", sensitive: false)
    ]
    await w.mergeLatest(pressAt: 1000, pb: pb, frontmost: "app", undo: undo) {
      pb.clearContents()
      pb.setString("copied during the save", forType: .string)
    }
    precondition(pb.string(forType: .string) == "copied during the save", "a newer copy stays")
    expect(try store.search("older newer", limit: 9).count == 1, "the merge was stored")
    expect(undo.pending == nil && Store.hidden.withLock { $0.held.isEmpty }, "not held any more")
  }
  checkBorrowedClipboard()
}

/// What an undo puts back is the user's own copy, like after a chord: on this Mac only, not an
/// echo, still forgotten, its cleaned link still pending. A clipboard macOS won't let Kopumi read
/// is never put back empty (T04).
@MainActor
private func checkBorrowedClipboard() {
  let pb = NSPasteboard(name: .init("kopumi-check-borrow-\(UUID())"))
  let saved = (
    Paster.pasteboard, Paster.onCleanWrite, Prefs.forgottenChangeCount, AccessGuard.shared,
    Paster.cleanPending.withLock { $0 }
  )
  Paster.pasteboard = pb
  var told = -1
  Paster.onCleanWrite = { told = $0 }
  defer {
    (Paster.pasteboard, Paster.onCleanWrite) = (saved.0, saved.1)
    (Prefs.forgottenChangeCount, AccessGuard.shared) = (saved.2, saved.3)
    Paster.cleanPending.withLock { $0 = saved.4 }
    pb.releaseGlobally()
  }
  let undo = UndoCenter()
  undo.schedule = { _, _ in }
  undo.hud = { _, _, _ in }
  func paste() {
    undo.pastedAI {
      pb.clearContents()
      pb.setString("AI result", forType: .string)
    }
  }
  pb.clearContents()
  pb.setString("mine", forType: .string)
  Prefs.forgottenChangeCount = pb.changeCount
  let link = Paster.CleanPending(changeCount: pb.changeCount, text: "clean", removed: 1)
  Paster.cleanPending.withLock { $0 = link }
  let echoes = Paster.recentWrites
  paste()
  let undone = undo.undo()
  let count = pb.changeCount
  let forgotten = Prefs.forgottenChangeCount
  Prefs.forgottenChangeCount = saved.2  // explicit: a crash mid-check must not keep it
  precondition(undone && pb.string(forType: .string) == "mine", "the clipboard is back")
  precondition(forgotten == count && Paster.lastWrite == count && told == count, "ours, forgotten")
  precondition(Paster.cleanPending.withLock { $0?.changeCount } == count, "still pasted cleaned")
  precondition(Paster.recentWrites == echoes, "a real re-copy of it counts")
  for state in [AccessState.asks, .denied, .deniedSuspected] {
    let access = AccessGuard(read: { .default })
    access.force(state)
    AccessGuard.shared = access
    paste()
    precondition(undo.pending == nil, "\(state): not read, so nothing to put back")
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
    id: "01936c2e-7b1a-7c00-8000-000000000501", deviceId: "phone", at: 4,
    text: "ghp_" + String(repeating: "c", count: 36), contentHash: "text:remote-secret")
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
      id: "00000000-0000-7000-8000-000000000001", deviceId: "phone", at: 11, text: text,
      contentHash: Watcher.hash("text", Data(text.utf8)))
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
  let invite = Invite(
    relay: URL(string: "https://relay.example.com")!, account: UUID().uuidString.lowercased(),
    secret: randomBytes(16), inviterPub: randomBytes(32))
  precondition(isSensitive(invite.link), "an invite is a secret")  // T39
  let pb = NSPasteboard(name: .init("kopumi-check-link-\(UUID())"))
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
  // v5 (T09), v6 and v7 (T10), v8 (T13), v9 (T24), v10 (T26) weren't there either
  try store!.run("DROP INDEX clips_pixel")
  for t in [
    "TRIGGER usage_gone", "TRIGGER usage_dropped", "TABLE usage", "TABLE affinity",
    "TABLE kindAffinity", "TRIGGER clips_st_gone", "TRIGGER clips_tri_ai", "TRIGGER clips_tri_ad",
    "TRIGGER clips_tri_au", "TABLE clips_tri", "INDEX clips_copied",
    "TABLE action_usage", "TABLE agent_log", "INDEX clips_name", "TRIGGER clips_name_gone",
    "TRIGGER clips_template_gone", "TRIGGER clips_tpl_gone", "TRIGGER clips_tpl_dropped",
  ] {
    try store!.run("DROP \(t)")
  }
  for col in [
    "localOnly", "extra", "pinnedAt", "titleAt", "titleSrc", "lastUsedBy", "pixelKey", "searchText",
    "copiedAt", "name", "nameAt", "template", "templateAt",
  ] {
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
  for _ in 0..<3000 where model.result == nil { try await Task.sleep(for: .milliseconds(10)) }
  try await Task.sleep(for: .milliseconds(500))  // the first one's would come now
  precondition(
    model.result == "second result" && model.running == nil,
    "only the newest action lands: \(model.result ?? "nil")")
}

/// precondition for conditions that call throwing code (its autoclosure can't throw).
func expect(_ ok: Bool, _ message: String) { precondition(ok, message) }
