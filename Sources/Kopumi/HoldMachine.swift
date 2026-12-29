// The Cmd+V tap-vs-hold state machine and the replay queue: pure, so `--check` can drive them.
// Also the tap's small helpers CleanGate and TapFuse.
import Foundation
import Synchronization

/// Cmd+V: quick tap = native paste, hold = open the panel. Pure state machine so it can be checked.
/// The trigger is ⌘V, or ⌥⌘V in native mode (`KeyTap.shouldIntercept` decides `trigger`).
/// Hold-to-cycle (T15): with the panel open and ⌘ still down, V steps down, ⇧V up, and releasing
/// ⌘ pastes the highlighted clip, but only after at least one step.
struct HoldMachine {
  enum Event: Equatable {
    /// `trigger`: V with the trigger modifiers (⇧ aside, see `shift`), in an app where Kopumi
    /// intercepts.
    case vDown(trigger: Bool, isRepeat: Bool, shift: Bool = false)
    /// The trigger modifiers are no longer all down; `option`: ⌥ still held (paste plain).
    case cmdReleased(option: Bool)
    case vUp, otherKeyDown, timerFired
  }
  enum Effect: Equatable {
    case none, startTimer, pasteNative, pasteNativeThenReplay, openPanel
    case step(Int)
    case commit(forcePlain: Bool)
    case disarm
  }
  /// `open`: panel open, trigger still held; `armed` once a step was taken (⌘ up then pastes).
  enum State: Equatable {
    case idle, pending, holding
    case open(armed: Bool)
  }

  private(set) var state = State.idle
  /// Set by the tap from `PanelController.show()`/`hide()`: ⌘V in the open panel arms cycling.
  var panelVisible = false
  /// A V-down swallowed while `.open`: its V-up is swallowed too, even after leaving `.open`.
  private var vHeld = false
  private var openedAt: UInt64 = 0
  private var lastStep: UInt64 = 0
  static let doubleVGuardNs: UInt64 = 80_000_000  // habitual double-V right after the panel opens
  static let repeatEveryNs: UInt64 = 1_000_000_000 / 12  // autorepeat: at most 12 steps/s

  /// `lostEvents`: the tap was off, so a V-up may never come. Otherwise (the panel closed) a V
  /// still held stays swallowed until its key-up: its repeats would each be a native paste.
  mutating func reset(lostEvents: Bool = false) {
    if state == .pending || state == .holding { vHeld = true }
    state = .idle
    if lostEvents { vHeld = false }
  }

  /// Whether to swallow the event, and what to do about it. `t`: now, in ns (any monotonic clock).
  mutating func handle(_ e: Event, at t: UInt64 = 0) -> (swallow: Bool, effect: Effect) {
    switch (state, e) {
    // ⌘V in the open panel (after a search): cycle from the current row, never paste the
    // clipboard into the search field.
    case (.idle, .vDown(trigger: true, isRepeat: false, shift: false)) where panelVisible:
      state = .open(armed: true)
      (openedAt, lastStep, vHeld) = (t, t, true)
      return (true, .step(0))
    case (.idle, .vDown(trigger: true, isRepeat: false, shift: false)):
      state = .pending
      vHeld = false  // a new V-down: any older one's V-up was lost
      return (true, .startTimer)
    case (.idle, .vUp) where vHeld:
      vHeld = false
      return (true, .none)
    case (.idle, .vDown(_, isRepeat: true, _)) where vHeld:  // ⌘ up with V held: no stray "vvv"
      return (true, .none)
    case (.idle, .vDown):
      vHeld = false  // a new V-down: any older one's V-up was lost
      return (false, .none)
    case (.idle, _):
      return (false, .none)
    case (.pending, .vDown):  // autorepeat while deciding
      return (true, .none)
    case (.pending, .vUp):
      state = .idle
      return (true, .pasteNative)
    case (.pending, .cmdReleased):
      state = .idle
      return (false, .pasteNative)
    // ⌘V then a quick ⏎: the key waits and goes out after the paste, so Slack never sends first.
    case (.pending, .otherKeyDown):
      state = .idle
      return (true, .pasteNativeThenReplay)
    case (.pending, .timerFired):
      state = .holding
      openedAt = t
      return (false, .openPanel)
    case (.holding, .vDown):
      return (true, .none)
    case (.holding, .cmdReleased):  // ⌘ up before V: the panel stays, no cycling; V-up swallowed
      state = .idle
      vHeld = true
      return (false, .none)
    case (.holding, .vUp):
      state = .open(armed: false)
      return (true, .none)
    case (.holding, _):
      return (false, .none)
    case (.open, _):
      return handleOpen(e, at: t)
    }
  }

