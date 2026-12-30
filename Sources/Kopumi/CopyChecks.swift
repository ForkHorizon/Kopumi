// T34 checks: the hold-⌘C machine and tap events, the wait for a copy, the action lists and
// transforms, Replace selection, secrets, QR payloads, and the snapshots.
import AppKit
import KopumiCore

func checkCopyHoldMachine() {
  func run(_ events: [CopyHoldMachine.Event]) -> [String] {
    var m = CopyHoldMachine()
    return events.map {
      let r = m.handle($0)
      return "\(r.swallow ? "S" : "P"):\(r.effect)"
    } + ["\(m.state)"]
  }
  let down = CopyHoldMachine.Event.cDown(cmdOnly: true, isRepeat: false)
  let rep = CopyHoldMachine.Event.cDown(cmdOnly: false, isRepeat: true)
  let cases: [([CopyHoldMachine.Event], [String])] = [
    ([down, .cUp], ["P:startTimer", "P:cancelTimer", "idle"]),  // quick tap: as today
    (
      [down, rep, rep, .timerFired, rep, .cUp, rep],
      ["P:startTimer", "S:none", "S:none", "P:openActions", "S:none", "P:none", "P:none", "idle"]
    ),
    ([down, .cmdReleased, .timerFired], ["P:startTimer", "P:cancelTimer", "P:none", "idle"]),
    ([down, .cmdReleased, rep], ["P:startTimer", "P:cancelTimer", "P:none", "idle"]),
    ([down, .otherKeyDown, .timerFired], ["P:startTimer", "P:cancelTimer", "P:none", "idle"]),
    // ⌘ up first after it opened: this hold's repeats never type "ccc"; the next C always passes
    (
      [down, .timerFired, .cmdReleased, rep, .cDown(cmdOnly: false, isRepeat: false), rep],
      ["P:startTimer", "P:openActions", "P:none", "S:none", "P:none", "P:none", "idle"]
    ),
    // a lost key-up: the next ⌘C starts over
    ([down, .timerFired, down], ["P:startTimer", "P:openActions", "P:startTimer", "pending"]),
    ([.cDown(cmdOnly: false, isRepeat: false), rep], ["P:none", "P:none", "idle"]),  // plain c
    // a double ⌘C merges: no actions, and holding it copies nothing more
    (
      [down, .cUp, down, .merged, rep, .timerFired, .cUp],
      ["P:startTimer", "P:cancelTimer", "P:startTimer", "P:cancelTimer", "S:none", "P:none"]
        + ["P:none", "idle"]
    ),
    ([.timerFired, .cUp, .cmdReleased], ["P:none", "P:none", "P:none", "idle"]),
  ]
  for (events, want) in cases {
    let got = run(events)
    precondition(got == want, "copy hold \(events): \(got), want \(want)")
  }
  checkCopyTapEvents()
  print("copy hold passed")
}

