// T27 (S16): take back a mistaken copy everywhere it synced. Forget Last Copy, Forget Recent,
// pause with auto-resume, Ignore Next Copy and age retention. Every forget goes through T18's held
// delete (UndoCenter): hidden at once, tombstoned and pushed only when its undo window ends.
import AppKit
import SQLite3

extension Store {
  /// v11: when the clip was last copied: a capture here (Store.upsert), or a clip new here from
  /// another device (applyRemote). Never a paste: `lastUsedAt` counts pastes (touch), so "forget
  /// the last 5 minutes" can't use it. Local only, never part of a sync record.
  static let copiedAtMigration = """
    ALTER TABLE clips ADD COLUMN copiedAt INTEGER;
    UPDATE clips SET copiedAt=createdAt;
    CREATE INDEX clips_copied ON clips(copiedAt);
    """

  /// Visible, unpinned clips copied at or after `ms` (the menu counts). Pins are always kept.
  func countSince(_ ms: Int64, now: Int64 = nowMs()) throws -> Int {
    var n = 0
    try run(
      "SELECT count(*) FROM clips WHERE \(Self.visible) AND clips.pinned=0 AND clips.copiedAt >= ?",
      [now, ms]
    ) { n = Int(sqlite3_column_int64($0, 0)) }
    return n
  }

  /// The ids `countSince` counts.
  func idsSince(_ ms: Int64, now: Int64 = nowMs()) throws -> Set<String> {
    var out: Set<String> = []
    try run(
      "SELECT clips.id FROM clips WHERE \(Self.visible) AND clips.pinned=0 AND clips.copiedAt >= ?",
      [now, ms]
    ) { out.insert(self.text($0, 0)!) }
    return out
  }

  /// The clip copied last: visible and unpinned.
  func lastCopied(now: Int64 = nowMs()) throws -> Clip? {
    var out: Clip?
    try run(
      """
      SELECT \(Self.cols) FROM clips WHERE \(Self.visible) AND clips.pinned=0
      ORDER BY clips.copiedAt DESC, clips.rowid DESC LIMIT 1
      """, [now]
    ) { out = self.clip($0) }
    return out
  }

  /// A forget's commit: tombstones `ids` with sync (their relay blobs go too, Sync.push), except a
  /// row copied again after `at` (a re-copy racing the commit) or pinned meanwhile.
  func forget(_ ids: Set<String>, copiedUpTo at: Int64, now: Int64 = nowMs()) throws {
    guard !ids.isEmpty else { return }
    try tombstone(
      where:
        "deleted=0 AND pinned=0 AND coalesce(copiedAt, 0) <= ? AND id IN (\(Self.literals(ids)))",
      [at], now: now)
  }

  /// Age retention: unpinned clips not used (copied or pasted) in `days`, pictures after
  /// min(days, 7). By `lastUsedAt` on purpose: a clip you keep pasting stays. Local only, like the
  /// count limit: another device keeps its own history. `days` 0 = forever.
  func pruneByAge(days: Int, now: Int64) throws {
    guard days > 0 else { return }
    let day: Int64 = 86_400_000
    try tombstone(
      where: "deleted=0 AND pinned=0 AND (lastUsedAt < ? OR (kind='image' AND lastUsedAt < ?))",
      [now - Int64(days) * day, now - Int64(min(days, 7)) * day], now: now, sync: false)
  }
}

extension Prefs {
  /// Ignore Next Copy: true once, then off.
  static func takeIgnoreNext() -> Bool {
    guard ignoreNextChange else { return false }
    ignoreNextChange = false
    return true
  }

  /// "12 min", "1 h 5 min"; nil for a pause until resumed (or one already over).
  static func pauseLeft(until: Date, now: Date) -> String? {
    guard until != .distantFuture, until > now else { return nil }
    let mins = Int((until.timeIntervalSince(now) / 60).rounded(.up))
    guard mins >= 60 else { return "\(mins) min" }
    return mins % 60 == 0 ? "\(mins / 60) h" : "\(mins / 60) h \(mins % 60) min"
  }
}

