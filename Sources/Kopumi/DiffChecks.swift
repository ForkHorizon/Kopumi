// T28 self-checks: word diff, kept ratio, CJK tokens, the 6k cap, drift flags, and the panel's
// result views (stale results, ⇥ cycling, ⇧↩ pastes the original without a derived clip).
import AppKit
import KopumiCore

func checkDiff() {
  let d = Diff.compute("The quick brown fox jumps.", "The quick red fox jumps.")!
  precondition(
    d.segments == [
      .init(kind: .same, text: "The quick "), .init(kind: .removed, text: "brown"),
      .init(kind: .added, text: "red"), .init(kind: .same, text: " fox jumps."),
    ], "segments: \(d.segments)")
  precondition(d.changes == 1 && d.words == (5, 5) && d.keptRatio == 0.8, "counts")
  // two edits split by a kept word are two changes; one split only by a space is one
  precondition(Diff.compute("a b c d", "x y c z")!.changes == 2, "changes")
  precondition(Diff.compute("", "")!.keptRatio == 1 && Diff.compute("", "new")!.keptRatio == 0)

  let edit = Diff.compute(
    "i think we shoud move the launch to friday", "I think we should move the launch to Friday.")!
  precondition(edit.keptRatio >= Diff.minKept, "an edit keeps most words: \(edit.keptRatio)")
  let rewrite = Diff.compute(
    "Please send me the quarterly report before the meeting",
    "Could you forward those Q3 figures ahead of our sync?")!
  precondition(rewrite.keptRatio < Diff.minKept, "a rewrite: \(rewrite.keptRatio)")

  precondition(Diff.tokens("今日は晴れ").count == 5, "CJK: one token per character")
  precondition(Diff.tokens("今日はgood day") == ["今", "日", "は", "good", " ", "day"], "mixed")
  let cjk = Diff.compute("今日は晴れ", "今日は雨")!
  precondition(cjk.segments.map(\.kind) == [.same, .removed, .added], "CJK diff \(cjk.segments)")

  let long = String(repeating: "word ", count: 1_201)  // 6,005 characters
  precondition(Diff.compute(long, "word") == nil && Diff.compute("word", long) == nil, "6k cap")

  // drift: facts of the original the result lost
  precondition(
    Diff.driftedFacts(original: "Pay $120 by May 3", result: "Pay $210 by May 3") == ["120"])
  let pay = Diff.compute("Pay $120 by May 3", "Pay $210 by May 3")!
  precondition(
    pay.segments.filter(\.flagged) == [
      .init(kind: .removed, text: "120", flagged: true),
      .init(kind: .added, text: "210", flagged: true),
    ], "both sides of a changed fact are marked: \(pay.segments)")
  precondition(
    Diff.driftedFacts(
      original: "Docs: https://example.com/v1/setup today",
      result: "Docs: https://example.com/v2/setup today")
      == ["https://example.com/v1/setup"], "a URL")
  let s = "Ask @dana and Anna, mail bob@x.com, run `make test`, total 1,250."
  precondition(Diff.driftedFacts(original: s, result: s) == [], "identical: nothing")
  precondition(
    Diff.driftedFacts(
      original: s, result: "Ask @dan and Anne, mail rob@x.com, run `make`, total 1,205.")
      == ["@dana", "Anna", "bob@x.com", "`make test`", "1,250"],
    "mention, name, email, code, number")
  precondition(
    Diff.driftedFacts(original: "Please call Anna today.", result: "Please call Anne today.") == [
      "Anna"
    ])
  // a capital at a sentence start says nothing; a name moved there still counts as kept
  precondition(
    Diff.driftedFacts(original: "Thanks. Please ask John.", result: "Thank you, please ask John.")
      == [])
  precondition(Diff.driftedFacts(original: "we met John.", result: "John and I met.") == [])
  precondition(
    Diff.driftedFacts(original: "Sure, I'll check.", result: "Certainly; I will verify.") == [])
  let caps = Diff.compute("see you friday, john", "See you Friday, John.")!
  precondition(
    caps.drifted == [] && !caps.segments.contains(where: \.flagged), "a capital is no fact")
  precondition(
    Diff.driftedFacts(original: "Hi all\r\nPlease send", result: "Hi all\r\nKindly send") == [])
  precondition(
    Diff.driftedFacts(original: "Done.\u{a0}Please send", result: "Done. Kindly send") == [])
  let thai = String(repeating: "สวัสดีครับ", count: 500)  // 3,500 tokens: under 6k characters
  precondition(thai.count < Diff.cap && Diff.compute(thai, "x") == nil, "token cap")
  precondition(Diff.tokens("สวัสดีครับ").count == "สวัสดีครับ".count, "Thai: per character")
  precondition(Diff.driftedFacts(original: "pay 120 and 120", result: "pay 120 and 210") == ["120"])

  precondition(
    ClipAction.all.filter(\.diffable).map(\.id) == ["fix", "shorter", "formal", "friendly"]
      && !ClipAction.cloud.contains(where: \.diffable), "diffable actions")
  print("diff passed")
}

