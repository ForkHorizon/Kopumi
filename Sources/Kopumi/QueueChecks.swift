// T30 self-checks: the paste queue (part of `Kopumi --check`). A private pasteboard only: never
// the user's clipboard, never a real ⌘V or Tab.
import AppKit
import KopumiCore

private func qclip(_ t: String, id: String? = nil, secret: Bool = false) -> Clip {
  Clip(id: id ?? t, kind: .text, text: t, sensitive: secret)
}

/// Runs `body` with `Paster.pasteboard` swapped for a private one holding "before".
@MainActor
private func withQueueBoard(_ body: (NSPasteboard) throws -> Void) rethrows {
  let pb = NSPasteboard(name: .init("kopumi-check-queue-\(UUID())"))
  let board = Paster.pasteboard
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = board
    pb.releaseGlobally()
  }
  pb.clearContents()
  pb.setString("before", forType: .string)
  try body(pb)
}

@MainActor
func checkPasteQueue() {
  checkQueueState()
  checkQueueHelpers()
  withQueue(checkQueueRun)
  withQueue(checkQueueSteps)
  withQueue(checkQueueEnds)
  withQueue(checkQueuePassthrough)
  withQueue(checkQueueNewerCopy)
  print("paste queue checks passed")
}

@MainActor private final class Clock { var t: TimeInterval = 100 }

/// A fresh queue (no HUD, no keys, injected time) on a private pasteboard holding "before". It is
/// ended before the pasteboard goes back, so nothing can ever touch the real one.
@MainActor
private func withQueue(_ body: (PasteQueue, Clock, NSPasteboard) -> Void) {
  withQueueBoard { pb in
    let q = PasteQueue()
    q.showHUD = false
    let c = Clock()
    q.now = { c.t }
    defer { q.end(.esc) }
    body(q, c, pb)
  }
}

/// The brief's run: collect 3 copies, 3 taps paste them, the 4th ends the queue.
@MainActor
private func checkQueueRun(_ q: PasteQueue, _ c: Clock, _ pb: NSPasteboard) {
  var badge: String?
  q.onBadge = { badge = $0 }
  func text() -> String? { pb.string(forType: .string) }
  // ⇧⌘C, three copies, three taps in order; the 4th tap ends it and pastes the old clipboard.
  q.key(.chord)
  expect(q.running && q.collecting && !PasteQueue.isActive.load(ordering: .relaxed), "collecting")
  expect(PasteQueue.isRunning.load(ordering: .relaxed) && badge == "0", "running, badge 0")
  for (i, s) in ["Acme Corp", "Jane", "jane@acme.com"].enumerated() {
    pb.clearContents()
    pb.setString(s, forType: .string)  // the user's copy
    q.append(qclip(s, id: "c\(i)"), blobs: [])
  }
  q.append(qclip("jane@acme.com", id: "c2"), blobs: [])  // second ⌘C of a double: same clip
  expect(q.state.items.count == 3 && badge == "3", "3 items, double ⌘C added nothing")
  expect(PasteQueue.isActive.load(ordering: .relaxed), "tap now pastes from the queue")
  var posted = 0
  for (i, want) in ["Acme Corp", "Jane", "jane@acme.com"].enumerated() {
    c.t += 1
    q.tapPaste { _ in posted += 1 }
    expect(text() == want && posted == i + 1, "tap \(i + 1) pastes \(want), then ⌘V")
    expect(Paster.lastWrite == pb.changeCount, "queue write marked as Kopumi's own")
  }
  expect(q.lastHUD == "Queue 3/3 · done", "last HUD: \(q.lastHUD ?? "nil")")
  c.t += 0.05
  q.tapPaste { _ in }  // a fast 4th tap waits the pop gap too (runs later, on an ended queue)
  expect(q.running && text() == "jane@acme.com", "no restore within 100 ms of the last pop")
  c.t += 1
  q.tapPaste(take: { false }, { _ in posted += 1 })  // the tap gave up waiting: no pop, no ⌘V
  expect(q.running && posted == 3, "a dropped ⌘V pops nothing")
  q.tapPaste { _ in posted += 1 }
  expect(!q.running && text() == "before" && posted == 4, "4th tap: restored, then ⌘V")
  expect(!PasteQueue.isActive.load(ordering: .relaxed) && badge == nil, "queue off, no badge")
  expect(Paster.lastWrite == pb.changeCount, "restore marked as Kopumi's own")
}

