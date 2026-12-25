// Self-checks for T07: tap-paste latency, the opt-in Auto hold delay, per-app and global native ⌘V.
import AppKit
import KopumiCore

func checkNativeCmdV() {
  checkTapStats()
  checkNativeTrigger()
  checkNativePrefsPublished()
}

/// Percentiles, the latency line, timestamps, the ring, Auto, the persist throttle.
private func checkTapStats() {

  // percentile (nearest rank) and the latency line
  let hundred = Array(1...100)
  expect(TapStats.percentile([], 50) == nil, "no samples")
  expect(TapStats.percentile([7], 99) == 7, "one sample")
  expect(TapStats.percentile(hundred.reversed(), 50) == 50, "median, unsorted input")
  expect(TapStats.percentile(hundred, 95) == 95, "p95")
  expect(TapStats.percentile(hundred, 99) == 99, "p99")
  expect(TapStats.percentile(hundred, 100) == 100 && TapStats.percentile(hundred, 0) == 1, "ends")
  expect(TapStats.latencyLine([]) == nil, "no line without samples")
  expect(
    TapStats.latencyLine([70, 74, 80, 112, 60]) == "Tap paste adds 74 ms (p95 112 ms)",
    "line \(TapStats.latencyLine([70, 74, 80, 112, 60]) ?? "nil")")

  // event timestamps: uptime ns kept, mach ticks (125/3 on Apple Silicon) converted, 0 stays 0
  let ns: UInt64 = 1_000_000_000_000  // 1000 s of uptime
  let ticks = ns * 3 / 125
  func conv(_ ts: UInt64) -> UInt64 {
    KeyTap.eventUptimeNs(
      ts, nowNs: ns + 50_000_000, nowTicks: ticks + 1_200_000, numer: 125, denom: 3)
  }
  expect(conv(ns) == ns, "ns stamp kept")
  expect(conv(ticks) == ns, "tick stamp → ns")
  expect(conv(0) == 0, "no stamp: no sample")
  expect(KeyTap.eventUptimeNs(ns, nowNs: ns, nowTicks: ns, numer: 1, denom: 1) == ns, "Intel 1:1")

  // ring: fills to 64, then overwrites the oldest; a seed keeps only the newest 64
  var ring = SampleRing()
  for i in 1...SampleRing.capacity { ring.add(i) }
  expect(ring.samples == Array(1...64), "ring fills in order")
  ring.add(65)
  ring.add(66)
  expect(ring.samples.count == 64 && ring.samples.prefix(3) == [65, 66, 3], "ring wraps oldest")
  var seeded = SampleRing(Array(1...70))
  expect(seeded.samples == Array(7...70), "seed keeps the newest 64")
  seeded.add(71)
  expect(seeded.samples.first == 71 && !seeded.samples.contains(7), "seeded ring wraps oldest")
  var short = SampleRing([5, 6])
  short.add(7)
  expect(short.samples == [5, 6, 7], "short seed appends")

  // Auto: nil under 30 taps; p99 + 60 clamped to 180–400; off or unlearned → manual
  expect(TapStats.autoHoldDelay(samples: Array(repeating: 100, count: 29)) == nil, "<30 → nil")
  expect(TapStats.autoHoldDelay(samples: Array(repeating: 100, count: 30)) == 180, "clamp 180")
  expect(TapStats.autoHoldDelay(samples: Array(repeating: 200, count: 30)) == 260, "p99 + 60")
  expect(TapStats.autoHoldDelay(samples: Array(1...100)) == 180, "p99 99 + 60 = 159 → 180")
  expect(TapStats.autoHoldDelay(samples: Array(150...249)) == 308, "p99 248 + 60")
  expect(TapStats.autoHoldDelay(samples: Array(repeating: 500, count: 40)) == 400, "clamp 400")
  let learned = Array(repeating: 200, count: 30)
  expect(TapStats.holdDelay(manual: 300, auto: false, taps: learned) == 300, "Auto off: manual")
  expect(TapStats.holdDelay(manual: 300, auto: true, taps: [100]) == 300, "unlearned: manual")
  expect(TapStats.holdDelay(manual: 300, auto: true, taps: learned) == 260, "Auto on: learned")

}

