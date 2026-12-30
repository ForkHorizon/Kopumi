// T18 self-checks: smart joiner, UndoCenter, hidden rows (deferred delete / clear), global ⌘⌥Z.
import AppKit
import KopumiCore
import SQLite3

@MainActor
func checkUndo() throws {
  checkJoiner()
  checkUndoCenter()
  try checkHiddenRows()
  checkGlobalUndoChord()
}

@MainActor
func checkJoiner() {
  let j = Watcher.joiner
  precondition(j("hello", "world") == " ", "short words: space")
  precondition(j("New York", "is big") == " ", "short phrases: space")
  precondition(j("one two three four", "x") == "\n", "longer: newline")
  precondition(j("line 1\nline 2", "x") == "\n", "multi-line: newline")
  precondition(j("para 1\n\npara 2", "x") == "\n\n", "paragraphs: blank line")
  precondition(j("a", "p1\n  \np2") == "\n\n", "blank line with spaces")
  precondition(j("a\r\n\r\nb", "c") == "\n\n", "CRLF paragraphs")
  precondition(
    Watcher.mergeLabel(previousUsedAt: 0, now: 600_000) == "Appended to the previous clip",
    "10 min is recent")
  precondition(
    Watcher.mergeLabel(previousUsedAt: 0, now: 2 * 3_600_000 + 5000)
      == "Appended to clip from 2 h ago", "old clip named")
}

@MainActor
func checkUndoCenter() {
  let u = UndoCenter()
  var timers: [(TimeInterval, @MainActor () -> Void)] = []
  u.schedule = { timers.append(($0, $1)) }
  var shown: [String] = []
  u.hud = { text, _, _ in shown.append(text) }
  var log: [String] = []
  func push(_ name: String) {
    u.push(
      label: name, commit: { log.append("commit " + name) },
      revert: { log.append("revert " + name) })
  }
  defer { KeyTap.undoUntil.store(0, ordering: .relaxed) }

  push("a")
  precondition(timers.last?.0 == 10 && shown == ["a"], "10 s window, HUD shown")
  precondition(KeyTap.undoUntil.load(ordering: .relaxed) > KeyTap.nowNs(), "global ⌘⌥Z armed")
  precondition(u.undo() && log == ["revert a"], "undo reverts")
  precondition(KeyTap.undoUntil.load(ordering: .relaxed) == 0, "global ⌘⌥Z disarmed on undo")
  precondition(!u.undo() && log == ["revert a"], "nothing to undo twice")
  timers[0].1()
  precondition(log == ["revert a"], "an undone item's timer commits nothing")

  push("b")
  push("c")
  precondition(log == ["revert a", "commit b"], "a new push commits the previous")
  timers[1].1()
  precondition(log == ["revert a", "commit b"], "b's old timer doesn't touch c")
  timers[2].1()
  precondition(log == ["revert a", "commit b", "commit c"], "commit on TTL")
  precondition(u.pending == nil && KeyTap.undoUntil.load(ordering: .relaxed) == 0, "cleared")

  push("d")
  u.commitPending()  // what quit and sleep call
  precondition(log.last == "commit d" && !u.undo(), "commit on quit/sleep")
}

