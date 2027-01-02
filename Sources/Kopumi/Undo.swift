// T18 (M4): undo instead of confirm. One pending action at a time, committed after its window.
// A deleted row is hidden at once (`Store.hidden`) and tombstoned (and so synced) only on commit:
// after the TTL, on quit or on sleep. A crash inside the window brings the rows back: fails safe.
import AppKit
import KopumiCore
import Synchronization

/// HUD allowlist (keep it strict: a noisy HUD breaks "quiet"). With Undo: delete (⌘⌫), edit (⌘E), Clear
/// History, double ⌘C merge, AI result pasted, Forget Last/Recent (T27). Text only: failures (download, secure input,
/// history repaired, …), and T34's answers to a held ⌘C, "Replaced" and a copied picture text. Never: a plain ⌘V, a paste from history, a copy (an image copy keeps its
/// thumbnail toast).
@MainActor
final class UndoCenter {
  static let shared = UndoCenter()

  struct Item {
    let commit: () -> Void
    let revert: () -> Void
    let gen: Int
  }
  private(set) var pending: Item?
  private var gen = 0
  /// Runs `work` after `seconds`; checks swap it to fire timers by hand.
  var schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { s, work in
    DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated(work) }
  }
  /// The HUD; checks turn it off.
  var hud: (_ text: String, _ subtitle: String?, _ extra: HUDExtra?) -> Void = {
    Toast.show(text: $0, subtitle: $1, undo: true, extra: $2)
  }
  /// A second HUD button for the next push only (T27: "Clear Clipboard").
  var nextExtra: HUDExtra?
  /// How long the global ⌘⌥Z is ours after a push.
  static let globalUndoSeconds: TimeInterval = 8

  /// A new action commits the previous one first. `subtitle` is HUD-only.
  func push(
    label: String, subtitle: String? = nil, commit: @escaping () -> Void,
    revert: @escaping () -> Void, ttl: TimeInterval = 10
  ) {
    commitPending()
    gen += 1
    let g = gen
    pending = Item(commit: commit, revert: revert, gen: g)
    KeyTap.undoUntil.store(
      KeyTap.nowNs() + UInt64(min(ttl, Self.globalUndoSeconds) * 1e9), ordering: .relaxed)
    hud(label, subtitle, nextExtra)
    nextExtra = nil
    schedule(ttl) { [weak self] in
      if self?.pending?.gen == g { self?.commitPending() }
    }
  }

  /// Reverts the pending action; false when there's none.
  @discardableResult
  func undo() -> Bool {
    guard let p = take() else { return false }
    p.revert()
    Toast.hideUndo()
    return true
  }

  /// Its HUD goes too: an Undo button must never outlive its window.
  func commitPending() {
    guard let p = take() else { return }
    Toast.hideUndo()
    p.commit()
  }

  /// True while quit or sleep commits: work that is normally handed to the Capturer runs now.
  private(set) var urgent = false

  private func take() -> Item? {
    defer { pending = nil }
    KeyTap.undoUntil.store(0, ordering: .relaxed)
    return pending
  }

  /// Quit or sleep inside the window commits (the user meant it; only a crash brings rows back).
  func commitOnQuitAndSleep() {
    NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { _ in MainActor.assumeIsolated { UndoCenter.shared.commitNow() } }
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
    ) { _ in MainActor.assumeIsolated { UndoCenter.shared.commitNow() } }
  }

  /// A clear's commit handed to the Capturer and not done yet: quit runs it here instead.
  var inFlight: (() -> Void)?

  func commitNow() {
    urgent = true
    defer { urgent = false }
    commitPending()
    inFlight?()  // idempotent (tombstones live rows only)
    inFlight = nil
  }
}

// MARK: - Undoable actions

extension UndoCenter {
  /// ⌘⌫: hidden now, tombstoned (and synced) on commit. A re-copy of the same content inside the
  /// window un-hides it (Store.upsert), and the commit then leaves it alone.
  /// `label`: an edit's old text goes this way too (A3).
  func delete(id: String, store: Store, label: String = "Deleted") {
    commitPending()  // its commit must not see this hide
    // A re-copy here racing the commit bumps lastUsedAt past this: the tombstone then skips it.
    guard let used = (try? store.clip(id: id))?.lastUsedAt else { return }
    Store.updateHidden { $0.ids.insert(id) }
    PasteQueue.shared.drop([id])  // T30
    push(
      label: label,
      commit: {
        if Store.hidden.withLock({ $0.ids.contains(id) }) {
          Self.write("delete the clip") { try store.commitDelete(id: id, usedUpTo: used) }
          _ = Sync.shared?.kick()
        }
        Store.updateHidden { $0.ids.remove(id) }
      },
      revert: { Store.updateHidden { $0.ids.remove(id) } })
  }

