// T31 self-checks: transform chords (part of `Kopumi --check`). A private pasteboard only: never
// the user's clipboard, never a real ⌘V, never a HUD.
import AppKit
import KopumiCore

@MainActor
func checkChordPaste() async throws {
  checkChordMatching()
  checkChordGate()
  checkChordTransforms()
  checkChordRecorder()
  checkChordTip()
  try await checkChordRun()
  print("chord paste passed")
}

private let plainMods: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate]
private let smartMods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]

private func checkChordMatching() {
  precondition(Chord.table(plain: false, smart: 0).isEmpty, "chords: all off by default")
  let smart = Int(smartMods.rawValue) | 9
  let table = Chord.table(plain: true, smart: smart)
  precondition(table.count == 2)
  func match(_ code: Int64, _ f: CGEventFlags, vKey: CGKeyCode = 9) -> ChordAction? {
    Chord.match(table, keyCode: code, flags: f, vKey: vKey)
  }
  precondition(match(9, plainMods) == .plain, "⌥⇧⌘V")
  // device bits (left ⌘) and Caps Lock don't count; the modifier set must be exact
  precondition(match(9, plainMods.union([.maskAlphaShift, .init(rawValue: 0x8)])) == .plain)
  precondition(match(9, .maskCommand) == nil, "plain ⌘V is never a chord")
  precondition(match(9, [.maskCommand, .maskAlternate]) == nil)
  precondition(match(9, plainMods.union(.maskControl)) == nil, "extra ⌃: not ⌥⇧⌘V")
  precondition(match(9, smartMods) == .smart, "⌃⌥⌘V")
  precondition(match(8, plainMods) == nil, "another key")
  // the plain chord follows the layout's V (T06); a recorded chord keeps its own key
  precondition(match(47, plainMods, vKey: 47) == .plain && match(9, plainMods, vKey: 47) == nil)
  precondition(match(9, smartMods, vKey: 47) == .smart)

  // tap state: swallow the down, its repeats and its up; autorepeat never fires it again
  var keys = ChordKeys()
  var runs = 0
  func feed(_ down: Bool, _ code: Int64 = 9, _ f: CGEventFlags = plainMods, repeating: Bool = false)
    -> (swallow: Bool, run: ChordAction?)
  {
    keys.handle(
      keyDown: down, code: code, flags: f, autorepeat: repeating,
      decide: { match($0, $1) })
  }
  var r = feed(true)
  precondition(r == (true, .plain))
  r = feed(true, repeating: true)
  precondition(r.swallow && r.run == nil, "autorepeat is swallowed, not run")
  r = feed(false)
  precondition(r == (true, nil), "the chord's key-up is swallowed")
  r = feed(false)
  precondition(r == (false, nil), "a second key-up goes through")
  r = feed(true, repeating: true)
  precondition(r == (false, nil), "a repeat with no chord press goes through")
  r = feed(true, 9, .maskCommand)
  precondition(r == (false, nil), "⌘V goes to the ⌘V machine")
  // not allowed (panel, passthrough, Secure Input): the app gets the key, and its key-up
  r = keys.handle(
    keyDown: true, code: 9, flags: plainMods, autorepeat: false,
    decide: { code, flags in
      runs += 1
      return match(code, flags).flatMap { _ in nil }
    })
  precondition(r == (false, nil) && runs == 1 && feed(false) == (false, nil))
  // a lost key-up (tap timeout): the next fresh press of that key isn't swallowed by mistake
  _ = feed(true)
  precondition(feed(true, 9, []) == (false, nil) && feed(false) == (false, nil))

  // keys held behind the chord's paste: its own repeats and key-up never reach the app
  keys = ChordKeys()
  _ = feed(true)
  precondition(keys.dropHeld(code: 9, keyUp: false, autorepeat: true), "the chord's repeat")
  precondition(!keys.dropHeld(code: 40, keyUp: false, autorepeat: false), "a typed key goes out")
  precondition(!keys.dropHeld(code: 36, keyUp: true, autorepeat: false), "and its key-up")
  precondition(keys.dropHeld(code: 9, keyUp: true, autorepeat: false), "the chord's key-up")
  precondition(!keys.dropHeld(code: 9, keyUp: false, autorepeat: false), "a new V press goes out")
  precondition(feed(false) == (false, nil), "the chord already ended")
  var queue = ReplayQueue<Int>()
  queue.armEmpty()
  for k in [1, 2, 3, 4] { _ = queue.hold(k) }
  queue.drop { $0 % 2 == 0 }
  precondition(queue.events == [1, 3] && queue.armed)
}