/// The tap's own half on made-up events that are never posted. Runs on this thread; its timers are
/// cancelled before they can fire.
private func checkCopyTapEvents() {
  func key(_ code: CGKeyCode, down: Bool = true, _ flags: CGEventFlags, rep: Bool = false)
    -> CGEvent
  {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
    e.flags = flags
    e.setIntegerValueField(.keyboardEventAutorepeat, value: rep ? 1 : 0)
    return e
  }
  let app = KeyTap.frontmost.withLock { $0 }
  defer {
    KeyTap.frontmost.withLock { $0 = app }
    KeyTap.resetCopyHold()
  }
  let c = KeyTap.cKeyCode
  KeyTap.frontmost.withLock { $0 = ("com.apple.TextEdit", 1) }
  var secure = false
  func hold(_ type: CGEventType, _ e: CGEvent, busy: Bool) -> Bool {
    KeyTap.copyHold(type, e, busy: busy, secure: { secure })
  }
  let (press, again) = (key(c, .maskCommand), key(c, .maskCommand, rep: true))
  expect(!hold(.keyDown, press, busy: false), "the first ⌘C reaches the app")
  expect(hold(.keyDown, again, busy: false), "its autorepeat doesn't")
  expect(!hold(.keyUp, key(c, down: false, .maskCommand), busy: false), "C up passes")
  expect(!hold(.keyDown, again, busy: false), "nothing is swallowed after it")
  for (busy, id) in [(true, "com.apple.TextEdit"), (false, "com.utmapp.UTM")] {
    KeyTap.frontmost.withLock { $0 = (id, 1) }
    _ = hold(.keyDown, press, busy: busy)
    expect(!hold(.keyDown, again, busy: busy), "panel open or a VM: ⌘C repeats natively")
  }
  KeyTap.frontmost.withLock { $0 = ("com.apple.TextEdit", 1) }
  _ = hold(.keyDown, press, busy: false)
  KeyTap.mergeCopyHold()
  expect(hold(.keyDown, again, busy: false), "a held double ⌘C doesn't copy again")
  KeyTap.resetCopyHold()  // missed events
  expect(!hold(.keyDown, again, busy: false), "reset")
  secure = true
  _ = hold(.keyDown, press, busy: false)
  expect(!hold(.keyDown, again, busy: false), "a password field: Kopumi stays out")
  let cmdShift: CGEventFlags = [.maskCommand, .maskShift]
  expect(KeyTap.isCopyText(code: 17, flags: cmdShift, autorepeat: false, key: 17), "⌘⇧T")
  expect(!KeyTap.isCopyText(code: 17, flags: .maskCommand, autorepeat: false, key: 17), "⌘T isn't")
  KeyTap.copyTextUntil.store(0, ordering: .relaxed)
  let t = CGKeyCode(KeyTap.copyTextKeyCode.load(ordering: .relaxed))
  expect(!KeyTap.copyTextKey(.keyDown, key(t, cmdShift)), "the app's while nothing is offered")
  // the accept it starts finds no picture offered
  KeyTap.copyTextUntil.store(.max, ordering: .relaxed)
  expect(KeyTap.copyTextKey(.keyDown, key(t, cmdShift)), "taken while offered")
  expect(KeyTap.copyTextKey(.keyDown, key(t, cmdShift, rep: true)), "and so are its repeats")
  expect(KeyTap.copyTextKey(.keyUp, key(t, down: false, cmdShift)), "and its key-up")
  expect(!KeyTap.copyTextKey(.keyDown, key(t, cmdShift)), "once: the next one is the app's")
}

private func aclip(_ kind: ClipKind, _ text: String?, secret: Bool = false) -> Clip {
  Clip(id: "a", kind: kind, text: text, sensitive: secret)
}

@MainActor
func checkActionsForKinds() {
  let saved = UserDefaults.standard.object(forKey: CloudAI.commandKey)
  UserDefaults.standard.removeObject(forKey: CloudAI.commandKey)  // no cloud rows
  defer { UserDefaults.standard.set(saved, forKey: CloudAI.commandKey) }
  func ids(_ c: Clip) -> [String] { ClipAction.available(for: c).map(\.id) }
  let want: [(ClipKind, String, [String])] = [
    (.url, "https://a.com", ["url.open", "url.markdown", "url.qr", "url.clean"]),
    (.json, "{}", ["json.pretty", "json.minify", "swift", "json.validate"]),
    (.color, "#ff8800", ["color.rgb", "color.hsl"]),
    (.email, "a@b.com", ["mail"]), (.phone, "+1 555", ["call"]),
    (.code, "  a;", ["code.dedent"]), (.code, "{ a", ["json.validate", "code.dedent"]),
    (.table, "a\tb\nc\td", ["extract", "queue.split", "markdown.copy", "table.csv"]),
    (
      .text, "one line",
      ["fix", "shorter", "bullets", "formal", "friendly", "extract", "case.upper", "case.lower"]
        + ["case.title"]
    ),
    (.date, "May 3", []), (.files, "/tmp/a", []),
  ]
  for (kind, text, list) in want {
    let got = ids(aclip(kind, text))
    expect(got == list, "\(kind) \(text): \(got)")
  }
  var pic = aclip(.image, nil)
  expect(ids(pic) == ["image.text"], "a picture")
  pic.hasQR = true
  expect(ids(pic) == ["image.text", "image.qr"], "with a code")
  pic.cloud = true
  expect(ids(pic).isEmpty, "not here yet")
  for kind in ClipKind.allCases where kind != .image && kind != .files {
    let c = aclip(kind, "sk-secret", secret: true)
    expect(ids(c) == ["secret.once", "secret.forget"], "secret \(kind): \(ids(c))")
  }
  let all =
    ClipAction.link + ClipAction.all + ClipAction.local + ClipAction.picture
    + ClipAction.secret + ClipAction.cloud
  expect(Set(all.map(\.id)).count == all.count, "ids are unique")
  expect(
    ClipAction.secret.allSatisfy { if case .local = $0.engine { true } else { false } },
    "a secret's actions never reach a model")
  checkCopyTransforms()
  print("actions for kinds passed")
}

