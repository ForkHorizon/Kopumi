// T47 self-checks: templates (the shared vectors, ⌘I, the form, what lands on the pasteboard).
import AppKit
import KopumiCore

@MainActor
func checkTemplates() throws {
  try checkTemplateVectors()
  checkMakeField()
  checkTemplateCursor()
  try checkTemplateStore()
  try checkTemplatePaste()
  try checkTemplateIntoTerminal()
  try checkFieldFromPreview()
}

private func typed<T>(_ type: T.Type, _ v: Any?) -> T {
  guard let v = v as? T else {
    preconditionFailure("template.json: \(String(describing: v)) isn't a \(type)")
  }
  return v
}

/// protocol/vectors/template.json: the same tokens, fields and text as Kotlin.
private func checkTemplateVectors() throws {
  let file = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../protocol/vectors/template.json")
  let cases = typed(
    [[String: Any]].self, try JSONSerialization.jsonObject(with: Data(contentsOf: file)))
  expect(cases.count >= 35, "\(cases.count) cases")
  for c in cases {
    let name = typed(String.self, c["name"])
    let tokens = Template.parse(typed(String.self, c["text"]))
    let want = typed([[Any]].self, c["tokens"]).map { t -> Template.Token in
      switch typed(String.self, t[0]) {
      case "text": .text(typed(String.self, t[1]))
      case "input": .input(typed(String.self, t[1]), default: t[2] as? String)
      case "date": .date(format: t[1] as? String, days: typed(Int.self, t[2]))
      case "time": .time
      case "clipboard": .clipboard
      default: .cursor
      }
    }
    expect(tokens == want, "template \"\(name)\": \(tokens)")
    let clipboard = c["clipboard"] as? String
    let fields = Template.fields(tokens, clipboard: clipboard).map { [$0.name, $0.fallback] }
    expect(
      fields == typed([[Any]].self, c["fields"]).map { [$0[0] as? String, $0[1] as? String] },
      "fields of \"\(name)\"")
    let r = Template.render(
      tokens, inputs: typed([String: String].self, c["inputs"]),
      now: typed(NSNumber.self, c["now"]).int64Value,
      zone: TimeZone(identifier: typed(String.self, c["tz"]))!, clipboard: clipboard)
    // utf8: == takes other spellings of the same accents for equal
    expect(
      Array(r.text.utf8) == Array(typed(String.self, c["rendered"]).utf8), "\"\(name)\": \(r.text)")
    expect(r.cursor == c["cursor"] as? Int, "cursor of \"\(name)\"")
  }
}

private func checkMakeField() {
  func make(_ text: String, _ word: String, template: Bool = false) -> (String, String, String)? {
    let m = Template.makeField(
      in: text, range: text.range(of: word)!, isTemplate: template)
    return m.map { ($0.text, $0.name, $0.value) }
  }
  expect(make("Hi Ann, bye", " Ann")! == ("Hi {input:text1}, bye", "text1", "Ann"), "a word")
  expect(make("to ann@example.com.", "ann@example.com")!.1 == "email", "an email")
  expect(make("see https://example.com/a now", "https://example.com/a")!.1 == "url", "a link")
  expect(make("call +49 30 901820 now", "+49 30 901820")!.1 == "phone", "a phone number")
  let two = make("{input:text1} and Bob", "Bob", template: true)!
  expect(two.0 == "{input:text1} and {input:text2}", "the next name")
  // what was literal stays literal
  expect(make("{{a}} Ann", "Ann")!.0 == "{{{{a}}}} {input:text1}", "escaped: no template before")
  expect(make("{{a}} Ann", "Ann", template: true)!.0 == "{{a}} {input:text1}", "already one")
  for (text, word) in [
    ("x{Ann}", "Ann"), ("{{Ann}}", "Ann"), ("{{{Ann}}}", "Ann"), ("a}}b}}}", "b"),
  ] {
    let m = make(text, word)!
    let r = Template.render(
      Template.parse(m.0), inputs: [m.1: m.2], now: 0, clipboard: nil)
    expect(r.text == text, "\(text) reads the same: \(m.0) → \(r.text)")
  }
  expect(make("Hi {input:Name}!", "Name", template: true) == nil, "not inside a field")
  expect(make("Hi {input:Name}!", "Hi {input", template: true) == nil, "nor across one")
  expect(make("a\nb", "a\nb") == nil && make("a  b", "  ") == nil, "one line, something on it")
}

@MainActor
private func checkTemplateCursor() {
  func steps(_ t: String, _ at: Int?, _ app: String? = "com.apple.TextEdit") -> Int {
    cursorSteps(t, at, target: app, passthrough: { $0 == "vm" })
  }
  expect(steps("Dear ,", 5) == 1 && steps("ab", 2) == 0 && steps("ab", nil) == 0, "steps")
  expect(steps("xe\u{301}👨‍👩‍👧y", 1) == 3, "one ← per character, not per code point")
  expect(steps("a\nb", 0) == 0 && steps(String(repeating: "a", count: 300), 0) == 0, "one line")
  for app in ["com.apple.Terminal", "com.apple.dt.Xcode", "vm", nil] {
    expect(steps("ab", 0, app) == 0, "not in \(app ?? "an unknown app")")
  }
  let events = Paster.leftEvents(2)
  expect(
    events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [123, 123, 123, 123]
      && events.map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp], "← twice")
  expect(
    events.allSatisfy {
      $0.flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskShift])
        && $0.getIntegerValueField(.eventSourceUserData) == KeyTap.marker
    }, "no modifiers, tagged as ours")
}