/// When a matched chord may run (the tap's gate).
private func checkChordGate() {
  func allowed(busy: Bool = false, _ app: String? = "com.apple.Safari", secure: Bool = false)
    -> Bool
  {
    KeyTap.chordAllowed(
      busy: busy, app: app, passthrough: { $0 == "com.vmware.fusion" }, secure: { secure })
  }
  precondition(allowed() && allowed(nil), "any app, or none known")
  precondition(!allowed(busy: true), "panel open, ⌘V pending or a queue running")
  precondition(!allowed("com.vmware.fusion"), "passthrough app")
  precondition(!allowed(KeyTap.ownApp), "Kopumi itself (Settings records chords)")
  precondition(!allowed(secure: true), "Secure Input")
}

private func checkChordTransforms() {
  let term = "com.apple.Terminal"
  let safari = "com.apple.Safari"
  func smart(_ t: String, _ target: String?) -> ChordPaste.Output {
    ChordPaste.smartTransform(t, target: target, clean: true)
  }
  var o = smart("https://example.com/a?utm_source=x&id=3", safari)
  precondition(o.text == "https://example.com/a?id=3", o.text)
  precondition(ChordPaste.receipt(.smart, o.notes) == "Smart paste · 1 tracker removed")
  o = smart("  see https://example.com/?utm_medium=a ok\n", safari)
  precondition(o.text == "see https://example.com/ ok" && o.notes.count == 1, "\(o)")
  o = smart("  padded\n", safari)
  precondition(o.text == "padded" && o.notes.isEmpty, "trimming alone isn't worth a receipt")
  // JSON: minified for a terminal, key order and numbers as written; URLs in JSON left as is
  let json = "{\n  \"b\": 1.0,\n  \"a\": [1, 2],\n  \"u\": \"https://x.com/?utm_source=y\"\n}\n"
  o = smart(json, term)
  precondition(o.text == "{\"b\":1.0,\"a\":[1,2],\"u\":\"https://x.com/?utm_source=y\"}", o.text)
  precondition(o.notes == ["JSON minified"], "\(o.notes)")
  precondition(smart(json, safari).text == json.trimmingCharacters(in: .whitespacesAndNewlines))
  // spaces and an escaped quote inside strings stay; so does an escaped backslash before a quote
  let escaped = "{\"a b\": \"x \\\" y\", \"c\": \"\\\\\"}"
  precondition(ChordPaste.minifyJSON(escaped) == "{\"a b\":\"x \\\" y\",\"c\":\"\\\\\"}")
  precondition(ChordPaste.minifyJSON("[1, 2") == nil && ChordPaste.minifyJSON("12") == nil)
  // terminals: never a trailing newline (it would run the command)
  o = smart("echo hi\n\n", term)
  precondition(o.text == "echo hi")
  o = ChordPaste.plainTransform("echo hi\n", target: term, clean: true)
  precondition(o.text == "echo hi" && o.notes.isEmpty, "\(o)")
  o = ChordPaste.plainTransform("ls\u{200B} -la", target: term, clean: true)
  precondition(o.text == "ls -la" && o.notes == ["1 hidden character removed"], "\(o)")
  // plain keeps the text (links as copied, T21); dropping formatting is its job: no receipt
  o = ChordPaste.plainTransform(" https://example.com/?utm_source=x ", target: safari, clean: true)
  precondition(o.text == " https://example.com/?utm_source=x " && o.notes.isEmpty)
  precondition(ChordPaste.receipt(.plain, ["1 hidden character removed"]) != nil)
  // nothing changed: silent
  o = smart("hello", safari)
  precondition(o.text == "hello" && ChordPaste.receipt(.smart, o.notes) == nil)
}