private func checkCopyTransforms() {
  expect(hexToHSL("#ff8800") == "hsl(32, 100%, 50%)", hexToHSL("#ff8800") ?? "nil")
  expect(hexToHSL("#fff") == "hsl(0, 0%, 100%)" && hexToHSL("#000") == "hsl(0, 0%, 0%)", "greys")
  expect(hexToHSL("#ff000080") == "hsla(0, 100%, 50%, 0.50)" && hexToHSL("red") == nil, "alpha")
  expect(dedent("    if a {\n      b\n\n    }") == "if a {\n  b\n\n}", "dedent")
  expect(dedent("\ta\r\n\t\tb") == "a\n\tb", "tabs, CRLF")
  expect(dedent("a\n  b") == nil && dedent("\ta\n  b") == nil && dedent("") == nil, "none shared")
  expect(tsvToCSV("a,b\tc\n\"q\"\t") == "\"a,b\",c\n\"\"\"q\"\"\",", "csv quoting")
  expect(jsonProblem("{\"a\": 1}") == nil, "valid")
  let why = jsonProblem("{\"a\": 1,\n \"b\" 2}") ?? "nil"
  expect(why.contains("line 2"), "where: \(why)")
  expect(webURL("example.com/a")?.absoluteString == "https://example.com/a", "no scheme")
  expect(webURL("file:///etc/passwd") == nil && webURL("ssh://host") == nil, "web links only")
  expect(mailURL("mailto:a@b.com?bcc=x@y.z")?.absoluteString == "mailto:a@b.com", "address only")
  expect(telURL("+1 (555) 010-0199")?.absoluteString == "tel:+15550100199", "tel")
  expect(telURL("call me") == nil, "no digits")
  var c = aclip(.url, "https://www.e.com/a_(b)?x=1")
  expect(markdownLink(c) == "[e.com/a\\_(b)](https://www.e.com/a_%28b%29?x=1)", markdownLink(c))
  c.meta = ["src": "https://www.e.com/a_(b)", "srcTitle": "The [A] page"]
  expect(markdownLink(c).hasPrefix("[The \\[A\\] page]("), markdownLink(c))
  c.meta["src"] = "https://other.com"
  expect(markdownLink(c).hasPrefix("[e.com/"), "another page's title isn't the link's")
  // the ocr column: text, then marked payloads (which may have lines)
  let (text, codes) = ("Menu\nQR: not a code", ["https://a.com", "BEGIN:VCARD\nN:Ann"])
  let joined = QR.join(text: text, payloads: codes)!
  expect(QR.split(joined) == (text, codes), "round trip")
  expect(QR.split(QR.join(text: nil, payloads: codes)!) == (nil, codes), "codes only")
  expect(QR.split(text) == (text, []) && QR.join(text: nil, payloads: []) == nil, "no code")
  expect(QR.image("https://a.com") != nil, "a QR code")
  expect(QR.image(String(repeating: "x", count: 5000)) == nil, "too long for one")
  // Replace selection only where text can go in
  let (range, value) = (kAXSelectedTextRangeAttribute, kAXValueAttribute)
  expect(EditTarget.isEditable(role: "AXTextArea") { [range, value].contains($0) }, "a text view")
  expect(!EditTarget.isEditable(role: "AXTextArea") { $0 == range }, "a read-only one")
  expect(!EditTarget.isEditable(role: "AXWebArea") { $0 == value }, "a page")
}