@MainActor
private func checkTemplateStore() throws {
  try withTempStore { s in
    let id = try s.upsert(textClip("Hi Ann, from Bob"), now: 1)
    try s.setName(id: id, "hi", now: 2)
    try s.saveTemplateValue(id, "x", "kept")
    let new = try s.makeTemplate(
      from: s.clip(id: id)!, text: "Hi {input:text1}, from Bob", field: "text1", value: "Ann",
      now: 3)
    let c = try s.clip(id: new)!
    expect(new != id && c.template && c.pinned && c.name == "hi", "its own pinned template")
    expect(try s.record(id: id)!.deleted, "in place of the old one")
    expect(try s.kv(templateKey(new, "text1")) == "Ann", "the word is offered first")
    expect(try s.kv(templateKey(new, "x")) == "kept", "the other values came along")
    expect(try s.kv(templateKey(id, "x")) == nil, "and left the old one")
    try s.saveTemplateValue(new, "text1", "sk-ant-api03-abcdefghijklmnopqrstuvwxyz")
    expect(try s.kv(templateKey(new, "text1")) == nil, "a secret isn't remembered")
    // {clipboard}
    func clipboard() throws -> String? { templateClipboard(try s.recent(limit: 200)) }
    expect(try clipboard() == nil, "a template isn't one")
    let a = try s.upsert(textClip("older"), now: 10)
    _ = try s.upsert(textClip("newer"), now: 20)
    _ = try s.upsert(textClip("hunter2", secret: true), now: nowMs())
    try s.touch(id: a, now: 30)
    expect(try clipboard() == "newer", "the newest copy, never a secret")
  }
}

/// ↩ on a template and on a clip that only looks like one.
@MainActor
private func checkTemplatePaste() throws {
  let pb = NSPasteboard(name: .init("kopumi-template-\(UUID())"))
  let old = Paster.pasteboard
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = old
    pb.releaseGlobally()
  }
  try withTempStore { s in
    let literal = try s.upsert(textClip("f {input:Name} {date}"), now: 1)
    _ = try s.upsert(textClip("ann@example.com"), now: 2)
    _ = try s.upsert(textClip("bob@example.com"), now: 3)
    let id = try s.upsert(textClip("Hi {input:Name=you}, {input:email}{cursor}!"), now: 4)
    let quick = try s.upsert(textClip("> {clipboard}"), now: 5)
    try s.setTemplate(id: id, true, now: 6)
    try s.setTemplate(id: quick, true, now: 7)
    let count = try s.int("SELECT count(*) FROM clips")
    let panel = PanelController(store: s, embedder: Embedder())
    let m = panel.model
    (m.postPaste, m.close) = (false, {})
    m.reset()
    @MainActor func row(_ id: String) -> Int { m.clips.firstIndex { $0.id == id }! }

    m.paste(row(literal))
    expect(pb.string(forType: .string) == "f {input:Name} {date}", "not flagged: as it is")
    m.refresh()
    m.paste(row(quick))
    expect(pb.string(forType: .string) == "> bob@example.com", "nothing to ask: pasted at once")
    m.refresh()
    m.paste(row(id), quick: true)
    let form = m.pin.form
    expect(form?.entries.map(\.name) == ["Name", "email"], "the form")
    expect(form?.entries.map(\.value) == ["you", ""], "with the default")
    expect(form?.entries[1].suggestions == ["bob@example.com", "ann@example.com"], "suggestions")
    expect(m.selected?.id == id && m.field == .input(0) && m.typesText, "typing goes to it")
    expect(!panel.handleKey(18, [], "1") && !panel.handleKey(51, .command, ""), "keys are typed")
    m.pin.form?.entries[0].value = "{date} Ann"
    expect(panel.handleKey(48, [], "") && m.field == .input(1), "⇥")
    expect(panel.handleKey(125, [], "") && m.pin.form?.entries[1].value == "bob@example.com", "↓")
    expect(panel.handleKey(48, .shift, "") && m.field == .input(0), "⇧⇥")
    for k in [KeyLayout.pKey, KeyLayout.uKey] {
      expect(panel.handleKey(k, .command, "") && m.pin.form != nil, "⌘P and ⌘U keep the form")
    }
    expect(try s.record(id: id)?.template == true, "and the clip as it was")
    for (k, f) in [
      (125, .shift), (126, .shift), (KeyLayout.pKey, .control), (KeyLayout.tKey, .control),
      (KeyLayout.zKey, .command),
    ] as [(UInt16, NSEvent.ModifierFlags)] {
      expect(
        !panel.handleKey(k, f, "") && m.pin.form != nil && m.picked.isEmpty, "the field's keys")
    }
    m.enter(forcePlain: false)
    expect(pb.string(forType: .string) == "Hi {date} Ann, bob@example.com!", "filled in, once")
    expect(m.pin.form == nil, "done")
    expect(pb.types?.contains(.init("org.nspasteboard.TransientType")) == true, "transient")
    expect(Watcher.snapshot(pb, sourceApp: nil) == nil, "never captured")
    expect(try s.int("SELECT count(*) FROM clips") == count, "nothing stored")
    expect(try s.search("Ann, bob", limit: 9).isEmpty, "nor found")
    expect(try s.record(id: id)!.text == "Hi {input:Name=you}, {input:email}{cursor}!", "unchanged")
    m.refresh()
    m.paste(row(id))
    expect(m.pin.form?.entries.map(\.value) == ["{date} Ann", "bob@example.com"], "remembered")
    expect(panel.handleKey(53, [], "") && m.pin.form == nil, "esc")
    m.paste(row(id))
    m.selection = row(literal)
    expect(m.pin.form == nil, "another row ends it")
    m.picked = [literal, id]
    m.queueReturn(option: false, shift: false)
    expect(
      m.error != nil && m.picked.count == 2 && !PasteQueue.shared.running, "no form in a queue")
    m.picked = []
    try s.setTemplate(id: id, false)
    m.refresh()
    m.paste(row(id))
    expect(pb.string(forType: .string)?.hasPrefix("Hi {input:Name=you}") == true, "unflagged")
  }
}

