// T24 self-checks: suggested slots (decay, threshold, skips, row 0, privacy and cleanup).
import AppKit
import KopumiCore
import SQLite3

@MainActor
func checkSuggestions() async throws {
  let day: Int64 = 86_400_000
  let t0 = nowMs() - 10 * day  // the panel reads at the real clock
  let week = Int64(Suggest.halfLifeMs)
  expect(Suggest.decayed(score: 1, at: 0, now: week) == 0.5, "decay: half after a half-life")
  expect(Suggest.decayed(score: 4, at: 0, now: 2 * week) == 1, "decay: a quarter after two")
  expect(Suggest.decayed(score: 3, at: 10, now: 5) == 3, "decay: a future stamp never grows it")
  expect(
    Suggest.rank(ageMs: 0, kind: .text, .init(targetPastes: 1, targetScore: 1)) == nil, "1 paste")
  expect(
    Suggest.rank(ageMs: 0, kind: .text, .init(targetPastes: 9, targetScore: 0.4)) == nil, "stale")
  let busy = Suggest.Evidence(targetPastes: 2, targetScore: 0.6, pastesAnywhere: 50)
  expect(Suggest.rank(ageMs: 0, kind: .text, busy)?.why == .often, "50 pastes anywhere: often")
  let few = Suggest.Evidence(targetPastes: 2, targetScore: 0.6, pastesAnywhere: 4)
  expect(Suggest.rank(ageMs: 0, kind: .text, few)?.why == .target(2), "4 anywhere: not often")
  try withTempStore { s in
    let term = "com.apple.Terminal"
    let ssh = try s.upsert(textClip("ssh deploy@prod.example.com"), now: t0 + 1)
    for (i, t) in ([1, 2, 3] as [Int64]).enumerated() {
      try s.upsert(textClip("note \(i)"), now: t0 + t * day)
    }
    expect(
      try s.suggestions(target: term, latestId: nil, now: t0 + 4 * day).isEmpty, "no history: []")
    // no paste history: the panel list is exactly today's, with no captions
    let fresh = PanelModel(store: s, embedder: Embedder())
    fresh.trust.snapshotTarget = term
    fresh.reset()
    let today = PanelModel.codeFirst(try s.search(SearchQuery(""), limit: 50))
    expect(
      fresh.clips.map(\.id) == today.map(\.id) && fresh.whyById.isEmpty, "no history: today's list")
    fresh.trust.snapshotTarget = nil
    // pasted 3× into Terminal over a few days
    for d: Int64 in [1, 2, 3] { try s.recordPaste(id: ssh, target: term, now: t0 + d * day + 5) }
    let latest = try s.upsert(textClip("just copied"), now: t0 + 4 * day)
    let got = try s.suggestions(target: term, latestId: latest, now: t0 + 4 * day)
    expect(got.map(\.clip.id) == [ssh], "suggested in Terminal: \(got.map(\.clip.id))")
    expect(got.first?.why == .target(3), "why: \(String(describing: got.first?.why))")
    expect(got.first?.why.caption(app: "Terminal") == "Pasted into Terminal 3×", "caption")
    expect(
      try s.suggestions(target: "com.apple.TextEdit", latestId: latest, now: t0 + 4 * day).isEmpty,
      "not in TextEdit")
    expect(
      try s.suggestions(target: term, latestId: ssh, now: t0 + 4 * day).isEmpty,
      "never the row-0 clip")
    // row 0 stays the latest copy, even against a huge affinity; the suggestion follows it
    let recent = try s.recent(limit: 50, now: t0 + 4 * day)
    let list = PanelModel.splice(recent, got.map(\.clip), latest: latest)
    expect(list[0].id == latest && list[1].id == ssh, "row 0 latest, then the suggestion")
    expect(list.count == recent.count && Set(list.map(\.id)) == Set(recent.map(\.id)), "no dupes")
    expect(
      PanelModel.splice(recent, [], latest: latest).map(\.id) == recent.map(\.id),
      "no suggestions: as is")
    try checkSuggestionPanel(s, term: term, ids: (ssh, latest))
    try checkSkips(s, term: term, ssh: ssh, now: t0 + 5 * day)
    try checkSuggestionPrivacy(s, term: term, now: t0 + 6 * day)
  }
  try checkKindPath()
  try await checkPrewarmSuggestion()
  print("suggestions passed")
}

/// The panel with an empty query: row 0, the caption, ⌘N order; a query, a password field or the
/// toggle off: today's list.
@MainActor
private func checkSuggestionPanel(_ s: Store, term: String, ids: (ssh: String, latest: String))
  throws
{
  let model = PanelModel(store: s, embedder: Embedder())
  let plain = (try s.recent(limit: 50)).map(\.id)
  model.trust.snapshotTarget = term
  model.reset()
  expect(model.clips.map(\.id).prefix(2) == [ids.latest, ids.ssh], "panel: latest, then ssh")
  expect(model.why(model.clips[1]) != nil && model.why(model.clips[0]) == nil, "only it has a why")
  expect(model.selection == 0, "selection stays on row 0")
  model.query = "note"
  expect(model.whyById.isEmpty && !model.clips.contains { $0.id == ids.ssh }, "a query: none")
  model.secureField = true
  model.reset()
  expect(model.clips.map(\.id) == plain, "password field: today's list")
  model.secureField = false
  UserDefaults.standard.set(false, forKey: Prefs.suggestionsKey)
  model.reset()
  UserDefaults.standard.removeObject(forKey: Prefs.suggestionsKey)
  expect(model.clips.map(\.id) == plain, "toggle off: today's list")
  try checkLearn(model, s, ids: ids)
  model.trust.snapshotTarget = nil
}