/// QR payloads make a picture searchable and badge its row, without the payload in its title.
@MainActor
func checkQRSearch() throws {
  try withTempStore { s in
    let pic = NewClip(
      kind: .image, text: nil, sourceApp: nil, contentHash: "image:1",
      blobs: [("public.png", encoded(testImage(8, 8), .png))])
    let id = try s.upsert(pic, now: 1)
    try s.saveEnrichment(
      id: id, title: "Image — QR code",
      ocr: QR.join(text: nil, payloads: ["https://kopumi.example/menu42"]), embedding: nil)
    let hit = try s.search("menu42", limit: 5)
    expect(hit.map(\.id) == [id] && hit[0].hasQR && !hit[0].hasText, "found by its payload")
    try s.saveEnrichment(id: id, title: nil, ocr: "QR: just words", embedding: nil)
    let plain = try s.clip(id: id)
    expect(plain?.hasQR == false && plain?.hasText == true, "text that says QR isn't one")
    // pictures read before T34 are read again, once
    expect(try s.nextToEnrich() == nil, "enriched")
    try s.rescanPictures()
    expect(try s.nextToEnrich()?.clip.id == id, "again for its codes")
    try s.saveEnrichment(id: id, title: nil, ocr: nil, embedding: nil)
    try s.rescanPictures()
    expect(try s.nextToEnrich() == nil, "only once")
  }
}

/// The wait for the held copy, then the panel's side: selection, 1–9, Replace selection, secrets.
@MainActor
func checkCopyActionsFlow() async throws {
  let pb = NSPasteboard(name: .init("kopumi-check-copyhold-\(UUID())"))
  let board = Paster.pasteboard
  let open = PanelModel.openURL
  Paster.pasteboard = pb
  defer {
    (Paster.pasteboard, PanelModel.openURL) = (board, open)
    pb.releaseGlobally()
  }
  try await withTempStores { store, capturer in
    let watcher = Watcher(store: store, capturer: capturer)
    watcher.pasteboard = pb
    pb.clearContents()
    pb.setString("an older copy", forType: .string)
    watcher.tick()
    await watcher.settled()
    let press = { ProcessInfo.processInfo.systemUptime }
    expect(await watcher.landed(since: press(), wait: 0.05) == .nothing, "never an older clip")
    let at = press()
    Task {
      try? await Task.sleep(for: .milliseconds(60))
      pb.clearContents()
      pb.setString("fix teh text", forType: .string)
    }
    // a generous wait: it ends as soon as the copy lands
    guard case .clip(let id) = await watcher.landed(since: at, wait: 5) else {
      preconditionFailure("a slow copy is waited for")
    }
    expect(try store.clip(id: id)?.text == "fix teh text", "the new clip")
    let at2 = press()
    pb.clearContents()
    pb.setString("hidden", forType: .init("org.nspasteboard.ConcealedType"))
    expect(await watcher.landed(since: at2, wait: 0.05) == .notSaved, "a password manager's copy")
    // Kopumi pasted this text, and the user holds ⌘C on it: the Watcher drops the copy as an echo
    pb.clearContents()
    pb.setString("fix teh text", forType: .string)
    Paster.remember(pb, id: nil)
    let at3 = press()
    pb.clearContents()
    pb.setString("fix teh text", forType: .string)
    expect(await watcher.landed(since: at3, wait: 0.05) == .clip(id), "its clip all the same")
    // pasted with a change (a cleaned link, a picture's text): not in the history yet
    pb.clearContents()
    pb.setString("https://a.com/clean", forType: .string)
    Paster.remember(pb, id: nil)
    let at4 = press()
    pb.clearContents()
    pb.setString("https://a.com/clean", forType: .string)
    guard case .clip(let link) = await watcher.landed(since: at4, wait: 0.05) else {
      preconditionFailure("a held copy of what Kopumi pasted is kept")
    }
    expect(try store.clip(id: link)?.text == "https://a.com/clean", "the pasted link")
    try await checkPictureOffer(watcher, pb)
    try await checkCopyPanel(store, id: id, pb: pb)
  }
  try checkCopyUnderPins()
  try checkDeviceNames()  // CycleChecks.swift
  try await checkLateUpdates()
  try await checkDetectedCLI()  // T29 (CloudChecks.swift)
  checkWarnContrast()  // T20 (TerminalChecks.swift)
  try await checkFixInPlace()  // T48 (FixChecks.swift)
  print("copy actions passed")
}

