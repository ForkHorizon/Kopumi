// A3 self-checks: editing a clip (the store, the panel's ⌘E, the editor's own typing). Over sync it's a
// scenario in protocol/vectors/sync-scenarios.json ("an edit is a new clip …").
import AppKit
import KopumiCore

private let apiKey = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz"

@MainActor
func checkEdit() throws {
  try checkEditKeepsPinAndName()
  try checkEditTemplate()
  try checkEditIntoOtherClip()
  try checkEditIntoSecret()
  try checkEditOfNothing()
  try checkEditOfSpaceAroundCode()
  try checkEditIsNoCopy()
  try checkEditInPanel()
  try checkEditRefused()
  try checkEditUndo()
  expect(Store.hidden.withLock { $0.ids.isEmpty }, "no check leaves a clip hidden")
}

private var passwordWarning: String {
  "This looks like a password: it will be hidden and deleted after "
    + "\(Store.sensitiveTTL / 60_000) minutes."
}

/// Like `textClip`, under the hash a real copy gets: an edit must find it.
private func copied(_ t: String, secret: Bool = false) -> NewClip {
  var c = textClip(t, secret: secret)
  c.contentHash = contentHash(prefix: "text", data: Data(t.utf8))
  return c
}

extension Store {
  fileprivate func live() throws -> [Clip] { try recent(limit: 50) }
}

/// Criteria 1, 3 and 11.
@MainActor
private func checkEditKeepsPinAndName() throws {
  try withTempStore { s in
    let id = try s.upsert(copied("1 Main Stret"), now: 1)
    try s.setName(id: id, "addr", now: 2)
    try s.run("UPDATE clips SET sourceApp='com.apple.Notes', title='made up' WHERE id=?", [id])
    let old = try s.clip(id: id)!
    let new = try s.edit(old, text: "https://example.com/main-street", now: 3)!
    // the crash: nothing after the first step
    expect(try new != id && s.live().map(\.id) == [new, id], "both are there, never neither")
    expect(try s.clip(id: id)!.name == "addr" && s.clip(id: id)!.pinned, "the old one untouched")
    try s.delete(id: id, now: 4)
    let c = try s.clip(id: new)!
    expect(try s.live().count == 1 && c.pinned && c.name == "addr", "keeps its pin and name")
    expect(c.text == "https://example.com/main-street" && c.kind == .url, "its kind decided again")
    expect(c.sourceApp == "com.apple.Notes" && c.title == nil, "the app, not the made-up title")
    expect(try s.blobs(id: new).isEmpty, "no rich text of the old one")
    let r = try s.record(id: new)!
    expect(r.pinned && r.name == "addr" && r.lastUsedAt > old.lastUsedAt, "just used")
    expect(Set(try s.pendingSync(limit: 9).map(\.id)) == [id, new], "both go out")
  }
  try withTempStore { s in
    let id = try s.upsert(copied("plain"), now: 1)
    let new = try s.edit(s.clip(id: id)!, text: " plain \n", now: 2)!
    let c = try s.clip(id: new)!
    expect(!c.pinned && c.name == nil && !c.template, "nothing it didn't have")
    expect(c.text == " plain \n", "stored as typed")
    try s.setPinned(id: new, true, now: 3)
    let pinned = try s.clip(id: s.edit(s.clip(id: new)!, text: "pinned", now: 4)!)!
    expect(pinned.pinned && pinned.name == nil, "a pin without a name")
  }
}

/// Criterion 2.
@MainActor
private func checkEditTemplate() throws {
  try withTempStore { s in
    let id = try s.upsert(copied("Hi {input:Name}"), now: 1)
    try s.setTemplate(id: id, true, now: 2)
    try s.saveTemplateValue(id, "Name", "Ann")
    let new = try s.edit(s.clip(id: id)!, text: "Hello {input:Name}", now: 3)!
    expect(try s.kv(templateKey(id, "Name")) == "Ann", "the old one keeps it too, for an undo")
    try s.delete(id: id, now: 4)
    let c = try s.clip(id: new)!
    expect(c.template && c.pinned && c.name == nil, "still a template")
    expect(try s.kv(templateKey(new, "Name")) == "Ann", "its fields remember")
  }
}