  /// Clear History: every unpinned row there is now (rowid ≤ the current max) is hidden. Rows
  /// added after it (a copy, another device's clip) have a higher rowid, and a re-copy of a hidden
  /// one joins `keep`: both stay visible and survive the commit. Rowids, not times: a clock running
  /// ahead or behind can't sweep a new clip into the clear.
  /// The commit runs on `capturer` (off main); on quit or sleep, or without one (checks), on
  /// `store` right away so it can't be lost. The rows stay hidden until it's done.
  func clearHistory(store: Store, capturer: Capturer? = nil) {
    FixInPlace.last = nil  // T48
    commitPending()
    let n = (try? store.liveCount()) ?? 0
    guard n > 0, let top = try? store.int("SELECT max(rowid) FROM clips"),
      let used = try? store.int("SELECT coalesce(max(lastUsedAt), 0) FROM clips")
    else { return }
    Store.updateHidden { $0.clear = (top, []) }
    @Sendable func done() {
      Store.updateHidden { if $0.clear?.upTo == top { $0.clear = nil } }
    }
    push(
      label: "Cleared \(n) clip\(n == 1 ? "" : "s")",
      commit: { [weak self] in
        // Read at commit time: quit and sleep set `urgent` just before.
        if let capturer, let self, !self.urgent {
          self.inFlight = { try? store.clearHistory(upToRowid: top, usedUpTo: used) }
          Task {
            do { try await capturer.clearHistory(upToRowid: top, usedUpTo: used) } catch {
              Self.failed("clear the history", error)
            }
            self.inFlight = nil
            done()
            _ = Sync.shared?.kick()
          }
        } else {
          Self.write("clear the history") {
            try store.clearHistory(upToRowid: top, usedUpTo: used)
          }
          done()
          _ = Sync.shared?.kick()
        }
      },
      revert: { done() })
  }
}

extension UndoCenter {
  /// T18: an AI result pasted by `paste`. Undo puts the previous clipboard back; the text in the
  /// app is the app's own ⌘Z. No undo when the clipboard was too big to keep, or unreadable.
  func pastedAI(_ paste: () -> Void) {
    let pb = Paster.pasteboard
    let before = ChordPaste.Held.ifAllowed(pb)
    paste()
    let written = pb.changeCount
    guard let before else { return }
    push(
      label: "Pasted the AI result", subtitle: "Undo restores the clipboard", commit: {},
      revert: { if pb.changeCount == written { before.putBack(pb) } })
  }
}

extension PanelModel {
  /// ⌘Z: undoes the last delete, clear, merge or AI paste; false when nothing is pending.
  func undo() -> Bool {
    guard undoCenter.undo() else { return false }
    refresh()
    return true
  }
}

// MARK: - Pasteboard snapshot (restore the exact items on undo)

typealias PasteboardItems = [[(NSPasteboard.PasteboardType, Data)]]

extension NSPasteboard {
  /// Every item with every type's data, as it is now; nil past `maxBytes` (a huge or promised
  /// clipboard: no undo rather than holding or forcing it all).
  /// ponytail: reading a lazy type still runs its provider once; the cap only bounds what's kept.
  func snapshotItems(maxBytes: Int = 20_000_000) -> PasteboardItems? {
    var total = 0
    var out: PasteboardItems = []
    for item in pasteboardItems ?? [] {
      var types: [(NSPasteboard.PasteboardType, Data)] = []
      for t in item.types where !t.rawValue.contains("promise") {
        guard let d = item.data(forType: t) else { continue }
        total += d.count
        if total > maxBytes { return nil }
        types.append((t, d))
      }
      out.append(types)
    }
    return out
  }

  /// Puts `items` back and marks the write as Kopumi's own (never re-captured), on this Mac only:
  /// the user's other devices got the copy when it was made. Not in the echo ring: it's the user's
  /// own copy, so a real re-copy of it soon after counts. Use `ChordPaste.Held`, which also carries
  /// the forget guard and the pending cleaned link.
  @MainActor func restore(_ items: PasteboardItems) {
    prepareForNewContents(with: .currentHostOnly)
    writeObjects(
      items.map { types in
        let item = NSPasteboardItem()
        for (t, d) in types { item.setData(d, forType: t) }
        return item
      })
    Paster.lastWrite = changeCount
  }
}

extension Watcher {
  /// Double ⌘C joiner: a space between two short phrases, a blank line when either side has
  /// paragraphs, else a newline.
  nonisolated static func joiner(_ a: String, _ b: String) -> String {
    // A blank line between two others ("\r\n" is one Character).
    func paragraphs(_ s: String) -> Bool {
      s.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst().dropLast()
        .contains { $0.allSatisfy(\.isWhitespace) }
    }
    func short(_ s: String) -> Bool {
      !s.contains(where: \.isNewline) && s.split(whereSeparator: \.isWhitespace).count <= 3
    }
    if paragraphs(a) || paragraphs(b) { return "\n\n" }
    return short(a) && short(b) ? " " : "\n"
  }

  /// "Appended to clip from 2 h ago" when the previous clip is older than 10 minutes.
  nonisolated static func mergeLabel(previousUsedAt: Int64, now: Int64) -> String {
    let age = (now - previousUsedAt) / 1000
    guard age > 600 else { return "Appended to the previous clip" }
    let ago =
      age < 3600 ? "\(age / 60) min" : age < 86_400 ? "\(age / 3600) h" : "\(age / 86_400) d"
    return "Appended to clip from \(ago) ago"
  }
}
