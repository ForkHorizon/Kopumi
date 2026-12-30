// Nothing copied or received is lost, brought back or sent by mistake: skipped copies, failed writes,
// twins, expired tombstones, uploads beside the sync runs.
import AppKit
import KopumiCore
import SQLite3
import Synchronization

@MainActor
func checkDataKept() async throws {
  try await checkSkippedStaysOut()
  try await checkLocalCopyBeforePick()
  try await checkSaveFailure()
  try checkFailedUndoCommit()
  try checkDeleteUsedElsewhere()
  try checkTwinKeepsPicture()
  try checkOldClipsForNewAccount()
  try checkExpiredTombstones()
  try checkSecretsStayPut()
  try checkNulText()
  try await checkIndexGap()
  try await checkFailedUpload()
  checkKeychainUpdate()
  print("data checks passed")
}

private func tempFolder() throws -> String {
  let dir = NSTemporaryDirectory() + "kopumi-data-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  return dir
}

@MainActor
private func withStore(_ body: (Store) throws -> Void) throws {
  let dir = try tempFolder()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try body(try Store(path: dir + "/db.sqlite", deviceId: "mac"))
}

private func remote(_ id: String, _ text: String, at: Int64 = nowMs()) -> SyncRecord {
  SyncRecord(
    id: id, deviceId: "phone", at: at, text: text,
    contentHash: Watcher.hash("text", Data(text.utf8)))
}

/// A copy skipped on purpose (paused, an ignored app or maybe one, Ignore Next Copy) and still on the
/// pasteboard isn't stored by a relaunch, nor once reads are allowed again.
@MainActor
private func checkSkippedStaysOut() async throws {
  let saved = (Prefs.ignoreNextChange, Prefs.pausedUntil, Prefs.forgottenChangeCount)
  defer {
    (Prefs.ignoreNextChange, Prefs.pausedUntil, Prefs.forgottenChangeCount) = saved
  }
  Prefs.pausedUntil = nil
  let ignored = Watcher.ignoredApps.first!
  let ways: [(name: String, state: NSPasteboard.AccessBehavior, app: String?, arm: () -> Void)] = [
    ("paused", .alwaysAllow, nil, { Prefs.pausedUntil = .distantFuture }),
    ("ignore next", .alwaysAllow, nil, { Prefs.ignoreNextChange = true }),
    ("ignored app", .alwaysAllow, ignored, {}),
    ("ignore next, blocked", .alwaysDeny, nil, { Prefs.ignoreNextChange = true }),
  ]
  for (name, state, app, arm) in ways {
    try await withTempStores { store, capturer in
      let (pb, other) = (
        NSPasteboard(name: .init("kopumi-check-skip-\(UUID())")),
        NSPasteboard(name: .init("kopumi-check-skip-\(UUID())"))
      )
      defer {
        pb.releaseGlobally()
        other.releaseGlobally()
      }
      Prefs.forgottenChangeCount = -1
      let w = Watcher(store: store, capturer: capturer, access: AccessGuard(read: { state }))
      w.access.refresh()
      w.pasteboard = pb
      _ = w.lastCount
      arm()
      pb.clearContents()
      pb.setString("skipped on purpose", forType: .string)
      if let app { w.copied(app: app, at: ProcessInfo.processInfo.systemUptime, double: false) }
      w.tick()
      (w.pasteboard, w.lastCount) = (other, other.changeCount)  // `copied` looks once more
      (Prefs.pausedUntil, Prefs.ignoreNextChange) = (nil, false)
      let relaunched = Watcher(store: store, capturer: capturer)
      relaunched.pasteboard = pb
      relaunched.captureCurrent()
      await relaunched.settled()
      expect(try store.recent(limit: 9).isEmpty, "\(name): not stored by a relaunch")
      pb.clearContents()
      pb.setString("copied later", forType: .string)
      relaunched.captureCurrent()
      await relaunched.settled()
      expect(try store.recent(limit: 9).count == 1, "\(name): a later copy is")
    }
  }
}

/// A copy the timer hasn't seen yet when a phone's clip arrives: it stays on the pasteboard and is stored.
@MainActor
private func checkLocalCopyBeforePick() async throws {
  let d = UserDefaults.standard
  let saved = (d.object(forKey: "remoteCopied"), Paster.lastUseMs)
  defer {
    d.set(saved.0, forKey: "remoteCopied")
    Paster.lastUseMs = saved.1
  }
  d.removeObject(forKey: "remoteCopied")
  Paster.lastUseMs = 0
  try await withTempStores { store, capturer in
    let pb = NSPasteboard(name: .init("kopumi-check-pick-\(UUID())"))
    defer { pb.releaseGlobally() }
    let w = Watcher(store: store, capturer: capturer)
    w.pasteboard = pb
    _ = w.lastCount
    let first = try store.applyRemote(remote(uuidv7(), "from the phone"))!
    expect(w.remoteClip([first], live: true)?.clip.id == first.id, "nothing copied here: taken")
    let second = try store.applyRemote(remote(uuidv7(), "from the phone again"))!
    pb.clearContents()
    pb.setString("just copied here", forType: .string)
    expect(w.remoteClip([second], live: true) == nil, "a copy made just now stays")
    await w.settled()
    expect(try store.recent(limit: 9).contains { $0.text == "just copied here" }, "and is stored")
    // A secret by this Mac's rules never goes on the pasteboard by itself.
    let secret = try store.applyRemote(
      remote(uuidv7(), "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0", at: nowMs() + 5_000))!
    expect(store.passive([secret]).isEmpty, "a secret here is never picked")
  }
}

