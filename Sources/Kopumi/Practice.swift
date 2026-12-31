// T35: the 30-second practice with the real ⌘V tap and three demo clips, and the first-week tip for
// people who only ever tap ⌘V.
import AppKit
import KopumiCore

/// What the user's fingers did with the trigger, from `HoldMachine`'s effects (observed only).
enum HoldGesture: Equatable {
  case began, tapped, held

  init?(_ effect: HoldMachine.Effect) {
    switch effect {
    case .startTimer: self = .began
    case .pasteNative, .pasteNativeThenReplay: self = .tapped
    case .openPanel: self = .held
    case .none, .step, .commit, .disarm: return nil
    }
  }
}

@MainActor
final class Practice: ObservableObject {
  enum Step: Int, CaseIterable { case tap, hold, pick, search }

  static let shared = Practice()
  @Published private(set) var done: Set<Step> = []
  /// ⌘V is down and undecided: the ring fills over the hold delay.
  @Published private(set) var holding = false
  @Published var text = ""  // the practice field
  @Published var openAtLogin = Autostart.isOn  // applied when the window closes: it restarts Kopumi

  /// The next step to do; nil when all are done.
  var next: Step? { Step.allCases.first { !done.contains($0) } }

  nonisolated static let texts = [
    "Kopumi keeps everything you copy",
    "Clip 2: one keystroke, straight from your history",
    "Brand color: deep ocean blue",
  ]

  /// Demo text copied back out of the practice field: `Watcher.build` drops it, so it can't reach
  /// history (or sync) that way either.
  nonisolated static func isDemo(_ text: String?, from app: String?) -> Bool {
    guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
    return texts.contains { $0 == t || (app == Paster.bundleId && $0.contains(t)) }
  }

  /// Only here, never in `Store`: the panel shows them while its `demo` is set.
  static let clips: [Clip] = texts.enumerated().map { i, text in
    Clip(
      id: "demo-\(i + 1)", kind: .text, text: text, sensitive: false,
      lastUsedAt: nowMs() - Int64(i) * 60_000)
  }

  /// `focused`: the practice window has the keyboard. Elsewhere ⌘V is the user's own.
  func gesture(_ g: HoldGesture, focused: Bool) {
    switch g {
    case .began: holding = focused
    case .tapped:
      holding = false
      if focused { done.insert(.tap) }
    case .held: holding = false
    }
  }

  /// The hold ended without a decision (the tap was turned off meanwhile).
  func cancelHold() { holding = false }

  /// The panel is about to open: the demo clips when it opens over the practice, else nil.
  func demoForHold(focused: Bool) -> [Clip]? {
    guard focused else { return nil }
    done.insert(.hold)
    return Self.clips
  }

  /// A demo clip was picked in the panel. It goes straight into the field: the user's clipboard
  /// stays as it is.
  func picked(_ clip: Clip) {
    text = clip.text ?? ""  // not appended: step 1 may have pasted something long
    if clip.id == Self.clips[1].id { done.insert(.pick) }
  }

  func searched(_ query: String) {
    if query.lowercased().contains("color") { done.insert(.search) }
  }

  /// Every ⌘V press the tap decides: the practice's steps, and the first-week tip.
  static func observe(_ g: HoldGesture) {
    shared.gesture(g, focused: Windows.isKey(ReadinessModel.window))
    if HoldNudge.record(g) {
      Toast.showAtCaret(text: "Tip: hold \(Prefs.trigger) for history", subtitle: nil, seconds: 5)
    }
  }

  func reset() { (done, holding, text, openAtLogin) = ([], false, "", Autostart.isOn) }

  /// What step 1 pasted is the user's own, maybe a password: it goes when the window closes.
  func reset(whenClosed window: NSWindow) {
    NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { _ in
      MainActor.assumeIsolated {
        let on = Practice.shared.openAtLogin
        Practice.shared.reset()
        guard on != Practice.shared.openAtLogin else { return }
        DispatchQueue.main.async { Autostart.turn(on, reopenSettings: false) }
      }
    }
  }
}

extension PanelModel {
  /// The demo list for what's typed: every word must be in the clip.
  func demoHits(_ demo: [Clip]) -> [Clip] {
    Practice.shared.searched(query)
    let words = query.lowercased().split(whereSeparator: \.isWhitespace)
    return demo.filter { c in words.allSatisfy { (c.text ?? "").lowercased().contains($0) } }
  }

  func pasteDemo(_ clip: Clip) {
    close()
    Practice.shared.picked(clip)
  }

  /// The keys the practice panel takes: moving and esc (⌘ may still be down), ↩, ⌘1–9 and typing.
  /// Everything else (pin, delete, secret, queue, …) works on stored clips, and a demo clip isn't one.
  static func demoAllows(code: UInt16, flags: NSEvent.ModifierFlags, chars: String) -> Bool {
    let mods = flags.intersection([.command, .option, .control, .shift])
    if code == 48 { return false }  // ⇥
    if code == 53 { return !mods.contains(.control) }
    if [125, 126].contains(code) { return mods.isSubset(of: .command) }
    // ⌘N; with ⌥ while native mode's ⌥⌘V is still down, with ⇧ where digits need it (AZERTY)
    if mods.contains(.command) {
      return !mods.contains(.control) && Int(chars).map { (1...9).contains($0) } ?? false
    }
    if [36, 76].contains(code) { return mods.isEmpty }
    return mods.isSubset(of: .shift)
  }
}

/// "Tip: hold ⌘V for history": once ever, after 20 taps without a single hold.
@MainActor
enum HoldNudge {
  static let tapsKey = "nativeTaps"
  static let holdsKey = "panelHolds"
  static let shownKey = "holdTipShown"

  static func due(taps: Int, holds: Int, shown: Bool) -> Bool { taps >= 20 && holds == 0 && !shown }

  /// Counts one; true when the tip is due now (then never again). Stops counting once it's settled.
  static func record(_ g: HoldGesture, _ d: UserDefaults = .standard) -> Bool {
    guard g != .began, !d.bool(forKey: shownKey), d.integer(forKey: holdsKey) == 0 else {
      return false
    }
    let key = g == .held ? holdsKey : tapsKey
    d.set(d.integer(forKey: key) + 1, forKey: key)
    guard due(taps: d.integer(forKey: tapsKey), holds: d.integer(forKey: holdsKey), shown: false)
    else { return false }
    d.set(true, forKey: shownKey)
    return true
  }
}

extension Prefs {
  static let lastTrustedBuildKey = "lastTrustedBuild"  // the build macOS last trusted (this Mac)
  static let onboardedKey = "onboarded"  // the practice was offered once
  /// How the trigger reads: ⌥⌘V in native mode.
  static var trigger: String { nativeMode ? "⌥⌘V" : "⌘V" }
}
