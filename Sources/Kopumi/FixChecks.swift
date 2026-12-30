// T48 self-checks: fix in place. A private pasteboard, a stand-in model and stand-in fields: never
// the user's clipboard, a real key event, a HUD or another app's text.
import AppKit
import KopumiCore

/// What may replace text without asking (`runChecks`).
func checkFixGate() {
  let base =
    "I recieve the report every monday morning, and teh whole team reads it before lunch. "
    + "Then we decide what to do next for the project and who is going to do it."
  func fixed(_ pairs: (String, String)...) -> String {
    pairs.reduce(base) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
  }
  let good = fixed(("recieve", "receive"), ("teh", "the"), ("monday", "Monday"))
  let v = FixGate.check(base, good)
  precondition(v.small, "typo fixes pass")
  precondition(
    FixGate.toast(v.changes) == "Fixed 3: recieve→receive, monday→Monday, teh→the · ⌘Z",
    FixGate.toast(v.changes))
  precondition(
    FixGate.isProofreadSized(base, fixed(("morning, and", "morning and"))), "a comma less")
  precondition(FixGate.isProofreadSized(base, base), "nothing changed")

  // apostrophes stay inside their word: one change
  let dont = FixGate.check(base + " I dont know.", base + " I don't know.")
  precondition(dont.small && dont.changes == [.init(old: "dont", new: "don't")], "\(dont)")

  // what a fix never changes, each in a text long enough that only that rule can fail it
  func guarded(_ a: String, _ b: String, _ why: String) {
    precondition(FixGate.isProofreadSized(base + " " + a, base + " " + a), "same: \(why)")
    precondition(!FixGate.isProofreadSized(base + " " + a, base + " " + b), why)
  }
  guarded("It costs 1,250 euros.", "It costs 1,260 euros.", "a number")
  guarded("See https://a.com/x?id=1 now.", "See https://a.com/x?id=2 now.", "a link")
  guarded("Ask @dana about it.", "Ask @dan about it.", "a mention")
  guarded("Run `git psuh` now.", "Run `git push` now.", "a code span")
  guarded("Well done 🎉 all.", "Well done all.", "an emoji")
  guarded("Well done 👍🏽 all.", "Well done 👍 all.", "an emoji's skin tone")
  guarded("One line\nand another.", "One line and another.", "a line break")
  guarded("One line\n\nand another.", "One line\nand another.", "a blank line")
  guarded("This is **very** good.", "This is very good.", "Markdown")
  guarded("Ask Marta about it.", "Ask Martha about it.", "a name")
  guarded("It works. We ship.", "It works, we ship.", "sentences joined")
  guarded("I do not agree with it.", "I do agree with it.", "a lost not")
  guarded("We don't agree with it.", "We do agree with it.", "a lost n't")
  for (with, without) in [
    ("Das geht heute nicht mehr gut.", "Das geht heute mehr gut."),
    ("Je ne suis pas contre cela.", "Je ne suis contre cela."),
    ("Ellos nunca vienen a casa.", "Ellos vienen a casa."),
    ("Oni nigdy tego chcą dla nas.", "Oni tego chcą dla nas."),
    ("Мы не хотим идти домой.", "Мы хотим идти домой."),
  ] { guarded(with, without, "a lost negation: \(with)") }
  guarded("They will accept the offer.", "They will reject the offer.", "another word")
  guarded("Pay 5 and then 5 more.", "Pay 5 and then more.", "a number said twice")

  let rewrite =
    "Every Monday the team reads the report before lunch, then plans who does what next."
  precondition(!FixGate.isProofreadSized(base, rewrite), "a rewrite")
  precondition(
    !FixGate.isProofreadSized(
      base,
      fixed(
        ("report", "summary"), ("whole team", "entire group"), ("decide", "figure out"),
        ("project", "product"), ("morning", "evening"), ("lunch", "dinner"), ("reads", "studies"))),
    "over 15% of the words")
  precondition(
    !FixGate.isProofreadSized(
      "The meeting starts at noon in the large room upstairs.",
      "La reunión empieza al mediodía en la sala grande de arriba."), "another language")
  // one rule alone: few tokens change, but the length or the language does
  let tail = " It was unbelievably nice."
  precondition(
    !FixGate.isProofreadSized(
      "We go to a big old inn by the sea on our way up to it, so do be on time for it all.",
      "We go to a big old inn by the sea on our way up to it, so do be on time for it all"
        + ", internationally."), "over 10% longer")
  precondition(FixGate.isProofreadSized(base + tail, base + tail), "and the same is fine")
  precondition(
    !FixGate.sameLanguage(base, "Todos los lunes el equipo lee el informe antes de comer."),
    "another language")
  precondition(!FixGate.isProofreadSized(base, ""), "nothing left")
  precondition(!FixGate.isProofreadSized("", "Hello"), "from nothing")

  checkFixToast()
}

