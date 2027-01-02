// User settings (UserDefaults keys + typed accessors). The Settings window binds to the same keys.
import AppKit
import KopumiCore

enum Prefs {
  static let maxItemsKey = "maxItems"
  static let holdDelayKey = "holdDelayMs"
  static let secretMinutesKey = Store.secretMinutesKey
  static let otpMinutesKey = Store.otpMinutesKey  // T23: one-time codes delete after 3, 5 or 10 min
  static let ignoredAppsKey = "ignoredApps"  // bundle ids, one per line
  static let passthroughAppsKey = "passthroughApps"  // bundle ids, one per line
  static let pausedUntilKey = "pausedUntil"  // seconds since 1970; 0 = capturing
  static let appearanceKey = "appearance"  // "system", "light" or "dark"
  static let screenshotsKey = "captureScreenshots"  // ⌘⇧3 / ⌘⇧4 files
  static let holdAutoKey = "holdDelayAuto"  // learn the hold delay from my taps; off by default
  static let nativePasteAppsKey = "nativePasteApps"  // bundle ids, one per line: ⌘V stays native
  static let nativeModeKey = "nativeCmdVMode"  // ⌘V never intercepted anywhere; hold ⌥⌘V instead
  // Tap-paste samples in ms, comma-separated. On this Mac only: never synced.
  static let tapLatencyKey = "tapLatencyMs"
  static let tapDurationsKey = "tapDurationsMs"
  static let hideFromShareKey = "hideFromScreenShare"  // panel and toasts: sharingType = .none
  static let remoteReplacesKey = "remoteReplacesClipboard"  // remote clips replace; default on
  static let terminalCleanKey = "terminalClean"  // T20: drop hidden characters; default on
  static let terminalRiskBadgeKey = "terminalRiskBadge"  // T20: flag risky web commands; default on
  static let cleanLinksKey = "cleanLinksOnPaste"  // T21: drop link trackers on paste; default on
  static let suggestionsKey = "suggestions"  // T24: suggested slots in the panel; default on
  static let ignoreNextKey = "ignoreNextChange"  // T27: skip the next outside copy, once
  static let maxAgeDaysKey = "maxAgeDays"  // T27: keep clips for 1, 7 or 30 days; 0 = forever
  static let forgottenCountKey = "forgottenChangeCount"  // T27: pasteboard count at a forget
  static let queueChordKey = "queueChord"  // T30: "shiftCmdC" (default), "ctrlOptCmdC" or "off"
  static let queueTabKey = "queueTab"  // T30: press Tab after each queued paste; default off
  static let queueIdleKey = "queueIdleSeconds"  // T30: an idle queue ends after 30, 60 or 180 s
  static let chordPlainKey = "chordPlain"  // T31: ⌥⇧⌘V pastes plain text everywhere; default off
  static let chordSmartKey = "chordSmart"  // T31: smart paste chord, keyCode | modifiers; 0 = none
  static let chordSmartLabelKey = "chordSmartLabel"  // T31: how that chord reads, e.g. "⌃⌥⌘V"
  static let chordFixKey = "chordFix"  // T48: fix in place, keyCode | modifiers; 0 = none
  static let chordFixLabelKey = "chordFixLabel"
  static let fixSkipAppsKey = "fixSkipApps"  // T48: bundle ids, one per line: they get that chord
  static let copyHoldDelayKey = "copyHoldDelayMs"  // T34: hold ⌘C this long for actions
  static let copyLandKey = "copyLandMs"  // T34: then wait this long for a slow copy (no UI)
  static let syncSourceTitlesKey = SourceContext.syncTitlesKey  // T33: titles sync too; default off

  static let lanKey = "lanTransfers"  // T49: unset until Settings › Sync has explained it, then on