private func checkChordRecorder() {
  let v: CGKeyCode = 9
  func refusal(_ code: Int64, _ mods: CGEventFlags, _ key: String = "K", v: CGKeyCode = 9)
    -> String?
  {
    ChordRecorder.refusal(keyCode: code, mods: mods, key: key, layout: (v, 8, 6))
  }
  precondition(refusal(9, .maskCommand, v: v) != nil, "⌘V")
  precondition(refusal(38, .maskCommand, v: v) != nil, "one mod")
  precondition(refusal(9, plainMods, v: v) != nil, "⌥⇧⌘V taken")
  precondition(
    refusal(9, [.maskCommand, .maskAlternate]) != nil)
  precondition(
    refusal(38, [.maskShift, .maskAlternate]) != nil,
    "needs ⌘ or ⌃")
  precondition(refusal(9, smartMods, v: v) == nil, "⌃⌥⌘V")
  precondition(refusal(9, smartMods, v: 47) == nil)
  precondition(refusal(8, [.maskCommand, .maskShift]) != nil, "the queue's ⇧⌘C")
  precondition(refusal(8, smartMods) != nil, "the queue's ⌃⌥⌘C")
  precondition(refusal(8, [.maskCommand, .maskControl]) == nil, "⌃⌘C is free")
  precondition(refusal(6, [.maskCommand, .maskAlternate]) != nil, "Kopumi's undo ⌥⌘Z")
  precondition(refusal(123, smartMods, "\u{F702}") != nil, "an arrow key has no name")
  precondition(refusal(36, smartMods, "\r") != nil && refusal(49, smartMods, " ") != nil)
  precondition(refusal(43, smartMods, ",") == nil, "a symbol key")
  precondition(ChordRecorder.label(smartMods, key: "V") == "⌃⌥⌘V")
  precondition(ChordRecorder.flags([.command, .option, .control, .capsLock]) == smartMods)
  precondition(ChordRecorder.axModifiers(.maskCommand) == 0)
  precondition(ChordRecorder.axModifiers(smartMods) == 6)
  precondition(ChordRecorder.axModifiers(plainMods) == 3)
  precondition(ChordRecorder.axModifiers([.maskControl, .maskAlternate]) == 14)
}

@MainActor
private func checkChordTip() {
  let name = "kopumi-check-chord-tip"
  let d = UserDefaults(suiteName: name)!
  defer { d.removePersistentDomain(forName: name) }
  for _ in 0..<4 { ChordPaste.countPlainEnter(d) }
  precondition(!ChordPaste.takeTip(d, chordOn: false), "not before the 5th ⌥↩")
  ChordPaste.countPlainEnter(d)
  precondition(!ChordPaste.takeTip(d, chordOn: true), "not when ⌥⇧⌘V is on")
  precondition(ChordPaste.takeTip(d, chordOn: false), "the 5th ⌥↩")
  ChordPaste.countPlainEnter(d)
  precondition(!ChordPaste.takeTip(d, chordOn: false), "once only")
}

/// Private pasteboard, counted ⌘Vs and receipts, no real ⌘V, HUD or Secure Input.
@MainActor
private final class ChordRig {
  let pb = NSPasteboard(name: .init("kopumi-check-chord-\(UUID())"))
  var posts = 0
  var receipts: [String] = []
  var ticks = 0
  var tickedAt = -1  // the pasteboard's changeCount when the Watcher ticked
  var watcherCounts: [Int] = []  // what `onCleanWrite` told the Watcher
  var secure = false