private func checkFixToast() {
  func change(_ a: String, _ b: String) -> FixGate.Change { .init(old: a, new: b) }
  precondition(FixGate.toast([change("teh", "the")]) == "Fixed 1: teh→the · ⌘Z")
  let many = [
    change("a", "b"), change("", ","), change("x ", ""), change(" ", "  "), change("c", "d"),
  ]
  precondition(FixGate.toast(many) == "Fixed 5: a→b, +,, −x, +2 more · ⌘Z", FixGate.toast(many))
  precondition(FixGate.label(change(" ", "  ")) == "spacing")
  let long = [("definately", "definitely"), ("neccessary", "necessary"), ("recieve", "receive")]
  let toast = FixGate.toast(long.map { change($0.0, $0.1) })
  precondition(
    toast == "Fixed 3: definately→definitely, neccessary→necessary, +1 more · ⌘Z", toast)
}

/// The clipboard is put back only over Kopumi's own write, byte for byte (`runChecks`).
@MainActor
func checkClipboardRestore() {
  precondition(PasteQueue.shouldRestore(current: 7, lastWrite: 7), "still ours")
  precondition(!PasteQueue.shouldRestore(current: 8, lastWrite: 7), "a newer copy wins")
  precondition(!PasteQueue.shouldRestore(current: 7, lastWrite: nil), "we wrote nothing")

  let pb = NSPasteboard(name: .init("kopumi-check-fix-\(UUID())"))
  let echoed = Paster.onCleanWrite
  Paster.onCleanWrite = { _ in }
  defer {
    Paster.onCleanWrite = echoed
    pb.releaseGlobally()
  }
  pb.clearContents()
  let items = ["one", "two"].map { s in
    let i = NSPasteboardItem()
    i.setString(s, forType: .string)
    i.setData(Data([1, 2, 3]), forType: .init("com.example.custom"))
    return i
  }
  pb.writeObjects(items)
  let before = contents(pb)
  let held = ChordPaste.Held(pb)!
  pb.clearContents()
  pb.setString("borrowed", forType: .string)
  held.putBack(pb)
  precondition(before.count == 2 && contents(pb) == before, "every item and type comes back")
  precondition(pb.changeCount == Paster.lastWrite, "and is never captured")

  // an item that gives no data (macOS denies reading): never held, so never written over
  final class Denied: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
      _: NSPasteboard?, item: NSPasteboardItem, provideDataForType: NSPasteboard.PasteboardType
    ) {}
  }
  let denied = NSPasteboardItem()
  denied.setDataProvider(Denied(), forTypes: [.string])
  pb.clearContents()
  pb.writeObjects([denied])
  precondition(ChordPaste.Held(pb) == nil, "unreadable: not borrowed")
}

@MainActor
private func contents(_ pb: NSPasteboard) -> [[String: Data]] {
  (pb.snapshotItems() ?? []).map {
    Dictionary(uniqueKeysWithValues: $0.map { ($0.0.rawValue, $0.1) })
  }
}

// MARK: - The flow

/// Read off the main thread by the flow's AX seams.
private final class Field: @unchecked Sendable {
  private let lock = NSLock()
  private var target: EditTarget?
  private var found = true
  var now: EditTarget? {
    get { lock.withLock { target } }
    set { lock.withLock { target = newValue } }
  }
  var selects: Bool {
    get { lock.withLock { found } }
    set { lock.withLock { found = newValue } }
  }
}

@MainActor
private final class FixRig {
  let pb = NSPasteboard(name: .init("kopumi-check-fixflow-\(UUID())"))
  let field = Field()
  var said: [String] = []
  var extras: [HUDExtra?] = []
  var pasted: [String] = []
  var types: [NSPasteboard.PasteboardType] = []
  var asked = 0
  var yes = false
  var secure = false
  var reply = ""
  let edit = FixRig.target([0, 12])