  static var lan: Bool { UserDefaults.standard.bool(forKey: lanKey) }
  static let agentAccessKey = "agentAccess"  // T45: AI agents may ask over MCP; default off
  static let agentWindowKey = "agentWindowHours"  // T45: 1, 24 (default) or 168
  static let agentPinsOnlyKey = "agentPinsOnly"
  static let shortcutsAccessKey = "shortcutsAccess"  // A8: Shortcuts may read; default off

  static var agentAccess: Bool { UserDefaults.standard.bool(forKey: agentAccessKey) }
  static var shortcutsAccess: Bool { shortcutsAccess(.standard) }
  static func shortcutsAccess(_ d: UserDefaults) -> Bool { d.bool(forKey: shortcutsAccessKey) }
  static var agentWindowHours: Int { int(agentWindowKey, 24) }
  static var agentPinsOnly: Bool { UserDefaults.standard.bool(forKey: agentPinsOnlyKey) }
  static var maxItems: Int { int(maxItemsKey, 500) }
  /// The tap's code for the queue chord (`QueueKey.classify`): 0 off, 1 ⇧⌘C, 2 ⌃⌥⌘C.
  static var queueChord: UInt8 {
    switch UserDefaults.standard.string(forKey: queueChordKey) {
    case "off": 0
    case "ctrlOptCmdC": 2
    default: 1
    }
  }
  static var chordPlain: Bool { UserDefaults.standard.bool(forKey: chordPlainKey) }
  static var chordSmart: Int { UserDefaults.standard.integer(forKey: chordSmartKey) }
  static var chordFix: Int { UserDefaults.standard.integer(forKey: chordFixKey) }
  static var fixSkipApps: [String] {
    (UserDefaults.standard.string(forKey: fixSkipAppsKey) ?? "")
      .split(separator: "\n").map(String.init)
  }
  static var queueTab: Bool { UserDefaults.standard.bool(forKey: queueTabKey) }
  static var queueIdleSeconds: Int { max(5, int(queueIdleKey, 60)) }
  static var maxAgeDays: Int { int(maxAgeDaysKey, 0) }
  static var forgottenChangeCount: Int {
    get { UserDefaults.standard.object(forKey: forgottenCountKey) as? Int ?? -1 }
    set { UserDefaults.standard.set(newValue, forKey: forgottenCountKey) }
  }
  static var ignoreNextChange: Bool {
    get { UserDefaults.standard.bool(forKey: ignoreNextKey) }
    set { UserDefaults.standard.set(newValue, forKey: ignoreNextKey) }
  }
  /// The slider value, never below the slider's minimum (a value saved by the old 200 ms slider).
  static var manualHoldDelayMs: Int { max(minHoldMs, int(holdDelayKey, 300)) }
  /// Not below the key-repeat delay (`max(200, keyRepeatDelay)`), but capped at the 300 ms
  /// default: macOS's own 500 ms repeat delay would otherwise make the default invalid.
  static var minHoldMs: Int { holdFloor(keyRepeatMs: NSEvent.keyRepeatDelay * 1000) }
  /// The slider's minimum: `max(200, keyRepeatDelay)` on the slider's 50 ms grid, capped at 300.
  static func holdFloor(keyRepeatMs: Double) -> Int {
    min(300, max(200, Int((keyRepeatMs / 50).rounded(.up)) * 50))
  }
  /// T34: 250 ms at least, so a slow tap of ⌘C is still a tap.
  static var copyHoldDelayMs: Int { min(1000, max(250, int(copyHoldDelayKey, 400))) }
  static var copyLandSeconds: Double { Double(min(1000, max(0, int(copyLandKey, 150)))) / 1000 }
  static var holdAuto: Bool { UserDefaults.standard.bool(forKey: holdAutoKey) }
  /// The hold delay in force: Auto (once learned) or the slider.
  static var holdDelayMs: Int {
    TapStats.holdDelay(manual: manualHoldDelayMs, auto: holdAuto, taps: ints(tapDurationsKey))
  }
  static var nativeMode: Bool { UserDefaults.standard.bool(forKey: nativeModeKey) }
  static var otpTTL: Int64 { Store.otpTTL }
  /// "When a clip arrives from another device": Replace clipboard (true) or Only show in Kopumi.
  static var remoteReplaces: Bool {
    UserDefaults.standard.object(forKey: remoteReplacesKey) as? Bool ?? true
  }
  static var terminalClean: Bool {
    UserDefaults.standard.object(forKey: terminalCleanKey) as? Bool ?? true
  }
  static var terminalRiskBadge: Bool {
    UserDefaults.standard.object(forKey: terminalRiskBadgeKey) as? Bool ?? true
  }
  static var suggestions: Bool {
    UserDefaults.standard.object(forKey: suggestionsKey) as? Bool ?? true
  }
  static var cleanLinksOnPaste: Bool {
    UserDefaults.standard.object(forKey: cleanLinksKey) as? Bool ?? true
  }
  static var hideFromScreenShare: Bool {
    UserDefaults.standard.object(forKey: hideFromShareKey) as? Bool ?? true
  }
  /// What screen sharing / recording may capture of Kopumi's own windows.
  static var sharingType: NSWindow.SharingType { hideFromScreenShare ? .none : .readOnly }
  static var captureScreenshots: Bool {
    UserDefaults.standard.object(forKey: screenshotsKey) as? Bool ?? true
  }

