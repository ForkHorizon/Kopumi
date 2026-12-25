// T35: one health checklist: the first-run window, Settings ▸ Status, the menu-bar badge and
// `--check` all show `readinessRows`. The probes live elsewhere (T04, T05, T12); this reads them.
import AppKit
import Combine
import KopumiCore

struct ReadinessRow: Identifiable, Equatable {
  enum ID: String { case hook, secureInput, clipboard, sync }
  enum State: String { case ok, warn, fail }
  enum Action: Equatable {
    case openAccessibility, revealInFinder, relaunch, restartHook
    case showHolder(pid_t, name: String)
    case recheckHook, recheckClipboard, clipboardHelp, syncNow, syncSettings

    var title: String {
      switch self {
      case .openAccessibility: "Open Settings"
      case .revealInFinder: "Reveal Kopumi in Finder"
      case .relaunch: "Relaunch"
      case .restartHook: "Restart"
      case .showHolder(_, let name): "Show \(name)"
      case .recheckHook, .recheckClipboard: "Check Again"
      case .clipboardHelp: "How to Fix…"
      case .syncNow: "Sync Now"
      case .syncSettings: "Sync Settings…"
      }
    }
  }
  let id: ID
  let title: String
  let state: State
  let text: String
  /// One button; the stale-grant row alone has more.
  let actions: [Action]
}

/// What the rows are made from. The defaults are a healthy, unpaired Mac.
struct ReadinessInput {
  var trusted = true
  var tapRunning = true
  var gaveUp = false
  var stale = false
  var bundled = true
  var access = AccessState.ok
  var hook = KeyboardHookState.active  // only its Secure Input case (debounced, T05)
  var sync: (status: SyncStatus, host: String, hint: SyncStatus.Hint?)?
}

/// Pure. Secure Input only while it's on, sync only when paired. `fail` = something the user counts
/// on doesn't work now, and it alone puts a badge on the menu-bar icon.
func readinessRows(_ i: ReadinessInput) -> [ReadinessRow] {
  var rows = [hookRow(i)]
  if case .pausedBySecureInput(let holder) = i.hook {
    let name = holder?.localizedName
    let fix = SecureInput.fix(bundleId: holder?.bundleIdentifier, name: name)
    var action = ReadinessRow.Action.recheckHook
    if let holder, let name, holder.bundleIdentifier != SecureInput.loginWindow {
      action = .showHolder(holder.processIdentifier, name: name)
    }
    rows.append(
      .init(
        id: .secureInput, title: "Secure Input", state: .fail,
        text: "\(SecureInput.explain(name: name)). \(fix).", actions: [action]))
  }
  let readable = i.access == .ok
  rows.append(
    .init(
      id: .clipboard, title: "Clipboard reading", state: readable ? .ok : .fail,
      text: readable ? "macOS lets Kopumi read what you copy." : Health.pausedNote + ".",
      actions: [readable ? .recheckClipboard : .clipboardHelp]))
  if let s = i.sync {
    let state: ReadinessRow.State =
      switch s.status.state {
      case _ where s.hint != nil: .fail
      case .retrying, .relayUnreachable: .warn
      default: .ok
      }
    rows.append(
      .init(
        id: .sync, title: "Sync", state: state, text: s.hint?.text ?? s.status.text(host: s.host),
        // re-pairing or another relay: trying again wouldn't help
        actions: [s.hint?.action == nil ? .syncNow : .syncSettings]))
  }
  return rows
}

private func hookRow(_ i: ReadinessInput) -> ReadinessRow {
  let (state, text, actions): (ReadinessRow.State, String, [ReadinessRow.Action]) =
    if !i.trusted, i.stale {
      (
        .fail,
        "macOS remembers an old copy of Kopumi. Select it, remove it with −, then add Kopumi again.",
        [.openAccessibility, .revealInFinder] + (i.bundled ? [.relaunch] : [])
      )
    } else if !i.trusted {
      (.fail, "Switch on Kopumi in Privacy & Security ▸ Accessibility.", [.openAccessibility])
    } else if i.gaveUp {
      (.fail, "Off: macOS kept timing out the keyboard hook.", [.restartHook])
    } else if !i.tapRunning {
      (.fail, "Off: the keyboard hook isn't running.", [.restartHook])
    } else {
      (.ok, "Kopumi notices when you hold \(Prefs.trigger).", [.restartHook])
    }
  return .init(id: .hook, title: "Keyboard hook", state: state, text: text, actions: actions)
}

/// Whether macOS probably holds an Accessibility grant for another copy of Kopumi: the switch looks
/// on, but this process isn't trusted. Either a different build was trusted before, or the user went
/// to System Settings over 20 s ago and still nothing changed.
func staleGrant(
  lastTrusted: String?, current: String, trustedNow: Bool, askedAt: Date?, now: Date
) -> Bool {
  guard !trustedNow else { return false }
  if let lastTrusted, lastTrusted != current { return true }
  return askedAt.map { now.timeIntervalSince($0) > 20 } ?? false
}

/// `CFBundleVersion` and the executable's path: what an Accessibility grant is tied to.
let currentBuild: String = {
  let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
  return version + "|" + (Bundle.main.executablePath ?? "")
}()

