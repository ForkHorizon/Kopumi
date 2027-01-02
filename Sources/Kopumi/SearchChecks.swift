// T25 self-checks: the shared filter grammar (protocol/vectors/search-grammar.json), the store's
// filters and facets, and the panel's pills, ghost row and implicit kind.
import AppKit
import KopumiCore

private struct GrammarVectors: Decodable {
  struct Parse: Decodable {
    let q, text: String
    let kind, app, notApp, day, notDay: String?
    let notKind: [String]?
    let pinned, named: Bool?
  }
  struct Implicit: Decodable {
    let q: String
    let kind: String?
  }
  struct Suggest: Decodable {
    struct Case: Decodable {
      let token: String
      let out: [[String]]
    }
    let facets: Facets
    let cases: [Case]
  }
  let parse: [Parse]
  let implicit: [Implicit]
  let suggest: Suggest
}

@MainActor
func checkSearchGrammar() throws {
  let v = try vector("search-grammar.json", GrammarVectors.self)
  expect(v.parse.count >= 30 && v.suggest.cases.count >= 10, "grammar vectors loaded")
  for c in v.parse {
    let q = SearchQuery(c.q)
    let got: [String?] = [
      q.text, q.kind?.rawValue, q.notKinds.map(\.rawValue).sorted().joined(separator: ","), q.app,
      q.notApp, q.day?.rawValue, q.notDay?.rawValue, q.pinned.map { "\($0)" },
      "\(q.named)",
    ]
    let want: [String?] = [
      c.text, c.kind, (c.notKind ?? []).joined(separator: ","), c.app, c.notApp, c.day, c.notDay,
      c.pinned.map { "\($0)" }, "\(c.named ?? false)",
    ]
    expect(got == want, "parse \(c.q): \(got) != \(want)")
  }
  for c in v.implicit {
    expect(SearchQuery.implicitKind(c.q)?.rawValue == c.kind, "implicit \(c.q)")
  }
  for c in v.suggest.cases {
    let got = filterSuggestions(c.token, v.suggest.facets).map { [$0.label, $0.token] }
    expect(got == c.out, "suggest \(c.token): \(got)")
  }
  try checkStoreFilters()
  try checkWeek()
  try checkPanelFilters()
}

/// Clips: a pinned picture from Zebra (yesterday), a link from Safari (today), an old note.
@MainActor
private func filterStore(_ body: (Store, _ ids: [String]) throws -> Void) throws {
  AppNames.cache.withLock { $0["dev.kopumi.zebra"] = "Zebra Notes" }  // no such app installed
  try withTempStore { s in
    let today = SearchQuery.startOfToday()
    var pic = textClip("cat picture")
    pic.kind = .image
    pic.sourceApp = "dev.kopumi.zebra"
    var link = textClip("https://example.com cat links")
    link.kind = .url
    link.sourceApp = "com.apple.Safari"
    // oldest first: the clock (HLC) never runs backwards
    let old = try s.upsert(textClip("old note"), now: today - 3 * 86_400_000)
    let ids = [try s.upsert(pic, now: today - 3_600_000), try s.upsert(link, now: nowMs()), old]
    try s.setPinned(id: ids[0], true)
    try body(s, ids)
  }
}

@MainActor
private func checkStoreFilters() throws {
  try filterStore { s, ids in
    func hits(_ q: String) -> [String] { ((try? s.search(q, limit: 10)) ?? []).map(\.id).sorted() }
    expect(hits("pinned") == [ids[0]], "pinned")
    expect(hits("-pinned") == [ids[1], ids[2]].sorted(), "-pinned")
    expect(hits("-type:image") == [ids[1], ids[2]].sorted(), "-type:image")
    expect(hits("cat -type:images") == [ids[1]], "negation with words")
    expect(hits("yesterday") == [ids[0]], "yesterday")
    expect(hits("today") == [ids[1]], "today")
    expect(hits("-today") == [ids[0], ids[2]].sorted(), "-today")
    expect(hits("-yesterday pinned").isEmpty && hits("-yesterday").count == 2, "-yesterday")
    expect(hits("app:zebra") == [ids[0]], "app: by display name")
    expect(hits("app:safari") == [ids[1]], "app: by bundle id")
    expect(hits("-app:zebra") == [ids[1], ids[2]].sorted(), "-app: keeps clips with no app")
    expect(hits("type:bogus").isEmpty && hits("app:nothing").isEmpty, "no match: empty")
    expect(hits("app:%").isEmpty && hits("app:_").isEmpty, "app: LIKE wildcards are literal")
    let tomorrow = SearchQuery.startOfToday() + 30 * 3_600_000  // days follow `now`, not the clock
    let byNow = ((try? s.search(SearchQuery("yesterday"), limit: 9, now: tomorrow)) ?? []).map(\.id)
    expect(byNow == [ids[1]], "yesterday as of tomorrow")
    expect(hits("TYPE:Links") == [ids[1]], "alias, any case")
    let f = try s.facets()
    let apps = f.apps.map { "\($0.id)=\($0.count) \($0.name ?? "-")" }
    expect(f.kinds == ["image": 1, "url": 1, "text": 1], "facet kinds \(f.kinds)")
    expect(apps == ["com.apple.Safari=1 Safari", "dev.kopumi.zebra=1 Zebra Notes"], "\(apps)")
    expect(f.pinned == 1 && f.today == 1, "facet pinned/today")
    let pic = try s.clip(id: ids[0])!
    let start = SearchQuery.startOfToday()
    expect(
      SearchQuery("app:zebra yesterday").matches(pic, startOfToday: start)
        && !SearchQuery("-pinned").matches(pic, startOfToday: start)
        && !SearchQuery("today").matches(pic, startOfToday: start)
        && !SearchQuery("-app:zebra").matches(pic, startOfToday: start)
        && !SearchQuery("-yesterday").matches(pic, startOfToday: start)
        && !SearchQuery("-type:img").matches(pic, startOfToday: start)
        && SearchQuery("-type:url -today -app:safari").matches(pic, startOfToday: start),
      "meaning hits are filtered the same way")
  }
}

