// Database hygiene (T09): incremental auto-vacuum, budgeted idle maintenance (tombstone purge,
// FTS optimize, shredding freed pages, WAL truncate, weekly quick_check), storage stats and
// corruption self-repair.
import AppKit
import KopumiCore
import SQLite3
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

extension Store {
  /// Deletes everything except pinned clips (tombstones keep ids for future sync), then shreds
  /// what it can in 50 ms; idle maintenance finishes the rest.
  /// `upToRowid`/`usedUpTo` (T18): only the rows there were at the clear, minus the ones copied
  /// (or received) again inside its undo window (`Store.hidden` keep, read here at the last moment).
  /// `usedUpTo` guards a copy here racing the commit; one only used on another device goes too, as
  /// on Android.
  func clearHistory(now: Int64 = nowMs(), upToRowid: Int64 = .max, usedUpTo: Int64 = .max) throws {
    let keep = Self.hidden.withLock { $0.clear?.keep } ?? []
    let except = keep.isEmpty ? "" : " AND id NOT IN (\(Self.literals(keep)))"
    try tombstone(
      where: "deleted=0 AND pinned=0 AND rowid <= ? AND \(Self.notUsedHereSince)\(except)",
      [upToRowid, usedUpTo, deviceId], now: now)
    dropUpgradeCopies()  // F4
    try wipeSuggestions(all: false)  // T24: per-clip rows went with their clips (v9 triggers)
    do { try shred() } catch { print("shred:", error) }  // later maintenance does it; they are gone
  }

  /// Not copied or used on this Mac after a time (binds: that time, this device).
  static let notUsedHereSince = "(lastUsedAt <= ? OR coalesce(lastUsedBy, deviceId) <> ?)"

  /// ⌘⌫'s commit (T18).
  func commitDelete(id: String, usedUpTo: Int64) throws {
    try tombstone(
      where: "id=? AND deleted=0 AND \(Self.notUsedHereSince)", [id, usedUpTo, deviceId],
      now: nowMs())
    dropUpgradeCopies()  // F4
  }
}

/// The history can't be opened, for a reason a repair doesn't fix (a full disk, permissions): says so
/// and quits. A crash would say nothing.
@MainActor func quitWithoutHistory(_ error: Error) -> Never {
  print("cannot open the history:", error)
  NSApplication.shared.setActivationPolicy(.accessory)
  NSApplication.shared.activate()
  let a = NSAlert()
  a.alertStyle = .critical
  a.messageText = "Kopumi can't open your history"
  a.informativeText =
    "\(error.localizedDescription)\n\nNothing was deleted. Check that the disk isn't full and that "
    + "you may write to ~/Library/Application Support/Kopumi, then open Kopumi again."
  a.addButton(withTitle: "Quit")
  a.runModal()
  exit(1)
}

/// Runs `Store.maintain` about every 6 h when macOS says the Mac is idle enough, never while the
/// ⌘V panel is open (it stops between steps if the panel opens), always on the Capturer.
enum Maintenance {
  /// Set by the panel; read off the main thread.
  static let panelOpen = Atomic<Bool>(false)
  @MainActor private static var activity: NSBackgroundActivityScheduler?

  @MainActor static func schedule(_ capturer: Capturer) {
    let a = NSBackgroundActivityScheduler(identifier: "com.daliys.kopumi.maintenance")
    a.repeats = true
    a.interval = 6 * 3600
    a.tolerance = 3600
    a.qualityOfService = .utility
    nonisolated(unsafe) let sched = a  // shouldDefer is documented thread-safe
    a.schedule { completion in
      guard !sched.shouldDefer, !panelOpen.load(ordering: .relaxed) else {
        completion(.deferred)
        return
      }
      let stop = { @Sendable in sched.shouldDefer || panelOpen.load(ordering: .relaxed) }
      Task {
        await capturer.maintain(budgetMs: 2000, stop: stop)
        completion(stop() ? .deferred : .finished)  // interrupted: retry soon, not in 6 h
      }
    }
    activity = a
  }
}

/// "44 MB · images 31 MB · 10 MB reclaimable" + Compact now (shreds freed pages, shrinks the file).
struct StorageRow: View {
  let capturer: Capturer
  @State private var line = "…"
  @State private var compacting = false

  var body: some View {
    LabeledContent("Storage") {
      HStack {
        Text(line).monospacedDigit().foregroundStyle(.secondary)
        compactButton
      }
    }
    .task { await refresh() }
  }

  private var compactButton: some View {
    Button(compacting ? "Compacting…" : "Compact Now") {
      compacting = true
      Task {
        await capturer.maintain(budgetMs: .max, full: true)
        await refresh()
        compacting = false
      }
    }
    .disabled(compacting)
  }

  private func refresh() async {
    guard let s = await capturer.storage() else { return }
    let fmt = ByteCountFormatter()
    fmt.allowsNonnumericFormatting = false  // "0 KB", not "Zero KB"
    let f = { fmt.string(fromByteCount: $0) }
    line = "\(f(s.total)) · images \(f(s.images)) · \(f(s.reclaimable)) reclaimable"
  }
}