/// HUD, ⌘Z step back, Reverse, the pop gap, and Esc over a newer copy.
@MainActor
private func checkQueueSteps(_ q: PasteQueue, _ c: Clock, _ pb: NSPasteboard) {
  func text() -> String? { pb.string(forType: .string) }
  // HUD after a paste, secrets masked; ⌘Z within 2 s steps back once; Reverse.
  q.start(
    items: [("a", false), ("sk_live_x", true), ("c", false)].map { (qclip($0, secret: $1), []) })
  expect(q.lastHUD == "Queue 0/3 · next: ‘a’", "start HUD: \(q.lastHUD ?? "nil")")
  c.t += 1
  q.tapPaste { _ in }
  expect(q.lastHUD == "Queue 1/3 · next: •••• secret", "secret masked: \(q.lastHUD ?? "")")
  c.t += 1
  q.key(.undo)
  expect(q.state.peek?.clip.text == "a", "⌘Z: same item next again")
  q.key(.undo)
  expect(q.state.cursor == 0, "nothing more to step back")
  c.t += 1
  q.tapPaste { _ in }
  c.t += 3
  q.key(.undo)
  expect(q.state.cursor == 1, "⌘Z after 2 s: no step back")
  q.reverse()
  expect(q.state.peek?.clip.text == "c", "Reverse: the rest in the opposite order")

  // Pops stay ≥ 100 ms apart: a tap 50 ms after a pop waits.
  c.t += 1
  q.tapPaste { _ in }
  c.t += 0.05
  var early = false
  q.tapPaste { _ in early = true }  // runs later; by then the queue has ended (no write)
  expect(!early && text() == "c", "a pop 50 ms after the last one waits")

  // Esc: a copy made since the last queue write wins (no restore).
  pb.clearContents()
  pb.setString("copied meanwhile", forType: .string)
  c.t += 1
  q.key(.esc)
  expect(!q.running && text() == "copied meanwhile", "never over a newer copy")
  expect(q.lastHUD == "Queue done", "end HUD: \(q.lastHUD ?? "")")
}

/// The delayed restore, the chord toggle, idle timeout, split and paste all.
@MainActor
private func checkQueueEnds(_ q: PasteQueue, _ c: Clock, _ pb: NSPasteboard) {
  func text() -> String? { pb.string(forType: .string) }
  // Ended right after a paste: the restore waits, and a new queue does it first.
  pb.clearContents()
  pb.setString("before", forType: .string)
  q.start(items: [(qclip("x"), []), (qclip("y"), [])], reversed: true)
  expect(q.state.peek?.clip.text == "y", "started reversed")
  q.pasteNext()
  q.end(.esc)
  expect(text() == "y", "restore waits for the app to read the paste")
  q.key(.chord)  // starts collecting: the pending restore runs first
  expect(text() == "before" && q.collecting, "pending restore done before the new queue")
  q.key(.chord)
  expect(!q.running, "the chord again ends it")

  // Idle: ends after the timeout, not before; a paste resets the timer.
  q.start(items: [(qclip("x"), []), (qclip("y"), [])])
  c.t += 30
  q.pasteNext()
  c.t += Double(Prefs.queueIdleSeconds) - 1
  q.checkIdle()
  expect(q.running, "not idle yet (a paste reset the timer)")
  c.t += 2
  q.checkIdle()
  expect(!q.running && text() == "before", "idle: ended, clipboard back")

  // Split into queue and Paste all.
  q.split(qclip("Name\nStreet 1\n\nCity\r\nZip"))
  expect(q.state.items.map(\.clip.text) == ["Name", "Street 1", "City", "Zip"], "4-line split")
  q.separator = .list
  q.pasteAll(target: nil, post: false)
  expect(text() == "- Name\n- Street 1\n- City\n- Zip" && !q.running, "paste all, then ended")
  q.split(qclip((1...600).map(String.init).joined(separator: "\n")))
  expect(q.state.items.count == PasteQueue.maxItems, "a huge split is capped")
  q.end(.esc)

  // A password manager's clipboard (Concealed) is never kept, so never put back.
  pb.clearContents()
  pb.setString("hunter2", forType: .string)
  pb.setString("", forType: .init("org.nspasteboard.ConcealedType"))
  q.start(items: [(qclip("x"), []), (qclip("y"), []), (qclip("z"), [])])
  q.moveSelected(by: 1)
  expect(q.state.items.map(\.clip.text) == ["y", "x", "z"] && q.selected == 1, "⌥↓ in the panel")
  UserDefaults.standard.set(true, forKey: Prefs.queueTabKey)
  var tab = false
  c.t += 1
  q.tapPaste { tab = $0 }
  UserDefaults.standard.removeObject(forKey: Prefs.queueTabKey)  // not in a defer (see notes)
  expect(tab && text() == "y", "Tab after the paste when the toggle is on")
  c.t += 1
  q.end(.esc)
  expect(text() == "y", "a concealed clipboard is never restored")
}