/// A full disk: said once, not on every copy, and again after one that worked.
@MainActor
private func checkSaveFailure() async throws {
  let dir = try tempFolder()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let store = try Store(path: dir + "/db.sqlite", deviceId: "mac")
  let told = Mutex<[String]>([])
  let capturer = Capturer(store: store) { t in told.withLock { $0.append(t) } }
  func copy(_ n: Int) async -> Bool {
    let text = "big copy \(n) " + String(repeating: "x", count: 200_000)
    return await capturer.ingest(
      PasteSnapshot(changeCount: n, sourceApp: "x", payload: .text(text, rich: []))) != nil
  }
  func full(_ on: Bool) throws {
    let pages = try store.int("PRAGMA page_count")
    try store.run("PRAGMA max_page_count=\(on ? pages : 1_000_000)")
  }
  try full(true)
  for n in 1...3 {
    let saved = await copy(n)
    expect(!saved, "no room")
  }
  expect(told.withLock { $0 } == ["Your copies aren't being saved: the disk is full"], "told once")
  try full(false)
  let saved = await copy(4)
  expect(saved, "room again")
  try full(true)
  _ = await copy(5)
  expect(told.withLock { $0.count } == 2, "told again")
}

@MainActor private func quiet() -> (UndoCenter, () -> Void) {
  let u = UndoCenter()
  var timers: [@MainActor () -> Void] = []
  u.schedule = { timers.append($1) }
  u.hud = { _, _, _ in }
  return (u, { timers.last?() })
}

/// A delete, clear or forget that can't be written brings its clips back, and says so.
@MainActor
private func checkFailedUndoCommit() throws {
  let (saved, count) = (UndoCenter.tell, Prefs.forgottenChangeCount)
  var told: [String] = []
  UndoCenter.tell = { told.append($0) }
  defer {
    UndoCenter.tell = saved
    Prefs.forgottenChangeCount = count
    Store.updateHidden { $0 = HiddenRows() }
  }
  try withStore { s in
    let id = try s.upsert(textClip("can't be deleted"))
    try s.run(
      "CREATE TRIGGER broken BEFORE UPDATE ON clips BEGIN SELECT RAISE(ABORT, 'disk'); END")
    let (u, fire) = quiet()
    for (n, act) in [
      { u.delete(id: id, store: s) }, { u.clearHistory(store: s) },
      { _ = u.forgetLast(store: s) },
    ].enumerated() {
      act()
      expect(try s.recent(limit: 9).isEmpty, "hidden")
      fire()
      expect(told.count == n + 1, "told: \(told)")
      expect(try s.recent(limit: 9).count == 1, "back")
    }
  }
}

/// T18: a clip deleted here and used on another device inside the window is still deleted, as on
/// Android; one copied again here stays.
@MainActor
private func checkDeleteUsedElsewhere() throws {
  defer { Store.updateHidden { $0 = HiddenRows() } }
  for clear in [false, true] {
    try withStore { s in
      let ids = try ["used on the phone", "used here"].map { try s.upsert(textClip($0)) }
      let (u, fire) = quiet()
      let used = try s.clip(id: ids[1])!.lastUsedAt
      if clear { u.clearHistory(store: s) } else { u.delete(id: ids[0], store: s) }
      var r = try s.record(id: ids[0])!
      (r.lastUsedAt, r.updatedAt) = (r.lastUsedAt + 5_000, r.updatedAt + 5_000)
      r.lastUsedBy = "phone"
      _ = try s.applyRemote(r)
      fire()
      expect(try s.record(id: ids[0])?.deleted == true, "used elsewhere: gone, clear \(clear)")
      guard !clear else { return }
      try s.touch(id: ids[1], now: used + 5_000)
      try s.commitDelete(id: ids[1], usedUpTo: used)
      expect(try s.record(id: ids[1])?.deleted == false, "a copy here racing the commit stays")
    }
  }
}

