// T27 self-checks: copiedAt, Forget Recent / Last through the held delete, age retention, Ignore
// Next Copy, pause text, the v11 backfill, and a forget reaching another store (and the relay).
import AppKit
import KopumiCore
import SQLite3

@MainActor
func checkForget() async throws {
  let savedCount = Prefs.forgottenChangeCount
  defer { Prefs.forgottenChangeCount = savedCount }
  checkForgetText()
  try withTempStore { try checkCopiedAt($0) }
  try withTempStore { try checkForgetHeld($0) }
  try withTempStore { try checkAgePrune($0) }
  try checkCopiedAtBackfill()
  try checkForgetAcrossStores()
  try withTempStore { try checkForgetMenu($0) }
  try await checkIgnoreNext()
  print("forget passed")
}

private func copiedAt(_ s: Store, _ id: String) throws -> Int64? {
  var v: Int64?
  try s.run("SELECT copiedAt FROM clips WHERE id=?", [id]) {
    v = sqlite3_column_type($0, 0) == SQLITE_NULL ? nil : sqlite3_column_int64($0, 0)
  }
  return v
}
private func row(_ s: Store, _ id: String) throws -> (deleted: Bool, dirty: Bool, local: Bool) {
  var r = (false, false, false)
  try s.run("SELECT deleted, dirty, localOnly FROM clips WHERE id=?", [id]) {
    r = (
      sqlite3_column_int($0, 0) == 1, sqlite3_column_int($0, 1) == 1, sqlite3_column_int($0, 2) == 1
    )
  }
  return r
}
private func pendingIds(_ s: Store) throws -> Set<String> {
  Set(try s.pendingSync(limit: 999).map(\.id))
}
@MainActor private func quietUndo() -> (UndoCenter, () -> Void) {
  let u = UndoCenter()
  var timers: [@MainActor () -> Void] = []
  u.schedule = { timers.append($1) }
  u.hud = { _, _, _ in }
  return (u, { timers.last?() })
}

@MainActor
private func checkForgetText() {
  let now = Date(timeIntervalSince1970: 1_000_000)
  expect(
    Prefs.pauseLeft(until: now.addingTimeInterval(11 * 60 + 5), now: now) == "12 min", "12 min")
  expect(Prefs.pauseLeft(until: now.addingTimeInterval(3600), now: now) == "1 h", "1 h")
  expect(Prefs.pauseLeft(until: now.addingTimeInterval(3900), now: now) == "1 h 5 min", "1 h 5")
  expect(Prefs.pauseLeft(until: .distantFuture, now: now) == nil, "until resumed: no time")
  var cal = Calendar(identifier: .gregorian)
  cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
  let w = MenuController.forgetWindows(now: now, calendar: cal)
  let ms: Int64 = 1_000_000_000
  expect(w.map(\.0) == ["Last 5 minutes", "15 minutes", "1 hour", "Today"], "window titles")
  expect(w[0].1 == ms - 300_000 && w[2].1 == ms - 3_600_000, "minute windows")
  expect(w[3].1 == Int64(cal.startOfDay(for: now).timeIntervalSince1970 * 1000), "local midnight")
}

/// copiedAt: set on insert and re-copy, never by a paste; the acceptance cases for "5 minutes".
@MainActor
private func checkCopiedAt(_ s: Store) throws {
  let week: Int64 = 7 * 86_400_000
  let now: Int64 = 10 * week
  let old = try s.upsert(textClip("first copied last week"), now: now - week)
  expect(try copiedAt(s, old) == now - week, "copiedAt on insert")
  let pasted = try s.upsert(textClip("copied an hour ago"), now: now - 3_600_000)
  try s.touch(id: pasted, now: now)  // pasted just now
  expect(try copiedAt(s, pasted) == now - 3_600_000, "a paste never sets copiedAt")
  expect(try s.clip(id: pasted)!.lastUsedAt >= now, "but it is the last used")
  try s.upsert(textClip("first copied last week"), now: now)  // copied again now
  expect(try copiedAt(s, old) == now, "a re-copy sets copiedAt")
  try s.touch(id: pasted, now: now + 1)  // the last used now, but not the last copied
  let pin = try s.upsert(textClip("pinned, copied now"), now: now)
  try s.setPinned(id: pin, true, now: now)
  let five = now - 300_000
  expect(try s.countSince(five, now: now) == 1, "5 min: the re-copied one, not the pasted one")
  expect(try s.idsSince(five, now: now) == [old], "ids for 5 min")
  expect(try s.countSince(now - 2 * 3_600_000, now: now) == 2, "2 h: pins excluded")
  expect(try s.lastCopied(now: now)?.id == old, "last copy: newest copiedAt, never a pin")
  let secret = try s.setSecret(id: pasted, true, now: now)!
  expect(try copiedAt(s, secret) == now - 3_600_000, "marking secret keeps copiedAt")
}