/// A copy made while a queue pastes is what comes back; "Paste all" shortens a code's life; a
/// forgotten clip leaves the queue; a clipboard Kopumi may not read is left as the queue wrote it.
@MainActor
private func checkQueueNewerCopy(_ q: PasteQueue, _ c: Clock, _ pb: NSPasteboard) {
  func text() -> String? { pb.string(forType: .string) }
  func copy(_ s: String) {
    pb.clearContents()
    pb.setString(s, forType: .string)
  }
  func finish() {
    c.t += 5
    q.end(.exhausted, restoreNow: true)
  }
  let abc = ["a", "b", "c"].map { (qclip($0), [Blob]()) }
  q.start(items: abc)
  q.pasteNext()
  copy("newer")
  q.pasteNext()
  q.pasteNext()
  finish()
  expect(text() == "newer", "the user's newer copy: \(text() ?? "nil")")
  q.start(items: abc)
  copy("newest")
  q.pasteAll(target: nil, post: false)
  q.flushRestore()
  expect(text() == "newest", "also after Paste all")

  let expire = Paster.onCodePaste
  var codes: [String] = []
  Paster.onCodePaste = { codes.append($0) }
  let otp = Clip(id: "otp", kind: .otp, text: "123456", sensitive: true)
  q.start(items: [(qclip("x"), []), (otp, [])])
  q.pasteAll(target: nil, post: false)
  Paster.onCodePaste = expire
  expect(codes == ["otp"], "a code pasted by Paste all goes soon")
  q.flushRestore()

  q.start(items: abc)
  q.pasteNext()
  q.drop(["a", "b"])
  expect(q.state.items.map(\.clip.id) == ["c"] && q.state.peek?.clip.id == "c", "forgotten: gone")
  q.key(.undo)
  expect(q.state.cursor == 0, "nothing pasted to step back to")
  q.drop(["c"])
  expect(q.state.isExhausted && !q.pasteNext(), "nothing left to paste")
  finish()

  let access = AccessGuard.shared
  AccessGuard.shared = AccessGuard(read: { .alwaysDeny })
  q.start(items: abc)
  q.pasteNext()
  finish()
  AccessGuard.shared = access
  expect(text() == "a", "never an empty clipboard put back")
}

private func checkQueueState() {
  var s = QueueState<String>(now: 0)
  for (i, x) in ["a", "b", "c"].enumerated() { s.append(x, now: TimeInterval(i)) }
  expect(s.next(now: 10) == "a" && s.next(now: 11) == "b", "FIFO")
  expect(s.stepBack(now: 12.9) && s.peek == "b", "step back within 2 s")
  expect(!s.stepBack(now: 13), "once per paste")
  expect(s.next(now: 20) == "b" && !s.stepBack(now: 22.5), "not after 2 s")
  expect(s.popDelay(now: 20.04) > 0.05 && s.popDelay(now: 20.2) == 0, "pops 100 ms apart")
  expect(s.next(now: 30) == "c" && s.isExhausted && s.next(now: 31) == nil, "exhausted")
  var r = QueueState<String>()
  for x in ["a", "b", "c", "d"] { r.append(x, now: 0) }
  _ = r.next(now: 1)
  r.reverse()
  expect(r.remaining == ["d", "c", "b"] && r.reversed, "reverse keeps the pasted item")
  expect(r.move(3, by: 1) == 3 && r.move(1, by: -1) == 1, "moves stop at the ends / pasted part")
  expect(r.move(1, by: 1) == 2 && r.remaining == ["c", "d", "b"], "⌥↓ swaps")
  expect(!r.isIdle(now: 59, timeout: 60) && r.isIdle(now: 61, timeout: 60), "idle after timeout")
}

