// Global keyboard tap (its Cmd+V state machine is in HoldMachine.swift).
import AppKit
import Synchronization
import os

/// Global keyboard tap. Needs Accessibility permission.
///
/// The tap is an active filter: macOS holds every keystroke (and the mouse events queued behind
/// it) until the callback answers. So it runs on its own thread, never the main thread: if the
/// UI stalls (rendering, search, database), system-wide input must not stall with it.
/// All tap state below is touched only on that thread; the main thread talks to it via `onTapThread`.
enum KeyTap {
  /// The keys that type "v", "c" and "x" with ⌘ on the current layout, packed (`KeyLayout.pack`).
  /// Written on the main thread by `KeyLayout.track()`; the tap does one load, no TIS calls.
  static let codes = Atomic<UInt32>(
    KeyLayout.pack(v: KeyLayout.fallback.v, c: KeyLayout.fallback.c))
  static var vKeyCode: CGKeyCode { KeyLayout.unpack(codes.load(ordering: .relaxed)).v }
  static var cKeyCode: CGKeyCode { KeyLayout.unpack(codes.load(ordering: .relaxed)).c }
  static var xKeyCode: CGKeyCode { KeyLayout.unpack(codes.load(ordering: .relaxed)).x }
  /// The key that types "z" with ⌘ (global ⌘⌥Z undo, T18).
  static let zKeyCode = Atomic<UInt16>(6)
  /// Until when (`nowNs`) the global ⌘⌥Z is Kopumi's undo; 0 = no undo pending, apps get it.
  static let undoUntil = Atomic<UInt64>(0)
  static func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
  @MainActor static var onUndo: () -> Void = {}

  /// Tap thread: whether this key-down is the global undo chord inside its window. Pure for checks.
  static func isGlobalUndo(
    keyCode: Int64, flags: CGEventFlags, autorepeat: Bool, zKey: UInt16, pending: Bool
  ) -> Bool {
    keyCode == Int64(zKey) && !autorepeat && pending
      && flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        == [.maskCommand, .maskAlternate]
  }
  /// Tag on our synthetic events so the tap lets them through untouched.
  static let marker: Int64 = 0x4B4F_5055  // "KOPU"
  /// Apps that read Cmd+V themselves (VMs, remote desktops): the tap never intercepts there, and a
  /// paste from history only fills the clipboard. Ids past the first four are best-known, unverified.
  static let builtInPassthrough: Set<String> = [
    "com.parallels.desktop.console", "com.vmware.fusion", "com.utmapp.UTM",
    "com.microsoft.rdc.macos", "com.citrix.receiver.icaviewer.mac", "com.p5sys.jump.mac.viewer",
    "com.edovia.screens5", "com.teamviewer.TeamViewer", "com.philandro.anydesk",
    "com.realvnc.vncviewer", "codes.rambo.VirtualBuddy",
  ]
  /// Built-in ∪ the user's list. Set on the main thread (`refreshTapPrefs`), read on any thread.
  static let passthrough = Mutex<Set<String>>(builtInPassthrough)
  static func isPassthrough(_ app: String?) -> Bool {
    guard let app else { return false }
    return passthrough.withLock { $0.contains(app) }
  }
  /// Where the tap never intercepts ⌘V: `passthrough` ∪ the user's "Pure native ⌘V" list.
  /// Set on the main thread (`refreshTapPrefs`), read by the tap.
  static let nativeApps = Mutex<Set<String>>(builtInPassthrough)
  /// Global "Native ⌘V mode": ⌘V is never intercepted, ⌥⌘V is the trigger instead.
  static let nativeMode = Atomic<Bool>(false)
  /// The hold delay in force (manual or Auto), published so the tap never reads UserDefaults.
  static let holdDelayMs = Atomic<Int>(300)