/// A held ⌘C with 50+ pins, which fill the panel's list: its actions open all the same.
@MainActor
private func checkCopyUnderPins() throws {
  try withTempStore { s in
    for i in 0..<55 {
      let id = try s.upsert(textClip("pin \(i)"), now: Int64(i))
      try s.setPinned(id: id, true, now: Int64(i))
    }
    let copy = try s.upsert(textClip("just copied"), now: 100)
    let model = PanelModel(store: s, embedder: Embedder())
    model.reset()
    expect(!model.clips.contains { $0.id == copy }, "the list holds pins only")
    model.openActions(copy, edit: nil)
    expect(model.selected?.id == copy && model.focus == .actions, "its actions open")
  }
}

/// ⌘⇧T belongs to the app again once something else is copied.
@MainActor
private func checkPictureOffer(_ watcher: Watcher, _ pb: NSPasteboard) async throws {
  func offered() -> Bool { KeyTap.copyTextUntil.load(ordering: .relaxed) > 0 }
  let png = encoded(testImage(8, 8), .png)
  pb.clearContents()
  pb.setData(png, forType: .png)
  let count = pb.changeCount
  PictureText.offer(png, changeCount: count - 1, on: pb)
  expect(!offered(), "a picture that's gone")
  PictureText.offer(png, changeCount: count, on: pb)
  expect(offered(), "a screenshot")
  pb.clearContents()
  pb.setString("newer", forType: .string)
  PictureText.accept()  // before the Watcher sees it
  try await Task.sleep(for: .milliseconds(50))
  expect(pb.string(forType: .string) == "newer", "a newer copy is never replaced")
  watcher.tick()
  await watcher.settled()
  expect(!offered(), "withdrawn")
  expect(PictureText.isScreenshot([.png, .tiff]), "picture types only")
  expect(!PictureText.isScreenshot([.png, .html]), "a browser's Copy Image isn't one")
}

@MainActor
private func checkCopyPanel(_ store: Store, id: String, pb: NSPasteboard) async throws {
  let model = PanelModel(store: store, embedder: Embedder())
  model.postPaste = false
  let center = UndoCenter()
  center.schedule = { _, _ in }
  center.hud = { _, _, _ in }
  model.undoCenter = center
  var isOpen = true
  model.isOpen = { isOpen }
  model.close = { isOpen = false }
  func reopen(_ clip: String, _ edit: EditTarget? = nil) {
    isOpen = true
    model.reset()
    model.openActions(clip, edit: edit)
  }
  func settle(_ what: String, _ done: () -> Bool) async throws {
    for _ in 0..<3000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    expect(done(), what)
  }
  // stand-ins: made, compared, never asked anything
  @Sendable nonisolated func target(_ window: pid_t, _ range: [Int] = [0, 12]) -> EditTarget {
    let e = AXUIElementCreateApplication(window)
    return EditTarget(pid: 1, window: e, element: e, selection: range)
  }
  reopen(id, target(1))
  expect(model.selected?.id == id && model.focus == .actions, "Actions mode on the copy")
  let upper = model.actions.firstIndex { $0.id == "case.upper" }!
  let row: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
  expect(model.actionKey(row[upper], []) && model.result == "FIX TEH TEXT", "a digit runs it")
  expect(model.replaces, "↩ replaces")
  // another selection, field or window by now: nothing is pasted, the result stays
  for moved in [target(2), target(1, [3, 2]), nil] {
    model.runAction(upper)
    let before = pb.changeCount
    model.readEdit = { _ in moved }
    model.acceptResult(forcePlain: false)
    try await settle("says it moved") { model.justCopied.moved }
    expect(isOpen && model.result != nil && pb.changeCount == before, "pasted nothing")
  }
  model.enter(forcePlain: false)
  expect(!isOpen && pb.string(forType: .string) == "FIX TEH TEXT", "then ↩ copies it")
  reopen(id, target(1))
  model.runAction(upper + 2)
  model.readEdit = { _ in target(1) }
  model.enter(forcePlain: false)
  try await settle("replaced") { !isOpen }
  expect(pb.string(forType: .string) == "Fix Teh Text" && center.pending == nil, "the result")
  reopen(id)
  expect(!model.back(), "Esc closes")
  model.toggleActions()
  expect(model.focus == .clips && !model.actionKey(18, []), "on the clips a digit is typed")

  try await checkCopySpecials(store, model, pb: pb, reopen: { reopen($0) }, isOpen: { isOpen })
}

