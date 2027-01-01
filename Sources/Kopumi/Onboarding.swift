// T35: the Readiness window: live permission rows, then the practice once the keyboard hook works.
import SwiftUI

/// One checklist row; the first-run window and Settings ▸ Status show the same ones.
struct ReadinessRowView: View {
  let row: ReadinessRow

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: symbol).foregroundStyle(color).accessibilityLabel(row.state.rawValue)
      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline) {
          Text(row.title).fontWeight(.medium)
          Spacer(minLength: 8)
          if row.actions.count == 1 { button(row.actions[0]) }
        }
        Text(row.text).font(.system(size: 12)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        if row.actions.count > 1 { HStack { ForEach(row.actions, id: \.title, content: button) } }
      }
    }
  }

  private func button(_ action: ReadinessRow.Action) -> some View {
    Button(action.title) { ReadinessModel.shared.perform(action) }.controlSize(.small)
  }

  private var symbol: String {
    switch row.state {
    case .ok: "checkmark.circle.fill"
    case .warn: "exclamationmark.triangle.fill"
    case .fail: "xmark.circle.fill"
    }
  }

  private var color: Color {
    switch row.state {
    case .ok: Theme.added
    case .warn: Theme.warn
    case .fail: Theme.removed
    }
  }
}

/// Settings ▸ Status.
struct StatusSection: View {
  @ObservedObject var readiness: ReadinessModel

  var body: some View {
    Section("Status") { ForEach(readiness.rows) { ReadinessRowView(row: $0) } }
  }
}

/// The live checklist, then the practice.
@MainActor func showReadiness() {
  Practice.shared.reset()
  Windows.show(ReadinessModel.window, title: "", chromeless: true, OnboardingView())
}

struct OnboardingView: View {
  @ObservedObject var readiness = ReadinessModel.shared

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("Kopumi").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.muted)
      if readiness.hookReady {
        PracticeView(practice: .shared, failing: readiness.rows.filter { $0.state == .fail })
      } else {
        permissions
      }
    }
    .font(.system(size: 13))
    .foregroundStyle(Theme.ink)
    .padding(.horizontal, 32).padding(.top, 36).padding(.bottom, 28)
    .frame(width: 460, alignment: .leading)
    .background(Theme.surface)
  }

  @ViewBuilder private var permissions: some View {
    Text("One permission, then you're set.").font(.system(size: 22, weight: .semibold))
    Text(
      "Kopumi needs \(ControlPage.current.title) to notice when you hold \(Prefs.trigger), to paste "
        + "for you and to see where a clip was copied from; it never records what you type or "
        + "your screen."
    )
    .lineSpacing(3)
    ForEach(readiness.rows) { ReadinessRowView(row: $0) }
    Text("This updates by itself, then shows you the one gesture to know.")
      .foregroundStyle(Theme.muted)
  }
}

struct PracticeView: View {
  @ObservedObject var practice: Practice
  /// Secure Input, say: no ⌘V arrives then, and the practice must say why nothing ticks.
  var failing: [ReadinessRow] = []
  @FocusState private var focused: Bool

  var body: some View {
    Text(practice.next == nil ? "That's all there is to it." : "Try it: 30 seconds.")
      .font(.system(size: 22, weight: .semibold))
    ForEach(failing) { ReadinessRowView(row: $0) }
    VStack(alignment: .leading, spacing: 10) {
      ForEach(Practice.Step.allCases, id: \.self, content: step)
    }
    TextField("Practice here", text: $practice.text)
      .textFieldStyle(.roundedBorder).focused($focused).onAppear { focused = true }
    Toggle("Open Kopumi at login, and again after a crash", isOn: $practice.openAtLogin)
    HStack {
      Text("Demo clips only. Your history isn't touched.").foregroundStyle(Theme.muted)
      Spacer()
      Button(practice.next == nil ? "Done" : "Skip") { Windows.close(ReadinessModel.window) }
    }
  }

  private func step(_ s: Practice.Step) -> some View {
    HStack(spacing: 12) {
      ZStack {
        if practice.done.contains(s) {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.added)
        } else {
          Circle().stroke(Theme.hairline, lineWidth: 2)
          if s == .hold { ring } else { Text("\(s.rawValue + 1)").font(.system(size: 10)) }
        }
      }
      .frame(width: 18, height: 18)
      Text(label(s)).fontWeight(practice.next == s ? .semibold : .regular)
        .foregroundStyle(practice.next == s ? Theme.ink : Theme.muted)
    }
    .accessibilityElement(children: .combine)
    .accessibilityValue(practice.done.contains(s) ? "done" : "to do")
  }

  /// Fills while ⌘V is held, over the real hold delay; empties at once when it was only a tap.
  private var ring: some View {
    Circle().trim(from: 0, to: practice.holding ? 1 : 0)
      .stroke(Theme.ink, style: StrokeStyle(lineWidth: 2, lineCap: .round))
      .rotationEffect(.degrees(-90))
      .animation(
        practice.holding ? .linear(duration: Double(Prefs.holdDelayMs) / 1000) : nil,
        value: practice.holding)
  }

  private func label(_ s: Practice.Step) -> String {
    let v = Prefs.trigger
    return switch s {
    // the field has no ⌥⌘V of its own, so nothing lands there in native mode
    case .tap: Prefs.nativeMode ? "Tap \(v): apps still get it" : "Tap \(v): it pastes, as always"
    case .hold: "Hold \(v): your history opens"
    case .pick: "Keep ⌘ down and press 2 to paste clip 2"
    case .search: "Hold \(v) again and type “color”"
    }
  }
}
