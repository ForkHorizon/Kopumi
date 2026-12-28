// T07: native-grade ⌘V — the trigger chord, tap-paste stats, and the paste the tap posts.
import AppKit
import KopumiCore

/// The last 64 samples (ms), oldest overwritten first. Tap thread only; persisted on-device only.
struct SampleRing {
  static let capacity = 64
  private(set) var samples: [Int]
  private var next: Int

  init(_ seed: [Int] = []) {
    samples = Array(seed.suffix(Self.capacity))
    next = samples.count % Self.capacity
  }

  mutating func add(_ ms: Int) {
    if samples.count < Self.capacity { samples.append(ms) } else { samples[next] = ms }
    next = (next + 1) % Self.capacity
  }
}

/// Tap-paste numbers (T07): measured latency and the opt-in "Auto" hold delay. Pure.
enum TapStats {
  /// Nearest-rank percentile; nil for no samples.
  static func percentile(_ xs: [Int], _ p: Double) -> Int? {
    guard !xs.isEmpty else { return nil }
    let s = xs.sorted()
    let rank = Int((p / 100 * Double(s.count)).rounded(.up))
    return s[min(max(rank, 1), s.count) - 1]
  }

  /// p99 of the user's own tap durations + 60 ms, clamped to 180–400; nil under 30 taps.
  static func autoHoldDelay(samples: [Int]) -> Int? {
    guard samples.count >= 30, let p99 = percentile(samples, 99) else { return nil }
    return min(max(p99 + 60, 180), 400)
  }

  /// The hold delay in force: Auto when on and learned, else the manual value.
  static func holdDelay(manual: Int, auto: Bool, taps: [Int]) -> Int {
    auto ? autoHoldDelay(samples: taps) ?? manual : manual
  }

  static func latencyLine(_ xs: [Int]) -> String? {
    guard let median = percentile(xs, 50), let p95 = percentile(xs, 95) else { return nil }
    return "Tap paste adds \(median) ms (p95 \(p95) ms)"
  }
}

extension KeyTap {
  /// A fresh, private event source for our synthetic paste. A default source reports a 0.25 s
  /// suppression interval with nothing permitted (Apple's header says local events aren't
  /// suppressed by default, so it's unclear which wins); set it explicitly so a paste can never
  /// swallow your typing or clicks. Private state: it never mixes in the keys you hold.
  static func pasteSource() -> CGEventSource? {
    let source = CGEventSource(stateID: .privateState)
    source?.localEventsSuppressionInterval = 0
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
      state: .eventSuppressionStateSuppressionInterval)
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
      state: .eventSuppressionStateRemoteMouseDrag)
    return source
  }

  /// The chord the tap owns: ⌘V, or ⌥⌘V in native mode.
  static func trigger(nativeMode: Bool) -> CGEventFlags {
    nativeMode ? [.maskCommand, .maskAlternate] : .maskCommand
  }

  /// Whether a V key-down with these modifiers starts a tap-or-hold decision. The one seam for
  /// other triggers (T31's chords must route through here so nothing fires twice).
  static func shouldIntercept(
    frontmost: String?, nativeSet: Set<String>, nativeMode: Bool, modifiers: CGEventFlags
  ) -> Bool {
    if let frontmost, nativeSet.contains(frontmost) { return false }
    return modifiers == trigger(nativeMode: nativeMode)
  }

  /// "⌘ released" generalised: the trigger modifiers are no longer all down.
  static func triggerReleased(_ flags: CGEventFlags, trigger: CGEventFlags) -> Bool {
    !flags.contains(trigger)
  }

  /// CGEvent timestamps are documented as uptime ns, but have been mach ticks on some Macs. The
  /// two clocks are ~40× apart on Apple Silicon, so the one the stamp sits nearer to is its unit.
  static func eventUptimeNs(
    _ ts: UInt64, nowNs: UInt64, nowTicks: UInt64, numer: UInt32, denom: UInt32
  ) -> UInt64 {
    guard ts > 0, denom > 0 else { return 0 }
    let offNs = nowNs > ts ? nowNs - ts : ts - nowNs
    let offTicks = nowTicks > ts ? nowTicks - ts : ts - nowTicks
    return offNs <= offTicks ? ts : ts / UInt64(denom) * UInt64(numer)
  }

  static let persistEveryNs: UInt64 = 30_000_000_000
  static func persistDue(now: UInt64, last: UInt64) -> Bool {
    last == 0 || now &- last >= persistEveryNs
  }

  /// Thread-safe: posting events needs no particular thread. Posts the key we detect as V.
  static func postPaste(flags: CGEventFlags = .maskCommand) {
    for e in pasteEvents(flags: flags) { e.post(tap: .cgSessionEventTap) }  // session level
  }

  /// The ⌘V (or ⌥⌘V) down/up pair, tagged, on the resolved V key (checked without posting).
  static func pasteEvents(flags: CGEventFlags = .maskCommand) -> [CGEvent] {
    cmdEvents(key: vKeyCode, flags: flags)
  }

  /// T48: a tagged ⌘C, which the tap ignores: no merge, no hold.
  static func postCopy() {
    for e in cmdEvents(key: cKeyCode) { e.post(tap: .cgSessionEventTap) }
  }

  static func cmdEvents(key: CGKeyCode, flags: CGEventFlags = .maskCommand) -> [CGEvent] {
    let source = pasteSource()
    // some apps check which Command / Option key
    var all = flags.union(leftCommandBit)
    if flags.contains(.maskAlternate) { all.formUnion(leftOptionBit) }
    return [true, false].compactMap { down in
      let e = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
      e?.flags = all
      e?.setIntegerValueField(.eventSourceUserData, value: marker)
      return e
    }
  }

  /// Device-dependent "left Command" / "left Option" flags (NX_DEVICELCMDKEYMASK, …LALTKEYMASK).
  static let leftCommandBit = CGEventFlags(rawValue: 0x8)
  static let leftOptionBit = CGEventFlags(rawValue: 0x20)
}