@MainActor
private func checkCopySpecials(
  _ store: Store, _ model: PanelModel, pb: NSPasteboard, reopen: (String) -> Void,
  isOpen: () -> Bool
) async throws {
  func run(_ action: String) { model.runAction(model.actions.firstIndex { $0.id == action }!) }
  var opened: [String] = []
  PanelModel.openURL = { opened.append($0.absoluteString) }
  reopen(try store.upsert(NewClip(kind: .url, text: "https://a.com/x", contentHash: "u")))
  run("url.qr")
  expect(model.note?.image != nil && isOpen() && model.back() && model.note == nil, "QR, then Esc")
  run("url.markdown")
  expect(model.result == "[a.com/x](https://a.com/x)", model.result ?? "nil")
  run("url.open")
  expect(opened == ["https://a.com/x"] && !isOpen(), "opened")
  // a secret pasted once leaves the history and the clipboard
  let clear = PanelModel.clearDelay
  PanelModel.clearDelay = 0
  defer { PanelModel.clearDelay = clear }
  let secret = try store.upsert(textClip("sk-once", secret: true))
  reopen(secret)
  expect(model.actions.count == 2, "only two actions")
  let secure = PanelModel.secureInput
  defer { PanelModel.secureInput = secure }
  PanelModel.secureInput = { true }
  run("secret.once")
  expect(isOpen() && model.error != nil, "Secure Input may eat the ⌘V: nothing is deleted")
  expect(try store.clip(id: secret) != nil, "still there")
  PanelModel.secureInput = { false }
  run("secret.once")
  expect(!isOpen() && pb.string(forType: .string) == "sk-once", "pasted")
  expect(Store.hidden.withLock { $0.ids.contains(secret) }, "gone from the history")
  model.undoCenter.commitPending()
  for _ in 0..<3000 where pb.string(forType: .string) != nil {
    try await Task.sleep(for: .milliseconds(10))
  }
  expect(pb.string(forType: .string) == nil, "and from the clipboard")
  expect(try store.clip(id: secret) == nil, "deleted")
  let other = try store.upsert(textClip("sk-forget", secret: true))
  reopen(other)
  run("secret.forget")
  expect(!isOpen() && Store.hidden.withLock { $0.ids.contains(other) }, "forgotten")
  model.undoCenter.commitPending()
  try await checkPictureActions(store, model, pb: pb, reopen: reopen)
  // a picture goes into a terminal as its text, ⌥↩ as itself
  let pic = try store.upsert(
    NewClip(
      kind: .image, text: nil, sourceApp: nil, contentHash: "image:2",
      blobs: [("public.png", encoded(testImage(8, 8), .png))]))
  try store.saveEnrichment(
    id: pic, title: nil, ocr: QR.join(text: "ls -la", payloads: ["x"]), embedding: nil)
  reopen(pic)
  let clip = model.selected!
  expect(model.textOfPicture(clip) == nil, "a picture elsewhere")
  model.trust.snapshotTarget = "com.apple.Terminal"
  expect(model.textOfPicture(clip)?.text == "ls -la", "its text in a terminal")
  expect(model.pastePlans?.plain?.label == "picture", "and the hint says so")
  model.trust.snapshotTarget = nil
}

/// "Copy text" and "Copy QR content", from what the enricher stored.
@MainActor
private func checkPictureActions(
  _ store: Store, _ model: PanelModel, pb: NSPasteboard, reopen: (String) -> Void
) async throws {
  let pic = try store.upsert(
    NewClip(
      kind: .image, text: nil, sourceApp: nil, contentHash: "image:both",
      blobs: [("public.png", encoded(testImage(8, 8), .png))]))
  try store.saveEnrichment(
    id: pic, title: nil, ocr: QR.join(text: "two words", payloads: ["https://q.r"]), embedding: nil)
  for (action, want) in [("image.text", "two words"), ("image.qr", "https://q.r")] {
    reopen(pic)
    model.runAction(model.actions.firstIndex { $0.id == action }!)
    for _ in 0..<3000 where pb.string(forType: .string) != want {
      try await Task.sleep(for: .milliseconds(10))
    }
    expect(pb.string(forType: .string) == want, action)
  }
}

