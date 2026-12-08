// Pasteboard access UI: panel banner and ghost rows, the Settings row, the explainer window.
import SwiftUI

/// One line under the search field while macOS blocks reading copies; nothing otherwise.
struct AccessBanner: View {
  @ObservedObject var access: AccessGuard

  var body: some View {
    if let note = access.health.menuNote {
      Label {
        Text(note)
      } icon: {
        Image(nsImage: Health.blockedIcon)
      }
      .font(.system(size: 12)).foregroundStyle(Theme.muted)
    }
  }
}

/// Copies made while reading was blocked: dimmed, never selectable, pasteable or searchable.
struct GhostRows: View {
  @ObservedObject var access: AccessGuard

  var body: some View {
    // ponytail: newest 3 only, so saved clips (what ↩ and ⌘1–9 paste) stay in view.
    ForEach(GhostClip.pruned(access.ghosts, now: Date()).suffix(3).reversed(), id: \.at) { g in
      HStack(spacing: 10) {
        Image(nsImage: Health.blockedIcon).frame(width: 16)
        Text(g.label).lineLimit(1)
        Spacer(minLength: 4)
        Text("\(g.at.formatted(date: .omitted, time: .shortened)) · not saved")
          .font(.system(size: 10))
      }
      .font(.system(size: 13))
      .foregroundStyle(Theme.muted)
      .opacity(0.7)
      .padding(.horizontal, 10).padding(.vertical, 7)
    }
  }
}

/// Settings ▸ Privacy: whether macOS lets Kopumi read copies.
struct AccessRow: View {
  @ObservedObject var access: AccessGuard

  var body: some View {
    LabeledContent("Clipboard access") {
      Text(access.state.label).foregroundStyle(.secondary)
      Button("Check Again") { access.refresh(manual: true) }
    }
    if let note = access.health.menuNote {
      Text(note).font(.caption).foregroundStyle(.secondary)
    }
  }
}

/// Why history stopped, and how to turn it back on. In-app only: no link to System Settings.
struct AccessHelpView: View {
  @ObservedObject var access: AccessGuard

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("Kopumi").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.muted)
      Text("History is paused by macOS.").font(.system(size: 22, weight: .semibold))
      Text(
        (access.state == .deniedSuspected
          ? "Kopumi's reads of your copies keep coming back empty, so macOS is probably blocking "
            + "them. "
          : access.state == .denied
            ? "macOS doesn't let Kopumi read copies. "
            : "macOS asks before Kopumi reads copies. ")
          + "In System Settings ▸ Privacy & Security ▸ Paste from Other Apps, set Kopumi to Allow."
      )
      .lineSpacing(3)
      Text("Until then, hold ⌘V and ⌘1–9 still paste saved clips.").foregroundStyle(Theme.muted)
      // Closes by itself once access is back (main.swift, AccessGuard.onChange).
      Button(action: { access.refresh(manual: true) }) {
        Text("Check Again").fontWeight(.semibold).foregroundStyle(Theme.surface)
          .padding(.horizontal, 16).padding(.vertical, 8)
          .background(Theme.ink, in: .rect(cornerRadius: 2))
      }
      .buttonStyle(.plain)
    }
    .font(.system(size: 13))
    .foregroundStyle(Theme.ink)
    .padding(.horizontal, 32).padding(.top, 36).padding(.bottom, 28)
    .frame(width: 460, alignment: .leading)
    .background(Theme.surface)
  }
}
