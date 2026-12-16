// T15 hold-to-cycle self-checks (`--check`).
import AppKit

private typealias E = HoldMachine.Event
private let down = E.vDown(trigger: true, isRepeat: false)
private let up = E.vDown(trigger: true, isRepeat: false, shift: true)
private let rep = E.vDown(trigger: true, isRepeat: true)
private let release = E.cmdReleased(option: false)
/// Hold ⌘V at 0 → panel at 300, V up at 400.
private let open: [(E, UInt64)] = [(down, 0), (.timerFired, 300), (.vUp, 400)]
private let opened = ["S:startTimer", "P:openPanel", "S:none"]

/// Each event's swallow/effect, then the final state.
private func run(_ events: [(E, UInt64)], visible: Bool = false) -> [String] {
  var m = HoldMachine()
  m.panelVisible = visible
  let steps = events.map { e, ms in
    let r = m.handle(e, at: ms * 1_000_000)
    return "\(r.swallow ? "S" : "P"):\(r.effect)"
  }
  return steps + ["\(m.state)"]
}

/// T15: hold ⌘V, keep ⌘ down, tap V to step, release ⌘ to paste. Times in ms.
func checkHoldToCycle() {
  let cases: [([(E, UInt64)], [String])] = [
    // no step: ⌘ up leaves the panel open, nothing pasted
    (open + [(release, 500)], opened + ["P:none", "idle"]),
    // one V tap, then ⌘ up: step down, paste
    (
      open + [(down, 500), (.vUp, 550), (release, 600)],
      opened + ["S:step(1)", "S:none", "P:commit(forcePlain: false)", "idle"]
    ),
    // ⇧V steps up; ⌥ still down at ⌘ up pastes plain
    (
      open + [(up, 500), (.vUp, 550), (.cmdReleased(option: true), 600)],
      opened + ["S:step(-1)", "S:none", "P:commit(forcePlain: true)", "idle"]
    ),
    // any other key disarms; ⌘ up then pastes nothing; the swallowed V's key-up stays swallowed
    (
      open + [(down, 500), (.otherKeyDown, 520), (.vUp, 550), (release, 600)],
      opened + ["S:step(1)", "P:disarm", "S:none", "P:none", "idle"]
    ),
    // a V within 80 ms of the panel opening is a habitual double-V: ignored, not armed
    (
      [(down, 0), (.timerFired, 300), (.vUp, 330), (down, 350), (.vUp, 360), (release, 400)],
      opened + ["S:none", "S:none", "P:none", "idle"]
    ),
    // ⌘ up before V: the panel stays; the V-up is swallowed; a later ⌘V can't step from stale state
    (
      open.dropLast() + [(release, 380), (.vUp, 400)],
      ["S:startTimer", "P:openPanel", "P:none", "S:none", "idle"]
    ),
    // ⌘ up while V autorepeats: paste, and the repeats (now plain V) never reach the app
    (
      open + [
        (down, 500), (release, 600), (.vDown(trigger: false, isRepeat: true), 650), (.vUp, 700),
      ],
      opened + ["S:step(1)", "P:commit(forcePlain: false)", "S:none", "S:none", "idle"]
    ),
    // autorepeat: at most 12 steps/s (one per 83 ms)
    (
      open + [(down, 500), (rep, 530), (rep, 560), (rep, 600), (rep, 630)],
      opened + ["S:step(1)", "S:none", "S:none", "S:step(1)", "S:none", "open(armed: true)"]
    ),
  ]
  for (events, want) in cases {
    let got = run(events)
    precondition(got == want, "hold-to-cycle \(events.map(\.0)): \(got), want \(want)")
  }
  checkCycleEdges()
}