/// `--check-ai`: Vision reads a code made by Core Image.
@MainActor
func checkQRDecode() async {
  let text = "https://example.com/menu?table=42"
  guard let code = QR.image(text) else { preconditionFailure("no QR code") }
  let got = await QR.payloads(encoded(code, .png))
  print("QR:", got)
  precondition(got == [text], "QR round trip")
  let none = await QR.payloads(encoded(testImage(200, 200), .png))
  precondition(none.isEmpty, "no code, no payload")
  // stored before T34: text only, so the picture is read for its codes
  let old = await PictureText.read("old text", codes: true) { encoded(code, .png) }
  precondition(old.text == "old text" && old.payloads == [text], "codes of an older picture")
  await checkQREnrich(encoded(code, .png), says: text)
}

/// The enricher stores the codes, and its re-scan keeps the text a picture already has.
@MainActor
private func checkQREnrich(_ png: Data, says: String) async {
  do {
    try await withTempStores { store, capturer in
      let id = try store.upsert(
        NewClip(
          kind: .image, text: nil, sourceApp: nil, contentHash: "image:q",
          blobs: [("public.png", png)]))
      try store.saveEnrichment(id: id, title: nil, ocr: "old words", embedding: nil)
      let enricher = Enricher(capturer: capturer, embedder: Embedder())
      enricher.kick()
      for _ in 0..<1000 where try store.clip(id: id)?.hasQR != true {
        try await Task.sleep(for: .milliseconds(10))
      }
      let ocr = try store.ocr(id: id).map(QR.split)
      precondition(ocr?.text == "old words" && ocr?.payloads == [says], "re-scan: \(ocr as Any)")
      print("QR re-scan passed")
    }
  } catch { preconditionFailure("\(error)") }
}

@MainActor
func snapshotCopyActions(to dir: String) throws {
  try snapshotFix(to: dir)  // T48
  try withTempStore { s in
    let secret = try s.upsert(
      textClip("sk-live-0123456789abcdef", secret: true), now: nowMs() - 9000)
    let pic = try s.upsert(
      NewClip(
        kind: .image, text: nil, sourceApp: nil, contentHash: "image:3",
        blobs: [("public.png", encoded(QR.image("https://example.com/menu")!, .png))]),
      now: nowMs() - 6000)
    try s.saveEnrichment(
      id: pic, title: "Image — QR code",
      ocr: QR.join(text: nil, payloads: ["https://example.com/menu"]), embedding: nil)
    let link = try s.upsert(
      NewClip(kind: .url, text: "https://example.com/docs/start?id=3", contentHash: "l"),
      now: nowMs() - 3000)
    let text = try s.upsert(textClip("i think we shoud move the launch to friday"), now: nowMs())
    let model = PanelModel(store: s, embedder: Embedder())
    @MainActor func shoot(
      _ id: String, _ name: String, _ look: NSAppearance.Name = .aqua, _ run: String? = nil
    )
      throws
    {
      model.reset()
      model.openActions(id, edit: nil)
      settleThumbs(model)
      if let run { model.runAction(model.actions.firstIndex { $0.id == run }!) }
      try render(panel(model), "\(dir)/panel-copied-\(name).png", look)
    }
    try shoot(text, "text-light")
    try shoot(text, "text-dark", .darkAqua)
    try shoot(secret, "secret-light")
    try shoot(pic, "picture-dark", .darkAqua)
    try shoot(link, "link-qr-light", .aqua, "url.qr")
    try withPhone {  // T41
      try shoot(link, "link-iphone-light")
      model.reset()
      try render(panel(model), "\(dir)/panel-iphone-hint-dark.png", .darkAqua)
    }
    let e = AXUIElementCreateApplication(1)
    model.reset()
    model.openActions(text, edit: EditTarget(pid: 1, window: e, element: e, selection: [0, 5]))
    model.justCopied.fix = true  // T48: "Fix in place"
    try render(panel(model), "\(dir)/panel-copied-fix-light.png", .aqua)
    model.runAction(model.actions.firstIndex { $0.id == "case.title" }!)
    try render(panel(model), "\(dir)/panel-copied-replace-light.png", .aqua)
    model.justCopied.moved = true
    try render(panel(model), "\(dir)/panel-copied-moved-light.png", .aqua)
  }
}
