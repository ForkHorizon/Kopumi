// T05 self-checks: Secure Input detection, the keyboard-hook state, the tap watchdog.
import AppKit
import KopumiCore

/// T05: Secure Input debounce, fix copy, the one-per-day HUD, hook state, watchdog rule, restart.
@MainActor
func checkSecureInput() {
  print(
    "IsSecureEventInputEnabled: \(SecureInput.isOn()), holder pid: \(String(describing: SecureInput.holderPID()))"
  )  // info only
  checkSecureDebounce()
  checkSecureCopy()
  checkHookState()
}

private func checkSecureDebounce() {
  func shownAfter(_ seconds: TimeInterval, holder: String? = nil) -> Bool {
    var d = SecureInputDebounce()
    var shown = false
    for t in stride(from: 0, through: seconds, by: 1) {
      shown = d.update(isOn: true, holder: holder, now: t)
    }
    return shown
  }
  precondition(!shownAfter(7), "7 s on → hidden")
  precondition(shownAfter(9), "9 s on → shown")
  precondition(!shownAfter(7, holder: "com.example.vpn"), "unknown holder waits")
  for id in [
    "com.apple.Terminal", "com.googlecode.iterm2", "com.1password.1password",
  ] {
    precondition(shownAfter(0, holder: id), "\(id) → shown at once")
  }
  // the PID key often blames loginwindow for any password field: it must wait like the rest
  precondition(!shownAfter(3, holder: "com.apple.loginwindow"), "loginwindow blip → hidden")
  var d = SecureInputDebounce()
  _ = d.update(isOn: true, holder: "com.apple.Terminal", now: 0)
  precondition(!d.update(isOn: false, holder: nil, now: 1), "off → hidden at once")
  d = SecureInputDebounce()
  for t in 0..<60 {  // a password field flapping: 3 s on, 1 s off, for a minute
    precondition(
      !d.update(isOn: t % 4 != 3, holder: nil, now: TimeInterval(t)), "flapping never shows")
  }
}

private func checkSecureCopy() {
  let generic = SecureInput.fix(bundleId: nil, name: nil)
  precondition(
    !generic.isEmpty && generic == "Another app has turned on Secure Input", "nil holder copy")
  precondition(
    SecureInput.explain(name: nil) == "Hold-⌘V paused: Secure Input is on", "no name, no parens")
  precondition(
    SecureInput.explain(name: "Terminal").hasSuffix("(held by Terminal)"), "names the holder")
  precondition(
    SecureInput.fix(bundleId: "com.apple.Terminal", name: nil).contains("Secure Keyboard Entry"),
    "terminal fix")
  precondition(
    SecureInput.fix(bundleId: "com.googlecode.iterm2", name: "iTerm2").contains("iTerm2 menu"),
    "iTerm fix")
  precondition(
    SecureInput.fix(bundleId: "com.apple.loginwindow", name: "loginwindow").contains("⌃⌘Q"),
    "loginwindow fix")
  precondition(
    SecureInput.fix(bundleId: "com.example.vpn", name: "VPN").contains("VPN"),
    "unknown holder named")

  let suite = "kopumi-check-hud"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let now = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 12))!
  precondition(SecureInput.hudDue(holder: "a", now: now, defaults: defaults), "first HUD shows")
  precondition(
    !SecureInput.hudDue(holder: "a", now: now.addingTimeInterval(60), defaults: defaults),
    "once per day")
  precondition(SecureInput.hudDue(holder: "b", now: now, defaults: defaults), "per holder")
  precondition(
    SecureInput.hudDue(holder: "a", now: now.addingTimeInterval(86_400), defaults: defaults),
    "again the next day")
}

@MainActor
private func checkHookState() {
  let me = NSRunningApplication.current
  typealias H = KeyboardHookState
  precondition(
    H.derive(gaveUp: true, tapEnabled: true, secureShown: true, holder: me) == .off(timedOut: true),
    "gave up wins")
  precondition(
    H.derive(gaveUp: false, tapEnabled: false, secureShown: false, holder: nil)
      == .off(timedOut: false), "no tap → off")
  precondition(
    H.derive(gaveUp: false, tapEnabled: true, secureShown: true, holder: me)
      == .pausedBySecureInput(holder: me), "paused")
  precondition(
    H.derive(gaveUp: false, tapEnabled: true, secureShown: false, holder: me) == .active,
    "debounced → active")
  precondition(
    H.pausedBySecureInput(holder: nil).label == "Paused: Secure Input is on", "label without a name"
  )
  precondition(
    H.pausedBySecureInput(holder: me) != .pausedBySecureInput(holder: nil), "holder matters")
  let again = NSRunningApplication(processIdentifier: getpid())!  // a fresh lookup each tick
  precondition(
    H.pausedBySecureInput(holder: again) == .pausedBySecureInput(holder: me), "same pid, same state"
  )

  precondition(
    KeyTap.shouldRevive(gaveUp: false, offTicks: 2, trusted: true), "revives a dropped tap")
  precondition(
    !KeyTap.shouldRevive(gaveUp: false, offTicks: 1, trusted: true), "first tick: callback's")
  precondition(!KeyTap.shouldRevive(gaveUp: false, offTicks: 0, trusted: true), "on: nothing to do")
  precondition(!KeyTap.shouldRevive(gaveUp: true, offTicks: 5, trusted: true), "never after gaveUp")
  precondition(!KeyTap.shouldRevive(gaveUp: false, offTicks: 5, trusted: false), "never without AX")

  // trusted: false always: a trusted restart() would install a real tap on the user's desktop.
  KeyTap.gaveUp.store(true, ordering: .relaxed)
  KeyTap.restart(trusted: false)
  precondition(
    KeyTap.gaveUp.load(ordering: .relaxed) && !KeyTap.isEnabled, "restart is a no-op without AX")
  KeyTap.gaveUp.store(false, ordering: .relaxed)
}