/// A template pasted from the menu bar into a terminal: its safe text (P-13).
@MainActor
private func checkTemplateIntoTerminal() throws {
  let old = Paster.pasteboard
  let pb = NSPasteboard(name: .init("kopumi-template-terminal-\(UUID())"))
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = old
    pb.releaseGlobally()
  }
  try withTempStore { s in
    let id = try s.upsert(textClip("ls {date}\u{200B}\n"), now: 1)
    try s.setTemplate(id: id, true, now: 2)
    let panel = PanelController(store: s, embedder: Embedder())
    pasteTemplate(try s.clip(id: id)!, s, panel, target: "com.apple.Terminal", post: false)
    let typed = pb.string(forType: .string) ?? ""
    expect(
      typed.hasPrefix("ls 2") && !typed.contains("\u{200B}") && !typed.hasSuffix("\n"), "cleaned")
  }
}

/// ⌘I through the preview's own selection.
@MainActor
private func checkFieldFromPreview() throws {
  try withTempStore { s in
    let id = try s.upsert(textClip("Hi Ann"), now: 1)
    let panel = PanelController(store: s, embedder: Embedder())
    let m = panel.model
    m.reset()
    expect(panel.handleKey(KeyLayout.iKey, .command, "i") && m.error != nil, "nothing selected")
    m.trust.previewSelection = ("other", NSRange(location: 0, length: 2))
    expect(m.makeField() && m.error != nil, "another clip's selection")
    m.trust.previewSelection = (id, NSRange(location: 3, length: 3))
    expect(m.makeField() && m.error == nil, "⌘I")
    expect(m.selected?.text == "Hi {input:text1}" && m.selected?.template == true, "a template")
    m.paste()
    expect(m.pin.form?.entries.map(\.value) == ["Ann"], "the word is what it's filled with first")
  }
}

/// `--snapshot`: a named pin being renamed, a template, and its form.
@MainActor
func snapshotPins(_ shoot: (PanelModel, String, NSAppearance.Name) throws -> Void) throws {
  try withTempStore { s in
    _ = try s.upsert(textClip("ann@example.com"), now: nowMs() - 60_000)
    _ = try s.upsert(textClip("bob@example.com"), now: nowMs() - 50_000)
    let addr = try s.upsert(textClip("1 Main Street, Springfield"), now: nowMs() - 40_000)
    let id = try s.upsert(
      textClip(
        "Hi {input:Name=there},\n\nthanks for writing. I'll come back to you by {date+7d:EEEE, d MMMM}."
          + " Until then please use {input:email}.\n\n{cursor}\nBest regards"), now: nowMs())
    try s.setName(id: addr, "addr")
    try s.setName(id: id, "reply")
    try s.setTemplate(id: id, true)
    let m = PanelModel(store: s, embedder: Embedder())
    m.reset()
    m.selection = m.clips.firstIndex { $0.id == id }!
    try shoot(m, "template-light", .aqua)
    m.paste()
    m.pin.form?.entries[0].value = "Ann"
    m.pin.form?.at = 1
    m.nextSuggestion(1)
    try shoot(m, "template-form-light", .aqua)
    try shoot(m, "template-form-dark", .darkAqua)
    m.selection = m.clips.firstIndex { $0.id == addr }!
    _ = m.startRename()
    try shoot(m, "rename-light", .aqua)
    try snapshotEdit(shoot)  // A3
  }
}