/// The same picture from another device under a smaller id: the bytes here move to it.
@MainActor
private func checkTwinKeepsPicture() throws {
  try withStore { s in
    let png = Data([1, 2, 3])
    let clip = NewClip(
      kind: .image, text: nil, contentHash: "image:same", blobs: [("public.png", png)])
    let mine = try s.upsert(clip, id: "01936c2e-0000-7000-8000-000000000009")
    var r = try s.record(id: mine)!
    (r.id, r.deviceId) = ("01936c2e-0000-7000-8000-000000000001", "phone")
    _ = try s.applyRemote(r)
    expect(try s.record(id: mine)?.deleted == true && s.blobs(id: mine).isEmpty, "the twin went")
    expect(try s.blobs(id: r.id).map(\.data) == [png], "its picture stayed")
    // What the smaller id already has is never replaced.
    let again = try s.upsert(clip)
    expect(again == r.id, "one row")
  }
}

/// Turn On Sync after an account that had everything: old clips go to the new one, secrets never.
@MainActor
private func checkOldClipsForNewAccount() throws {
  try withStore { s in
    let id = try s.upsert(textClip("synced with the account before"))
    try s.upsert(textClip("a password", secret: true))
    try s.markSynced(s.pendingSync(limit: 9))
    expect(try s.pendingSync(limit: 9).isEmpty, "all sent")
    let sync = Sync(store: s, account: nil)
    sync.create(relay: URL(string: "http://127.0.0.1:9")!, persist: false)
    sync.use(nil, persist: false)
    expect(try s.pendingSync(limit: 9).map(\.id) == [id], "sent again, without the secret")
  }
}

/// A secret from another device, deleted here: its tombstone outlives the secret's expiry until sent.
@MainActor
private func checkExpiredTombstones() throws {
  try withStore { s in
    let now = nowMs()
    let r = remote(uuidv7(), "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0")
    _ = try s.applyRemote(r)
    let own = try s.upsert(textClip("own secret", secret: true))
    for id in [r.id, own] { try s.delete(id: id) }
    let later = now + Store.sensitiveTTL + 60_000
    try s.dropExpiredSecrets(now: later)
    let sent = try s.pendingSync(limit: 9)
    expect(sent.map(\.id) == [r.id] && sent[0].deleted, "still goes out")
    expect(try s.record(id: own) == nil, "our own never left: dropped")
    try s.markSynced(sent)
    try s.dropExpiredSecrets(now: later)
    expect(try s.record(id: r.id) == nil, "dropped once sent")
  }
}

/// What the enricher finds never lands on a clip that became a secret meanwhile, and the text of a
/// picture that shows a secret is never stored.
@MainActor
private func checkSecretsStayPut() throws {
  try withStore { s in
    let id = try s.upsert(textClip("marked while it was read", secret: true))
    let title = try s.clip(id: id)?.title
    try s.saveEnrichment(
      id: id, title: "marked while", ocr: "marked while", embedding: ("m", [1, 2]))
    expect(try s.clip(id: id)?.title == title, "title kept")
    expect(try s.int("SELECT count(*) FROM embeddings") == 0, "no embedding")
    expect(try s.int("SELECT count(*) FROM clips WHERE ocr IS NOT NULL") == 0, "no text")
  }
  let key = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0"
  expect(Enricher.openText("Settings\nAPI keys\n\(key)\nCopy") == nil, "a key in a screenshot")
  expect(Enricher.openText("Invoice\nTotal 120") == "Invoice\nTotal 120", "plain text")
}

/// Text after a NUL character is stored, read, found and synced like the rest.
@MainActor
private func checkNulText() throws {
  try withStore { s in
    let text = "before\u{0}afterwards zürich"
    let id = try s.upsert(textClip(text))
    expect(try s.clip(id: id)?.text == text && s.record(id: id)?.text == text, "whole")
    expect(try s.search("afterwards", limit: 9).map(\.id) == [id], "found")
    try s.setPinned(id: id, true)
    try s.delete(id: id)
    try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
    expect(try s.search("afterwards", limit: 9).isEmpty, "and gone from the index")
    let empty = try s.upsert(NewClip(kind: .text, text: "", contentHash: "text:empty"))
    expect(try s.clip(id: empty)?.text == "", "empty isn't null")
  }
}

/// An index that is sound in itself but lacks a clip is filled again.
@MainActor
private func checkIndexGap() async throws {
  try await withTempStores { store, capturer in
    let id = try store.upsert(textClip("lost from the index"))
    try store.run(
      """
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr)
        SELECT 'delete', rowid, text, title, ocr FROM clips WHERE id=?
      """, [id])
    expect(try store.prefixSearch(SearchQuery("lost"), limit: 9, now: nowMs()).isEmpty, "a gap")
    await capturer.checkIndex()
    expect(try store.prefixSearch(SearchQuery("lost"), limit: 9, now: nowMs()).count == 1, "filled")
  }
}