/// shouldIntercept, ⌥⌘V through HoldMachine, the menu toggle.
private func checkNativeTrigger() {
  // shouldIntercept truth table
  let cmd = CGEventFlags.maskCommand
  let optCmd: CGEventFlags = [.maskCommand, .maskAlternate]
  let set: Set = ["com.apple.Terminal"]
  let table: [(String?, Bool, CGEventFlags, Bool)] = [
    ("com.apple.TextEdit", false, cmd, true),  // normal: ⌘V intercepted
    ("com.apple.TextEdit", false, optCmd, false),  // ⌥⌘V untouched normally
    ("com.apple.TextEdit", false, [.maskCommand, .maskShift], false),
    ("com.apple.Terminal", false, cmd, false),  // native list: never
    ("com.apple.Terminal", true, optCmd, false),  // native list wins over native mode too
    ("com.apple.TextEdit", true, cmd, false),  // native mode: ⌘V untouched
    ("com.apple.TextEdit", true, optCmd, true),  // native mode: ⌥⌘V is the trigger
    ("com.apple.TextEdit", true, [.maskCommand, .maskAlternate, .maskShift], false),
    (nil, false, cmd, true),  // unknown app: intercept as before
  ]
  for (app, mode, mods, want) in table {
    expect(
      KeyTap.shouldIntercept(frontmost: app, nativeSet: set, nativeMode: mode, modifiers: mods)
        == want, "shouldIntercept(\(app ?? "nil"), mode \(mode), \(mods.rawValue)) ≠ \(want)")
  }

  // ⌥⌘V through the same HoldMachine: tap → paste with ⌥⌘ flags; hold → panel;
  // ⌘V in native mode → pass through; releasing ⌥ (or ⌘) counts as "trigger released".
  func run(_ mods: CGEventFlags, _ tail: [HoldMachine.Event]) -> [HoldMachine.Effect] {
    var m = HoldMachine()
    let hit = KeyTap.shouldIntercept(
      frontmost: "com.apple.finder", nativeSet: [], nativeMode: true, modifiers: mods)
    return ([.vDown(trigger: hit, isRepeat: false)] + tail).map { m.handle($0).effect }
  }
  expect(run(optCmd, [.vUp]) == [.startTimer, .pasteNative], "⌥⌘V tap pastes")
  expect(run(optCmd, [.timerFired, .vUp]) == [.startTimer, .openPanel, .none], "⌥⌘V hold opens")
  expect(run(cmd, [.vUp]) == [.none, .none], "native mode: ⌘V passes through")
  let trig = KeyTap.trigger(nativeMode: true)
  expect(trig == optCmd && KeyTap.trigger(nativeMode: false) == cmd, "trigger flags")
  expect(KeyTap.triggerReleased(.maskCommand, trigger: trig), "⌥ up releases ⌥⌘V")
  expect(KeyTap.triggerReleased(.maskAlternate, trigger: trig), "⌘ up releases ⌥⌘V")
  expect(!KeyTap.triggerReleased(optCmd, trigger: trig), "both down: held")
  expect(!KeyTap.triggerReleased([.maskCommand, .maskShift], trigger: cmd), "⌘ still down")
  let posted = KeyTap.pasteEvents(flags: trig)
  expect(
    posted.count == 2 && posted.allSatisfy { $0.flags.contains(optCmd) }
      && posted.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == KeyTap.marker },
    "⌥⌘V tap re-posts ⌥⌘V, tagged")
  expect(
    KeyTap.pasteEvents().allSatisfy { !$0.flags.contains(.maskAlternate) },
    "plain paste has no ⌥")

  // persist throttle: the first write at once, then at most every 30 s
  let s30 = KeyTap.persistEveryNs
  expect(KeyTap.persistDue(now: 5, last: 0), "first sample persists at once")
  expect(!KeyTap.persistDue(now: 1_000 + s30 - 1, last: 1_000), "within 30 s: wait")
  expect(KeyTap.persistDue(now: 1_000 + s30, last: 1_000), "after 30 s: write")

  // menu toggle adds / removes the frontmost app
  expect(Prefs.toggled("a", in: []) == ["a"], "toggle adds")
  expect(Prefs.toggled("a", in: ["b", "a"]) == ["b"], "toggle removes")
}

/// Defaults for existing users are unchanged, and the tap's copies follow the prefs.
private func checkNativePrefsPublished() {
  let d = UserDefaults.standard
  let keys = [
    Prefs.holdDelayKey, Prefs.holdAutoKey, Prefs.nativeModeKey, Prefs.nativePasteAppsKey,
    Prefs.tapDurationsKey,
  ]
  let saved = keys.map { d.object(forKey: $0) }
  defer {
    for (k, v) in zip(keys, saved) { d.set(v, forKey: k) }
    KeyTap.refreshTapPrefs()
  }
  for k in keys { d.removeObject(forKey: k) }
  KeyTap.refreshTapPrefs()
  precondition(
    KeyTap.holdDelayMs.load(ordering: .relaxed) == 300
      && !KeyTap.nativeMode.load(ordering: .relaxed)
      && !KeyTap.nativeApps.withLock { $0.contains("com.apple.Terminal") }
      && KeyTap.nativeApps.withLock { $0.contains("com.utmapp.UTM") },
    "defaults: 300 ms, native mode off, empty list (built-in VMs still native)")

  Prefs.setInts(Array(repeating: 200, count: 30), Prefs.tapDurationsKey)
  KeyTap.refreshTapPrefs()
  precondition(KeyTap.holdDelayMs.load(ordering: .relaxed) == 300, "Auto off: learned ignored")
  d.set(true, forKey: Prefs.holdAutoKey)
  d.set(true, forKey: Prefs.nativeModeKey)
  Prefs.nativePasteApps = ["com.apple.Terminal"]
  KeyTap.refreshTapPrefs()
  precondition(KeyTap.holdDelayMs.load(ordering: .relaxed) == 260, "Auto on: published")
  precondition(KeyTap.nativeMode.load(ordering: .relaxed), "native mode published")
  precondition(KeyTap.nativeApps.withLock { $0.contains("com.apple.Terminal") }, "list published")
}
