// Secure Input: while any app holds it, the key tap gets no events, so hold-⌘V and double-⌘C
// go silent. Notice it, name who holds it, say how to fix it. Kopumi never turns it on itself.
import AppKit
import Carbon.HIToolbox
import IOKit
import os

enum SecureInput {
  static func isOn() -> Bool { IsSecureEventInputEnabled() }

  /// Best effort: the key is undocumented and often reports loginwindow (openradar 48953777).
  static func holderPID() -> pid_t? {
    let root = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/")
    guard root != 0 else { return nil }
    defer { IOObjectRelease(root) }
    let users =
      IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
      .takeRetainedValue() as? [[String: Any]]
    for u in users ?? [] {
      if let pid = u["kCGSSessionSecureInputPID"] as? Int, pid > 0 { return pid_t(pid) }
    }
    return nil
  }

  static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2"]
  static let loginWindow = "com.apple.loginwindow"

  /// First menu row; also the tooltip and the HUD. Reads right with no name.
  static func explain(name: String?) -> String {
    "Hold-⌘V paused: Secure Input is on" + (name.map { " (held by \($0))" } ?? "")
  }

  /// How to release it, per holder. Kopumi never changes the holder's setting itself.
  static func fix(bundleId: String?, name: String?) -> String {
    if let bundleId, terminals.contains(bundleId) {
      return "Turn off Secure Keyboard Entry in the \(name ?? "Terminal") menu"
    }
    if bundleId == loginWindow { return "Lock and unlock your Mac (⌃⌘Q) to release it" }
    if let name { return "Close the password field or quit \(name) to release it" }
    return "Another app has turned on Secure Input"
  }

  /// The one-time HUD: true at most once per holder per calendar day (and records it).
  static func hudDue(holder: String, now: Date, defaults: UserDefaults = .standard) -> Bool {
    let key = "secureInputHUD"
    let d = Calendar.current.dateComponents([.year, .month, .day], from: now)  // local day
    let today = "\(d.year ?? 0)-\(d.month ?? 0)-\(d.day ?? 0)"
    var seen = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    guard seen[holder] != today else { return false }
    seen[holder] = today
    defaults.set(seen, forKey: key)
    return true
  }
}

/// Whether to show the Secure Input state: after ~8 s on, at once for known long-term holders,
/// hidden at once when it turns off. Short blips (a password field) never show.
struct SecureInputDebounce {
  static let delay: TimeInterval = 8
  /// ponytail: not loginwindow, though the brief lists it: the PID key often blames loginwindow
  /// for any password field, so it waits out the debounce like every other holder.
  static let longTermHolders: Set<String> = SecureInput.terminals.union([
    "com.1password.1password"
  ])
  private var since: TimeInterval?

  mutating func update(isOn: Bool, holder: String?, now: TimeInterval) -> Bool {
    guard isOn else {
      since = nil
      return false
    }
    let start = since ?? now
    since = start
    return holder.map(Self.longTermHolders.contains) == true || now - start >= Self.delay
  }
}

/// The keyboard hook's health: one value for the icon, menu, HUD and Settings (part of `Health`).
enum KeyboardHookState: Equatable {
  case active
  case pausedBySecureInput(holder: NSRunningApplication?)
  /// `timedOut`: Kopumi gave up after repeated timeouts; otherwise the tap isn't running.
  case off(timedOut: Bool)

  static func derive(
    gaveUp: Bool, tapEnabled: Bool, secureShown: Bool, holder: NSRunningApplication?
  ) -> Self {
    if gaveUp { return .off(timedOut: true) }
    if !tapEnabled { return .off(timedOut: false) }
    return secureShown ? .pausedBySecureInput(holder: holder) : .active
  }

  var label: String {
    switch self {
    case .active: "Active"
    case .pausedBySecureInput(let h):
      h?.localizedName.map { "Paused: Secure Input held by \($0)" } ?? "Paused: Secure Input is on"
    case .off(timedOut: true): "Off after repeated timeouts"
    case .off(timedOut: false): "Off: check Accessibility access, then Restart"
    }
  }

  /// Same holder = same pid: each tick looks the app up afresh, so object identity would differ.
  static func == (a: Self, b: Self) -> Bool {
    switch (a, b) {
    case (.active, .active): true
    case (.pausedBySecureInput(let x), .pausedBySecureInput(let y)):
      x?.processIdentifier == y?.processIdentifier
    case (.off(let x), .off(let y)): x == y
    default: false
    }
  }
}

/// 1 s main-thread poll (stopped while asleep): Secure Input, the tap watchdog, the hook state.
@MainActor
final class HookMonitor: ObservableObject {
  static var shared: HookMonitor?
  @Published private(set) var state = KeyboardHookState.active
  var onChange: (_ old: KeyboardHookState, _ new: KeyboardHookState) -> Void = { _, _ in }
  private var debounce = SecureInputDebounce()
  private var timer: Timer?
  private static let log = Logger(subsystem: "com.daliys.kopumi", category: "keytap")

  func start() {
    schedule()
    let nc = NSWorkspace.shared.notificationCenter
    nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
      [weak self] _ in
      MainActor.assumeIsolated {
        self?.timer?.invalidate()
        self?.timer = nil
      }
    }
    nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.schedule() }
    }
  }

  private func schedule() {
    timer?.invalidate()
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    t.tolerance = 0.5
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }

  func tick() {
    KeyTap.watchdog()
    let on = SecureInput.isOn()
    let holder = on ? SecureInput.holderPID().flatMap(NSRunningApplication.init) : nil
    let shown = debounce.update(
      isOn: on, holder: holder?.bundleIdentifier, now: ProcessInfo.processInfo.systemUptime)
    set(
      .derive(
        gaveUp: KeyTap.gaveUp.load(ordering: .relaxed), tapEnabled: KeyTap.running,
        secureShown: shown, holder: holder))
  }

  private func set(_ new: KeyboardHookState) {
    let old = state
    guard new != old else { return }
    state = new
    Self.log.notice("keyboard hook: \(new.label, privacy: .public)")
    onChange(old, new)
  }

  /// Snapshot only: shows a state without asking macOS.
  func force(_ s: KeyboardHookState) { state = s }
}
