// T47: templates in the panel: the form their fields are typed into, the filled paste, and ⌘I.
import AppKit
import KopumiCore
import SwiftUI

/// A template being filled in.
struct TemplateForm {
  struct Entry {
    let name: String
    var value: String
    let suggestions: [String]
  }
  let clip: Clip
  let filler: TemplateFiller
  var entries: [Entry]
  var at = 0  // the field with the keyboard

  var inputs: [String: String] {
    Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.value) })
  }
}

/// A flagged clip's placeholders and what `{clipboard}` is right now.
struct TemplateFiller {
  let tokens: [Template.Token]
  let clipboard: String?
  let fields: [Template.Field]

  /// nil: not a template, so its text is used as it is, whatever braces it holds.
  init?(_ clip: Clip, recent: [Clip]) {
    guard clip.template, !clip.sensitive, let text = clip.text else { return nil }
    tokens = Template.parse(text)
    clipboard = templateClipboard(recent)
    fields = Template.fields(tokens, clipboard: clipboard)
  }

  func render(_ inputs: [String: String], now: Int64 = nowMs()) -> (text: String, cursor: Int?) {
    Template.render(tokens, inputs: inputs, now: now, clipboard: clipboard)
  }

  /// What is pasted: under the template's id, never stored. Typed-in secrets are pasted as secrets.
  static func filled(_ clip: Clip, _ text: String) -> Clip {
    clip.carrying(text, kind: .text, sensitive: isSensitive(text))
  }

  /// For pastes without a form (the menu bar, a queue): filled when there is nothing to ask.
  static func plain(_ clip: Clip, recent: [Clip]) -> Clip? {
    guard let f = TemplateFiller(clip, recent: recent), f.fields.isEmpty else { return nil }
    return filled(clip, f.render([:]).text)
  }
}

extension PanelModel {
  /// ↩ on a template: its form, or the paste when there's nothing to ask. false: not one.
  func pasteTemplate(_ i: Int, forcePlain: Bool, quick: Bool = false) -> Bool {
    // the newest copy is always among the last used
    let recent = clips[i].template ? (try? store.recent(limit: 200)) ?? [] : []
    guard let filler = TemplateFiller(clips[i], recent: recent) else { return false }
    let clip = clips[i]
    let comment = forcePlain && !quick && i == selection && risk != nil  // T20
    cancelDownload()
    guard !filler.fields.isEmpty else {
      pasteFilled(clip, filler, [:], forcePlain: forcePlain, comment: comment)
      return true
    }
    selection = i
    focus = .clips
    resetAction()
    let entries = filler.fields.map { f in
      let last = try? store.kv(templateKey(clip.id, f.name))
      return TemplateForm.Entry(
        name: f.name, value: last ?? f.fallback ?? "",
        suggestions: Self.suggestions(f.name, recent))
    }
    pin.form = TemplateForm(clip: clip, filler: filler, entries: entries)
    return true
  }

  /// From the menu bar: the panel is open, now this clip's form.
  func fillIn(_ id: String) {
    guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
    _ = pasteTemplate(i, forcePlain: false)
  }

  /// The last emails, links or phone numbers copied, for a field named after one.
  static func suggestions(_ field: String, _ recent: [Clip]) -> [String] {
    guard let kind = Template.kind(ofField: field) else { return [] }
    var out: [String] = []
    // ponytail: short texts among the last 40 used; finding parts in long ones takes too long here
    for c in recent.sorted(by: { $0.newAt > $1.newAt }).prefix(40)
    where !c.sensitive && !c.template && c.kind != .files && (c.text?.count ?? 999) < 500 {
      // the dot: a text that is nothing but one part has no parts
      for p in textParts("· " + c.text!, sourceApp: c.sourceApp)
      where p.kind == kind && !out.contains(p.value) {
        out.append(p.value)
        if out.count == 4 { return out }
      }
    }
    return out
  }

  /// ↩ in the form.
  func submitForm(forcePlain: Bool) {
    guard let form = pin.form else { return }
    for e in form.entries { try? store.saveTemplateValue(form.clip.id, e.name, e.value) }
    pasteFilled(
      form.clip, form.filler, form.inputs, forcePlain: forcePlain,
      comment: forcePlain && risk != nil)
  }