/// Criterion 4.
@MainActor
private func checkEditIntoOtherClip() throws {
  try withTempStore { s in
    let other = try s.upsert(copied("1 Main Street"), now: 1)
    let id = try s.upsert(copied("1 Main Stret"), now: 2)
    try s.setName(id: id, "addr", now: 3)
    expect(try s.edit(s.clip(id: id)!, text: "1 Main Street", now: 4) == other, "that clip")
    try s.delete(id: id, now: 5)
    let left = try s.live()
    expect(left.map(\.id) == [other] && left[0].pinned && left[0].name == "addr", "takes them")
    // one that is a secret, though its text doesn't look like one
    let secret = try s.upsert(copied("hunter2", secret: true), now: nowMs())
    expect(try s.edit(left[0], text: "hunter2") == secret, "a secret with that text")
    let r = try s.record(id: secret)!
    expect(r.name == nil && !r.pinned, "gets neither a name nor a pin")
    expect(try s.clip(id: secret)!.sensitive, "and stays one")
  }
}

/// Criterion 5.
@MainActor
private func checkEditIntoSecret() throws {
  try withTempStore { s in
    let id = try s.upsert(copied("my key"), now: nowMs())
    try s.setName(id: id, "key")
    let c = try s.clip(id: id)!
    let key = try s.clip(id: s.edit(c, text: apiKey)!)!
    expect(key.sensitive && key.expiresAt != nil, "a secret, and it expires")
    expect(key.name == nil && !key.pinned, "no name, no pin")
    expect(try !s.pendingSync(limit: 9).contains { $0.id == key.id }, "never sent")
    // a message with a code in it isn't cut down to the code
    let message = "Your verification code is 482913. Ring twice."
    expect(capturedText(message).text == "482913", "a copy is")
    let whole = try s.clip(id: s.edit(c, text: message)!)!
    expect(
      whole.text == message && whole.sensitive && whole.expiresAt != nil, "all of it, a secret")
    let code = try s.clip(id: s.edit(c, text: "482913\n")!)!
    expect(code.kind == .otp && code.text == "482913", "nothing but a code is a code")
    // "Not a secret" holds for an edit as for a copy
    try s.setSecret(id: key.id, false)
    let allowed = try s.clip(id: s.edit(c, text: apiKey)!)!
    expect(allowed.id == key.id && !allowed.sensitive && allowed.name == "key", "allowed by hand")
  }
}

/// Criterion 7, in the store; and what can't be edited.
@MainActor
private func checkEditOfNothing() throws {
  try withTempStore { s in
    let id = try s.upsert(copied("text"), now: 1)
    try s.run("UPDATE clips SET dirty=0")
    let c = try s.clip(id: id)!
    for t in ["text", "", " \n\t"] {
      expect(try s.edit(c, text: t) == nil, "\(t.debugDescription)")
    }
    for (kind, secret) in [(ClipKind.image, false), (.files, false), (.otp, true), (.text, true)] {
      let x = Clip(id: id, kind: kind, text: "text", sensitive: secret)
      expect(try !x.isEditable && s.edit(x, text: "other") == nil, "not \(kind.rawValue)")
    }
    expect(try s.live().map(\.text) == ["text"] && s.pendingSync(limit: 9).isEmpty, "unchanged")
  }
}

/// A code is stored without the space around it: the edited clip itself, which must not be deleted.
@MainActor
private func checkEditOfSpaceAroundCode() throws {
  try withTempStore { s in
    let id = try s.upsert(copied("482913"), now: 1)
    try s.setName(id: id, "door", now: 2)
    let (panel, m) = editPanel(s)
    for text in ["482913\n", " 482913 "] {
      expect(m.startEdit(), "opens")
      m.pin.edit?.text = text
      expect(panel.handleKey(36, .command, "\r") && m.pin.edit == nil, "⌘↩")
      expect(m.undoCenter.pending == nil, "nothing to undo")
      expect(Store.hidden.withLock { $0.ids.isEmpty } && m.clips.map(\.id) == [id], "not hidden")
      m.undoCenter.commitPending()
      let c = try s.clip(id: id)
      expect(c?.text == "482913" && c?.pinned == true && c?.name == "door", "still there, whole")
      expect(try s.edit(c!, text: text) == nil, "the store says so too")
    }
  }
}

