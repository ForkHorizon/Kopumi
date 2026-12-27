// T44: Settings → Actions: the user's action files, import with a review, and the built-ins to hide
// or duplicate.
import AppKit
import KopumiCore
import SwiftUI
import UniformTypeIdentifiers

struct ActionsSection: View {
  @ObservedObject var actions: UserActions

  var body: some View {
    Section("Actions") {
      ForEach(actions.files) { f in
        LabeledContent {
          Text(ran(f)).foregroundStyle(.secondary)
        } label: {
          Text(f.name)
          Text(f.kinds.map(\.rawValue).joined(separator: ", "))
        }
      }
      if !actions.errors.isEmpty {
        let n = actions.errors.count
        caption(
          "\(n) action\(n == 1 ? "" : "s") couldn't be read: "
            + actions.errors.joined(separator: "; "))
      }
      if let problem = actions.problem { caption(problem) }
      HStack {
        Button("Reveal in Finder") {
          if let dir = actions.dir { NSWorkspace.shared.open(dir) }
        }
        Button("Import actions…", action: pick)
      }
      caption(
        "One JSON file per action. In the panel, ⇥ and type to ask something once; ⌘S keeps it "
          + "as an action.")
      DisclosureGroup("Built-in actions") {
        ForEach(ClipAction.builtIns) { a in
          let hidden = actions.hidden.contains(a.id)
          LabeledContent {
            if a.duplicate != nil {
              Button("Duplicate") { actions.duplicate(a) }
                .help("Writes a copy you can edit to the Actions folder")
            }
            Button(hidden ? "Show" : "Hide") { actions.hide(a.id, !hidden) }
          } label: {
            Label(a.title, systemImage: a.symbol).opacity(hidden ? 0.5 : 1)
          }
        }
      }
    }
    .sheet(item: $actions.importing) { ImportSheet(actions: actions, review: $0) }
  }

  private func ran(_ f: ActionFile) -> String {
    let place =
      switch f.ai?.engine {
      case .onDevice: "On-device"
      case .cloud: "Cloud CLI ↗"
      case nil: "Local steps"
      }
    return f.hidden == true ? place + ", hidden" : place
  }

  private func pick() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    panel.allowsMultipleSelection = true
    if panel.runModal() == .OK { actions.review(panel.urls) }
  }
}

/// Every step and prompt of the picked files, before any of them is copied in.
struct ImportSheet: View {
  let actions: UserActions
  let review: ImportReview

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("Import \(review.files.count) action\(review.files.count == 1 ? "" : "s")?").font(
        .headline)
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          ForEach(Array(review.files.enumerated()), id: \.offset) { _, f in details(f) }
          ForEach(review.errors, id: \.self) { caption("Skipped " + $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { actions.importing = nil }.keyboardShortcut(.cancelAction)
        Button("Import", action: actions.confirmImport).keyboardShortcut(.defaultAction)
          .disabled(review.files.isEmpty)
      }
    }
    .padding(20).frame(width: 460, height: 380)
  }

  private func details(_ f: ActionFile) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(f.name).fontWeight(.medium)
      caption(
        "For " + f.kinds.map(\.rawValue).joined(separator: ", ")
          + (f.apps.map { " in " + $0.joined(separator: ", ") } ?? ""))
      ForEach(Array(f.steps.enumerated()), id: \.offset) { i, s in
        Text("\(i + 1). \(s.summary)").font(.system(.caption, design: .monospaced))
      }
      if let ai = f.ai {
        caption(
          ai.engine == .cloud
            ? "Sends the result to your cloud CLI, after asking you:" : "Then on this Mac:")
        Text(ai.prompt).font(.callout).textSelection(.enabled)
      }
    }
  }
}

private func caption(_ text: String) -> some View {
  Text(text).font(.caption).foregroundStyle(.secondary)
}