  @MainActor static var onHold: () -> Void = {}
  /// T16: ⌘V went down in app `pid` (frontmost at that moment) at `vDownNs` (CLOCK_UPTIME_RAW):
  /// prewarm the panel. A tap (or another key) ending the hold cancels it.
  @MainActor static var onPrewarm: (_ pid: pid_t, _ vDownNs: UInt64) -> Void = { _, _ in }
  @MainActor static var onCancelPrewarm: () -> Void = {}
  /// Hold-to-cycle (T15): move the highlight by n (0 = arm on the current row), paste it
  /// (`true` = plain), or forget the arm. Sent in order (main queue FIFO), never awaited.
  @MainActor static var onStep: (Int) -> Void = { _ in }
  @MainActor static var onCommit: (Bool) -> Void = { _ in }
  @MainActor static var onDisarm: () -> Void = {}
  /// A plain Cmd+C or Cmd+X at system uptime `at` in `app` (frontmost at the key press, not when
  /// the pasteboard is read); `double` on the second Cmd+C of a quick pair.
  @MainActor static var onCopy: (_ app: String?, _ at: TimeInterval, _ double: Bool) -> Void = {
    _, _, _ in
  }

  // Tap-thread state.
  nonisolated(unsafe) private static var port: CFMachPort?
  nonisolated(unsafe) private static var loop: CFRunLoop?
  nonisolated(unsafe) private static var machine = HoldMachine()
  nonisolated(unsafe) private static var copyTap = DoubleTap()
  nonisolated(unsafe) private static var holdTimer: CFRunLoopTimer?
  nonisolated(unsafe) private static var holdSpan: OSSignpostIntervalState?
  /// Whether ⌘ is down, as last seen by the tap.
  nonisolated(unsafe) private static var cmdDown = false
  nonisolated(unsafe) static var replay = ReplayQueue<CGEvent>()
  /// The chord of the pending decision (⌘ or ⌥⌘), and its V-down time (ns, CLOCK_UPTIME_RAW).
  nonisolated(unsafe) private static var pendingTrigger = CGEventFlags.maskCommand
  nonisolated(unsafe) private static var vDownAt: UInt64 = 0
  nonisolated(unsafe) private static var tapSpan: OSSignpostIntervalState?
  /// V-down → paste posted, and V-down → V-up of taps. Seeded from defaults by `start()`.
  nonisolated(unsafe) private static var latency = SampleRing()
  nonisolated(unsafe) private static var tapDurations = SampleRing()
  nonisolated(unsafe) private static var lastPersist: UInt64 = 0
  nonisolated(unsafe) private static var persistTimer: CFRunLoopTimer?
  /// Frontmost app (bundle id, pid), written on the main thread by a workspace notification, read
  /// on the tap thread.
  static let frontmost = Mutex<(bundle: String?, pid: pid_t)>((nil, 0))
  nonisolated(unsafe) private static var fuse = TapFuse()
  /// Set once macOS keeps timing the tap out: Kopumi stops intercepting so input stays native.
  static let gaveUp = Atomic<Bool>(false)
  /// Keeps App Nap from throttling the hold timer, only while ⌘ is down or the panel is open.
  @MainActor private static var activity: NSObjectProtocol?
  @MainActor static var cmdHeld = false { didSet { updateActivity() } }
  @MainActor static var panelOpen = false { didSet { updateActivity() } }
  private static let log = Logger(subsystem: "com.daliys.kopumi", category: "keytap")
  static let signposter = OSSignposter(subsystem: "com.daliys.kopumi", category: "capture")