  private func pasteFilled(
    _ clip: Clip, _ filler: TemplateFiller, _ inputs: [String: String], forcePlain: Bool,
    comment: Bool
  ) {
    let (text, cursor) = filler.render(inputs)
    guard !text.isEmpty else {
      pin.form = nil
      error = "Nothing to paste: filled in, this template is empty."
      return
    }
    let app = target
    pin.form = nil
    close()
    used(clip)
    let removed = Paster.paste(
      TemplateFiller.filled(clip, comment ? commentedOut(text) : text), blobs: [],
      target: app?.bundleIdentifier, forcePlain: forcePlain, post: postPaste)
    learn(clip, skips: true)
    guard postPaste, removed == 0, !comment, let app else { return }
    let n = cursorSteps(text, cursor, target: app.bundleIdentifier)
    if n > 0 { Paster.stepLeft(n, in: app.processIdentifier) }
  }

  /// Keys that would close a template's form or the name field, and lose what's typed: false leaves them to
  /// the text field, true does nothing. nil: any other key.
  func keepsTyping(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool? {
    guard pin.form != nil || pin.rename != nil else { return nil }
    switch code {
    case 125 where !flags.isDisjoint(with: [.shift, .option]),
      126 where !flags.isDisjoint(with: [.shift, .option]):
      return false  // ⇧↑ selects text
    case KeyLayout.pKey where flags.contains(.control),
      KeyLayout.tKey where flags.contains(.control),
      KeyLayout.zKey where flags.contains(.command):
      return false
    case KeyLayout.pKey where flags.contains(.command),
      KeyLayout.uKey where flags.contains(.command):
      return true
    default: return nil
    }
  }

  /// ⇥ and ⇧⇥ between the fields.
  func nextField(_ delta: Int) {
    guard let f = pin.form else { return }
    pin.form?.at = (f.at + delta + f.entries.count) % f.entries.count
  }

  /// ↑↓ in a field go through its suggestions.
  func nextSuggestion(_ delta: Int) {
    guard let f = pin.form, case let e = f.entries[f.at], !e.suggestions.isEmpty else { return }
    let n = e.suggestions.count
    let i = e.suggestions.firstIndex(of: e.value).map { ($0 + delta + n) % n }
    pin.form?.entries[f.at].value = e.suggestions[i ?? (delta > 0 ? 0 : n - 1)]
  }

  /// ⌘I: the word selected in the preview becomes a field, and the clip a template. false: not now.
  func makeField() -> Bool {
    guard demo == nil, focus == .clips, !typesText, running == nil, result == nil, consent == nil,
      let c = selected, !c.sensitive, c.kind != .image, c.kind != .files, let text = c.text
    else { return false }
    disarm()
    resetAction()
    guard let s = trust.previewSelection, s.id == c.id, let range = Range(s.range, in: text) else {
      error = "Select a word in the preview first, then ⌘I makes it a field to fill in."
      return true
    }
    guard let made = Template.makeField(in: text, range: range, isTemplate: c.template) else {
      error = "Select a word on one line, and not part of a field that's already there."
      return true
    }
    do {
      let id = try store.makeTemplate(
        from: c, text: made.text, field: made.name, value: made.value)
      changeClip(id) {}
    } catch { self.error = "Couldn't save: \(error.localizedDescription)" }
    return true
  }
}

/// How often ← brings the cursor back to where `{cursor}` was: 0 unless it's sure to get there.
// ponytail: one line only, at most 200 steps, and not in terminals, editors or a VM: they may complete,
// indent or wrap what's pasted. Accessibility could set the cursor exactly if that isn't enough.
func cursorSteps(
  _ text: String, _ cursor: Int?, target: String?,
  passthrough: (String?) -> Bool = KeyTap.isPassthrough
) -> Int {
  guard let cursor, let target, !isCodeApp(target), !passthrough(target),
    !text.contains(where: \.isNewline)
  else { return 0 }
  let n = String(decoding: Array(text.utf16.dropFirst(cursor)), as: UTF16.self).count
  return n <= 200 ? n : 0
}

extension Paster {
  /// After `paste` posted its ⌘V (80 ms): ← `n` times, tagged, if the same app is still in front.
  static func stepLeft(_ n: Int, in pid: pid_t) {
    Task {
      try? await Task.sleep(for: .milliseconds(250))
      guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
      for e in leftEvents(n) { e.post(tap: .cgSessionEventTap) }
    }
  }