/// A picture that can't go up: its record waits with it, and it is tried again, not every 10 s.
@MainActor
private func checkFailedUpload() async throws {
  let dir = try tempFolder()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let s = Sync(
    store: try Store(path: dir + "/db.sqlite", deviceId: "mac"),
    account: .create(relay: URL(string: "http://127.0.0.1:9")!))  // nobody listens there
  s.direction = { .both }
  let pic = imageClip(encoded(testImage(40, 30), .png), uti: "public.png", sourceApp: "x")!
  let id = try s.store.upsert(pic)
  expect(s.hasUnsent, "due")
  s.startUploads()
  await s.uploads?.value
  expect(try s.store.pendingSync(limit: 9).map(\.id) == [id], "the record waits")
  expect((s.blobRetryAt[id] ?? 0) > nowMs() && !s.hasUnsent, "not again at once")
  s.reconnect()  // a network change; the run it starts fails like the upload
  expect(s.hasUnsent, "due again")
  s.use(nil, persist: false)
  // The relay drops what went up first: a long queue ends with its newest.
  let now = nowMs()
  func rows(_ ages: Int64...) throws -> [SyncRecord] {
    try ages.map {
      var r = try s.store.record(id: id)!
      r.updatedAt = now - $0
      return r
    }
  }
  let old = try rows(9_000_000, 8_000_000)
  let fresh = try rows(9_000_000, 5000)
  expect(nextPicture(old, now: now)?.updatedAt == old[0].updatedAt, "the oldest first")
  expect(nextPicture(fresh, now: now)?.updatedAt == now - 5000, "but a new copy at once")
}

/// `--check-sync`: text goes while a picture still goes up, or failed to; and what a run pulled is
/// applied even if its push fails.
@MainActor
func checkUploadsBesideRuns(_ a: Sync, _ b: Sync) async throws {
  let big = imageClip(
    encoded(testImage(1400, 1000, noise: true), .png), uti: "public.png", sourceApp: "x")!
  let pic = try a.store.upsert(big)
  a.blobRetryAt[pic] = nowMs() + 60_000  // it failed just now
  let text = try a.store.upsert(clip("text beside a picture"))
  await a.syncNow()
  await b.syncNow()
  expect(try b.store.clip(id: text) != nil && b.store.record(id: pic) == nil, "only the text went")
  expect(!a.running && a.uploads == nil && !a.hasUnsent, "nothing due")
  a.retryUploads()
  await a.syncNow()
  expect(a.uploads != nil && !a.running, "the run is over while the picture goes up")
  await a.runToEnd()
  expect(try a.store.pendingCount() == 0, "the record followed its picture")
  await b.syncNow()
  try await settleBlobs(b)
  expect(try b.store.blobs(id: pic).first?.data == big.blobs[0].data, "and B has it")

  var got: [String] = []
  let real = b.onApplied
  b.onApplied = { rs, _ in got += rs.map(\.id) }
  let sent = try a.store.upsert(clip("arrives while a push fails"))
  await a.syncNow()
  try b.store.upsert(clip("can't be marked as sent"))
  try b.store.run(
    """
    CREATE TRIGGER broken BEFORE UPDATE OF dirty ON clips WHEN old.dirty=1 AND new.dirty=0
      BEGIN SELECT RAISE(ABORT, 'disk'); END
    """)
  await b.syncNow()
  expect(!healthy(b) && got == [sent], "applied though the push failed: \(got) \(b.state)")
  try b.store.run("DROP TRIGGER broken")
  b.onApplied = real
  b.kick(.user)
  await b.runToEnd()
  expect(healthy(b), "B is fine again")
  print("uploads beside runs passed")
}

/// Saving over a Keychain item keeps the item (a failed write must not lose the account).
@MainActor
private func checkKeychainUpdate() {
  let service = "com.daliys.kopumi.check.\(UUID())"  // never the app's own
  let keys = SyncKeychain(service: service)
  let q =
    [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "account",
    ] as [CFString: Any]
  defer { keys.save(nil) }
  let relay = URL(string: "https://relay.example.com")!
  let (one, two) = (SyncAccount.create(relay: relay), SyncAccount.create(relay: relay))
  keys.save(one)
  guard keys.load()?.id == one.id else { return print("keychain: not available, check skipped") }
  expect(
    SecItemUpdate(q as CFDictionary, [kSecAttrComment: "same item"] as CFDictionary)
      == errSecSuccess, "marked")
  keys.save(two)
  expect(keys.load()?.id == two.id, "the new account")
  var out: AnyObject?
  SecItemCopyMatching(q.merging([kSecReturnAttributes: true]) { $1 } as CFDictionary, &out)
  expect((out as? [CFString: Any])?[kSecAttrComment] as? String == "same item", "updated in place")
  keys.save(nil)
  expect(keys.load() == nil, "and removed")
}