/// An edited clip is used, not copied: `{clipboard}` and Forget Last Copy still mean the real copy.
@MainActor
private func checkEditIsNoCopy() throws {
  try withTempStore { s in
    let twin = try s.upsert(copied("twin"), now: 10)
    let old = try s.upsert(copied("old"), now: 20)
    let last = try s.upsert(copied("last copy"), now: 30)
    for (text, at) in [("edited", Int64(20)), ("twin", 10)] {
      let new = try s.edit(s.clip(id: old)!, text: text, now: 40)!
      expect(try s.clip(id: new)!.copiedAt == at, "\(text): copied when it was")
      expect(try s.live()[0].id == new, "but just used")
      expect(try s.lastCopied()?.id == last && s.idsSince(30) == [last], "not the last copy")
      expect(try templateClipboard(s.live()) == "last copy", "nor {clipboard}")
      expect((new == twin) == (text == "twin"), "\(text)")
    }
    _ = try s.upsert(copied("edited"), now: 50)
    expect(try s.lastCopied()?.text == "edited", "a real copy of it is one")
  }
}

/// A panel on `s` whose undo window ends only by hand.
@MainActor
private func editPanel(_ s: Store) -> (PanelController, PanelModel) {
  let panel = PanelController(store: s, embedder: Embedder())
  let undo = UndoCenter()
  undo.schedule = { _, _ in }
  undo.hud = { _, _, _ in }
  panel.model.undoCenter = undo
  panel.model.postPaste = false
  panel.model.reset()
  return (panel, panel.model)
}

/// Criteria 1, 7 and 10, through the panel's own key handling.
@MainActor
private func checkEditInPanel() throws {
  try withTempStore { s in
    let a = try s.upsert(copied("first"), now: 1)
    _ = try s.upsert(copied("second"), now: 2)
    try s.setName(id: a, "one", now: 3)
    let (panel, m) = editPanel(s)
    var closed = false
    m.close = { closed = true }
    @MainActor func edit() {
      m.selection = m.clips.firstIndex { $0.name == "one" }!
      expect(panel.handleKey(KeyLayout.eKey, .command, "e"), "⌘E")
    }
    edit()
    expect(m.pin.edit?.text == "first" && m.field == .edit && m.typesText, "the whole text")
    let typed: [(UInt16, NSEvent.ModifierFlags, String)] = [
      (36, [], "\r"), (76, [], "\r"), (36, .shift, "\r"), (48, [], "\t"), (125, [], ""),
      (126, .shift, ""), (51, .command, ""), (51, [], ""), (18, .command, "1"), (18, [], "1"),
      (KeyLayout.zKey, .command, "z"), (KeyLayout.pKey, .command, "p"),
      (KeyLayout.uKey, .command, "u"),
    ]
    for (code, flags, chars) in typed {
      expect(!panel.handleKey(code, flags, chars), "\(code) \(flags.rawValue) is the editor's")
    }
    expect(m.pin.edit?.text == "first" && !closed, "↩ pastes nothing")
    expect(try s.live().count == 2 && s.clip(id: a)?.sensitive == false, "and nothing happened")
    m.pin.edit?.text = "changed"
    expect(panel.handleKey(53, [], "") && m.pin.edit == nil && m.field == .search, "esc")
    expect(try !closed && s.live().map(\.text) == ["first", "second"], "changes nothing")
    edit()
    expect(panel.handleKey(36, .command, "\r") && m.pin.edit == nil, "⌘↩ on the same text")
    expect(try s.live().map(\.id).contains(a) && m.undoCenter.pending == nil, "nothing to save")
    try checkEmptyEdit(s, panel, edit)
    edit()
    m.pin.edit?.text = "first\nline two"
    expect(panel.handleKey(36, .command, "\r") && !closed, "⌘↩")
    let c = m.selected!
    expect(m.pin.edit == nil && m.field == .search, "the editor is gone")
    expect(c.text == "first\nline two" && c.pinned && c.name == "one" && c.id != a, "saved")
    expect(m.clips.map(\.text) == ["first\nline two", "second"], "in the old one's place")
    expect(try s.record(id: a)?.deleted == false, "which waits for the undo window")
    m.undoCenter.commitPending()
    expect(try s.record(id: a)?.deleted == true && s.live().count == 2, "and is then deleted")
  }
}