/// A4: `week` is today and the 6 calendar days before it, also when one of them has 23 or 25 hours, or
/// today has no midnight.
@MainActor
private func checkWeek() throws {
  @MainActor func check(_ zone: String, now: String, out: [String], in days: [String]) throws {
    let was = NSTimeZone.default
    NSTimeZone.default = TimeZone(identifier: zone)!
    defer { NSTimeZone.default = was }
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone)
    f.dateFormat = "yyyy-MM-dd HH:mm"
    func ms(_ s: String) -> Int64 { Int64(f.date(from: s)!.timeIntervalSince1970 * 1000) }
    try withTempStore { s in
      for d in out + days { try s.upsert(textClip(d), now: ms(d)) }  // oldest first
      let midnight = SearchQuery.startOfToday(now: ms(now))
      for (q, want) in [("week", days), ("-week", out), ("is:week", days)] {
        let query = SearchQuery(q)
        let hits = try s.search(query, limit: 9, now: ms(now)).compactMap(\.text).sorted()
        expect(hits == want, "\(q) in \(zone) on \(now): \(hits)")
        let all = try s.recent(limit: 9).filter { query.matches($0, startOfToday: midnight) }
        expect(all.compactMap(\.text).sorted() == want, "\(q): meaning hits the same way")
      }
      expect(try s.search("\"week\"", limit: 9).isEmpty, "quoted: the word")
    }
  }
  try check(
    "Europe/Berlin", now: "2026-06-10 09:00", out: ["2026-06-03 23:59"],
    in: ["2026-06-04 00:00", "2026-06-07 12:00", "2026-06-10 08:00"])
  try check(
    "Europe/Berlin", now: "2026-03-30 09:00", out: ["2026-03-23 23:30"], in: ["2026-03-24 00:00"])
  try check(
    "Europe/Berlin", now: "2026-10-26 09:00", out: ["2026-10-19 23:30"], in: ["2026-10-20 00:30"])
  try check(
    "Africa/Cairo", now: "2026-04-24 12:00", out: ["2026-04-17 23:30"], in: ["2026-04-18 00:30"])
}

@MainActor
private func checkPanelFilters() throws {
  try filterStore { s, ids in
    let m = PanelModel(store: s, embedder: Embedder())
    m.reset()
    m.filter.facets = try s.facets()
    // implicit kind: "images" has no word hits → the image clip, as an auto pill; ⌫ undoes it
    m.query = "images"
    expect(m.filter.auto == .image && m.clips.map(\.id) == [ids[0]], "implicit kind")
    expect(m.ghost.isEmpty, "no ghost over an auto pill")
    expect(m.backspace() && m.filter.auto == nil && m.clips.isEmpty, "⌫ restores the words")
    m.query = "image"
    expect(m.filter.auto == nil, "removed: not again until the query is cleared")
    m.query = ""
    m.query = "cat"
    expect(m.filter.auto == nil && m.clips.count == 2, "word hits: never implicit")
    m.query = "images"
    expect(m.filter.auto == .image, "a cleared query re-arms it")
    m.query = "links"
    expect(m.filter.auto == nil && m.clips.map(\.id) == [ids[1]], "a kind word with word hits")
    m.togglePill("today")
    m.filter.pills[0] = FilterSuggestion(label: "Link", token: "type:url")
    m.query = "images"
    expect(m.filter.auto == nil && m.clips.isEmpty, "never implicit over a type: pill")
    m.filter.pills = []
    m.query = "notes"
    expect(m.filter.auto == nil && m.clips.isEmpty, "no kind word: nothing implicit")
    // ghost row: only facets with rows; ⇥ makes a pill; no ghost: ⇥ is actions
    m.query = "cat pin"
    expect(m.ghost.map(\.label) == ["Pinned (1)"], "ghost \(m.ghost)")
    expect(m.acceptGhost() && m.query == "cat", "⇥ accepts")
    expect(m.filter.pills.map(\.label) == ["Pinned"] && m.clips.map(\.id) == [ids[0]], "pill")
    m.query = "cat "
    expect(m.ghost.isEmpty && !m.acceptGhost(), "after a space: no ghost, ⇥ is actions")
    m.query = "app:zeb"
    expect(m.ghost.first?.label == "App: Zebra Notes (1)", "app ghost by display name")
    m.query = "to"
    expect(m.ghost.map(\.token) == ["today"], "today ghost")
    // ⌃T / ⌃P toggles; ⌫ on an empty field drops the last pill, else it is typed
    m.query = ""
    m.togglePill("today")
    expect(m.clips.isEmpty, "pinned + today: none")
    m.togglePill("pinned")
    expect(m.filter.pills.map(\.token) == ["today"] && m.clips.map(\.id) == [ids[1]], "⌃P off")
    m.query = "x"
    expect(!m.backspace(), "⌫ with text is typed")
    m.query = ""
    expect(m.backspace() && m.filter.pills.isEmpty && m.clips.count == 3, "⌫ drops the pill")
    m.togglePill("pinned")
    m.reset()
    expect(m.filter.pills.isEmpty && m.filter.auto == nil && m.clips.count == 3, "reset")
  }
}
