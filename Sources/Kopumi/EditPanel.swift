// A3: editing a clip's text in the panel (⌘E). The preview becomes a text field; ⌘↩ saves the text as a
// new clip (StoreEdit.swift), and the old one goes through the undo window.
import KopumiCore
import SwiftUI

extension PinState {
  /// The clip being edited, what is typed, why it wasn't saved, and what saving would do to it.
  struct Edit {
    let clip: Clip
    var text: String
    var note: String?
    var warning: String?
    /// `editedText` of the last text looked at: too slow for the main thread when that is long.
    var seen: (text: String, new: NewClip)?

    static let nothing = "Nothing to save. ⌘⌫ deletes the clip."
  }
}

extension PanelModel {
  /// ⌘E: the preview of the selected clip becomes an editor. false: not now (a result is shown…).
  func startEdit() -> Bool {
    guard demo == nil, focus == .clips, !typesText, running == nil, result == nil, consent == nil,
      let c = selected
    else { return false }
    disarm()
    resetAction()
    guard c.isEditable, let text = c.text else {
      error =
        c.sensitive && c.kind != .otp
        ? "A secret can't be edited: it is hidden and deletes itself." : "Only text can be edited."
      return true
    }
    pin.edit = .init(clip: c, text: text)
    return true
  }

  /// ⌘↩: the text becomes a clip with the old one's pin and name. Not saved: the editor stays open.
  /// A text that would become a secret is saved only once the editor has said so.
  func saveEdit() {
    guard let e = pin.edit else { return }
    guard e.text != e.clip.text else {
      pin.edit = nil
      return
    }
    guard e.text.contains(where: { !$0.isWhitespace }) else {
      pin.edit?.note = PinState.Edit.nothing
      return
    }
    let edited =
      e.seen.flatMap { $0.text == e.text ? $0.new : nil }
      ?? editedText(e.text, sourceApp: e.clip.sourceApp)
    let warning = editWarning(edited)
    guard warning == nil || warning == e.warning else {
      (pin.edit!.warning, pin.edit!.seen) = (warning, (e.text, edited))
      return
    }
    do {
      // as it is now: another device may have pinned or named it meanwhile
      let now = try store.clip(id: e.clip.id) ?? e.clip
      let new = try store.edit(now, text: e.text, new: edited)
      pin.edit = nil
      // nothing to do, or it became a secret meanwhile; never delete the clip that was saved
      guard let new, new != e.clip.id else { return }
      undoCenter.delete(id: e.clip.id, store: store, label: "Edited")
      changeClip(new) {}
    } catch { pin.edit?.note = "Couldn't save: \(error.localizedDescription)" }
  }

  /// Keys while a clip is edited: true: done here; false: typed; nil: not editing, or Esc.
  func editKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool? {
    guard let e = pin.edit, code != 53 else { return nil }
    guard flags.contains(.command) else { return false }
    switch code {
    case 36, 76: saveEdit()
    case 51 where e.note == PinState.Edit.nothing:  // what the note says
      pin.edit = nil
      deleteSelected()
    default: return false
    }
    return true
  }

  /// After a pause in typing: says what saving the text would do. Off the main thread.
  func checkEditedText() async {
    try? await Task.sleep(for: .milliseconds(200))
    guard !Task.isCancelled, let e = pin.edit else { return }
    let new = await Task.detached { editedText(e.text, sourceApp: e.clip.sourceApp) }.value
    guard pin.edit?.clip.id == e.clip.id, pin.edit?.text == e.text else { return }
    let warning = e.text == e.clip.text ? nil : editWarning(new)
    (pin.edit!.warning, pin.edit!.seen) = (warning, (e.text, new))
  }

  private func editWarning(_ new: NewClip) -> String? {
    guard store.notSecretApplied(new).sensitive else { return nil }
    let code = new.kind == .otp
    let n = (code ? Store.otpTTL : Store.sensitiveTTL) / 60_000
    return "This looks like a "
      + (code ? "one-time code: it will be" : "password: it will be hidden and")
      + " deleted after \(n) minute\(n == 1 ? "" : "s")."
  }

  var editHint: [(String, String)] { selected?.isEditable == true ? [("⌘E", "Edit")] : [] }
}

/// The preview's place while its clip is edited.
struct EditView: View {
  @ObservedObject var model: PanelModel
  let edit: PinState.Edit
  let field: FocusState<PanelField?>.Binding

  var body: some View {
    let mono = [.code, .json, .table].contains(edit.clip.kind)
    VStack(alignment: .leading, spacing: 8) {
      TextEditor(
        text: Binding(
          get: { model.pin.edit?.text ?? "" },
          set: {
            guard model.pin.edit?.clip.id == edit.clip.id, model.pin.edit?.text != $0
            else { return }
            (model.pin.edit!.text, model.pin.edit!.note) = ($0, nil)
          })
      )
      .font(mono ? .system(size: 12, design: .monospaced) : .system(size: 13)).lineSpacing(3)
      .scrollContentBackground(.hidden).autocorrectionDisabled()
      .focused(field, equals: .edit)
      // too early in the update that adds the editor, like SaveForm
      .onAppear { DispatchQueue.main.async { field.wrappedValue = .edit } }
      .padding(.vertical, 6).padding(.horizontal, 3)
      .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.ink))
      .accessibilityLabel("Text of the clip")
      if let line = edit.note ?? edit.warning {
        Text(line).font(.system(size: 11)).foregroundStyle(Theme.warn)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .task(id: edit.text) { await model.checkEditedText() }
    .id(edit.clip.id)
  }
}