  func settle() async throws { try await Task.sleep(for: .milliseconds(80)) }
  func fill(_ text: String, html: String? = nil, extra: NSPasteboard.PasteboardType? = nil) {
    pb.clearContents()
    let item = NSPasteboardItem()
    item.setString(text, forType: .string)
    if let html { item.setData(Data(html.utf8), forType: .html) }
    if let extra { item.setData(Data([1, 2, 3]), forType: extra) }
    pb.writeObjects([item])
  }
  func items() -> [[String: Data]] {
    (pb.snapshotItems() ?? []).map {
      Dictionary(uniqueKeysWithValues: $0.map { ($0.0.rawValue, $0.1) })
    }
  }
}

@MainActor
private func checkChordRun() async throws {
  let rig = ChordRig()
  let saved = (
    ChordPaste.post, ChordPaste.secureInput, ChordPaste.restoreDelay, ChordPaste.showReceipt,
    ChordPaste.beforeWrite, Paster.cleanPending.withLock { $0 }, Paster.onCleanWrite
  )
  ChordPaste.post = { rig.posts += 1 }
  ChordPaste.secureInput = { rig.secure }
  ChordPaste.restoreDelay = { _ in 0.01 }
  ChordPaste.showReceipt = { rig.receipts.append($0) }
  ChordPaste.beforeWrite = {
    rig.ticks += 1
    rig.tickedAt = rig.pb.changeCount
  }
  Paster.onCleanWrite = { rig.watcherCounts.append($0) }
  defer {
    (ChordPaste.post, ChordPaste.secureInput, ChordPaste.restoreDelay) = (saved.0, saved.1, saved.2)
    (ChordPaste.showReceipt, ChordPaste.beforeWrite) = (saved.3, saved.4)
    Paster.cleanPending.withLock { $0 = saved.5 }
    Paster.onCleanWrite = saved.6
    rig.pb.releaseGlobally()
  }
  try await checkChordRestore(rig)
  try await checkChordPassThrough(rig)
  try await checkChordEdges(rig)
  try await checkChordMarkdown(rig)
  checkLateChord()
}

/// T31 + T32: which app gets Markdown, formatted text, or the clipboard as it is.
@MainActor
private func checkChordMarkdown(_ rig: ChordRig) async throws {
  let pb = rig.pb
  let name = "kopumi-check-chord-sites"
  let saved = (MarkdownSites.defaults, ChordPaste.host, ChordPaste.storedAsCode)
  MarkdownSites.defaults = UserDefaults(suiteName: name)!
  defer {
    MarkdownSites.defaults.removePersistentDomain(forName: name)
    (MarkdownSites.defaults, ChordPaste.host, ChordPaste.storedAsCode) = saved
  }
  var page = "github.com"
  ChordPaste.host = { page }
  ChordPaste.storedAsCode = { _ in false }
  rig.receipts = []
  let html = "<h2>Plan</h2><p>Ship <b>it</b></p>"
  /// What a smart paste of the clipboard puts on it for `app`; nil: nothing, the app's own paste.
  func smart(_ app: String) async throws -> (text: String, rich: Bool)? {
    let (cc, before) = (pb.changeCount, rig.items())
    ChordPaste.run(.smart, target: app, pb: pb)
    defer { precondition(rig.items() == before, "\(app): clipboard back") }
    guard pb.changeCount != cc else { return nil }
    let out = (pb.string(forType: .string) ?? "", pb.data(forType: .rtf) != nil)
    precondition(out.1 == (pb.data(forType: .html) != nil))
    try await rig.settle()
    return out
  }
  rig.fill("Plan\nShip it", html: html)
  for app in ["com.microsoft.VSCode", "com.jetbrains.intellij"] {
    let r = try await smart(app)
    precondition(r?.text == "## Plan\n\nShip **it**" && r?.rich == false, "\(app): \(r as Any)")
  }
  precondition(rig.receipts.last == "Smart paste · Markdown", "\(rig.receipts)")
  for app in ["com.tinyspeck.slackmacgap", "notion.id", "com.apple.mail", "com.apple.Notes"] {
    expect(try await smart(app) == nil, "\(app) takes formatted text itself")
  }
  expect(try await smart("com.apple.Terminal") == nil, "a terminal takes the text as it is")
  // a browser: only the site where the user picked Markdown twice
  let safari = "com.apple.Safari"
  expect(try await smart(safari) == nil, "no site remembered")
  for _ in 0..<2 { MarkdownSites.picked(safari, page, on: true) }
  expect(try await smart(safari)?.text == "## Plan\n\nShip **it**", "a remembered site")
  page = "docs.google.com"
  expect(try await smart(safari) == nil, "another site")
  // code from an editor: its HTML is only colours
  ChordPaste.storedAsCode = { _ in true }
  expect(try await smart("com.microsoft.VSCode") == nil, "code stays code")
  ChordPaste.storedAsCode = { _ in false }
  // Markdown source: formatted in Mail, as it is in apps that show it or parse it themselves
  rig.fill("# Plan\n\n- **one**\n- two")
  let mail = try await smart("com.apple.mail")
  precondition(mail?.rich == true && mail?.text == "# Plan\n\n- **one**\n- two", "Mail: formatted")
  precondition(rig.receipts.last == "Smart paste · formatted from Markdown", "\(rig.receipts)")
  for app in ["com.tinyspeck.slackmacgap", "com.apple.TextEdit", "com.microsoft.VSCode"] {
    expect(try await smart(app) == nil, "\(app): Markdown as written")
  }
}