/// A second, explicit HUD action (T27: "Clear Clipboard" after a forget).
struct HUDExtra {
  let title: String
  let run: @MainActor () -> Void
}

// MARK: - Held forgets (T18's UndoCenter)

extension UndoCenter {
  /// Forget Recent: every visible unpinned clip copied since `ms`. Returns how many.
  @discardableResult
  func forgetSince(_ ms: Int64, store: Store, now: Int64 = nowMs()) -> Int {
    commitPending()  // its commit must not see this hide
    let ids = (try? store.idsSince(ms, now: now)) ?? []
    forget(ids, what: "\(ids.count) clip\(ids.count == 1 ? "" : "s")", store: store, now: now)
    return ids.count
  }

  /// Forget Last Copy: the clip with the newest copiedAt. Returns its id and label (the HUD's).
  @discardableResult
  func forgetLast(store: Store, now: Int64 = nowMs()) -> (id: String, label: String)? {
    commitPending()
    guard let c = (try? store.lastCopied(now: now)) ?? nil else { return nil }
    let label = c.label.count > 40 ? String(c.label.prefix(40)) + "…" : c.label
    forget([c.id], what: "“\(label)”", store: store, now: now)
    return (c.id, label)
  }

  /// Hidden now (out of lists, search and sync), tombstoned with sync after the window. A re-copy
  /// inside it un-hides its row (Store.kept) and the commit leaves that row alone.
  func forget(_ ids: Set<String>, what: String, store: Store, now: Int64) {
    guard !ids.isEmpty else { return }
    Store.updateHidden { $0.ids.formUnion(ids) }
    let count = NSPasteboard.general.changeCount
    nextExtra = HUDExtra(title: "Also Clear Clipboard") {
      // Not a copy made after the forget.
      if NSPasteboard.general.changeCount == count { Self.clearClipboard() }
    }
    push(
      label: Self.forgottenWhere, subtitle: what,
      commit: {
        // ponytail: on the main connection like ⌘⌫; a forget is a few hundred rows at most.
        let left = Store.hidden.withLock { $0.ids.intersection(ids) }
        try? store.forget(left, copiedUpTo: now)
        try? store.shred()  // a missed recovery phrase must not linger in the WAL (capped at 50 ms)
        // ponytail: the whole pasteboard, forgotten clip on it or not; a relaunch then skips a
        // launch capture that `ifNew` would have skipped anyway (anything copied since is stored).
        Prefs.forgottenChangeCount = NSPasteboard.general.changeCount
        Store.updateHidden { $0.ids.subtract(ids) }
        _ = Sync.shared?.kick()  // the 10 s poll would push it anyway; now, not later
      },
      revert: { Store.updateHidden { $0.ids.subtract(ids) } })
  }

  /// "this Mac" when sync is off, or only receives (T39).
  static var forgottenWhere: String {
    Sync.shared?.account == nil || Prefs.syncDirection == .receive
      ? "Forgotten on this Mac" : "Forgotten on all your devices"
  }

  /// Only from the HUD's explicit button or a "Paste once" (T34): never on Kopumi's own accord.
  static func clearClipboard(_ pb: NSPasteboard = .general) {
    pb.clearContents()
    Paster.remember(pb, id: nil)  // our own write: not a copy (no capture, no "unreadable")
  }
}

// MARK: - Menu rows

extension MenuController {
  var syncOn: Bool { Sync.shared?.account != nil && Prefs.syncDirection != .receive }

  /// "Last 5 minutes", "15 minutes", "1 hour", "Today" (from local midnight) and their start.
  static func forgetWindows(now: Date, calendar: Calendar = .current) -> [(String, Int64)] {
    let ms = { (d: Date) in Int64(d.timeIntervalSince1970 * 1000) }
    return [("Last 5 minutes", 300), ("15 minutes", 900), ("1 hour", 3600)].map {
      ($0.0, ms(now) - Int64($0.1) * 1000)
    } + [("Today", ms(calendar.startOfDay(for: now)))]
  }