  static func target(_ range: [Int]) -> EditTarget {
    let e = AXUIElementCreateApplication(1)
    return EditTarget(pid: 1, window: e, element: e, selection: range)
  }
  func copy(_ text: String) {
    pb.clearContents()
    pb.setString(text, forType: .string)
  }
  /// The fix, its paste and the restore, all done.
  func fix(_ text: String, _ out: String) async throws {
    (said, extras, pasted, asked, reply) = ([], [], [], 0, out)
    FixInPlace.run(text, at: edit, bundle: "com.apple.TextEdit")
    try await finish()
  }
  func finish() async throws {
    await FixInPlace.settled()
    ChordPaste.flushRestore()
  }
}

@MainActor
func checkFixInPlace() async throws {
  let rig = FixRig()
  let field = rig.field
  let old = (
    FixInPlace.unavailable, FixInPlace.model, FixInPlace.read, FixInPlace.select, FixInPlace.ask,
    FixInPlace.say, FixInPlace.busy, FixInPlace.postCopy
  )
  let paste = (
    ChordPaste.post, ChordPaste.secureInput, ChordPaste.beforeWrite, Paster.pasteboard,
    Paster.onCleanWrite
  )
  defer {
    (FixInPlace.unavailable, FixInPlace.model, FixInPlace.read) = (old.0, old.1, old.2)
    (FixInPlace.select, FixInPlace.ask, FixInPlace.say) = (old.3, old.4, old.5)
    (FixInPlace.busy, FixInPlace.postCopy) = (old.6, old.7)
    (ChordPaste.post, ChordPaste.secureInput, ChordPaste.beforeWrite) = (paste.0, paste.1, paste.2)
    (Paster.pasteboard, Paster.onCleanWrite) = (paste.3, paste.4)
    (FixInPlace.last, Paster.awaitingCopy) = (nil, false)
    rig.pb.releaseGlobally()
  }
  FixInPlace.unavailable = { nil }
  FixInPlace.model = { _ in rig.reply }
  FixInPlace.read = { _ in field.now }
  FixInPlace.select = { _, at in
    if field.selects { field.now = at }
    return field.selects
  }
  FixInPlace.ask = { _, _ in
    rig.asked += 1
    return rig.yes
  }
  FixInPlace.say = {
    rig.said.append($0)
    rig.extras.append($1)
  }
  FixInPlace.busy = { _ in }
  ChordPaste.post = {
    rig.pasted.append(rig.pb.string(forType: .string) ?? "")
    rig.types = rig.pb.types ?? []
  }
  ChordPaste.secureInput = { rig.secure }
  ChordPaste.beforeWrite = {}
  Paster.pasteboard = rig.pb
  Paster.onCleanWrite = { _ in }
  field.now = rig.edit
  try await checkFixReplace(rig)
  try await checkFixRefusals(rig)
  try await checkFixUndo(rig)
  try await checkFixChord(rig)
  try await checkFixTiming(rig)
  try await checkFixFromPanel(rig)
  await checkFixBubble()
  print("fix in place passed")
}

private let typo = "  I think teh plan we made for the launch next week is a good one to follow.\n"
private let right = "I think the plan we made for the launch next week is a good one to follow."

@MainActor
private func checkFixReplace(_ rig: FixRig) async throws {
  rig.copy("the user's own")
  let before = contents(rig.pb)
  try await rig.fix(typo, right)
  expect(rig.pasted == ["  " + right + "\n"], "in place, outer spaces kept: \(rig.pasted)")
  expect(rig.said == ["Fixed 1: teh→the · ⌘Z"] && rig.asked == 0, "\(rig.said)")
  for t in ["TransientType", "AutoGeneratedType"] {
    expect(rig.types.contains(.init("org.nspasteboard." + t)), "no clipboard manager keeps it")
  }
  expect(contents(rig.pb) == before, "the clipboard as it was")
  expect(rig.pb.changeCount == Paster.lastWrite, "and never a clip")

  try await rig.fix(typo, typo.trimmingCharacters(in: .whitespacesAndNewlines))
  expect(rig.pasted.isEmpty && rig.said == ["No mistakes found"], "nothing to fix")

  // more than a proofread: never by itself
  let rewrite = "The launch plan for next week looks good, so let's go with it."
  rig.yes = false
  try await rig.fix(typo, rewrite)
  expect(rig.asked == 1 && rig.pasted.isEmpty && rig.said.isEmpty, "discarded")
  rig.yes = true
  try await rig.fix(typo, rewrite)
  expect(rig.asked == 1 && rig.pasted == ["  " + rewrite + "\n"], "applied")

  // a copy made before the restore stays
  rig.reply = right
  FixInPlace.run(typo, at: rig.edit, bundle: nil)
  await FixInPlace.settled()
  rig.copy("a newer copy")
  ChordPaste.flushRestore()
  expect(rig.pb.string(forType: .string) == "a newer copy", "a newer copy wins")
}

