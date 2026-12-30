// The panel's action rows (split out of PanelView.swift).
import KopumiCore
import SwiftUI

struct ActionList: View {
  @ObservedObject var model: PanelModel
  let field: FocusState<PanelField?>.Binding  // T44

  var body: some View {
    let copied = model.focus == .actions && model.selected?.id == model.justCopied.id
    section(copied ? "Actions for what you just copied" : "Actions") {
      if model.canAsk { AskRow(model: model, field: field) }  // T44: always first
      // Full list when it fits; otherwise a scroll view that follows the keyboard selection.
      ViewThatFits(in: .vertical) {
        rows
        ScrollViewReader { proxy in
          ScrollView { rows }
            .onAppear { follow(proxy) }  // the first selection may be below the edge
            .onChange(of: model.actionSelection) { follow(proxy) }
        }
      }
    }
  }

  private func follow(_ proxy: ScrollViewProxy) {
    if model.actions.indices.contains(model.actionSelection) {
      proxy.scrollTo(model.actions[model.actionSelection].id)
    }
  }

  private var rows: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(Array(model.actions.enumerated()), id: \.element.id) { i, a in
        let on = model.focus == .actions && i == model.actionSelection
        HStack(spacing: 10) {
          Image(systemName: a.symbol).fontWeight(.light).frame(width: 16)
          let disabled = model.selected.map(a.isDisabled) == true
          VStack(alignment: .leading, spacing: 1) {
            Text(a.title).fontWeight(on ? .semibold : .regular)
            if disabled, let clip = model.selected, let note = a.badge(for: clip) {
              Text(note).font(.system(size: 10)).foregroundStyle(on ? Theme.surface : Theme.muted)
            }
          }
          Spacer()
          if !disabled, let clip = model.selected, let badge = a.badge(for: clip) {
            Text(badge).font(.system(size: 9, weight: .medium)).lineLimit(1)
              .foregroundStyle(on ? Theme.surface : Theme.muted)
          }
          if model.focus == .actions, i < 9 {  // T34: 1–9 run it
            Text("\(i + 1)").font(.system(size: 10)).monospacedDigit()
              .foregroundStyle(on ? Theme.surface : Theme.muted)
          }
        }
        .opacity(model.selected.map(a.isDisabled) == true ? 0.5 : 1)
        .font(.system(size: 12))
        .foregroundStyle(on ? Theme.surface : Theme.ink)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(
          rowFill(inverted: on, hovered: model.hovered == a.id), in: .rect(cornerRadius: 2)
        )
        .contentShape(.rect)
        .hoverTracked(a.id, model)
        .onTapGesture { model.runAction(i) }
        .id(a.id)
      }
    }
  }
}