/// Deferred delete and clear on a temp DB: hidden rows are absent everywhere (search, recent,
/// clips(ids:), has, enrichment, pendingSync); undo restores them intact; commit tombstones them
/// and marks them dirty.
@MainActor
func checkHiddenRows() throws {
  let path = NSTemporaryDirectory() + "kopumi-undo-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let s = try Store(path: path, deviceId: "mac")
  let u = UndoCenter()
  var timers: [@MainActor () -> Void] = []
  u.schedule = { timers.append($1) }
  u.hud = { _, _, _ in }
  defer {
    u.commitPending()
    Store.updateHidden { $0 = HiddenRows() }
  }
  let t0: Int64 = 1_000
  let a = try s.upsert(textClip("alpha clip"), now: t0)
  let b = try s.upsert(textClip("beta clip"), now: t0 + 1)
  let p = try s.upsert(textClip("pinned clip"), now: t0 + 2)
  try s.setPinned(id: p, true, now: t0 + 3)
  try s.saveEnrichment(
    id: a, title: nil, ocr: nil, embedding: ("m", [1, 0]), now: t0 + 4)
  try s.run("UPDATE clips SET dirty=1")
  func pending() throws -> Set<String> { try pendingIds(s) }
  func embeddings() throws -> Int { Int(try s.int("SELECT count(*) FROM embeddings")) }
  func tombstoned(_ id: String) throws -> Bool { try isTombstone(s, id) }

  // Delete: hidden everywhere, nothing tombstoned yet.
  u.delete(id: a, store: s)
  expect(!ids(try s.recent(limit: 9)).contains(a), "hidden: recent")
  expect(try s.search("alpha", limit: 9).isEmpty, "hidden: search")
  expect(try s.clips(ids: [a]).isEmpty, "hidden: clips(ids:)")
  expect(try !s.has(contentHash: textClip("alpha clip").contentHash), "hidden: has")
  expect(!(try pending()).contains(a), "hidden: never pushed")
  try s.saveEnrichment(id: p, title: nil, ocr: nil, embedding: nil, now: t0 + 5)
  expect(try s.nextToEnrich()?.clip.id == b, "b waits for enrichment")
  Store.updateHidden { $0.ids.insert(b) }  // a second hidden row, without committing a's delete
  expect(try s.nextToEnrich()?.clip.id != b, "hidden: not enriched")
  Store.updateHidden { $0.ids.remove(b) }
  expect(try !tombstoned(a), "not tombstoned in the window")
  // Undo: back intact (text, embedding).
  expect(u.undo(), "undo delete")
  expect(try s.search("alpha", limit: 9).map(\.id) == [a], "restored")
  let emb = try embeddings()
  expect(try emb == 1 && pending().contains(a), "embedding kept, syncs as before")
  // Delete again, window ends: tombstoned and dirty.
  u.delete(id: a, store: s)
  timers.last!()
  let gone = try tombstoned(a)
  expect(try gone && pending().contains(a), "commit tombstones and marks dirty")
  expect(try embeddings() == 0, "commit drops the embedding")

  // Re-copied inside the window: visible again, and the commit leaves it alone.
  u.delete(id: b, store: s)
  try s.upsert(textClip("beta clip"), now: t0 + 10)
  expect(try s.clips(ids: [b]).count == 1, "re-copy un-hides")
  timers.last!()
  expect(try !tombstoned(b), "re-copied row survives the commit")

  try checkHiddenClear(s, u, pinned: p, b: b) { timers.last!() }
}

private func ids(_ cs: [Clip]) -> Set<String> { Set(cs.map(\.id)) }
private func pendingIds(_ s: Store) throws -> Set<String> {
  Set(try s.pendingSync(limit: 99).map(\.id))
}
private func isTombstone(_ s: Store, _ id: String) throws -> Bool {
  var d = false
  try s.run("SELECT deleted FROM clips WHERE id=?", [id]) { d = sqlite3_column_int($0, 0) == 1 }
  return d
}

/// Deferred Clear History (rowid bound + keep), continuing checkHiddenRows' store.
@MainActor
private func checkHiddenClear(
  _ s: Store, _ u: UndoCenter, pinned p: String, b: String, fire: () -> Void
) throws {
  func pending() throws -> Set<String> { try pendingIds(s) }
  func tombstoned(_ id: String) throws -> Bool { try isTombstone(s, id) }
  // Clear History: hides every unpinned row there is; a copy after it stays visible.
  let old = try s.upsert(textClip("old one"), now: 1_020)
  u.clearHistory(store: s)
  expect(ids(try s.recent(limit: 9)) == [p], "clear: only pinned left")
  let pend = try pending()
  expect(!pend.contains(old) && !pend.contains(b), "clear: nothing pushed")
  let fresh = try s.upsert(textClip("fresh after clear"), now: 1)  // even with an old clock
  expect(ids(try s.recent(limit: 9)) == [p, fresh], "a copy after the clear stays visible")
  expect(u.undo(), "undo clear")
  expect(ids(try s.recent(limit: 9)) == [p, fresh, b, old], "clear undone: all back")
  u.clearHistory(store: s)
  let later = try s.upsert(textClip("later copy"), now: 1)
  try s.upsert(textClip("old one"), now: 1)  // copied again inside the window: kept
  fire()
  let cleared = try [b, fresh].allSatisfy(tombstoned)
  let kept = try ![p, later, old].contains(where: tombstoned)
  expect(cleared, "commit clears")
  expect(kept, "pinned, later and re-copied rows survive")
  expect(ids(try s.recent(limit: 9)) == [p, later, old], "after commit")
  expect(Store.hidden.withLock { $0.ids.isEmpty && $0.clear == nil }, "nothing left hidden")

  // The newest row is hard-deleted inside the window (an expired secret), so the next insert
  // reuses its rowid; a clip arriving from another device then must survive the commit.
  let path2 = NSTemporaryDirectory() + "kopumi-undo-remote-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path2) }
  let other = try Store(path: path2, deviceId: "phone")
  let remote = try other.records(forCheck: other.upsert(textClip("from the phone"), now: 1))
  let doomed = try s.upsert(textClip("doomed top row"), now: 1)
  u.clearHistory(store: s)
  try s.run("DELETE FROM clips WHERE id=?", [doomed])
  _ = try s.applyRemote(remote)
  expect(try s.clips(ids: [remote.id]).count == 1, "remote clip visible during the clear")
  fire()
  expect(try !tombstoned(remote.id), "remote clip with a reused rowid survives the commit")
}