/// The panel side: only the newest action's result gets a diff, ⇥ cycles, ⇧↩ pastes the clip.
@MainActor
func checkDiffModel() async throws {
  let path = NSTemporaryDirectory() + "kopumi-diff-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let store = try Store(path: path, deviceId: "mac")
  let original = "Pay $120 by May 3, said Anna"
  try store.upsert(textClip(original))
  let model = PanelModel(store: store, embedder: Embedder())
  model.reset()
  model.postPaste = false
  let pb = NSPasteboard(name: .init("kopumi-check-diff-\(UUID())"))
  let saved = Paster.pasteboard
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = saved
    pb.releaseGlobally()
  }
  func run(_ source: String?, _ out: String, ms: Int = 0) { runCanned(model, source, out, ms: ms) }
  func landed() async throws { try await until { model.diff != nil || model.diffNote != nil } }

  run(original, "Pay $210 by May 3, said Anna")
  try await landed()
  expect(model.resultView == .diff && model.diff?.drifted == ["120"], "an edit shows its diff")
  for want: PanelModel.ResultView in [.result, .original, .diff] {
    model.cycleView()
    expect(model.resultView == want, "⇥ cycles Diff → Result → Original")
  }

  run(original, "Settle the invoice soon")  // a rewrite: plain result and a note
  try await landed()
  expect(model.diff == nil && model.diffNote?.hasPrefix("Rewritten") == true, "rewritten note")
  model.cycleView()
  model.cycleView()
  expect(model.resultView == .result, "no diff: Result ↔ Original")

  // stale: action A's diff is still computing when B starts and returns the very same text, so
  // only the generation guard keeps A's diff off B's result
  let big = String(repeating: "Pay 120 to Anna today. ", count: 50)
  let edited = big.replacingOccurrences(of: "120", with: "121")
  model.diffDelay = .milliseconds(300)  // the diff is still on its way in both tests below
  defer { model.diffDelay = .zero }
  run(big, edited)
  try await until { model.result != nil }
  expect(model.diff == nil, "the diff is held back")
  run(nil, edited)  // not an edit: no diff
  try await until { model.running == nil }
  try await Task.sleep(for: .milliseconds(800))  // past A's held-back diff (it must not land)
  expect(model.result == edited && model.diff == nil && model.resultView == .result, "stale diff")

  // ⇥ pressed before a late diff lands: the diff is kept but the view stays where the user put it
  run(big, edited)
  try await until { model.result != nil }
  expect(model.diff == nil, "the diff is held back")
  model.cycleView()  // Result → Original
  try await landed()
  expect(model.diff != nil && model.resultView == .original, "a late diff keeps the user's view")

  // ⇧↩ pastes the clip itself: no derived clip
  let rows = try store.recent(limit: 50).count
  model.enter(forcePlain: false, shift: true)
  expect(pb.string(forType: .string) == original, "⇧↩ pastes the original")
  expect(try store.recent(limit: 50).count == rows, "no derived clip")
  try await checkLocalOverRunning(store, model)
  print("diff model passed")
}

/// A local action over a running one: no spinner left, and the old result never lands.
@MainActor
private func checkLocalOverRunning(_ store: Store, _ model: PanelModel) async throws {
  let link = "https://x.com/p?utm_source=a"
  try store.upsert(NewClip(kind: .url, text: link, contentHash: "t28-link"))
  model.reset()
  model.selection = model.clips.firstIndex { $0.text == link } ?? 0
  runCanned(model, nil, "slow", ms: 200)
  model.runAction(model.actions.firstIndex { $0.id == "url.clean" }!)
  expect(model.running == nil && model.result == "https://x.com/p", "local result shown")
  try await Task.sleep(for: .milliseconds(500))
  expect(model.result == "https://x.com/p", "the cancelled action never lands")
}

/// Starts an action that returns `out` (after `ms`), as an edit of `source` when given.
@MainActor
private func runCanned(_ model: PanelModel, _ source: String?, _ out: String, ms: Int = 0) {
  model.diffSource = source
  model.start(
    "edit", describe: { _ in "" },
    {
      if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
      return out
    })
}

/// Polls with a generous deadline (the Mac may be loaded): no wall-clock threshold.
@MainActor
private func until(_ done: () -> Bool) async throws {
  let end = Date() + 20
  while !done(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
}