/// learn(): a panel paste records it and skips the shown ones; nothing in a password field; a
/// live code (T23) stays row 0 with the latest after it, then the suggestion.
@MainActor
private func checkLearn(_ model: PanelModel, _ s: Store, ids: (ssh: String, latest: String)) throws
{
  model.reset()
  let latest = try s.clip(id: ids.latest)!
  let ssh = try s.clip(id: ids.ssh)!
  let usage = try n(s, "SELECT count(*) FROM usage")
  model.secureField = true
  model.learn(latest, skips: true)
  expect(try n(s, "SELECT count(*) FROM usage") == usage, "password field: nothing learned")
  model.secureField = false
  model.learn(latest, skips: true)
  expect(try n(s, "SELECT pastes FROM usage WHERE clipId=?", [ids.latest]) == 1, "learn: a paste")
  expect(
    try n(s, "SELECT skips FROM affinity WHERE clipId=?", [ids.ssh]) == 1, "learn: ssh skipped")
  model.learn(ssh, skips: false)
  expect(try n(s, "SELECT skips FROM affinity WHERE clipId=?", [ids.ssh]) == 0, "learn: ssh pasted")
  let code = try s.upsert(
    NewClip(kind: .otp, text: "550119", contentHash: "text:550119", sensitive: true))
  let after = try s.upsert(textClip("copied after the code"), now: nowMs() + 1)
  model.reset()
  expect(model.clips.map(\.id).prefix(3) == [code, after, ids.ssh], "code, latest, suggestion")
  // a pin too: the code sits above it (T23); the suggestion still follows the latest, never a pin
  let pin = try s.upsert(textClip("pinned one"))
  try s.setPinned(id: pin, true)
  model.reset()
  let top = Array(model.clips.map(\.id).prefix(4))
  expect(top == [code, pin, after, ids.ssh], "code, pin, latest, suggestion: \(top)")
  for id in [code, after, pin] { try s.delete(id: id) }
}

/// The hold's off-main read (T16) brings the suggestions with it.
private func checkPrewarmSuggestion() async throws {
  let path = NSTemporaryDirectory() + "kopumi-check-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let s = try Store(path: path, deviceId: "check")
  let ssh = try s.upsert(textClip("ssh prod"))
  for _ in 0..<2 { try s.recordPaste(id: ssh, target: "com.apple.Terminal") }
  try s.upsert(textClip("newest"), now: nowMs() + 1)
  let reader = try PrewarmReader(path: path, deviceId: "check")
  let got = await reader.top(px: 64, target: "com.apple.Terminal")?.suggested
  expect(
    got?.map(\.clip.id) == [ssh], "prewarm: suggested \(String(describing: got?.map(\.clip.id)))")
}

/// Ignored 3 times in Terminal: gone there until pasted there again.
@MainActor
private func checkSkips(_ s: Store, term: String, ssh: String, now: Int64) throws {
  let other = try s.upsert(textClip("something else"), now: now)
  try s.recordSkip(target: term, suggestedIds: [ssh], pastedId: ssh, now: now)
  expect(try n(s, "SELECT skips FROM affinity WHERE clipId=?", [ssh]) == 0, "pasting it: no skip")
  for i in 1...2 {
    try s.recordSkip(target: term, suggestedIds: [ssh], pastedId: other, now: now + Int64(i))
  }
  expect(try !s.suggestions(target: term, latestId: other, now: now + 10).isEmpty, "2 skips: still")
  try s.recordSkip(target: term, suggestedIds: [ssh], pastedId: other, now: now + 3)
  expect(try s.suggestions(target: term, latestId: other, now: now + 10).isEmpty, "3 skips: damped")
  try s.recordPaste(id: ssh, target: term, now: now + 20)
  expect(try n(s, "SELECT skips FROM affinity WHERE clipId=?", [ssh]) == 0, "a paste resets skips")
  expect(try !s.suggestions(target: term, latestId: other, now: now + 30).isEmpty, "back again")
}