@MainActor
private func checkQueueHelpers() {
  expect(PasteQueue.split("a\nb\nc") == ["a", "b", "c"], "lines")
  expect(
    PasteQueue.split("id\tname\n1\tAcme\n2\tJane\n") == ["id\tname", "1\tAcme", "2\tJane"],
    "TSV rows")
  expect(
    PasteQueue.split("Jane\tDoe\tjane@x.com") == ["Jane", "Doe", "jane@x.com"], "one row: cells")
  expect(PasteQueue.canSplit("a\nb") && !PasteQueue.canSplit("one\n\n"), "canSplit")
  expect(
    PasteQueue.split("a,b\nc,d") == ["a,b", "c,d"] && PasteQueue.split("one") == ["one"], "CSV")
  expect(PasteQueue.joined(["a", "b"], .comma) == "a, b", "comma")
  expect(PasteQueue.joined(["a", "b"], .tab) == "a\tb", "tab")
  expect(PasteQueue.shouldRestore(current: 7, lastWrite: 7), "restore over our own write")
  expect(!PasteQueue.shouldRestore(current: 8, lastWrite: 7), "not over a newer copy")
  expect(
    !PasteQueue.shouldRestore(current: 7, lastWrite: nil), "nothing written: nothing to put back")
  let long = qclip("Acme Corporation International Holdings")
  expect(
    PasteQueue.hud(pasted: 2, total: 5, next: long)
      == "Queue 2/5 · next: ‘Acme Corporation Interna…’", "HUD")
  // The tap's keys: the chord as set, Esc and ⌘Z only while a queue runs and the panel is closed.
  func k(
    _ code: Int64, _ f: CGEventFlags, chord: UInt8 = 1, active: Bool = true, panel: Bool = false
  )
    -> QueueKey?
  {
    QueueKey.classify((code, f), layout: (8, 6), chord: chord, active: active, panel: panel)
  }
  expect(k(8, [.maskCommand, .maskShift], active: false) == .chord, "⇧⌘C starts")
  expect(k(8, [.maskCommand, .maskShift], chord: 2) == nil, "⇧⌘C when ⌃⌥⌘C is set")
  expect(k(8, [.maskCommand, .maskControl, .maskAlternate], chord: 2) == .chord, "⌃⌥⌘C")
  expect(k(8, [.maskCommand, .maskShift], chord: 0) == nil && k(8, .maskCommand) == nil, "off; ⌘C")
  expect(
    k(53, []) == .esc && k(53, [], active: false) == nil && k(53, [], panel: true) == nil, "esc")
  expect(k(6, .maskCommand) == .undo && k(6, [.maskCommand, .maskShift]) == nil, "⌘Z, not ⇧⌘Z")
  // "Split into queue" is offered for multi-line text and tables only, never for secrets.
  let lines = qclip("1\n2\n3\n4")
  expect(ClipAction.available(for: lines).contains { $0.id == ClipAction.splitId }, "split offered")
  expect(
    !ClipAction.available(for: qclip("one line")).contains { $0.id == ClipAction.splitId },
    "one line")
  expect(
    !ClipAction.available(for: qclip("1\n2", secret: true)).contains {
      $0.id == ClipAction.splitId
    },
    "secrets: no split")
}

