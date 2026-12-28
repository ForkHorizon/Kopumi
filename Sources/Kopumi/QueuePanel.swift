// T30: the paste queue in the panel: multi-select, ⌘↩ Queue, ⌥⌘↩ Paste all, the pinned section.
import AppKit
import KopumiCore
import SwiftUI

extension PanelModel {
  /// ⌘-click: picks a row, or unpicks it.
  func togglePick(_ id: String) {
    guard demo == nil else { return }
    if let i = picked.firstIndex(of: id) { picked.remove(at: i) } else { picked.append(id) }
  }

  /// ⇧↑/⇧↓: the current row is picked, then the one moved to.
  func pickMove(_ delta: Int) {
    guard focus == .clips, let id = selected?.id else { return move(delta) }
    if !picked.contains(id) { picked.append(id) }
    move(delta)
    if let next = selected?.id, !picked.contains(next) { picked.append(next) }
  }

  /// A picked row's place in the queue, shown where its ⌘N would be.
  func pickLabel(_ id: String) -> String? {
    picked.firstIndex(of: id).map { "queue \($0 + 1)" }
  }

  /// ⌘↩ queues the picks in pick order (⇧⌘↩: last first); ⌥⌘↩ pastes a running queue at once.
  /// With nothing to queue it's a plain ↩.
  func queueReturn(option: Bool, shift: Bool) {
    let queue = PasteQueue.shared
    if option, queue.running {
      close()
      return queue.pasteAll(target: target?.bundleIdentifier, post: postPaste)
    }
    guard !picked.isEmpty else { return enter(forcePlain: option, shift: shift) }
    // T47: a template with nothing to ask is filled in; there's no form here for the others
    let recent = (try? store.recent(limit: 200)) ?? []
    for case let c? in picked.map({ try? store.clip(id: $0) })
    where TemplateFiller(c, recent: recent)?.fields.isEmpty == false {
      error = "“\(c.label)” has fields to fill in. Paste it on its own with ↩."
      return
    }
    let items = picked.compactMap { id -> (Clip, [Blob])? in
      guard let c = try? store.clip(id: id) else { return nil }
      if let filled = TemplateFiller.plain(c, recent: recent) { return (filled, []) }
      let blobs = (try? store.blobs(id: id)) ?? []
      // a picture not downloaded yet can't be pasted from the queue
      return c.kind == .image && pictureData(blobs) == nil ? nil : (c, blobs)
    }
    picked = []
    close()
    queue.start(items: items, reversed: shift)
  }

  /// The "Split into queue" action: one queue item per line (or per cell of one TSV row).
  func splitIntoQueue(_ clip: Clip) {
    close()
    PasteQueue.shared.split(clip)
  }

  /// ⌥↑/⌥↓: reorders a running queue, else moves like ↑/↓.
  func queueReorder(_ delta: Int) {
    if PasteQueue.shared.running { PasteQueue.shared.moveSelected(by: delta) } else { move(delta) }
  }
}

/// The running queue, pinned above the clips: what's pasted, what's next, the order and the
/// Paste all separator. Secrets stay masked.
struct QueueSection: View {
  @ObservedObject var queue = PasteQueue.shared

  var body: some View {
    if queue.running {
      let s = queue.state
      let current = max(queue.selected, s.cursor)
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 10) {
          Text(title(s)).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.ink)
          Spacer(minLength: 4)
          Picker("Paste all with", selection: $queue.separator) {
            ForEach(PasteQueue.Separator.allCases) { Text($0.rawValue).tag($0) }
          }
          .labelsHidden().pickerStyle(.menu).fixedSize().help("How ⌥⌘↩ joins the items")
          Button("Reverse", action: queue.reverse).buttonStyle(.plain)
          Button("End") { queue.end(.esc) }.buttonStyle(.plain)
        }
        ForEach(Array(s.items.enumerated()), id: \.element.id) { i, item in
          HStack(spacing: 8) {
            Text("\(i + 1)").monospacedDigit().foregroundStyle(Theme.muted).frame(width: 16)
            Text(item.clip.sensitive ? "•••• secret" : item.clip.label).lineLimit(1)
            Spacer(minLength: 4)
            if i == s.cursor { Text("next").foregroundStyle(Theme.muted) }
          }
          .font(.system(size: 12))
          .padding(.horizontal, 6).padding(.vertical, 3)
          .opacity(i < s.cursor ? 0.4 : 1)  // pasted
          .background(
            i == current && i >= s.cursor ? Theme.hairline : .clear, in: .rect(cornerRadius: 2)
          )
          .contentShape(.rect)
          .onTapGesture { queue.selected = i }
        }
        Text("⌘V next · ⌥↑↓ reorder · ⌥⌘↩ paste all · esc ends")
          .font(.system(size: 10)).foregroundStyle(Theme.muted).lineLimit(1)
      }
      .font(.system(size: 11)).foregroundStyle(Theme.muted)
      .padding(8)
      .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline))
      .padding(.bottom, 6)
    }
  }

  private func title(_ s: QueueState<PasteQueue.Item>) -> String {
    let n = "Queue \(s.cursor)/\(s.items.count)"
    guard queue.collecting else { return n }
    return s.items.isEmpty ? "Queue · copy the items" : n + " · collecting"
  }
}

/// `--snapshot`: a running queue (2 of 4 pasted, a secret masked) and two picked rows. Uses a
/// private pasteboard, never the user's clipboard.
@MainActor
func snapshotQueue(
  _ model: PanelModel, _ shoot: (String, NSAppearance.Name) throws -> Void
) throws {
  let q = PasteQueue.shared
  let (board, hud) = (Paster.pasteboard, q.showHUD)
  let pb = NSPasteboard(name: .init("kopumi-snapshot-queue-\(UUID())"))
  (Paster.pasteboard, q.showHUD) = (pb, false)
  defer {
    q.end(.esc)
    model.picked = []
    pb.releaseGlobally()
    (Paster.pasteboard, q.showHUD) = (board, hud)
  }
  let texts = ["Acme Corp", "hello@example.com", "sk_live_51H8xQ2eZvKYlo2C", "+1 555 0100"]
  q.start(
    items: texts.enumerated().map { i, t in
      (
        Clip(id: "q\(i)", kind: .text, text: t, sensitive: i == 2), []
      )
    })
  q.pasteNext()
  q.pasteNext()
  model.picked = model.clips.prefix(2).map(\.id)
  try shoot("light", .aqua)
  try shoot("dark", .darkAqua)
}