/// ⌘↩ on an emptied text: the editor says what to do, and ⌘⌫ does it.
@MainActor
private func checkEmptyEdit(_ s: Store, _ panel: PanelController, _ edit: () -> Void) throws {
  let m = panel.model
  let before = try s.live().map(\.id)
  edit()
  let id = m.pin.edit!.clip.id
  m.pin.edit?.text = " \n"
  expect(!panel.handleKey(51, .command, ""), "⌘⌫ is typed")
  expect(panel.handleKey(76, .command, "\r"), "⌘↩")
  expect(m.pin.edit?.note == PinState.Edit.nothing, "stays open and says so")
  expect(try s.live().map(\.id) == before && m.undoCenter.pending == nil, "the store is unchanged")
  expect(panel.handleKey(51, .command, "") && m.pin.edit == nil, "⌘⌫ now")
  expect(!m.clips.contains { $0.id == id }, "deletes the clip")
  expect(panel.handleKey(KeyLayout.zKey, .command, "z") && m.clips.map(\.id) == before, "⌘Z")
}

/// Criterion 6.
@MainActor
private func checkEditRefused() throws {
  try withTempStore { s in
    let secret = try s.upsert(copied("hunter2", secret: true), now: nowMs())
    let others = [
      NewClip(kind: .image, text: nil, contentHash: "image:1"),
      NewClip(kind: .files, text: "/tmp/a.txt", contentHash: "files:1"), capturedText("482913"),
    ]
    let rest = try others.map { try s.upsert($0, now: nowMs()) }
    let text = try s.upsert(copied("text"), now: nowMs())
    let (panel, m) = editPanel(s)
    @MainActor func press(_ id: String) {
      m.selection = m.clips.firstIndex { $0.id == id }!
      _ = panel.handleKey(KeyLayout.eKey, .command, "e")
    }
    press(secret)
    expect(
      m.pin.edit == nil
        && m.error == "A secret can't be edited: it is hidden and deletes itself.", "a secret")
    for id in rest {
      press(id)
      expect(m.pin.edit == nil && m.error != nil && m.editHint.isEmpty, "not \(m.selected!.kind)")
    }
    press(text)
    expect(m.pin.edit != nil && m.error == nil && m.editHint.count == 1, "a text can")
    // said before it's saved
    m.pin.edit?.text = "482 913"
    m.saveEdit()
    expect(m.pin.edit?.warning?.hasPrefix("This looks like a one-time code") == true, "a code")
    m.pin.edit?.text = apiKey
    m.saveEdit()
    expect(m.pin.edit?.warning == passwordWarning, m.pin.edit?.warning ?? "nil")
    expect(try s.live().contains { $0.id == text && !$0.sensitive }, "nothing is stored yet")
    m.saveEdit()
    expect(m.selected?.sensitive == true && m.selected?.text == apiKey, "stored as a secret")
    m.selection = m.clips.count - 1
    m.focus = .actions
    expect(!m.startEdit() && m.pin.edit == nil, "not from the actions")
    m.undoCenter.commitPending()
  }
}

/// Criterion 8.
@MainActor
private func checkEditUndo() throws {
  try withTempStore { s in
    let id = try s.upsert(copied("old"), now: 1)
    try s.setName(id: id, "one", now: 2)
    let (panel, m) = editPanel(s)
    @MainActor func save(_ text: String) {
      expect(m.startEdit(), "opens")
      m.pin.edit?.text = text
      expect(panel.handleKey(36, .command, "\r"), "⌘↩")
    }
    save("new")
    expect(m.clips.map(\.text) == ["new"], "edited")
    expect(panel.handleKey(KeyLayout.zKey, .command, "z"), "⌘Z")
    let old = m.clips.first { $0.id == id }
    expect(old?.text == "old" && old?.pinned == true && old?.name == "one", "the old one is back")
    expect(m.clips.count == 2, "the new one stays")
    // edited back to what it was inside the window: the old clip itself, and the other one goes
    try s.delete(id: id)
    m.refresh()
    save("newer")
    save("new")
    expect(m.clips.map(\.text) == ["new"] && m.clips[0].name == "one", "and back")
    m.undoCenter.commitPending()
    expect(try s.live().map(\.text) == ["new"], "one clip is left")
  }
}