  static var ignoredApps: [String] {
    get {
      (UserDefaults.standard.string(forKey: ignoredAppsKey) ?? "")
        .split(separator: "\n").map(String.init)
    }
    set { UserDefaults.standard.set(newValue.joined(separator: "\n"), forKey: ignoredAppsKey) }
  }

  /// Extra VM / remote-desktop apps: a paste from history only fills the clipboard there.
  static var passthroughApps: [String] {
    (UserDefaults.standard.string(forKey: passthroughAppsKey) ?? "")
      .split(separator: "\n").map(String.init)
  }

  /// Apps where ⌘V stays fully native (no tap-or-hold, native key repeat).
  static var nativePasteApps: [String] {
    get {
      (UserDefaults.standard.string(forKey: nativePasteAppsKey) ?? "")
        .split(separator: "\n").map(String.init)
    }
    set { UserDefaults.standard.set(newValue.joined(separator: "\n"), forKey: nativePasteAppsKey) }
  }

  /// The menu-bar toggle: adds `app` to the native list, or removes it.
  static func toggled(_ app: String, in list: [String]) -> [String] {
    list.contains(app) ? list.filter { $0 != app } : list + [app]
  }

  static func ints(_ key: String) -> [Int] {
    (UserDefaults.standard.string(forKey: key) ?? "").split(separator: ",").compactMap { Int($0) }
  }
  static func setInts(_ xs: [Int], _ key: String) {
    UserDefaults.standard.set(xs.map(String.init).joined(separator: ","), forKey: key)
  }

  static var pausedUntil: Date? {
    get {
      let t = UserDefaults.standard.double(forKey: pausedUntilKey)
      return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }
    set { UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0, forKey: pausedUntilKey) }
  }
  static var isPaused: Bool { (pausedUntil ?? .distantPast) > Date() }

  private static func int(_ key: String, _ fallback: Int) -> Int {
    UserDefaults.standard.object(forKey: key) as? Int ?? fallback
  }
}

/// Two presses of the same shortcut within `window` seconds count as a double press.
struct DoubleTap {
  var window: TimeInterval = 0.4
  private var last: TimeInterval?

  /// True on the second press of a pair; the pair is then consumed. `copy` false: a ⌘X came
  /// between, so the next ⌘C starts a new pair.
  mutating func press(at t: TimeInterval, copy: Bool = true) -> Bool {
    guard copy else {
      last = nil
      return false
    }
    if let last, t - last <= window {
      self.last = nil
      return true
    }
    last = t
    return false
  }
}