/// The forget goes through the held delete: hidden, not pushed, undo restores everything with no
/// sync traffic; the commit tombstones with sync.
@MainActor
private func checkForgetHeld(_ s: Store) throws {
  let (u, fire) = quietUndo()
  defer {
    u.commitPending()
    Store.updateHidden { $0 = HiddenRows() }
  }
  let now: Int64 = 100_000_000
  let a = try s.upsert(textClip("recent a"), now: now - 10_000)
  let b = try s.upsert(textClip("recent b"), now: now - 5_000)
  let older = try s.upsert(textClip("older"), now: now - 3_600_000)
  let pin = try s.upsert(textClip("pinned recent"), now: now - 1_000)
  try s.setPinned(id: pin, true, now: now)
  try s.saveEnrichment(id: a, title: nil, ocr: nil, embedding: ("m", [1, 0]), now: now)
  try s.markSynced(try s.pendingSync(limit: 99))
  expect(try pendingIds(s).isEmpty, "all pushed before")

  expect(u.forgetSince(now - 60_000, store: s, now: now) == 2, "forgets a and b, not the pin")
  expect(try s.countSince(0, now: now) == 1, "only `older` visible")
  expect(try pendingIds(s).isEmpty, "nothing pushed in the window")
  expect(try !row(s, a).deleted && !row(s, b).deleted, "not tombstoned yet")
  expect(u.undo(), "undo")
  expect(try s.clip(id: a)?.text == "recent a" && s.blobs(id: a).count == 1, "text and blob back")
  expect(try s.int("SELECT count(*) FROM embeddings") == 1, "embedding back")
  expect(try pendingIds(s).isEmpty, "undo: no sync traffic")

  // Forget Last Copy: the newest copiedAt (b), never the pin.
  expect(u.forgetLast(store: s, now: now)?.id == b, "forget last = b")
  Prefs.forgottenChangeCount = -1
  fire()
  expect(Prefs.forgottenChangeCount == NSPasteboard.general.changeCount, "a relaunch skips it")
  expect(try row(s, b).deleted && pendingIds(s) == [b], "committed: tombstone, synced")
  expect(try !row(s, a).deleted && !row(s, older).deleted && !row(s, pin).deleted, "others stay")

  // A re-copy inside the window keeps its row.
  u.forgetSince(now - 60_000, store: s, now: now)
  try s.upsert(textClip("recent a"), now: now + 1_000)
  fire()
  expect(try !row(s, a).deleted, "re-copied in the window: kept")
  u.forgetSince(0, store: s, now: now + 2_000)  // "Today": everything unpinned
  fire()
  expect(try row(s, a).deleted && row(s, older).deleted && !row(s, pin).deleted, "pins kept")
  expect(try s.int("SELECT count(*) FROM embeddings") == 0, "embeddings gone")
}

/// Age retention: local tombstones (dirty=0, localOnly), pictures sooner, pins never.
@MainActor
private func checkAgePrune(_ s: Store) throws {
  let day: Int64 = 86_400_000
  let now = 100 * day
  // In time order: version stamps never go back (HLC).
  let pin = try s.upsert(textClip("pinned old"), now: now - 90 * day)
  try s.setPinned(id: pin, true, now: now - 90 * day)
  let old = try s.upsert(textClip("used 40 days ago"), now: now - 40 * day)
  let pastedOld = try s.upsert(textClip("copied 40 days ago, pasted today"), now: now - 40 * day)
  let kept = try s.upsert(textClip("used 10 days ago"), now: now - 10 * day)
  let img = try s.upsert(
    NewClip(kind: .image, text: nil, contentHash: "image:x", blobs: [("public.png", Data([1]))]),
    now: now - 8 * day)
  try s.touch(id: pastedOld, now: now - day)
  try s.markSynced(try s.pendingSync(limit: 99))
  try s.prune(maxItems: 500, maxAgeDays: 0, now: now)
  expect(try !row(s, old).deleted, "forever keeps all")
  try s.prune(maxItems: 500, maxAgeDays: 30, now: now)
  let o = try row(s, old)
  expect(o.deleted && !o.dirty && o.local, "age prune is local (dirty=0, localOnly)")
  expect(try pendingIds(s).isEmpty, "never reaches other devices")
  expect(try !row(s, kept).deleted && !row(s, pastedOld).deleted, "recent use keeps a clip")
  expect(try !row(s, pin).deleted, "pins never pruned")
  expect(try row(s, img).deleted, "pictures go after 7 days when an age is set")
}