  static func leftEvents(_ n: Int) -> [CGEvent] {
    let source = KeyTap.pasteSource()
    return (0..<n * 2).compactMap { i in
      let e = CGEvent(keyboardEventSource: source, virtualKey: 123, keyDown: i % 2 == 0)
      e?.flags = []  // ⌘ may still be held from ⌘1–9: ⌘← would go to the start of the line
      e?.setIntegerValueField(.eventSourceUserData, value: KeyTap.marker)
      return e
    }
  }
}

// MARK: - Views

/// The fields, and what will be pasted.
struct TemplateFormView: View {
  @ObservedObject var model: PanelModel
  let form: TemplateForm
  let field: FocusState<PanelField?>.Binding

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(Array(form.entries.enumerated()), id: \.element.name) { i, e in
          VStack(alignment: .leading, spacing: 4) {
            Text(e.name).font(.system(size: 11)).foregroundStyle(Theme.muted)
            TextField(e.name, text: value(i), prompt: Text(""))
              .textFieldStyle(.plain).font(.system(size: 13)).focused(field, equals: .input(i))
              .padding(.horizontal, 8).padding(.vertical, 5)
              .overlay(
                RoundedRectangle(cornerRadius: 2)
                  .strokeBorder(i == form.at ? Theme.ink : Theme.hairline))
            if !e.suggestions.isEmpty { suggestions(i, e) }
          }
        }
        Theme.hairline.frame(height: 1)
        Text(form.filler.render(form.inputs).text).font(.system(size: 13)).lineSpacing(3)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityLabel("What will be pasted")
      }
    }
    .scrollIndicators(.never)
    // too early in the update that adds the fields, like SaveForm
    .onAppear { DispatchQueue.main.async { field.wrappedValue = .input(form.at) } }
    .onChange(of: field.wrappedValue) { _, now in  // a click into another field
      if case .input(let i)? = now, model.pin.form != nil { model.pin.form?.at = i }
    }
  }

  private func value(_ i: Int) -> Binding<String> {
    Binding(
      // another template's form, with fewer fields, may have taken this one's place
      get: {
        model.pin.form.flatMap { $0.entries.indices.contains(i) ? $0.entries[i].value : nil } ?? ""
      },
      set: {
        guard model.pin.form?.entries.indices.contains(i) == true,
          model.pin.form?.clip.id == form.clip.id
        else { return }
        model.pin.form?.entries[i].value = $0
      })
  }

  private func suggestions(_ i: Int, _ e: TemplateForm.Entry) -> some View {
    HStack(spacing: 6) {
      ForEach(e.suggestions, id: \.self) { s in
        let on = s == e.value
        Button {
          model.pin.form?.entries[i].value = s
          model.pin.form?.at = i
        } label: {
          Text(s).lineLimit(1).truncationMode(.middle).padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(on ? Theme.surface : Theme.ink)
            .background(rowFill(inverted: on, hovered: false), in: .rect(cornerRadius: 2))
            .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.hairline))
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
      }
    }
    .font(.system(size: 11))
  }
}

/// Above a template's text in the preview.
struct TemplateNote: View {
  let clip: Clip

  var body: some View {
    let fields = Template.fields(Template.parse(clip.text ?? ""), clipboard: "").map(\.name)
    Label(
      fields.isEmpty ? "Template" : "Template · ↩ asks for \(fields.joined(separator: ", "))",
      systemImage: "curlybraces"
    )
    .font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(1)
  }
}

/// From the menu bar's menu: pasted at once, or the panel asks for its fields.
@MainActor
func pasteTemplate(
  _ clip: Clip, _ store: Store, _ panel: PanelController, target: String? = menuTarget(),
  post: Bool = true
) {
  let recent = (try? store.recent(limit: 200)) ?? []
  guard let out = TemplateFiller.plain(clip, recent: recent) else {
    panel.show()
    return panel.model.fillIn(clip.id)
  }
  try? store.touch(id: clip.id)
  Paster.paste(out, blobs: [], target: target, post: post)
}

/// Where a paste from the menu bar lands (the menu takes no focus): a terminal gets its safe text.
@MainActor
func menuTarget() -> String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