  /// Forget Last Copy (⌘⌫ while the menu is open), then Forget Recent ▸ with live counts.
  func addForgetRows(now: Date = Date()) {
    let at = Int64(now.timeIntervalSince1970 * 1000)
    let last = add("Forget Last Copy", #selector(forgetLast), key: "\u{8}")
    if (try? store.lastCopied(now: at)) ?? nil == nil { last.action = nil }  // disabled
    let sub = NSMenu()
    for (title, since) in Self.forgetWindows(now: now) {
      let n = (try? store.countSince(since, now: at)) ?? 0
      let item = sub.addItem(
        withTitle: "\(title) (\(n))", action: n > 0 ? #selector(forgetRecent(_:)) : nil,
        keyEquivalent: "")
      item.target = self
      item.representedObject = since
    }
    menu.addItem(withTitle: "Forget Recent", action: nil, keyEquivalent: "").submenu = sub
  }

  /// Pause 15 min / 1 h / until resumed; with ⌥: 5 min and Ignore Next Copy. While paused only
  /// "Resume Capture (12 min left)".
  func addPauseRows(now: Date = Date()) {
    if let until = Prefs.pausedUntil, until > now {
      let left = Prefs.pauseLeft(until: until, now: now).map { " (\($0) left)" } ?? ""
      add("Resume Capture" + left, #selector(resume))
      return
    }
    add("Pause 15 Minutes", #selector(pause(_:))).tag = 15
    alternate("Pause 5 Minutes", #selector(pause(_:))).tag = 5
    add("Pause 1 Hour", #selector(pause(_:))).tag = 60
    add("Pause Until Resumed", #selector(pause(_:))).tag = 0
    // Armed: shown without ⌥ (checked) so it can be seen and turned off.
    let ignore =
      Prefs.ignoreNextChange
      ? add("Ignore Next Copy", #selector(ignoreNext))
      : alternate("Ignore Next Copy", #selector(ignoreNext))
    ignore.state = Prefs.ignoreNextChange ? .on : .off
  }

  @discardableResult
  private func alternate(_ title: String, _ action: Selector) -> NSMenuItem {
    let item = add(title, action)
    item.isAlternate = true
    item.keyEquivalentModifierMask = .option
    return item
  }

  /// A clear that reaches other devices: asked first (once pushed it can't be undone there).
  func confirmClearEverywhere() -> Bool {
    NSApp.activate()
    return Self.clearEverywhereAlert().runModal() == .alertFirstButtonReturn
  }

  static func clearEverywhereAlert() -> NSAlert {
    let a = NSAlert()
    a.messageText = "Clear history on all your devices?"
    a.informativeText =
      "Every clip except pinned ones is deleted here and on your other devices. "
      + "You can undo for 10 seconds; after that it can't be undone."
    a.addButton(withTitle: "Clear History").hasDestructiveAction = true
    a.addButton(withTitle: "Cancel")
    return a
  }

  @objc func forgetLast() { UndoCenter.shared.forgetLast(store: store) }
  @objc func forgetRecent(_ sender: NSMenuItem) {
    guard let since = sender.representedObject as? Int64 else { return }
    UndoCenter.shared.forgetSince(since, store: store)
  }
  @objc func ignoreNext() { Prefs.ignoreNextChange.toggle() }
  @objc func resume() { setPause(nil) }
  @objc func pause(_ sender: NSMenuItem) {
    setPause(sender.tag == 0 ? .distantFuture : Date().addingTimeInterval(Double(sender.tag) * 60))
  }

  func setPause(_ until: Date?) {
    Prefs.pausedUntil = until
    onPauseChange()
    // The icon un-dims when the pause ends, not up to 30 s later.
    guard let until, until != .distantFuture else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + until.timeIntervalSinceNow + 0.5) {
      [weak self] in MainActor.assumeIsolated { self?.onPauseChange() }
    }
  }
}