/// v11 on a v10 database: copiedAt = createdAt.
@MainActor
private func checkCopiedAtBackfill() throws {
  let path = NSTemporaryDirectory() + "kopumi-forget-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  var id = ""
  do {
    let s = try Store(path: path, deviceId: "mac")
    id = try s.upsert(textClip("from before v11"), now: 1234)
    try s.exec(
      """
      \(undoPinMigrations) DROP TABLE agent_log; DROP TABLE action_usage; DROP INDEX clips_copied; ALTER TABLE clips DROP COLUMN copiedAt;
      PRAGMA user_version=10;
      """)
  }
  let s = try Store(path: path, deviceId: "mac")
  expect(try s.int("PRAGMA user_version") == Int64(Store.migrations.count), "migrated")
  let created = try s.int("SELECT createdAt FROM clips")
  expect(try copiedAt(s, id) == created, "backfill copiedAt = createdAt")
}

/// Two stores: a clip new from the other device counts as recent here; a forget's tombstone
/// applies on the other store.
@MainActor
private func checkForgetAcrossStores() throws {
  let mac = try Store(path: ":memory:", deviceId: "mac")
  let phone = try Store(path: ":memory:", deviceId: "phone")
  let (u, fire) = quietUndo()
  defer { Store.updateHidden { $0 = HiddenRows() } }
  let now = nowMs()
  let id = try phone.upsert(textClip("oops, my recovery phrase"), now: now - 2_000)
  for r in try phone.pendingSync(limit: 9) { try mac.applyRemote(r, now: now) }
  expect(try copiedAt(mac, id).map { abs($0 - (now - 2_000)) < 10_000 } == true, "remote copiedAt")
  expect(try mac.countSince(now - 300_000, now: now) == 1, "phone copy is recent on the Mac")
  u.forgetSince(now - 300_000, store: mac, now: now)
  expect(try mac.pendingSync(limit: 9).isEmpty, "held")
  fire()
  for r in try mac.pendingSync(limit: 9) { try phone.applyRemote(r, now: now) }
  expect(try row(phone, id).deleted, "the forget reached the phone")
  // Same content on both: the phone's older id stays, with the Mac's newer copy time.
  let early = try phone.upsert(textClip("same on both"), now: now - 1_200_000)
  let late = try mac.upsert(textClip("same on both"), now: now)
  expect(early < late, "the phone's id is the smaller")
  for r in try phone.pendingSync(limit: 9) { try mac.applyRemote(r, now: now) }
  expect(try row(mac, late).deleted && copiedAt(mac, early) == now, "twin keeps our copy time")
}

/// The menu rows as built (no key events on the live desktop): ⌘⌫, counts, the ⌥ alternates.
@MainActor
private func checkForgetMenu(_ s: Store) throws {
  let saved = (Prefs.ignoreNextChange, Prefs.pausedUntil)
  defer { (Prefs.ignoreNextChange, Prefs.pausedUntil) = saved }
  (Prefs.ignoreNextChange, Prefs.pausedUntil) = (false, nil)
  let now = Date()
  try s.upsert(textClip("in the menu"), now: Int64(now.timeIntervalSince1970 * 1000) - 60_000)
  func rows(_ build: (MenuController) -> Void) -> [NSMenuItem] {
    let m = MenuController(store: s)
    build(m)
    return m.menu.items
  }
  let forget = rows { $0.addForgetRows(now: now) }
  let last = forget[0]
  expect(
    last.title == "Forget Last Copy" && last.keyEquivalent == "\u{8}"
      && last.keyEquivalentModifierMask == .command && last.action != nil, "⌘⌫ Forget Last Copy")
  let windows = forget[1].submenu?.items ?? []
  expect(
    windows.map(\.title) == MenuController.forgetWindows(now: now).map { "\($0.0) (1)" }
      && windows.allSatisfy { $0.action != nil }, "Forget Recent with counts")
  let pause = rows { $0.addPauseRows(now: now) }
  expect(
    pause.map(\.title) == [
      "Pause 15 Minutes", "Pause 5 Minutes", "Pause 1 Hour", "Pause Until Resumed",
      "Ignore Next Copy",
    ], "pause rows")
  expect(
    pause.map(\.isAlternate) == [false, true, false, false, true]
      && pause.filter(\.isAlternate).allSatisfy { $0.keyEquivalentModifierMask == .option },
    "⌥ shows Pause 5 Minutes and Ignore Next Copy")
  Prefs.ignoreNextChange = true
  let armed = rows { $0.addPauseRows(now: now) }.last!
  expect(!armed.isAlternate && armed.state == .on, "armed Ignore Next Copy shows, checked")
  Prefs.pausedUntil = now.addingTimeInterval(11 * 60 + 5)
  expect(
    rows { $0.addPauseRows(now: now) }.map(\.title) == ["Resume Capture (12 min left)"],
    "paused: only Resume")
  let alert = MenuController.clearEverywhereAlert()  // Clear History with sync on
  expect(
    alert.messageText == "Clear history on all your devices?"
      && alert.buttons.map(\.title) == ["Clear History", "Cancel"]
      && alert.buttons[0].hasDestructiveAction, "Clear History on all devices asks first")
}