/// T15: ⌘V in the already-open panel, ⇧⌘V passing through, and reset.
private func checkCycleEdges() {
  // the panel already open (after a search): ⌘V arms on the current row instead of pasting the
  // clipboard into the search field; the next V steps, ⌘ up pastes
  let armed = run([(down, 0), (.vUp, 50), (down, 200), (.vUp, 250), (release, 300)], visible: true)
  precondition(
    armed == [
      "S:step(0)", "S:none", "S:step(1)", "S:none", "P:commit(forcePlain: false)", "idle",
    ], "⌘V in the open panel: \(armed)")
  // ⇧⌘V with the panel hidden (or open but not cycling) is the app's own: passed through
  precondition(run([(up, 0), (.vUp, 50)]) == ["P:none", "P:none", "idle"], "⇧⌘V passes")
  precondition(run([(up, 0), (.vUp, 50)], visible: true) == ["P:none", "P:none", "idle"])
  // reset (panel hidden, tap disabled) forgets the arm: ⌘ up pastes nothing
  var m = HoldMachine()
  for (e, ms) in open + [(down, 500)] { _ = m.handle(e, at: ms * 1_000_000) }
  m.reset()
  precondition(m.handle(release, at: 600_000_000) == (false, .none) && m.state == .idle)
  precondition(m.handle(.vUp) == (true, .none), "panel closed: the held V's key-up stays swallowed")
  m = HoldMachine()
  for (e, ms) in open + [(down, 500)] { _ = m.handle(e, at: ms * 1_000_000) }
  m.reset(lostEvents: true)
  precondition(m.handle(.vUp) == (false, .none), "tap was off: V-up state forgotten")
}

/// T15: stepping clamps at the ends, a late semantic merge never moves rows while armed, and the
/// commit is by id. No paste is posted: the model is never "open" here.
@MainActor
func checkCycleModel() throws {
  let path = NSTemporaryDirectory() + "kopumi-cycle-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let store = try Store(path: path, deviceId: "mac")
  for (i, t) in ["c", "b", "a"].enumerated() {  // newest first: a, b, c
    try store.upsert(
      NewClip(kind: .text, text: t, sourceApp: nil, contentHash: "cycle\(t)"), now: 1_000 + Int64(i)
    )
  }
  let model = PanelModel(store: store, embedder: Embedder())
  model.reset()
  let ids = model.clips.map(\.id)
  expect(model.clips.compactMap(\.text) == ["a", "b", "c"], "cycle: \(model.clips.map(\.text))")
  model.step(-1)  // already at the top: stays (haptic), but armed
  expect(model.armed && model.selection == 0 && model.armedId == ids[0], "step clamps at the top")
  model.step(1)  // first step from a fresh open: the clip before last
  expect(model.selection == 1 && model.armedId == ids[1], "first step lands on index 1")
  model.step(1)
  model.step(1)
  expect(model.selection == 2, "step clamps at the bottom")
  model.step(-1)
  // late meaning-based results: frozen while armed
  let late = Clip(
    id: "late", kind: .text, text: "late", title: nil, sourceApp: nil, sensitive: false,
    lastUsedAt: 0)
  model.mergeIn([late])
  expect(model.clips.map(\.id) == ids && model.selection == 1, "rows frozen while armed")
  expect(model.armedId == ids[1], "the commit target is the armed id")
  model.disarm()
  // the deferred merge landed on disarm, and the highlight followed the clip by id
  expect(
    model.clips.map(\.id) == ids + ["late"] && model.selected?.id == ids[1], "merge after disarm")
  model.step(1)
  let (rows, target) = (model.clips.map(\.id), model.armedId)
  model.mergeIn([late])  // a late merge waiting at ⌘ up…
  model.commit(forcePlain: false)  // panel not open: no paste, just disarmed…
  expect(!model.armed && model.armedId == nil, "commit with the panel closed only disarms")
  expect(
    model.clips.map(\.id) == rows && model.selected?.id == target,
    "…and the closing panel never re-sorts")
  model.start("action", describe: { _ in "" }, { "result" })
  model.step(0)
  expect(
    model.running == nil && model.result == nil, "arming clears an AI result: ⌘ up pastes the clip")
  model.disarm()
  expect(!model.armed, "disarm")
  model.step(0)
  let before = model.clips.map(\.id)
  model.pendingChanged(1)
  model.pendingChanged(-1)  // a copy stored while armed: rows stay put…
  expect(model.armed && model.clips.map(\.id) == before, "no refresh while armed")
  model.disarm()  // …and land once disarmed
  expect(model.clips.map(\.id) == ids, "refresh after disarm")
  model.step(1)
  model.query = "x"  // typing: a new list, no arm left over
  expect(!model.armed && model.armedId == nil, "a new query disarms")
}