/// The editor itself: it has the keyboard, holds the whole text, and changes nothing by itself.
@MainActor
func checkEditor() async throws {
  let path = checkTemp + "kopumi-editor-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let s = try Store(path: path, deviceId: "check")
  let text = "let a = \"b\" -- c\n\tend\r\n"
  _ = try s.upsert(NewClip(kind: .code, text: text, contentHash: "text:code"), now: 1)
  let (panel, m) = editPanel(s)
  m.query = "let"
  func wait(_ what: String, _ done: () -> Bool) async throws {
    for _ in 0..<3000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    expect(done(), what)
  }
  expect(m.startEdit(), "⌘E")
  try await wait("the keyboard is in the editor") { panel.focusedEditor?.isFieldEditor == false }
  let editor = panel.focusedEditor!
  expect(editor.string == text && m.pin.edit?.text == text, "all of it: \(editor.string)")
  editor.selectedRange = NSRange(location: 0, length: 0)
  editor.insertNewline(nil)
  try await wait("↩ adds a line") { m.pin.edit?.text == "\n" + text }
  let pb = NSPasteboard(name: .init("kopumi-editor-\(UUID())"))
  let old = Paster.pasteboard
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = old
    pb.releaseGlobally()
  }
  pb.clearContents()
  pb.setString("pasted", forType: .string)
  m.step(0)  // ⌘V
  try await wait("⌘V pastes into it") { m.pin.edit?.text == "\npasted" + text }
  expect(!m.armed, "and isn't a step through the history")
  expect(
    !editor.isAutomaticQuoteSubstitutionEnabled && !editor.isAutomaticDashSubstitutionEnabled
      && !editor.isAutomaticTextReplacementEnabled && !editor.isAutomaticSpellingCorrectionEnabled,
    "typed text stays as typed")
  m.pin.edit?.text = apiKey
  try await wait("the warning shows by itself") { m.pin.edit?.warning == passwordWarning }
  m.pin.edit?.text = text + "."
  try await wait("and goes again") { m.pin.edit?.warning == nil }
  editor.setMarkedText(
    "か", selectedRange: NSRange(location: 1, length: 0),
    replacementRange: NSRange(location: NSNotFound, length: 0))
  expect(!panel.handleKey(53, [], "") && m.pin.edit != nil, "Esc is the input method's")
  editor.unmarkText()
  expect(panel.handleKey(53, [], "") && m.pin.edit == nil, "then it cancels")
  try await wait("the keyboard is back in the search") { panel.focusedText == "let" }
  expect(try s.recent(limit: 9).map(\.text) == [text], "nothing was saved")
}

/// `--snapshot`: the editor, and a text that would become a secret.
@MainActor
func snapshotEdit(_ shoot: (PanelModel, String, NSAppearance.Name) throws -> Void) throws {
  try withTempStore { s in
    _ = try s.upsert(copied("bob@example.com"), now: nowMs() - 50_000)
    let text = "Hi Ann,\n\nthe office is at 1 Main Stret, Springfield.\n\nBest regards\nBob"
    let id = try s.upsert(copied(text), now: nowMs())
    try s.setName(id: id, "address")
    let m = PanelModel(store: s, embedder: Embedder())
    m.reset()
    try shoot(m, "edit-before-light", .aqua)
    _ = m.startEdit()
    m.pin.edit?.text = text.replacingOccurrences(of: "Stret", with: "Street")
    try shoot(m, "edit-light", .aqua)
    try shoot(m, "edit-dark", .darkAqua)
    m.pin.edit?.text = apiKey
    m.saveEdit()
    try shoot(m, "edit-secret-light", .aqua)
    try shoot(m, "edit-secret-dark", .darkAqua)
  }
}