/// Ignore Next Copy skips exactly one outside copy; our own write doesn't consume it.
@MainActor
private func checkIgnoreNext() async throws {
  let saved = (Prefs.ignoreNextChange, Prefs.pausedUntil)
  defer { (Prefs.ignoreNextChange, Prefs.pausedUntil) = saved }
  Prefs.pausedUntil = nil
  expect(!Prefs.takeIgnoreNext(), "off: nothing to take")
  try await withTempStores { store, capturer in
    let pb = NSPasteboard(name: .init("kopumi-check-ignore-\(UUID())"))
    defer {
      pb.releaseGlobally()
      Paster.lastWrite = -1
    }
    let w = Watcher(store: store, capturer: capturer)
    w.pasteboard = pb
    @MainActor func copy(_ t: String) async {
      pb.clearContents()
      pb.setString(t, forType: .string)
      w.tick()
      await w.settled()
    }
    Prefs.ignoreNextChange = true
    pb.clearContents()
    pb.setString("our own write", forType: .string)
    Paster.remember(pb, id: nil)
    w.tick()
    expect(Prefs.ignoreNextChange, "our own write keeps the flag")
    pb.clearContents()
    pb.setString("from a password manager", forType: .string)
    pb.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    w.tick()
    expect(Prefs.ignoreNextChange, "a copy that is skipped anyway keeps it too")
    await copy("secret phrase")
    expect(!Prefs.ignoreNextChange, "consumed")
    await copy("next one")
    expect(try store.recent(limit: 9).compactMap(\.text) == ["next one"], "exactly one skipped")
    UndoCenter.clearClipboard(pb)
    w.tick()
    expect(pb.string(forType: .string) == nil, "Clear Clipboard empties it")
    expect(try store.recent(limit: 9).count == 1, "and is not captured")
    pb.clearContents()
    pb.setString("forgotten, still on the pasteboard", forType: .string)
    Prefs.forgottenChangeCount = pb.changeCount
    w.captureCurrent()  // a relaunch
    await w.settled()
    expect(try store.recent(limit: 9).count == 1, "a relaunch doesn't bring a forgotten clip back")
    Prefs.forgottenChangeCount = -1
    w.captureCurrent()
    await w.settled()
    expect(try store.recent(limit: 9).count == 2, "anything else is captured at launch")
  }
}

/// `--check-sync`: a forgotten picture's tombstone deletes its relay blob, only after the window.
@MainActor
func checkForgetRelay(_ a: Sync, _ b: Sync) async throws {
  let (u, fire) = quietUndo()
  guard let account = a.account else { return }
  let png = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    .representation(using: .png, properties: [:])!
  let since = nowMs() - 1
  let img = try a.store.upsert(
    NewClip(
      kind: .image, text: nil, contentHash: Watcher.hash("image", png),
      blobs: [("public.png", png)]))
  await a.runToEnd()
  func blobStatus() async throws -> Int {
    let (_, resp) = try await URLSession.shared.data(
      for: a.request(account, "/blobs/\(img)", method: "GET"))
    return (resp as? HTTPURLResponse)?.statusCode ?? 0
  }
  expect(try await blobStatus() == 200, "the picture is on the relay")
  expect(u.forgetSince(since, store: a.store) == 1, "forget the picture")
  await a.syncNow()
  expect(try await blobStatus() == 200, "held: the blob stays in the window")
  fire()
  await a.syncNow()
  await b.syncNow()
  expect(try await blobStatus() == 404, "committed: the relay blob is deleted")
  expect(try b.store.clip(id: img) == nil, "and B forgot it")
  print("forget relay passed")
}