/// Quit or sleep inside a clear's window commits it right away, also when a Capturer would
/// normally take it; and a commit already handed to the Capturer is run again at quit.
@MainActor
func checkClearCommitOnQuit() async throws {
  try await withTempStores { store, capturer in
    let u = UndoCenter()
    u.schedule = { _, _ in }
    u.hud = { _, _, _ in }
    defer { Store.updateHidden { $0 = HiddenRows() } }
    let id = try store.upsert(textClip("cleared at quit"), now: 1)
    u.clearHistory(store: store, capturer: capturer)
    u.commitNow()
    expect(
      try store.pendingSync(limit: 9).first { $0.id == id }?.deleted == true, "quit commits now")
    let id2 = try store.upsert(textClip("cleared then quit"), now: 2)
    u.clearHistory(store: store, capturer: capturer)
    u.commitPending()  // the window ends: handed to the Capturer
    expect(u.inFlight != nil, "commit in flight")
    u.commitNow()  // quit before it ran
    expect(
      try store.pendingSync(limit: 9).first { $0.id == id2 }?.deleted == true,
      "in-flight commit run at quit")
    await capturer.prune()  // let the Capturer's own commit finish (a second, empty tombstone pass)
  }
}

/// Global ⌘⌥Z: only the exact chord, only inside the window.
func checkGlobalUndoChord() {
  let cmdOpt: CGEventFlags = [.maskCommand, .maskAlternate]
  func hit(
    _ code: Int64 = 6, f: CGEventFlags = cmdOpt, rep: Bool = false, now: UInt64 = 5,
    until: UInt64 = 10
  ) -> Bool {
    KeyTap.isGlobalUndo(keyCode: code, flags: f, autorepeat: rep, zKey: 6, pending: now <= until)
  }
  precondition(hit(), "⌘⌥Z inside the window")
  precondition(!hit(now: 11), "after the window: the app gets it")
  precondition(!hit(until: 0), "nothing pending: the app gets it")
  precondition(!hit(f: [.maskCommand]), "plain ⌘Z passes")
  precondition(!hit(f: [.maskCommand, .maskAlternate, .maskShift]), "⌘⌥⇧Z passes")
  precondition(!hit(7), "another key passes")
  precondition(!hit(rep: true), "autorepeat passes")
  precondition(hit(f: [.maskCommand, .maskAlternate, .maskAlphaShift]), "caps lock ignored")
  // held: one undo, and the app sees neither the repeats nor the key-up (events never posted)
  func key(_ down: Bool, rep: Int64 = 0, pending: Bool = false) -> (swallow: Bool, run: Bool) {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: 6, keyDown: down)!
    e.flags = cmdOpt
    e.setIntegerValueField(.keyboardEventAutorepeat, value: rep)
    return KeyTap.undoKey(down ? .keyDown : .keyUp, e, pending: pending, zKey: 6)
  }
  precondition(key(true, pending: true) == (true, true), "the press undoes")
  precondition(key(true, rep: 1) == (true, false) && key(true, rep: 1) == (true, false), "repeats")
  precondition(key(false) == (true, false), "its key-up")
  precondition(key(true) == (false, false) && key(false) == (false, false), "then it's the app's")
}

/// T18: a delete inside its undo window never reaches the relay; undone, B never sees it; once the
/// window ends, the tombstone arrives. (Both stores share the process-wide hidden set, so B is read
/// with raw SQL.)
@MainActor
func checkDeferredDelete(_ a: Sync, _ b: Sync) async throws {
  let u = UndoCenter()
  var timers: [@MainActor () -> Void] = []
  u.schedule = { timers.append($1) }
  u.hud = { _, _, _ in }
  let id = try a.store.upsert(clip("deferred delete \(UUID())"))
  await a.syncNow()
  await b.syncNow()
  func deletedOnB() throws -> Bool? {
    var d: Bool?
    try b.store.run("SELECT deleted FROM clips WHERE id=?", [id]) {
      d = sqlite3_column_int($0, 0) == 1
    }
    return d
  }
  expect(try deletedOnB() == false, "B has the clip")
  u.delete(id: id, store: a.store)
  expect(try a.store.pendingSync(limit: 99).allSatisfy { $0.id != id }, "hidden: not pending")
  await a.syncNow()
  await b.syncNow()
  expect(try deletedOnB() == false, "no push inside the window")
  u.undo()
  await a.syncNow()
  await b.syncNow()
  expect(try deletedOnB() == false, "undone: B never saw a delete")
  u.delete(id: id, store: a.store)
  timers.last!()  // the window ends
  await a.syncNow()
  await b.syncNow()
  expect(try deletedOnB() == true, "committed: the tombstone arrived")
  print("deferred delete passed")
}