@MainActor
private func checkFixRefusals(_ rig: FixRig) async throws {
  let count = rig.pb.changeCount
  rig.field.now = FixRig.target([3, 2])
  try await rig.fix(typo, right)
  expect(rig.pasted.isEmpty && rig.extras.first??.title == "Copy", "the selection moved")
  rig.field.now = rig.edit
  rig.secure = true
  try await rig.fix(typo, right)
  expect(rig.pasted.isEmpty && rig.said == ["Secure input is on"], "\(rig.said)")
  expect(FixInPlace.refusal(app: nil) == "Secure input is on", "nor starts")
  rig.secure = false
  expect(rig.pb.changeCount == count, "the clipboard wasn't touched")

  expect(FixInPlace.refusal(app: "com.apple.TextEdit") == nil, "an app with text")
  expect(FixInPlace.refusal(app: "com.apple.Terminal") != nil, "a terminal")
  expect(FixInPlace.refusal(app: "com.microsoft.VSCode") != nil, "an editor")
  FixInPlace.unavailable = { "Turn on Apple Intelligence" }
  expect(FixInPlace.refusal(app: nil) == "Turn on Apple Intelligence", "the model's own reason")
  FixInPlace.unavailable = { nil }
  expect(FixInPlace.refusal(typo) == nil, "text")
  expect(FixInPlace.refusal(" \n") == "Select text first", "nothing")
  let never = "Kopumi doesn't fix code, links or secrets"
  for t in [
    "https://example.com/a", "{\"a\": 1}", "ghp_" + String(repeating: "a1B2", count: 9),
    "func add(a: Int, b: Int) -> Int {\n  return a + b\n}",
  ] {
    expect(FixInPlace.refusal(t) == never, "never fixed: \(t)")
  }
  expect(FixInPlace.refusal(String(repeating: "word ", count: 700)) != nil, "too long")
}

@MainActor
private func checkFixUndo(_ rig: FixRig) async throws {
  rig.copy("the user's own")
  try await rig.fix(typo, right)
  (rig.pasted, rig.said) = ([], [])
  rig.field.selects = false
  FixInPlace.undoLast()
  try await rig.finish()
  expect(rig.pasted.isEmpty && FixInPlace.last != nil, "the text changed since: nothing pasted")
  expect(rig.extras.last??.title == "Copy Original", "the original can still be had")
  rig.field.selects = true
  FixInPlace.undoLast()
  try await rig.finish()
  expect(rig.pasted == [typo] && FixInPlace.last == nil, "the original is back")
  expect(rig.field.now?.selection == [0, right.utf16.count + 3], "over the whole fixed text")
  expect(rig.pb.string(forType: .string) == "the user's own", "the clipboard too")
  rig.field.now = rig.edit
}