/// Secrets are never learned or suggested; delete, Clear History and the toggle clean up; nothing
/// learned ever makes a clip pending sync.
@MainActor
private func checkSuggestionPrivacy(_ s: Store, term: String, now: Int64) throws {
  let secret = try s.upsert(textClip("hunter2", secret: true), now: now)
  for i in 0..<3 { try s.recordPaste(id: secret, target: term, now: now + Int64(i)) }
  expect(try n(s, "SELECT count(*) FROM usage WHERE clipId=?", [secret]) == 0, "secret: no usage")
  expect(
    try n(s, "SELECT count(*) FROM affinity WHERE clipId=?", [secret]) == 0, "secret: no affinity")
  try s.recordSkip(target: term, suggestedIds: [secret], pastedId: "x", now: now)
  expect(
    try n(s, "SELECT count(*) FROM affinity WHERE clipId=?", [secret]) == 0, "secret: no skip row")
  // a clip learned, then marked secret (⌘U re-keys; the old id is a tombstone): its rows go
  let marked = try s.upsert(textClip("token abc"), now: now)
  try s.recordPaste(id: marked, target: term, now: now)
  try s.setSecret(id: marked, true, now: now + 1)
  expect(try n(s, "SELECT count(*) FROM usage WHERE clipId=?", [marked]) == 0, "⌘U: usage gone")
  // nothing learned is dirty: mark all clean, learn, push nothing
  try s.run("UPDATE clips SET dirty=0")
  let live = try s.recent(limit: 1, now: now + 2)[0].id
  try s.recordPaste(id: live, target: term, now: now + 2)
  try s.recordSkip(target: term, suggestedIds: [live], pastedId: "x", now: now + 2)
  expect(try s.pendingSync(limit: 100).isEmpty, "learning never makes a clip pending")
  // delete: its rows go
  let gone = try s.recent(limit: 1, now: now + 2)[0].id
  try s.delete(id: gone, now: now + 3)
  expect(try n(s, "SELECT count(*) FROM usage WHERE clipId=?", [gone]) == 0, "delete: usage gone")
  expect(
    try n(s, "SELECT count(*) FROM affinity WHERE clipId=?", [gone]) == 0, "delete: affinity gone")
  // Clear History: every unpinned clip's rows and all kind affinities
  try s.clearHistory(now: now + 4)
  for t in ["usage", "affinity", "kindAffinity"] {
    expect(try n(s, "SELECT count(*) FROM \(t)") == 0, "clear history: \(t) empty")
  }
  // prune past the limit, then the toggle off
  let a = try s.upsert(textClip("kept a"), now: now + 5)
  let b = try s.upsert(textClip("kept b"), now: now + 6)
  for id in [a, b] { try s.recordPaste(id: id, target: term, now: now + 7) }
  try s.prune(maxItems: 1, now: now + 8)
  expect(try n(s, "SELECT count(*) FROM usage WHERE clipId=?", [a]) == 0, "prune: usage gone")
  try s.wipeSuggestions()
  for t in ["usage", "affinity", "kindAffinity"] {
    expect(try n(s, "SELECT count(*) FROM \(t)") == 0, "toggle off: \(t) empty")
  }
}

/// URLs pasted into Safari again and again: the newest link is suggested there ("URL · you're in
/// Safari"); plain text never takes the kind path.
@MainActor
private func checkKindPath() throws {
  try withTempStore { s in
    let safari = "com.apple.Safari"
    let day: Int64 = 86_400_000
    var links: [String] = []
    for i in 0..<4 {
      let id = try s.upsert(
        NewClip(kind: .url, text: "https://e.com/\(i)", contentHash: "u\(i)"), now: Int64(i + 1))
      try s.recordPaste(id: id, target: safari, now: Int64(i + 1) * 10)
      links.append(id)
    }
    let newLink = try s.upsert(
      NewClip(kind: .url, text: "https://new.com", contentHash: "n"), now: day)
    let latest = try s.upsert(textClip("latest text"), now: day + 1)
    let got = try s.suggestions(target: safari, latestId: latest, now: day + 2)
    // each link pasted here once (no 2-paste evidence of its own): the kind brings links in, the
    // ones pasted here rank above the unpasted newest one
    expect(got.count == 2 && got.allSatisfy { $0.why == .kind(.url) }, "two links, by kind")
    expect(got.map(\.clip.id) == [links[3], links[2]], "ranked: \(got.map(\.clip.id))")
    expect(!got.contains { $0.clip.id == newLink }, "fewer than the pasted ones")
    expect(got[0].why.caption(app: "Safari") == "URL · you're in Safari", "kind caption")
    let pinned = try s.upsert(
      NewClip(kind: .url, text: "https://pin.com", contentHash: "p"), now: day + 3)
    try s.setPinned(id: pinned, true)
    expect(
      try !s.suggestions(target: safari, latestId: latest, now: day + 4).contains {
        $0.clip.id == pinned
      }, "never a pin")
    // text pasted into TextEdit 5×, all different clips: no kind path, no suggestion
    let edit = "com.apple.TextEdit"
    for i in 0..<5 {
      let id = try s.upsert(textClip("para \(i)"), now: day + 10 + Int64(i))
      try s.recordPaste(id: id, target: edit, now: day + 20)
    }
    expect(
      try s.suggestions(target: edit, latestId: nil, now: day + 30).isEmpty, "text: no kind path")
  }
}

/// One integer from a query (counts, skips).
private func n(_ s: Store, _ sql: String, _ args: [Any?] = []) throws -> Int {
  var v = 0
  try s.run(sql, args) { v = Int(sqlite3_column_int64($0, 0)) }
  return v
}
