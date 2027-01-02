// T44: the Ask row above the actions, the line under a result ("Save as action?", "Retry in …") and
// the form that saves an Ask.
import KopumiCore
import SwiftUI

/// Which of the panel's text fields has the keyboard.
enum PanelField: Hashable {
  case search, ask, name, rename, edit
  case input(Int)
}

extension PanelModel {
  var field: PanelField {
    if let f = pin.form { return .input(f.at) }
    if pin.rename != nil { return .rename }
    if pin.edit != nil { return .edit }
    return skill.form != nil ? .name : focus == .actions && canAsk ? .ask : .search
  }
}

struct AskRow: View {
  @ObservedObject var model: PanelModel
  let field: FocusState<PanelField?>.Binding

  var body: some View {
    let on = model.focus == .actions && model.actionSelection == PanelModel.askRow
    HStack(spacing: 10) {
      Image(systemName: "sparkles").fontWeight(.light).frame(width: 16)
      TextField("Ask…", text: Binding(get: { model.skill.ask }, set: model.setAsk))
        .textFieldStyle(.plain).focused(field, equals: .ask)
      Text(CloudAI.isReady ? "On-device · ⌥↩ \(CloudAI.name) ↗" : "On-device")
        .font(.system(size: 9, weight: .medium)).lineLimit(1).fixedSize()
        .foregroundStyle(Theme.muted)
    }
    .font(.system(size: 12))
    .padding(.horizontal, 10).padding(.vertical, 5)
    // outlined, not inverted: the text cursor stays visible
    .overlay {
      RoundedRectangle(cornerRadius: 2).strokeBorder(on ? Theme.ink : Theme.hairline)
    }
    .contentShape(.rect)
    .onTapGesture { field.wrappedValue = .ask }
    .onChange(of: field.wrappedValue) { _, now in  // a click into the field
      if now == .ask, model.focus != .actions {
        (model.focus, model.actionSelection) = (.actions, PanelModel.askRow)
      }
    }
  }
}

/// Under a result's title: what else can be done with it.
struct SkillLine: View {
  @ObservedObject var model: PanelModel

  var body: some View {
    if let name = model.skill.saved {
      Label("Saved as “\(name)”", systemImage: "checkmark").font(.system(size: 11))
        .foregroundStyle(Theme.muted)
    } else if model.offersSave || model.canRetry {
      HStack(spacing: 12) {
        if model.offersSave { Button("Save as action? ⌘S") { _ = model.startSave() } }
        if model.canRetry {
          Button("Retry in \(CloudAI.name) ↗ ⌘R") { _ = model.retryInCloud() }
        }
      }
      .buttonStyle(.link).font(.system(size: 11))
    }
  }
}

struct SaveForm: View {
  @ObservedObject var model: PanelModel
  let field: FocusState<PanelField?>.Binding

  var body: some View {
    if let form = model.skill.form {
      VStack(alignment: .leading, spacing: 10) {
        TextField(
          "Name",
          text: Binding(get: { model.skill.form?.name ?? "" }, set: { model.skill.form?.name = $0 })
        )
        .textFieldStyle(.plain).font(.system(size: 13)).focused(field, equals: .name)
        // The panel moves the focus in the update that adds this field, which is too early for it.
        .onAppear { DispatchQueue.main.async { field.wrappedValue = .name } }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.ink))
        Text(form.ai.prompt).lineLimit(3).foregroundStyle(Theme.muted)
        HStack(spacing: 6) {
          Text("For").foregroundStyle(Theme.muted)
          ForEach([ClipKind.text, .code, .json, .table, .url, .email], id: \.self) { kind in
            chip(kind, on: form.kinds.contains(kind))
          }
        }
        Text(
          form.kinds.isEmpty
            ? "Pick at least one kind"
            : form.ai.engine == .onDevice ? "Runs on this Mac" : "Runs in \(CloudAI.name) ↗"
        )
        .foregroundStyle(Theme.muted)
        if let error = form.error { Text(error).foregroundStyle(Theme.warn) }
      }
      .font(.system(size: 11))
    }
  }

  private func chip(_ kind: ClipKind, on: Bool) -> some View {
    Button {
      if on { model.skill.form?.kinds.remove(kind) } else { model.skill.form?.kinds.insert(kind) }
    } label: {
      Text(kind.rawValue).padding(.horizontal, 6).padding(.vertical, 3)
        .foregroundStyle(on ? Theme.surface : Theme.ink)
        .background(rowFill(inverted: on, hovered: false), in: .rect(cornerRadius: 2))
        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.hairline))
    }
    .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
  }
}