  /// Creates the tap and its thread. False without Accessibility access (call again later).
  /// Safe to call again: an existing tap is re-enabled on its thread, never created twice.
  @MainActor
  static func start() -> Bool {
    if port != nil {
      reenable(countFuse: false)
      return true
    }
    let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) {
      $0 | 1 << $1.rawValue
    }
    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: callback,
        userInfo: nil)
    else { return false }
    port = tap
    // before the thread starts, so the tap thread never reads UserDefaults
    latency = SampleRing(Prefs.ints(Prefs.tapLatencyKey))
    tapDurations = SampleRing(Prefs.ints(Prefs.tapDurationsKey))
    quitWhenExecutableReplaced()
    trackFrontmostApp()
    let thread = Thread {
      KeyTap.loop = CFRunLoopGetCurrent()
      if let port = KeyTap.port {
        CFRunLoopAddSource(
          CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
      }
      CFRunLoopRun()
    }
    thread.name = "Kopumi key tap"
    thread.qualityOfService = .userInteractive
    thread.start()
    return true
  }

  /// Main thread: whether the tap exists and macOS has it enabled.
  @MainActor static var isEnabled: Bool { port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

  /// "Restart Keyboard Hook": forget the timeouts and turn the tap back on (or create it).
  /// Does nothing without Accessibility access: an untrusted tap would only stall input.
  @MainActor static func restart(trusted: Bool = AXIsProcessTrusted()) {
    guard trusted else { return }
    onTapThread { fuse = TapFuse() }  // runs before start()'s re-enable: blocks run in order
    gaveUp.store(false, ordering: .relaxed)
    _ = start()
  }

  /// Main thread: ticks in a row the watchdog saw the tap off. One tick may be macOS mid-timeout
  /// (the callback re-enables it and counts the fuse itself), so act only from the second.
  @MainActor private(set) static var offTicks = 0
  /// For the health state: the tap exists and wasn't off for two ticks in a row.
  @MainActor static var running: Bool { port != nil && offTicks < 2 }

  /// The watchdog's rule, pure so it's checked: never after giving up, never without AX, never
  /// on the first tick off (that timeout is the callback's to count).
  static func shouldRevive(gaveUp: Bool, offTicks: Int, trusted: @autoclosure () -> Bool) -> Bool {
    !gaveUp && offTicks >= 2 && trusted()
  }

  /// Main thread, every tick: macOS can turn a tap off without telling the callback. Each revival
  /// counts on the same fuse as a timeout, so it can never loop.
  @MainActor static func watchdog() {
    guard port != nil else { return }
    offTicks = isEnabled ? 0 : offTicks + 1
    guard
      shouldRevive(
        gaveUp: gaveUp.load(ordering: .relaxed), offTicks: offTicks, trusted: AXIsProcessTrusted())
    else { return }
    reenable(countFuse: true)
  }

  /// Turns the existing tap back on, on the tap thread, unless Kopumi gave up on it meanwhile.
  private static func reenable(countFuse: Bool) {
    onTapThread {
      guard let port, !gaveUp.load(ordering: .relaxed), !CGEvent.tapIsEnabled(tap: port) else {
        return
      }
      if countFuse, fuse.trip(at: ProcessInfo.processInfo.systemUptime) {
        gaveUp.store(true, ordering: .relaxed)
        log.fault("key tap keeps turning off; leaving it off so system input stays responsive")
        return
      }
      log.error("key tap was off, re-enabling")
      CGEvent.tapEnable(tap: port, enable: true)
    }
  }

  /// Two scopes nest (⌘ held, panel open): the activity runs while either is on. Idempotent
  /// flags instead of begin/end calls, so a missed ⌘ key-up can't unbalance it for good.
  @MainActor private static func updateActivity() {
    let want = cmdHeld || panelOpen
    if want, activity == nil {
      activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .latencyCritical],
        reason: "⌘ is down or the panel is open: the ⌘V hold timer must fire on time")
    } else if !want, let a = activity {
      ProcessInfo.processInfo.endActivity(a)
      activity = nil
    }
  }

  nonisolated(unsafe) private static var executableWatch: DispatchSourceFileSystemObject?

  /// A rebuild or update deletes the app bundle under the running process. macOS then stops
  /// trusting this process ("Sender is prohibited from synthesizing events") while its tap is
  /// still installed, and every keystroke system-wide waits for the tap timeout. The stale
  /// process is useless anyway, so the moment its executable goes away: tap off, quit.
  private static func quitWhenExecutableReplaced() {
    guard let path = Bundle.main.executablePath else { return }
    executableWatch = watchFileGone(path) {
      executableWatch?.cancel()  // one-shot
      gaveUp.store(true, ordering: .relaxed)  // the watchdog must not turn it back on
      if let port { CGEvent.tapEnable(tap: port, enable: false) }
      log.fault("executable was deleted or replaced on disk; quitting so input stays responsive")
      DispatchQueue.main.async { NSApp.terminate(nil) }
    }
  }

  /// Calls `handler` (off the main thread) when the file at `path` is deleted or replaced.
  static func watchFileGone(_ path: String, handler: @escaping @Sendable () -> Void)
    -> DispatchSourceFileSystemObject?
  {
    let fd = open(path, O_EVTONLY)
    guard fd >= 0 else { return nil }
    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: [.delete, .rename], queue: .global(qos: .userInteractive))
    source.setEventHandler(handler: handler)
    source.setCancelHandler { close(fd) }
    source.resume()
    return source
  }

  /// The C callback macOS calls on the tap thread. Declared here, not inside `start()`: a closure
  /// written in a @MainActor function is main-actor isolated, and Swift traps when it runs elsewhere.
  static let callback: CGEventTapCallBack = { _, type, event, _ in KeyTap.handle(type, event) }

  /// Runs on the tap thread for every key event. Must answer fast and never wait on the main thread.
  private static func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    let pass = Unmanaged.passUnretained(event)
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      // os_log, never print(): a write to an undrained stdout pipe could block this thread,
      // and while it's blocked every keystroke in the system waits.
      // Key events were missed while disabled (maybe the V key-up), so forget any half-seen
      // ⌘V: otherwise the hold timer could open the panel unasked and keep swallowing V.
      if case .open = machine.state { toMain { onDisarm() } }
      toMain { onCancelPrewarm() }  // a half-seen hold won't open the panel
      machine.reset(lostEvents: true)
      cancelHoldTimer()
      endTapSpan("reset")
      setCmdDown(false)  // the ⌘ key-up may have been missed too
      afterCallback { flushReplay(paste: !queuedGate) }  // keys typed behind a ⌘V are never lost
      // An untrusted process (permission revoked, bundle replaced) can never answer in time:
      // re-enabling would only stall input again.
      if type == .tapDisabledByTimeout,
        !AXIsProcessTrusted() || fuse.trip(at: ProcessInfo.processInfo.systemUptime)
      {
        gaveUp.store(true, ordering: .relaxed)
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
        log.fault("key tap kept timing out; leaving it off so system input stays responsive")
        return pass
      }
      log.error(
        "key tap disabled by macOS (\(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)), re-enabling"
      )
      if let port { CGEvent.tapEnable(tap: port, enable: true) }
      return pass
    }
    guard event.getIntegerValueField(.eventSourceUserData) != marker else { return pass }
    if replay.armed, type == .keyDown || type == .keyUp, let copy = event.copy() {
      // full: don't wait (a queued paste waits for main: an early ⌘V would paste a stale item)
      if replay.hold(copy), !queuedGate { afterCallback { flushReplay() } }
      return nil  // goes out after the paste, in order
    }
    if type == .flagsChanged { setCmdDown(event.flags.contains(.maskCommand)) }
    // ⌘⌥Z is swallowed only while an undo is pending (≤ 8 s); otherwise the app gets it.
    if type == .keyDown,
      isGlobalUndo(
        keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags,
        autorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
        zKey: zKeyCode.load(ordering: .relaxed),
        pending: nowNs() <= undoUntil.load(ordering: .relaxed))
    {
      undoUntil.store(0, ordering: .relaxed)
      toMain { onUndo() }
      return nil
    }
    // T30: the queue chord, Esc, ⌘Z (observed only); T31: transform chords (swallowed)
    if type == .keyDown { observeQueueKey(event, panel: machine.panelVisible) }
    if chordKey(type, event, busy: machine.panelVisible || machine.state != .idle) { return nil }
    guard let e = Self.event(type, event) else { return pass }
    if type == .keyDown, isPlainCmd(cKeyCode, event) || isPlainCmd(xKeyCode, event) {
      let at = ProcessInfo.processInfo.systemUptime
      let app = frontmost.withLock { $0.bundle }
      let double = isPlainCmd(cKeyCode, event) && copyTap.press(at: at)
      // observe only: the copy itself always goes through, and nothing here waits on main
      Task { @MainActor in onCopy(app, at, double) }
    }
    return feed(e, event) ? nil : pass
  }

  private static func modifiers(_ e: CGEvent) -> CGEventFlags {
    e.flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
  }

  /// Tap thread: ⌘ went down or up. Hops to main (FIFO, so down/up stay in order) only on a change.
  private static func setCmdDown(_ down: Bool) {
    guard down != cmdDown else { return }
    cmdDown = down
    DispatchQueue.main.async { MainActor.assumeIsolated { cmdHeld = down } }
  }

  static func isPlainCmd(_ key: CGKeyCode, _ e: CGEvent) -> Bool {
    e.getIntegerValueField(.keyboardEventKeycode) == Int64(key)
      && modifiers(e) == .maskCommand && e.getIntegerValueField(.keyboardEventAutorepeat) == 0
  }

  private static func event(_ type: CGEventType, _ event: CGEvent) -> HoldMachine.Event? {
    let isV = event.getIntegerValueField(.keyboardEventKeycode) == Int64(vKeyCode)
    switch type {
    case .keyDown where isV:
      let app = frontmost.withLock { $0.bundle }
      let mods = modifiers(event)
      return .vDown(
        trigger: shouldIntercept(
          frontmost: app, nativeSet: nativeApps.withLock { $0 },
          nativeMode: nativeMode.load(ordering: .relaxed), modifiers: mods.subtracting(.maskShift)),
        isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
        shift: mods.contains(.maskShift))
    case .keyUp where isV: return .vUp
    case .keyDown: return .otherKeyDown
    case .flagsChanged where triggerReleased(event.flags, trigger: pendingTrigger):
      // ⌥ left down = plain text (unless ⌥ is part of the trigger: native mode's ⌥⌘V)
      return .cmdReleased(
        option: event.flags.contains(.maskAlternate) && !pendingTrigger.contains(.maskAlternate))
    default: return nil
    }
  }

  /// Tap thread only. Returns whether to swallow the event.
  private static func feed(_ e: HoldMachine.Event, _ event: CGEvent? = nil) -> Bool {
    let (swallow, effect) = machine.handle(e, at: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
    switch effect {
    case .none: break
    case .startTimer:
      pendingTrigger = event.map(modifiers) ?? .maskCommand  // intercepted: exactly the trigger
      vDownAt = event.map { uptimeNs($0.timestamp) } ?? 0
      endTapSpan("replaced")
      tapSpan = signposter.beginInterval("tapPaste")
      startHoldTimer()
      let (pid, at) = (frontmost.withLock { $0.pid }, vDownAt)  // the one extra tap-thread read
      toMain { onPrewarm(pid, at) }
    case .pasteNative:
      toMain { onCancelPrewarm() }
      // a V-up ended it: that's a tap's own duration, for Auto
      if e == .vUp, let up = event.map({ uptimeNs($0.timestamp) }), vDownAt > 0, up > vDownAt {
        let ms = Int((up - vDownAt) / 1_000_000)
        // a near-miss hold isn't a tap: counting it would ratchet Auto up to its 400 ms clamp
        if ms < holdDelayMs.load(ordering: .relaxed) - 30 { tapDurations.add(ms) }
      }
      if queueOn {
        pasteCleaned(queued: true)  // T30: the next queued item, then ⌘V
      } else if Paster.cleanPending.withLock({ $0 != nil }) {
        pasteCleaned()
      } else {
        afterCallback { postTapPaste() }  // never post while macOS waits on us
      }
    // ponytail: keys typed behind the ⌘V paste natively, uncleaned (rare); clean there too if missed
    case .pasteNativeThenReplay:
      toMain { onCancelPrewarm() }
      if queueOn, let copy = event?.copy() {  // T30: main writes the item first, the key waits
        pasteCleaned(queued: true)
        _ = replay.hold(copy)
        break
      }
      if let copy = event?.copy() { replay.arm(copy) }
      afterCallback { if replay.armed { flushReplay() } else { postTapPaste() } }
    case .openPanel:
      endTapSpan("hold")
      vDownAt = 0
      Task { @MainActor in onHold() }
    case .step(let n):
      if n == 0, let event { pendingTrigger = modifiers(event) }  // armed in the open panel
      toMain { onStep(n) }
    case .commit(let plain): toMain { onCommit(plain) }
    case .disarm: toMain { onDisarm() }
    }
    return swallow
  }

  /// An event's timestamp as ns of CLOCK_UPTIME_RAW (0 stays 0: synthetic, unmeasurable).
  private static func uptimeNs(_ ts: CGEventTimestamp) -> UInt64 {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return eventUptimeNs(
      ts, nowNs: clock_gettime_nsec_np(CLOCK_UPTIME_RAW), nowTicks: mach_absolute_time(),
      numer: tb.numer, denom: tb.denom)
  }

  private static func endTapSpan(_ how: StaticString) {
    if let span = tapSpan { signposter.endInterval("tapPaste", span, "\(how)") }
    tapSpan = nil
  }

  /// Tap thread: the paste a tap decided, with the trigger's own flags (⌥⌘V stays ⌥⌘V for
  /// Finder's "Move item here"). Records the latency the tap added: V-down → this post.
  private static func postTapPaste() {
    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    if vDownAt > 0, now > vDownAt {
      let ms = Int((now - vDownAt) / 1_000_000)
      if ms < 2000 { latency.add(ms) }  // a stale timestamp is no measurement
    }
    vDownAt = 0
    endTapSpan("pasted")
    postPaste(flags: pendingTrigger)
    persistStats(now: now)
  }

  /// At most every 30 s: copy the rings to UserDefaults on main (on-device only, never synced).
  /// A skipped write is caught up by one timer at the end of the window, so nothing is left behind.
  private static func persistStats(now: UInt64) {
    guard persistDue(now: now, last: lastPersist) else {
      guard persistTimer == nil else { return }
      let wait = Double(lastPersist &+ persistEveryNs &- now) / 1e9
      let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + wait, 0, 0, 0) {
        _ in
        persistTimer = nil
        persistStats(now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
      }
      CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
      persistTimer = timer
      return
    }
    lastPersist = now
    let (l, t) = (latency.samples, tapDurations.samples)
    Task { @MainActor in
      Prefs.setInts(l, Prefs.tapLatencyKey)
      Prefs.setInts(t, Prefs.tapDurationsKey)
    }
  }

  /// One-shot timer on the tap thread's run loop; a new press replaces a pending one.
  /// Signposted ("hold"): the interval is the real delay, its end message the lateness.
  private static func startHoldTimer() {
    cancelHoldTimer()
    let fire = CFAbsoluteTimeGetCurrent() + Double(holdDelayMs.load(ordering: .relaxed)) / 1000
    holdSpan = signposter.beginInterval("hold")
    let timer = CFRunLoopTimerCreateWithHandler(nil, fire, 0, 0, 0) { _ in
      if let span = holdSpan {
        let late = Int((CFAbsoluteTimeGetCurrent() - fire) * 1000)
        signposter.endInterval("hold", span, "fired, late \(late) ms")
        holdSpan = nil
      }
      _ = KeyTap.feed(.timerFired)
    }
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
    holdTimer = timer
  }

  private static func cancelHoldTimer() {
    if let holdTimer { CFRunLoopTimerInvalidate(holdTimer) }
    if let span = holdSpan { signposter.endInterval("hold", span, "cancelled") }
    holdSpan = nil
  }

  /// Tap thread only: the paste, then the keys typed behind it, tagged so the tap lets them pass.
  /// Copies keep their original flags (⌘ neither added nor stripped). True if it pasted.
  @discardableResult static func flushReplay(paste: Bool = true) -> Bool {
    if let g = cleanGate {  // a paste going out now: main mustn't write the clipboard after it
      (cleanGate, queuedGate) = (nil, false)
      _ = g.take()
    }
    let steps = replay.flush()
    for step in steps {
      switch step {
      case .paste: if paste { postTapPaste() }
      case .replay(let e):
        e.setIntegerValueField(.eventSourceUserData, value: marker)
        e.post(tap: .cgSessionEventTap)
      }
    }
    return paste && !steps.isEmpty  // a flush starts with the paste whenever it has steps
  }

  /// T21's quick ⌘V on a copied link with trackers (matched at capture): main writes the cleaned
  /// string, then ⌘V goes out from this thread, keys typed meanwhile behind it. The tap never waits
  /// on main: if main hasn't answered in 150 ms, the copy as it is gets pasted instead.
  /// T30 `queued`: main writes the next queued item; if it stalls 500 ms, that ⌘V is dropped
  /// rather than pasting a stale item.
  private static func pasteCleaned(queued: Bool = false) {
    let gate = CleanGate()
    (cleanGate, queuedGate) = (gate, queued)
    replay.armEmpty()
    toMain {
      if queued {  // T30: gate taken after the pop gap; a Tab only after a ⌘V that went out
        return PasteQueue.shared.tapPaste(take: gate.take) { tab in
          onTapThread {
            guard flushReplay(), tab else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { postTab() }
          }
        }
      }
      guard gate.take() else { return }
      Paster.writeCleanPending()
      onTapThread { flushReplay() }
    }
    let fallback = CFRunLoopTimerCreateWithHandler(
      nil, CFAbsoluteTimeGetCurrent() + (queued ? 0.5 : 0.15), 0, 0, 0
    ) { _ in if gate.take() { flushReplay(paste: !queued) } }
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), fallback, .commonModes)
  }
  nonisolated(unsafe) static var cleanGate: CleanGate?
  nonisolated(unsafe) static var queuedGate = false  // that gate is a queued paste (T30)

  /// Called when the panel closes, so a lost V key-up can never leave Cmd+V stuck.
  @MainActor static func reset() { onTapThread { machine.reset() } }

  /// The panel opened or closed: ⌘V in the open panel arms cycling instead of pasting.
  @MainActor static func setPanelVisible(_ visible: Bool) {
    onTapThread { machine.panelVisible = visible }
  }

  /// Tap thread → main, FIFO, so a step always lands before the commit that follows it.
  private static func toMain(_ work: @escaping @MainActor () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(work) }
  }

  /// `@Sendable` keeps the block nonisolated even when the caller is on the main actor.
  /// A no-op until the tap thread has started (that thread enables the tap itself).
  static func onTapThread(_ work: @escaping @Sendable () -> Void) {
    guard let loop else { return }
    CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
    CFRunLoopWakeUp(loop)
  }

  @MainActor private static func trackFrontmostApp() {
    let update: @Sendable () -> Void = {
      let app = NSWorkspace.shared.frontmostApplication
      frontmost.withLock { $0 = (app?.bundleIdentifier, app?.processIdentifier ?? 0) }
    }
    update()
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { _ in update() }
  }

  /// Main thread: publish the tap's prefs (lists, native mode, hold delay) now and whenever
  /// defaults change.
  @MainActor static func trackTapPrefs() {
    let update: @Sendable () -> Void = { refreshTapPrefs() }
    update()
    // queue nil + async hop: with `queue: .main`, a defaults write on another thread would block
    // until main ran this, and deadlock if main were waiting on that thread.
    NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: nil, queue: nil
    ) { _ in DispatchQueue.main.async(execute: update) }
  }

  static func refreshTapPrefs() {
    let merged = builtInPassthrough.union(Prefs.passthroughApps)
    passthrough.withLock { $0 = merged }
    let native = merged.union(Prefs.nativePasteApps)
    nativeApps.withLock { $0 = native }
    nativeMode.store(Prefs.nativeMode, ordering: .relaxed)
    holdDelayMs.store(Prefs.holdDelayMs, ordering: .relaxed)
    queueChord.store(Prefs.queueChord, ordering: .relaxed)
  }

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

  /// Runs `work` on the tap thread right after the current callback has returned.
  private static func afterCallback(_ work: @escaping @Sendable () -> Void) {
    let current = CFRunLoopGetCurrent()
    CFRunLoopPerformBlock(current, CFRunLoopMode.commonModes.rawValue, work)
    CFRunLoopWakeUp(current)
  }
}