@MainActor
private func checkFixChord(_ rig: FixRig) async throws {
  let pb = rig.pb
  func chord(_ bundle: String? = "com.apple.TextEdit") async {
    (rig.said, rig.pasted, rig.reply) = ([], [], right)
    let field = rig.field
    await FixInPlace.chord(pb: pb, bundle: bundle) { field.now }
    ChordPaste.flushRestore()
  }
  rig.copy("the user's own")
  let before = contents(pb)
  FixInPlace.postCopy = {
    expect(Paster.awaitingCopy, "the Watcher looks away")
    rig.copy(typo)
  }
  await chord()
  expect(rig.pasted == ["  " + right + "\n"], "\(rig.pasted) \(rig.said)")
  expect(contents(pb) == before && !Paster.awaitingCopy, "the clipboard as it was")

  FixInPlace.postCopy = { rig.copy("https://example.com/a") }
  await chord()
  expect(rig.pasted.isEmpty && rig.said.count == 1 && contents(pb) == before, "a link: \(rig.said)")

  // nothing lands: said, and the clipboard is still the user's
  FixInPlace.postCopy = {}
  let count = pb.changeCount
  await chord()
  expect(rig.said == ["The app didn't copy in time"] && pb.changeCount == count, "no copy")
  // a password manager's item is never borrowed
  FixInPlace.postCopy = { preconditionFailure("no ⌘C over a concealed item") }
  pb.clearContents()
  pb.setString("hunter2", forType: .string)
  pb.setString("", forType: .init("org.nspasteboard.ConcealedType"))
  let concealed = pb.changeCount
  await chord()
  expect(rig.pasted.isEmpty && pb.changeCount == concealed, "concealed: \(rig.said)")
  rig.copy("the user's own")
  // the user's own ⌘C meanwhile (the Watcher clears the flag): theirs stays
  FixInPlace.postCopy = {
    rig.copy("their copy")
    Paster.awaitingCopy = false
  }
  await chord()
  expect(rig.pasted.isEmpty && pb.string(forType: .string) == "their copy", "the user's copy")

  FixInPlace.postCopy = { preconditionFailure("no ⌘C without an editable selection") }
  await chord("com.apple.Terminal")
  expect(rig.said == ["Kopumi doesn't fix text in code apps"], "\(rig.said)")
  rig.field.now = nil
  await chord()
  expect(rig.said == ["Select text first"], "nothing selected")
  rig.field.now = rig.edit

  // the tap's table: off by default, and an app on the list keeps the key
  let mods: CGEventFlags = [.maskControl, .maskAlternate]
  let table = Chord.table(plain: false, smart: 0, fix: Int(mods.rawValue) | 3, fixSkip: ["a.b"])
  expect(Chord.match(table, keyCode: 3, flags: mods, vKey: 9, app: "c.d") == .fix, "⌃⌥F")
  expect(Chord.match(table, keyCode: 3, flags: mods, vKey: 9, app: "a.b") == nil, "not in a.b")
  let copy = KeyTap.cmdEvents(key: KeyTap.cKeyCode)
  expect(copy.count == 2, "⌘C down and up")
  for e in copy {
    expect(e.getIntegerValueField(.eventSourceUserData) == KeyTap.marker, "tagged as ours")
    expect(e.getIntegerValueField(.keyboardEventKeycode) == Int64(KeyTap.cKeyCode), "C")
  }
}

/// Slow apps, impatient presses and the Watcher.
@MainActor
private func checkFixTiming(_ rig: FixRig) async throws {
  let (pb, field) = (rig.pb, rig.field)
  rig.copy("the user's own")
  let before = contents(pb)
  var late = 0
  var copies = 0
  FixInPlace.postCopy = {
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(late)) {
      rig.copy(typo)
      copies += 1
    }
  }
  func press() {
    FixInPlace.start {
      await FixInPlace.chord(pb: pb, bundle: "com.apple.TextEdit") { field.now }
    }
  }
  // landing well after the wait ended: put back all the same, never pasted
  (rig.pasted, rig.said, late) = ([], [], 900)
  press()
  try await rig.finish()
  expect(copies == 1 && rig.pasted.isEmpty && contents(pb) == before, "late: \(rig.said)")
  // pressed again before the first ⌘C landed: both are put back, one fix
  (rig.pasted, rig.said, late) = ([], [], 120)
  press()
  try await Task.sleep(for: .milliseconds(60))
  press()
  try await rig.finish()
  expect(copies == 3 && rig.pasted.count == 1, "two presses: \(copies) \(rig.pasted)")
  expect(contents(pb) == before && !Paster.awaitingCopy, "the clipboard survives both")

  try await withTempStores { store, capturer in
    let watcher = Watcher(store: store, capturer: capturer)
    watcher.pasteboard = pb
    watcher.tick()  // what's there now isn't new
    Paster.awaitingCopy = true
    rig.copy("Kopumi's own copy of the selection")
    watcher.tick()
    await watcher.settled()
    expect(try store.liveCount() == 0, "the chord's ⌘C is never a clip")
    watcher.copied(app: nil, at: ProcessInfo.processInfo.systemUptime, double: false)
    expect(!Paster.awaitingCopy, "the user's own ⌘C ends that")
    watcher.tick()
    await watcher.settled()
    expect(try store.liveCount() == 1, "and is stored as usual")
  }
}

