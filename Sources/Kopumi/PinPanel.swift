// T47: naming a pin in the panel (⌘R).
import KopumiCore
import SwiftUI

struct PinState {
  /// The row being renamed, and what is typed.
  struct Rename: Equatable {
    let id: String
    var text: String
  }
  var rename: Rename?
  var form: TemplateForm?  // TemplatePanel.swift
  var edit: Edit?  // EditPanel.swift
  var naming: NewSearch?  // SavedSearches.swift

  /// One of them has the keyboard.
  var isTyping: Bool { rename != nil || form != nil || edit != nil || naming != nil }
}

extension PanelModel {
  /// ⌘R: the selected row's label becomes a field with its name. false: not now (a result is shown…).
  func startRename() -> Bool {
    guard demo == nil, focus == .clips, !typesText, running == nil, result == nil, consent == nil,
      let c = selected
    else { return false }
    disarm()
    resetAction()
    guard !c.sensitive else {
      error = "A secret can't have a name: names are shown and synced."
      return true
    }
    pin.rename = .init(id: c.id, text: c.name ?? "")
    return true
  }

  /// ↩ in the field: saves the name, which also pins the clip; empty takes the name off.
  func saveName() {
    guard let r = pin.rename else { return }
    pin.rename = nil
    changeClip(r.id) { try store.setName(id: r.id, r.text) }
  }

  /// An edit of one clip that may move it in the list: the selection follows.
  func changeClip(_ id: String, _ edit: () throws -> Void) {
    do { try edit() } catch {
      self.error = "Couldn't save: \(error.localizedDescription)"
      return
    }
    Sync.shared?.kick()
    refresh()
    selection = clips.firstIndex { $0.id == id } ?? 0
  }

  /// A right-click acts on the row under the mouse.
  func select(_ id: String) {
    disarm()
    selection = clips.firstIndex { $0.id == id } ?? selection
    focus = .clips
  }
}

/// A row while its clip is being named.
struct RenameRow: View {
  @ObservedObject var model: PanelModel
  let clip: Clip
  let field: FocusState<PanelField?>.Binding

  private var unnamed: Clip {
    var c = clip
    c.name = nil
    return c
  }

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "pin").fontWeight(.light).frame(width: 16)
      TextField(
        "Name, e.g. addr",
        text: Binding(
          get: { model.pin.rename?.text ?? "" }, set: { model.pin.rename?.text = $0 })
      )
      .textFieldStyle(.plain).focused(field, equals: .rename)
      // too early in the update that adds the field, like SaveForm
      .onAppear { DispatchQueue.main.async { field.wrappedValue = .rename } }
      .accessibilityLabel("Name of the pin")
      Text(unnamed.label).lineLimit(1).foregroundStyle(Theme.muted)
        .frame(maxWidth: 110, alignment: .trailing)
    }
    .font(.system(size: 13))
    .padding(.horizontal, 10).padding(.vertical, 7)
    .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.ink))
  }
}

/// The right-click menu of a row.
struct RowMenu: View {
  let clip: Clip
  let model: PanelModel

  var body: some View {
    if !clip.sensitive, model.demo == nil {
      Button(clip.name == nil ? "Name… (⌘R)" : "Rename… (⌘R)") {
        model.select(clip.id)
        _ = model.startRename()
      }
      if clip.isEditable {
        Button("Edit… (⌘E)") {
          model.select(clip.id)
          _ = model.startEdit()
        }
      }
      if clip.kind != .image, clip.kind != .files {
        Toggle(
          "Template",
          isOn: Binding(
            get: { clip.template },
            set: { on in
              model.changeClip(clip.id) { try model.store.setTemplate(id: clip.id, on) }
            }))
      }
    }
  }
}