@MainActor
final class ReadinessModel: ObservableObject {
  static let shared = ReadinessModel()
  @Published private(set) var rows: [ReadinessRow] = []
  /// When the user first went to System Settings from here; cleared once access is there.
  private(set) var askedAt: Date?
  private var timer: Timer?
  private var wasTrusted: Bool?
  /// "Sync Settings…": the Settings form scrolls there.
  let showSync = PassthroughSubject<Void, Never>()
  /// The rows changed: the menu-bar badge follows.
  var onChange: () -> Void = {}
  var restartHook: () -> Void = { KeyTap.restart() }  // checks swap in their own

  /// The hook works: the first-run window moves on to the practice.
  var hookReady: Bool { rows.first { $0.id == .hook }?.state == .ok }

  /// This process, now. Reads only.
  static func input(askedAt: Date? = nil) -> ReadinessInput {
    let trusted = AXIsProcessTrusted()
    return ReadinessInput(
      trusted: trusted, tapRunning: KeyTap.running,
      gaveUp: KeyTap.gaveUp.load(ordering: .relaxed),
      stale: staleGrant(
        lastTrusted: UserDefaults.standard.string(forKey: Prefs.lastTrustedBuildKey),
        current: currentBuild, trustedNow: trusted, askedAt: askedAt, now: Date()),
      bundled: Bundle.main.bundleURL.pathExtension == "app",
      access: AccessGuard.shared?.state ?? .map(NSPasteboard.general.accessBehavior),
      hook: HookMonitor.shared?.state ?? .active,
      sync: Sync.shared.flatMap { s in
        s.account.map { (s.status, $0.relay.host() ?? "the relay", s.hint) }
      })
  }

  /// Every second while a window shows the rows (`poll`), and with every menu-bar icon refresh.
  @discardableResult
  func refresh(trusted: Bool = AXIsProcessTrusted(), _ d: UserDefaults = .standard)
    -> [ReadinessRow]
  {
    if regained(trusted: trusted) { restartHook() }
    return apply(Self.input(askedAt: askedAt), windowOpen: Windows.isVisible(Self.window), d)
  }

  /// Access was off and is back: the hook gave up meanwhile (macOS times out an untrusted tap), and
  /// nothing else would turn it on again.
  func regained(trusted: Bool) -> Bool {
    defer { wasTrusted = trusted }
    return trusted && wasTrusted == false
  }

  /// The rows for `input`, and what is remembered about it. `d`: checks swap in their own.
  func apply(_ input: ReadinessInput, windowOpen: Bool, _ d: UserDefaults = .standard)
    -> [ReadinessRow]
  {
    if input.trusted {
      askedAt = nil
      if d.string(forKey: Prefs.lastTrustedBuildKey) != currentBuild {
        d.set(currentBuild, forKey: Prefs.lastTrustedBuildKey)
      }
    }
    let new = readinessRows(input)
    let changed = new != rows
    if changed { rows = new }
    if hookReady, windowOpen, !d.bool(forKey: Prefs.onboardedKey) {
      d.set(true, forKey: Prefs.onboardedKey)  // the practice was offered
    }
    if changed { onChange() }
    return new
  }

  static let window = "onboarding"

  /// Called when any window opens; stops itself once neither window with rows is on screen.
  func poll() {
    guard timer == nil, Self.watched else { return }
    refresh()
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        guard Self.watched else {
          self.timer?.invalidate()
          self.timer = nil
          return
        }
        self.refresh()
      }
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
  }
  private static var watched: Bool { Windows.isVisible(window) || Windows.isVisible("settings") }

  /// Snapshot only: shows rows without asking macOS.
  func force(_ r: [ReadinessRow]) { rows = r }

  func perform(_ action: ReadinessRow.Action) {
    switch action {
    case .openAccessibility: requestAccess()
    case .revealInFinder:
      // a bare `swift run` binary: its bundle URL is only the folder around it
      let bundled = Bundle.main.bundleURL.pathExtension == "app"
      let url = bundled ? Bundle.main.bundleURL : Bundle.main.executableURL
      NSWorkspace.shared.activateFileViewerSelecting([url ?? Bundle.main.bundleURL])
    case .relaunch: relaunch()
    case .restartHook: KeyTap.restart()
    case .showHolder(let pid, _): NSRunningApplication(processIdentifier: pid)?.activate()
    case .recheckHook: HookMonitor.shared?.tick()
    case .recheckClipboard: AccessGuard.shared?.refresh(manual: true)
    case .clipboardHelp: showAccessHelp()
    case .syncNow: Sync.shared?.kick(.user)
    case .syncSettings:
      menuController.openSettings()
      DispatchQueue.main.async { self.showSync.send() }  // once the form is there
    }
    refresh()
  }

  private func requestAccess() {
    askedAt = askedAt ?? Date()  // a second click doesn't restart the 20 s
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  }

  /// Only offered from a bundle: `open` can't start a bare `swift run` binary as an app.
  private func relaunch() {
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-n", Bundle.main.bundleURL.path]
    guard (try? open.run()) != nil else { return }
    open.waitUntilExit()  // it only hands the launch over
    if open.terminationStatus == 0 { NSApp.terminate(nil) }
  }
}