/// A chord main answers late (its keys already went out after 500 ms): a newer ⌘V waiting for its
/// paste keeps its queue and its gate. Nothing is held here, so no key event is ever posted.
private func checkLateChord() {
  let (old, new) = (CleanGate(), CleanGate())
  KeyTap.cleanGate = new
  KeyTap.replay.armEmpty()
  KeyTap.flushChord(old)
  precondition(KeyTap.replay.armed && KeyTap.cleanGate === new, "the newer paste still waits")
  KeyTap.flushChord(new)
  precondition(!KeyTap.replay.armed && KeyTap.cleanGate == nil && !new.take(), "its own flush")
}

/// Plain on rich text: string only while ⌘V goes out, then every type back byte for byte.
@MainActor
private func checkChordRestore(_ rig: ChordRig) async throws {
  let pb = rig.pb
  // plain on rich text: string only while ⌘V goes out, then every type comes back byte for byte
  let custom = NSPasteboard.PasteboardType("com.example.custom")
  rig.fill("Hello world", html: "<b>Hello</b> world", extra: custom)
  let before = rig.items()
  let ccBefore = pb.changeCount
  Paster.cleanPending.withLock {
    $0 = .init(changeCount: ccBefore, text: "Hello world", removed: 1)
  }
  let echoes = Paster.recentWrites
  ChordPaste.run(.plain, target: "com.tinyspeck.slackmacgap", pb: pb)
  precondition(rig.posts == 1 && rig.ticks == 1, "one ⌘V")
  precondition(rig.tickedAt == ccBefore, "the Watcher ticked before the write: a copy is kept")
  precondition(pb.string(forType: .string) == "Hello world" && pb.data(forType: .html) == nil)
  precondition(Set(pb.types ?? []).isSubset(of: ChordPaste.plainTypes), "string only")
  precondition(pb.changeCount == Paster.lastWrite, "our write is never captured")
  precondition(rig.watcherCounts == [pb.changeCount], "nor seen as a copy by the Watcher")
  precondition(Paster.recentWrites == echoes, "not an echo: a real copy of it later is stored")
  precondition(rig.receipts.isEmpty, "plain is the point: no receipt")
  try await rig.settle()
  precondition(rig.items() == before, "clipboard restored byte-identical")
  precondition(pb.changeCount == Paster.lastWrite, "the restore is never captured either")
  precondition(rig.watcherCounts.last == pb.changeCount, "the Watcher keeps T21's pending link")
  precondition(Paster.recentWrites == echoes, "the restored copy isn't an echo either")
  precondition(
    Paster.cleanPending.withLock { $0?.changeCount } == pb.changeCount,
    "T21's quick-⌘V cleaning follows the restored copy")
  Paster.cleanPending.withLock { $0 = nil }

  // T27: a forgotten clip on the clipboard stays forgotten after the restore
  let forgotten = Prefs.forgottenChangeCount
  rig.fill("forgotten", html: "<b>forgotten</b>")
  Prefs.forgottenChangeCount = pb.changeCount
  ChordPaste.run(.plain, target: nil, pb: pb)
  try await rig.settle()
  let carried = Prefs.forgottenChangeCount == pb.changeCount
  Prefs.forgottenChangeCount = forgotten  // explicit reset: a crash mid-check must not keep it
  precondition(carried && pb.data(forType: .html) != nil, "forget guard follows the restore")

  // a copy made before the restore wins: nothing put back over it
  rig.fill("<i>x</i>", html: "<i>x</i>")
  ChordPaste.run(.plain, target: nil, pb: pb)
  rig.fill("newer copy")
  try await rig.settle()
  precondition(pb.string(forType: .string) == "newer copy" && pb.data(forType: .html) == nil)
}