  /// Panel open, trigger held: V steps, ⌘ up pastes (once armed), any other key disarms.
  private mutating func handleOpen(_ e: Event, at t: UInt64) -> (swallow: Bool, effect: Effect) {
    switch e {
    case .vDown(trigger: true, let isRepeat, let shift):
      vHeld = true
      if t &- openedAt < Self.doubleVGuardNs || (isRepeat && t &- lastStep < Self.repeatEveryNs) {
        return (true, .none)
      }
      state = .open(armed: true)
      lastStep = t
      return (true, .step(shift ? -1 : 1))
    case .vUp:
      vHeld = false
      return (true, .none)
    case .cmdReleased(let option) where state == .open(armed: true):
      state = .idle
      return (false, .commit(forcePlain: option))
    case .cmdReleased:
      state = .idle
      return (false, .none)
    case .vDown, .otherKeyDown:  // Esc, arrows, typing: back to the panel
      state = .idle
      if case .vDown = e { vHeld = false }  // this V-down passes, so its V-up must too
      return (false, .disarm)
    case .timerFired:
      return (false, .none)
    }
  }
}

/// Keys typed while a ⌘V was being decided: they go out after the paste, in the order typed.
/// Pure (generic) so the order is checked; the tap keeps one of CGEvents on its own thread.
struct ReplayQueue<E> {
  enum Step {
    case paste
    case replay(E)
  }
  static var limit: Int { 8 }
  private(set) var events: [E] = []
  private var due = false
  /// A paste is due, and keys wait behind it.
  var armed: Bool { due || !events.isEmpty }

  /// The key that ended the ⌘V decision.
  mutating func arm(_ first: E) { events = [first] }

  /// T21: a paste is due with no key yet (the cleaned link is being written on main): keys typed
  /// meanwhile wait behind it.
  mutating func armEmpty() {
    events = []
    due = true
  }

  /// A key arriving before the replay ran. True = full: replay now.
  mutating func hold(_ e: E) -> Bool {
    events.append(e)
    return events.count >= Self.limit
  }

  /// T31: takes out the waiting keys `gone` says (asked once each, in arrival order).
  mutating func drop(where gone: (E) -> Bool) { events = events.filter { !gone($0) } }

  /// Paste first, then every waiting key in arrival order; empties the queue.
  mutating func flush() -> [Step] {
    defer { (events, due) = ([], false) }
    return armed ? [.paste] + events.map { .replay($0) } : []
  }
}

/// T21: whoever takes it first (main writing the cleaned link, or the tap's 150 ms fallback) pastes.
final class CleanGate: Sendable {
  private let taken = Atomic<Bool>(false)
  func take() -> Bool { !taken.exchange(true, ordering: .acquiringAndReleasing) }
}

/// Safety fuse: if macOS times the tap out `limit` times within `window` seconds, something keeps
/// it from answering, so Kopumi stops re-enabling it rather than stalling input again and again.
struct TapFuse {
  var limit = 3
  var window: TimeInterval = 60
  private var hits: [TimeInterval] = []

  /// Records a timeout; true when the tap should stay off.
  mutating func trip(at t: TimeInterval) -> Bool {
    hits = hits.filter { t - $0 < window } + [t]
    return hits.count >= limit
  }
}
