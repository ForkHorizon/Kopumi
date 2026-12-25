// T34: hold ⌘C. The copy always goes through at once; still held after the delay, the panel opens
// with the actions for what was just copied. The pure machine, its tap-thread half and the wait
// for the copy to land.
import AppKit
import KopumiCore
import Synchronization

/// ⌘C down → still held after the delay → open the actions. Never swallows a fresh key-down: only
/// the autorepeats of a held ⌘C, so the app copies once.
struct CopyHoldMachine {
  enum Event: Equatable {
    case cDown(cmdOnly: Bool, isRepeat: Bool)
    case cUp, cmdReleased, otherKeyDown, timerFired
    case merged  // the second ⌘C of a double one: it merges, so no actions on top
  }
  enum Effect: Equatable { case none, startTimer, cancelTimer, openActions }
  /// `opened`: the actions were asked for (or the copy merged) and C is still down.
  enum State: Equatable { case idle, pending, opened }
  private(set) var state = State.idle

  mutating func handle(_ e: Event) -> (swallow: Bool, effect: Effect) {
    switch (state, e) {
    case (_, .cDown(cmdOnly: true, isRepeat: false)):  // also after a lost key-up
      state = .pending
      return (false, .startTimer)
    case (.idle, _): return (false, .none)
    case (_, .cDown(_, isRepeat: true)): return (true, .none)
    case (.pending, .timerFired):
      state = .opened
      return (false, .openActions)
    case (.pending, .merged):
      state = .opened
      return (false, .cancelTimer)
    // ⌘ up before C: C still repeats, and those would type "ccc" into the search field (or over
    // the selection). Only repeats of this same hold: a fresh C always passes.
    case (.opened, .cmdReleased), (.opened, .timerFired): return (false, .none)
    default:  // C or ⌘ up, or any other key
      let was = state
      state = .idle
      return (false, was == .pending ? .cancelTimer : .none)
    }
  }
}

extension KeyTap {
  /// The delay in force, published so the tap never reads UserDefaults.
  static let copyHoldMs = Atomic<Int>(400)
  /// ⌘C was held in app `pid`; `pressAt`: when it went down (system uptime).
  @MainActor static var onCopyHold: (_ pid: pid_t, _ pressAt: TimeInterval) -> Void = { _, _ in }

  // Tap-thread state.
  nonisolated(unsafe) private static var copyMachine = CopyHoldMachine()
  nonisolated(unsafe) private static var copyTimer: CFRunLoopTimer?
  nonisolated(unsafe) private static var copyPress: (pid: pid_t, at: TimeInterval) = (0, 0)

  /// Tap thread, every key event: whether to swallow it (a held ⌘C's autorepeat). `busy`: the
  /// panel is open or a ⌘V is being decided.
  static func copyHold(
    _ type: CGEventType, _ e: CGEvent, busy: Bool, secure: () -> Bool = SecureInput.isOn
  ) -> Bool {
    if copyTextKey(type, e) { return true }
    let isC = e.getIntegerValueField(.keyboardEventKeycode) == Int64(cKeyCode)
    let isRepeat = e.getIntegerValueField(.keyboardEventAutorepeat) != 0
    switch type {
    case .keyDown where isC:
      let (app, pid) = frontmost.withLock { $0 }
      let hold =
        isPlainCmd(cKeyCode, e)
        && chordAllowed(
          busy: busy || PasteQueue.isRunning.load(ordering: .relaxed), app: app,
          passthrough: isPassthrough, secure: secure)
      if hold { copyPress = (pid, ProcessInfo.processInfo.systemUptime) }
      return feedCopy(.cDown(cmdOnly: hold, isRepeat: isRepeat))
    case .keyUp where isC: return feedCopy(.cUp)
    case .keyDown: return feedCopy(.otherKeyDown)
    case .flagsChanged where !e.flags.contains(.maskCommand): return feedCopy(.cmdReleased)
    default: return false
    }
  }

  private static func feedCopy(_ e: CopyHoldMachine.Event) -> Bool {
    let (swallow, effect) = copyMachine.handle(e)
    switch effect {
    case .none: break
    case .startTimer:
      cancelCopyTimer()
      let fire = CFAbsoluteTimeGetCurrent() + Double(copyHoldMs.load(ordering: .relaxed)) / 1000
      let timer = CFRunLoopTimerCreateWithHandler(nil, fire, 0, 0, 0) { _ in
        _ = feedCopy(.timerFired)
      }
      CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .commonModes)
      copyTimer = timer
    case .cancelTimer: cancelCopyTimer()
    case .openActions:
      let (pid, at) = copyPress
      Task { @MainActor in onCopyHold(pid, at) }
    }
    return swallow
  }

  /// Tap thread: a double ⌘C.
  static func mergeCopyHold() { _ = feedCopy(.merged) }

  /// Tap thread: key events were missed.
  static func resetCopyHold() {
    cancelCopyTimer()
    copyTextDown = false
    copyMachine = CopyHoldMachine()
  }

  private static func cancelCopyTimer() {
    if let copyTimer { CFRunLoopTimerInvalidate(copyTimer) }
    copyTimer = nil
  }
}

// MARK: - The copy that was held

extension Watcher {
  enum Landed: Equatable {
    case clip(String)
    /// Something was copied, but Kopumi doesn't keep it (a password manager, paused, …).
    case notSaved
    case nothing
  }

  /// The clip the ⌘C at `pressAt` stored. Slow apps write late: looks every 25 ms for `wait` more
  /// seconds. Only what landed after the press counts, never an older clip.
  /// ponytail: "landed" is when the Watcher saw it, so a menu copy made under 1 s before the press
  /// (its idle poll) can count when this ⌘C copied nothing; a changeCount read in the tap would
  /// tell, but the tap must never wait on the pasteboard server.
  func landed(since pressAt: TimeInterval, wait: TimeInterval = Prefs.copyLandSeconds) async
    -> Landed
  {
    let end = ProcessInfo.processInfo.systemUptime + wait
    while true {
      tick()
      await settled()  // until what tick() saw is stored
      if let c = captures.last, c.storedAt >= pressAt { return .clip(c.id) }
      // Kopumi's own paste, copied again: dropped as an echo, but this hold wants its actions
      if var e = echoed, e.at >= pressAt {
        echoed = nil
        e.snap.echoes = []
        if let id = await capturer.ingest(e.snap)?.id {
          onChange()
          return .clip(id)
        }
      }
      if ProcessInfo.processInfo.systemUptime >= end {
        return lastSeenAt >= pressAt ? .notSaved : .nothing
      }
      try? await Task.sleep(for: .milliseconds(25))
    }
  }
}

@MainActor
enum CopyHold {
  /// ⌘C held: the panel in Actions mode on that copy, or a quiet word when there's nothing new.
  static func open(pid: pid_t, pressAt: TimeInterval, watcher: Watcher, panel: PanelController)
    async
  {
    // read while the app still has the keyboard; off main (AX can block)
    async let edit = Task.detached(priority: .userInitiated) { EditTarget.read(pid: pid) }.value
    let landed = await watcher.landed(since: pressAt)
    let target = await edit
    // a slow save, and the user is elsewhere by now: no panel over another app
    guard KeyTap.frontmost.withLock({ $0.pid }) == pid else { return }
    switch landed {
    case .clip(let id): panel.showActions(clipId: id, edit: target)
    case .notSaved: Toast.showAtCaret(text: "Kopumi doesn't keep this copy", subtitle: nil)
    case .nothing: Toast.showAtCaret(text: "Nothing new copied", subtitle: nil)
    }
  }
}