/// Smart, secrets, and what goes out as the app's own ⌘V (or not at all).
@MainActor
private func checkChordPassThrough(_ rig: ChordRig) async throws {
  let pb = rig.pb
  // smart: cleaned link, receipt, restored; unchanged text = the app's own paste, no write
  (rig.posts, rig.receipts) = (0, [])
  rig.fill("https://example.com/?utm_source=x&id=1")
  var cc = pb.changeCount
  ChordPaste.run(.smart, target: "com.apple.Safari", pb: pb)
  precondition(pb.string(forType: .string) == "https://example.com/?id=1" && rig.posts == 1)
  precondition(rig.receipts == ["Smart paste · 1 tracker removed"])
  try await rig.settle()
  precondition(pb.string(forType: .string) == "https://example.com/?utm_source=x&id=1")
  rig.fill("<b>rich</b>", html: "<b>rich</b>")
  cc = pb.changeCount
  ChordPaste.run(.smart, target: "com.apple.TextEdit", pb: pb)
  precondition(
    pb.changeCount == cc && rig.posts == 2 && rig.receipts.count == 1, "unchanged: silent")
  // formatted text with a dirty link: cleaned plain text, like ↩ in the panel; then all of it back
  rig.fill("see https://example.com/?utm_source=x", html: "<a href=\"x\">see</a>")
  let formatted = rig.items()
  ChordPaste.run(.smart, target: "com.apple.TextEdit", pb: pb)
  precondition(pb.string(forType: .string) == "see https://example.com/" && rig.posts == 3)
  precondition(pb.data(forType: .html) == nil, "the dirty link isn't in the HTML either")
  try await rig.settle()
  precondition(rig.items() == formatted, "restored")
  // ...except into a terminal, which takes text only (VS Code copies JSON with HTML)
  rig.fill("{\n  \"a\": 1\n}\n", html: "<pre>{ \"a\": 1 }</pre>")
  ChordPaste.run(.smart, target: "com.apple.Terminal", pb: pb)
  precondition(pb.string(forType: .string) == "{\"a\":1}" && pb.data(forType: .html) == nil)
  precondition(rig.receipts.last == "Smart paste · JSON minified", "\(rig.receipts)")
  try await rig.settle()
  precondition(pb.data(forType: .html) != nil)
  rig.fill("plain only")
  cc = pb.changeCount
  ChordPaste.run(.plain, target: "com.apple.Safari", pb: pb)
  precondition(pb.changeCount == cc && rig.posts == 5, "already plain: just ⌘V")

  // secrets: smart pastes them unchanged; plain writes the string only, concealed
  let secret = "ghp_" + String(repeating: "a1B2", count: 9)
  precondition(isSensitive(secret))
  rig.fill(secret + " https://example.com/?utm_source=x", html: "<b>s</b>")
  cc = pb.changeCount
  ChordPaste.run(.smart, target: "com.apple.Terminal", pb: pb)
  precondition(pb.changeCount == cc && rig.posts == 6, "a secret is never transformed")
  ChordPaste.run(.plain, target: "com.apple.Safari", pb: pb)
  precondition(pb.data(forType: .html) == nil && rig.posts == 7)
  precondition(!Watcher.skipTypes.isDisjoint(with: pb.types ?? []), "written concealed")
  try await rig.settle()
  precondition(pb.data(forType: .html) != nil, "secret restored")

  // a password manager's item: just ⌘V, never written over (its auto-clear must still work)
  pb.clearContents()
  pb.setString("hunter2", forType: .string)
  pb.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
  cc = pb.changeCount
  ChordPaste.run(.plain, target: "com.apple.Safari", pb: pb)
  precondition(pb.changeCount == cc && rig.posts == 8)
  // no text (a picture): the app's own paste
  pb.clearContents()
  pb.setData(Data([0x89, 0x50]), forType: .png)
  ChordPaste.run(.plain, target: nil, pb: pb)
  precondition(rig.posts == 9)
  // Secure Input on: no write and no ⌘V (it would be dropped, leaving a half-done paste)
  rig.secure = true
  rig.fill("<b>x</b>", html: "<b>x</b>")
  cc = pb.changeCount
  ChordPaste.run(.plain, target: nil, pb: pb)
  precondition(pb.changeCount == cc && rig.posts == 9)
}