/// Held ⌘C → "Fix in place" in the panel → over the selection. And what forgets the original.
@MainActor
private func checkFixFromPanel(_ rig: FixRig) async throws {
  rig.copy("the user's own")
  try await withTempStores { store, _ in
    let id = try store.upsert(
      NewClip(kind: .text, text: typo, contentHash: "fix"), now: nowMs())
    let model = PanelModel(store: store, embedder: Embedder())
    model.postPaste = false
    var isOpen = true
    model.isOpen = { isOpen }
    model.close = { isOpen = false }
    model.reset()
    model.openActions(id, edit: nil)
    expect(!model.justCopied.fix, "no editable selection: the usual action")
    model.reset()
    model.openActions(id, edit: rig.edit)
    let fix = model.actions.firstIndex { $0.id == "fix" }!
    expect(model.actions[fix].title == "Fix in place", "says so")
    (rig.pasted, rig.reply) = ([], right)
    model.runAction(fix)
    try await rig.finish()
    expect(!isOpen && rig.pasted == ["  " + right + "\n"], "from the panel: \(rig.said)")

    let center = UndoCenter()
    center.schedule = { _, _ in }
    center.hud = { _, _, _ in }
    expect(FixInPlace.last != nil, "can be undone")
    center.forget([id], what: "", store: store, now: nowMs())
    expect(FixInPlace.last == nil, "a forget drops the original")
    center.undo()
    try await rig.fix(typo, right)
    center.clearHistory(store: store)
    expect(FixInPlace.last == nil, "so does Clear History")
    center.undo()
  }
}

/// Its keys, without a window on screen.
@MainActor
private func checkFixBubble() async {
  let diff = Diff.compute("one two three", "one 2 three")!
  func answer(_ code: UInt16, repeating: Bool = false) -> [Bool] {
    var got: [Bool] = []
    let b = FixBubble(diff) { got.append($0) }
    let e = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
      context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeating,
      keyCode: code)!
    b.sendEvent(e)
    b.sendEvent(e)
    b.finish(false)
    return got
  }
  expect(answer(36) == [true] && answer(76) == [true], "⏎ applies, once")
  expect(answer(53) == [false], "esc discards")
  expect(answer(36, repeating: true) == [false], "a held ⏎ isn't a yes")
}

/// The real model (`--check-ai`): plain typos are fixed and pass the gate.
@MainActor
func checkFixModel() async {
  if let why = OnDeviceAI.unavailableReason { return print("fix in place:", why) }
  for text in [
    "I recieve the report every Monday morning, and teh whole team reads it before lunch.",
    "We should definately move the meeting to Thursday, becuase the room is not free on Friday.",
    "Please let me know if you have any questions about the shedule for next week, I am hapy to help.",
  ] {
    do {
      let out = try await FixInPlace.respond(text)
      let v = FixGate.check(text, out)
      print("fix in place:", v.small ? FixGate.toast(v.changes) : "GATE FAILED: " + out)
      precondition(v.small && !v.changes.isEmpty, "a typo fix passes the gate")
    } catch {
      preconditionFailure("fix in place: " + OnDeviceAI.describe(error))
    }
  }
}

/// The notices and the bubble (`--snapshot`).
@MainActor
func snapshotFix(to dir: String) throws {
  let a = "Hi Marta, i has looked at teh numbers and there wrong. We sold 120 not 210 last week."
  let b = "Hi Marta, I looked at the numbers and they're wrong: we sold 120, not 210, last week."
  let diff = Diff.compute(a, b)!
  let long = Diff.compute(
    String(repeating: a + "\n", count: 9), String(repeating: b + "\n", count: 9))!
  try render(FixBubbleView(diff: diff) { _ in }, "\(dir)/fix-bubble-light.png", .aqua)
  try render(FixBubbleView(diff: diff) { _ in }, "\(dir)/fix-bubble-dark.png", .darkAqua)
  try render(FixBubbleView(diff: long) { _ in }, "\(dir)/fix-bubble-long-light.png", .aqua)
  let words = [("definately", "definitely"), ("neccessary", "necessary"), ("recieve", "receive")]
  let toast = FixGate.toast(words.map { .init(old: $0.0, new: $0.1) } + [.init(old: "a", new: "b")])
  try render(
    UndoHUDView(text: toast, subtitle: nil, undo: nil), "\(dir)/fix-toast-light.png", .aqua)
  try render(
    UndoHUDView(text: "Fixing…", subtitle: nil, busy: true, undo: nil),
    "\(dir)/fix-busy-dark.png", .darkAqua)
}