/// Panel picks, the Watcher feeding a collecting queue, no queue write ever captured or stored,
/// and the double-⌘C merge off while collecting.
@MainActor
func checkQueueCapture() async throws {
  let q = PasteQueue.shared
  let hud = q.showHUD
  q.showHUD = false
  defer { q.showHUD = hud }
  try await withTempStores { store, capturer in
    let pb = NSPasteboard(name: .init("kopumi-check-queue-capture-\(UUID())"))
    let board = Paster.pasteboard
    Paster.pasteboard = pb
    defer {
      q.end(.esc)
      Paster.pasteboard = board
      pb.releaseGlobally()
    }
    let one = try store.upsert(textClip("one"), now: 1)
    let two = try store.upsert(textClip("two"), now: 2)
    let three = try store.upsert(textClip("three"), now: 3)
    let model = PanelModel(store: store, embedder: Embedder())
    model.postPaste = false
    model.reset()
    // ⌘-click in any order: that's the queue order; a second ⌘-click unpicks.
    for id in [two, three, one, three] { model.togglePick(id) }
    expect(model.picked == [two, one] && model.pickLabel(one) == "queue 2", "picks in order")
    model.queueReturn(option: false, shift: false)
    expect(q.state.items.map(\.clip.text) == ["two", "one"] && model.picked.isEmpty, "⌘↩ queued")
    model.selection = 0
    model.pickMove(1)
    expect(model.picked == [model.clips[0].id, model.clips[1].id], "⇧↓ picks both rows")
    model.queueReturn(option: false, shift: true)
    expect(q.state.items.map(\.clip.text) == ["two", "three"], "⇧⌘↩: last picked first")
    q.separator = .comma
    model.queueReturn(option: true, shift: false)  // ⌥⌘↩
    expect(pb.string(forType: .string) == "two, three" && !q.running, "paste all")
    // The panel's "Split into queue" action on a 4-line clip: 4 items, not stored.
    let four = try store.upsert(textClip("Name\nStreet 1\nCity\nZip"), now: 4)
    model.reset()
    model.selection = model.clips.firstIndex { $0.id == four } ?? -1
    model.runAction(model.actions.firstIndex { $0.id == ClipAction.splitId })
    expect(q.state.items.map(\.clip.text) == ["Name", "Street 1", "City", "Zip"], "split action")
    q.end(.esc)
    let rows = try store.recent(limit: 99).count

    // Collecting: a copy is stored as usual and queued; the queue's own write isn't captured.
    let w = Watcher(store: store, capturer: capturer)
    w.pasteboard = pb
    _ = w.lastCount
    q.startCollecting()
    pb.clearContents()
    pb.setString("fresh copy", forType: .string)
    w.tick()
    await w.settled()
    expect(q.state.items.map(\.clip.text) == ["fresh copy"], "collected")
    expect(try store.recent(limit: 99).count == rows + 1, "the copy itself is in history")
    // An item that isn't in history: pasting it must not store or sync it.
    let synced = try store.pendingSync(limit: 999).count
    q.end(.esc)
    q.start(items: [(qclip("only in the queue"), [])])
    q.tapPaste { _ in }
    w.tick()
    await w.settled()
    expect(pb.string(forType: .string) == "only in the queue", "queued item on the pasteboard")
    expect(try store.recent(limit: 99).count == rows + 1, "queue write never captured")
    expect(try store.search("only in the queue", limit: 9).isEmpty, "not in history")
    expect(try store.pendingSync(limit: 999).count == synced, "nothing queued syncs")
    q.end(.esc)
    q.startCollecting()  // runs a pending restore now, so it can't land during the merge below

    try await checkQueueMerge(w, store, pb)
  }
  print("paste queue capture checks passed")
}

/// Double ⌘C while collecting does nothing; once the queue ends, the same press merges.
@MainActor
private func checkQueueMerge(_ w: Watcher, _ store: Store, _ pb: NSPasteboard) async throws {
  let q = PasteQueue.shared
  let undo = UndoCenter()
  undo.schedule = { _, _ in }
  undo.hud = { _, _, _ in }
  defer { undo.commitPending() }
  pb.clearContents()
  pb.setString("fresh copy", forType: .string)
  let n = pb.changeCount
  let newest = try store.recent(limit: 1)[0].id
  @MainActor func merge() async {
    w.captures = [
      .init(changeCount: n, id: newest, storedAt: 10.1, sourceApp: "app", sensitive: false)
    ]
    await w.mergeLatest(pressAt: 10, pb: pb, frontmost: "app", undo: undo)
  }
  await merge()
  expect(pb.changeCount == n && undo.pending == nil, "no merge while collecting")
  q.end(.esc)
  await merge()
  expect(pb.changeCount != n && undo.pending != nil, "the same press merges outside a queue")
}

/// In a passthrough app (VM, remote desktop) ⌘V is never intercepted, so the queue can't pop.
@MainActor private func checkQueuePassthrough(_ q: PasteQueue, _: Clock, _ pb: NSPasteboard) {
  q.start(items: [(qclip("a", id: "a"), [])])
  expect(PasteQueue.isActive.load(ordering: .relaxed), "passthrough: a queue is active")
  let utm = KeyTap.shouldIntercept(
    frontmost: "com.utmapp.UTM", nativeSet: KeyTap.builtInPassthrough, nativeMode: false,
    modifiers: .maskCommand)
  var m = HoldMachine()
  let effect = m.handle(.vDown(trigger: utm, isRepeat: false)).effect
  expect(!utm && effect == .none, "passthrough: ⌘V untouched, nothing popped")
  expect(
    q.state.remaining.count == 1 && pb.string(forType: .string) == "before",
    "passthrough: queue paused")
}