/// Two chords in a row, a queue starting, a too-large clipboard, a link with its URL type.
@MainActor
private func checkChordEdges(_ rig: ChordRig) async throws {
  let pb = rig.pb
  rig.secure = false
  (rig.posts, rig.receipts) = (0, [])
  // plain, then smart before the restore: the user's clipboard comes back, not the plain copy
  rig.fill("https://example.com/?utm_source=x", html: "<a>link</a>")
  let original = rig.items()
  ChordPaste.run(.plain, target: "com.apple.Safari", pb: pb)
  ChordPaste.run(.smart, target: "com.apple.Safari", pb: pb)
  precondition(rig.posts == 2 && pb.string(forType: .string) == "https://example.com/")
  try await rig.settle()
  precondition(rig.items() == original, "the first chord's restore ran first")
  // a paste queue starting (PasteQueue.begin) flushes a waiting restore before its snapshot
  ChordPaste.run(.plain, target: nil, pb: pb)
  precondition(pb.data(forType: .html) == nil)
  ChordPaste.flushRestore()
  precondition(rig.items() == original, "restored at once")
  // too large to snapshot: nothing written, no ⌘V, a HUD says why
  let max = ChordPaste.snapshotMax
  ChordPaste.snapshotMax = 10
  let cc = pb.changeCount
  ChordPaste.run(.plain, target: nil, pb: pb)
  ChordPaste.snapshotMax = max
  precondition(pb.changeCount == cc && rig.posts == 3)
  precondition(rig.receipts.last == "The clipboard is too large to paste this way")
  // a copied link (string + URL type): plain sends the string alone
  pb.clearContents()
  pb.setString("https://example.com/", forType: .string)
  pb.setString("https://example.com/", forType: .URL)
  ChordPaste.run(.plain, target: "com.apple.Notes", pb: pb)
  precondition(pb.types?.contains(.URL) == false && rig.posts == 4, "string only")
  try await rig.settle()
  precondition(pb.types?.contains(.URL) == true, "restored")
}
