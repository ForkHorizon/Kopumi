// Search: the filter grammar (protocol/SEARCH.md, T25) and its suggestions; meaning-based search
// is VectorIndex.swift.
import Foundation
import SQLite3
import Synchronization

/// Search box syntax: free text plus `type:url`, `app:xcode`, `today`, `pinned`, `-` negation.
/// Anything not understood stays free text (protocol/SEARCH.md is the contract, Kotlin twin:
/// Search.kt).
struct SearchQuery: Equatable {
  enum Day: String { case today, yesterday }

  var text = ""
  var kind: ClipKind?
  var notKinds: Set<ClipKind> = []
  var app: String?
  var notApp: String?
  var day: Day?
  var notDay: Day?
  var pinned: Bool?  // true: pinned only, false: `-pinned`

  init(_ raw: String) {
    var words: [Substring] = []
    for w in raw.split(whereSeparator: \.isWhitespace) where !apply(w.lowercased()) {
      words.append(w)
    }
    text = words.joined(separator: " ")
  }

  /// Applies one filter token (lowercased); false: it is free text.
  private mutating func apply(_ t: String) -> Bool {
    let neg = t.hasPrefix("-")
    let f = neg ? String(t.dropFirst()) : t
    if f.hasPrefix("type:") {
      guard let k = Self.kindWord(String(f.dropFirst(5))) else { return false }
      if neg { notKinds.insert(k) } else { kind = k }
    } else if f.hasPrefix("app:"), f.count > 4 {
      if neg { notApp = String(f.dropFirst(4)) } else { app = String(f.dropFirst(4)) }
    } else if let d = Day(rawValue: f.hasPrefix("is:") ? String(f.dropFirst(3)) : f) {
      if neg { notDay = d } else { day = d }
    } else if f == "pinned" || f == "is:pinned" {
      pinned = !neg
    } else {
      return false
    }
    return true
  }

  static let kindAliases: [String: ClipKind] = {
    var m = Dictionary(uniqueKeysWithValues: ClipKind.allCases.map { ($0.rawValue, $0) })
    for (k, words) in [
      (ClipKind.image, "images img picture"), (.url, "urls link links"), (.files, "file"),
      (.email, "emails"), (.phone, "phones"), (.color, "colors"), (.table, "tables"),
    ] {
      for w in words.split(separator: " ") { m[String(w)] = k }
    }
    return m
  }()

  static func kindWord(_ w: String) -> ClipKind? { kindAliases[w.lowercased()] }

  /// T25 implicit intent: the whole query is one kind word ("images", "links").
  static func implicitKind(_ raw: String) -> ClipKind? {
    kindWord(raw.trimmingCharacters(in: .whitespaces))
  }

  /// `[start, end)` in ms for a day; today has no end.
  static func range(_ d: Day, startOfToday: Int64) -> (Int64, Int64?) {
    guard d == .yesterday else { return (startOfToday, nil) }
    let today = Date(timeIntervalSince1970: Double(startOfToday) / 1000)
    let y = Calendar.current.date(byAdding: .day, value: -1, to: today) ?? today
    return (Int64(y.timeIntervalSince1970 * 1000), startOfToday)
  }

  func matches(_ c: Clip, startOfToday: Int64) -> Bool {
    func on(_ d: Day) -> Bool {
      let (a, b) = Self.range(d, startOfToday: startOfToday)
      return c.lastUsedAt >= a && b.map { c.lastUsedAt < $0 } != false
    }
    func from(_ a: String) -> Bool {
      let id = c.sourceApp ?? ""
      return id.lowercased().contains(a) || AppNames.name(id)?.lowercased().contains(a) == true
    }
    return (kind == nil || c.kind == kind) && !notKinds.contains(c.kind)
      && (app.map(from) ?? true) && !(notApp.map(from) ?? false)
      && (day.map(on) ?? true) && !(notDay.map(on) ?? false)
      && (pinned.map { $0 == c.pinned } ?? true)
  }

  /// Local midnight of the day `now` (ms) falls on.
  static func startOfToday(now: Int64 = nowMs()) -> Int64 {
    let d = Date(timeIntervalSince1970: Double(now) / 1000)
    return Int64(Calendar.current.startOfDay(for: d).timeIntervalSince1970 * 1000)
  }

  /// `%`, `_` and `\` typed in `app:` are literal (bound with `ESCAPE '\'`).
  static func likeEscaped(_ s: String) -> String {
    s.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_")
  }
}

/// Bundle id → display name, cached: LaunchServices is slow and `app:` filters ask per keystroke.
enum AppNames {
  static let cache = Mutex<[String: String?]>([:])  // checks seed it
  static func name(_ bundle: String) -> String? {
    guard !bundle.isEmpty else { return nil }
    if let hit = cache.withLock({ $0[bundle] }) { return hit }
    let n = appDisplayName(bundle)
    cache.withLock { $0[bundle] = n }
    return n
  }
}

/// What the history holds (T25), read once per panel open: counts per kind, the top 8 apps, and
/// the pinned and today counts.
struct Facets: Decodable, Equatable {
  struct App: Decodable, Equatable {
    var id: String
    var name: String?
    var count: Int
  }
  var kinds: [String: Int] = [:]
  var apps: [App] = []
  var pinned = 0
  var today = 0
}

/// A filter offered for the token being typed: "App: Safari (42)" adds `app:com.apple.safari`.
struct FilterSuggestion: Equatable {
  var label: String
  var token: String
}

extension ClipKind {
  var label: String {
    switch self {
    case .url: "Link"
    case .json: "JSON"
    case .otp: "One-time code"
    default: rawValue.capitalized
    }
  }
}

/// protocol/SEARCH.md "Facets and suggestions"; Kotlin twin: `filterSuggestions` in Search.kt.
func filterSuggestions(_ lastToken: String, _ f: Facets) -> [FilterSuggestion] {
  let t = lastToken.lowercased()
  guard t.count >= 2, !t.hasPrefix("\""), !t.hasPrefix("-") else { return [] }
  func kinds(_ v: String) -> [FilterSuggestion] {
    ClipKind.allCases
      .filter { k in
        (f.kinds[k.rawValue] ?? 0) > 0
          && SearchQuery.kindAliases.contains { $0.value == k && $0.key.hasPrefix(v) }
      }
      .sorted { (f.kinds[$0.rawValue]!, $1.rawValue) > (f.kinds[$1.rawValue]!, $0.rawValue) }
      .map {
        FilterSuggestion(
          label: "Type: \($0.label) (\(f.kinds[$0.rawValue]!))", token: "type:\($0.rawValue)")
      }
  }
  func apps(_ v: String) -> [FilterSuggestion] {
    f.apps.filter { a in
      a.count > 0
        && (v.isEmpty || a.id.lowercased().contains(v) || a.name?.lowercased().contains(v) == true)
    }.map {
      FilterSuggestion(
        label: "App: \($0.name ?? $0.id) (\($0.count))", token: "app:\($0.id.lowercased())")
    }
  }
  if t.hasPrefix("type:") { return Array(kinds(String(t.dropFirst(5))).prefix(4)) }
  if t.hasPrefix("app:") { return Array(apps(String(t.dropFirst(4))).prefix(4)) }
  func starts(_ words: String...) -> Bool { words.contains { $0.hasPrefix(t) } }
  var out: [FilterSuggestion] = []
  if starts("type:") { out += kinds("") }
  if starts("app:") { out += apps("") }
  if starts("pinned", "is:pinned"), f.pinned > 0 {
    out.append(FilterSuggestion(label: "Pinned (\(f.pinned))", token: "pinned"))
  }
  if starts("today", "is:today"), f.today > 0 {
    out.append(FilterSuggestion(label: "Today (\(f.today))", token: "today"))
  }
  return Array(out.prefix(4))
}

extension Store {
  /// SQL for the query's filters other than `type:` and the words (`Store.search` adds those).
  func filterSQL(_ q: SearchQuery, now: Int64) throws -> (conds: [String], args: [Any?]) {
    var conds: [String] = []
    var args: [Any?] = []
    func marks(_ n: Int) -> String { Array(repeating: "?", count: n).joined(separator: ",") }
    if !q.notKinds.isEmpty {
      conds.append("clips.kind NOT IN (\(marks(q.notKinds.count)))")
      args += q.notKinds.map(\.rawValue)
    }
    // COALESCE: a clip with no source app is "not from Slack", never unknown (NOT NULL drops it)
    for (a, neg) in [(q.app, false), (q.notApp, true)] {
      guard let a else { continue }
      let ids = try appIds(named: a)
      let app = "COALESCE(clips.sourceApp, '')"
      let match = "(\(app) LIKE ? ESCAPE '\\' OR \(app) IN (\(marks(ids.count))))"
      conds.append(neg ? "NOT \(match)" : match)
      args += ["%\(SearchQuery.likeEscaped(a))%"] + ids
    }
    for (d, neg) in [(q.day, false), (q.notDay, true)] {
      guard let d else { continue }
      let (start, end) = SearchQuery.range(d, startOfToday: SearchQuery.startOfToday(now: now))
      let upTo = end == nil ? "" : " AND clips.lastUsedAt < ?"
      conds.append("\(neg ? "NOT " : "")(clips.lastUsedAt >= ?\(upTo))")
      args += [start] + (end.map { [$0] } ?? [])
    }
    if let p = q.pinned {
      conds.append("clips.pinned=?")
      args.append(p)
    }
    return (conds, args)
  }

  /// Source apps whose display name contains `name` (lowercased). Resolving every id also warms
  /// `AppNames`, so `appIds(named: "")` off the main thread spares the panel's first `app:` key.
  func appIds(named name: String) throws -> [String] {
    var ids: [String] = []
    try run("SELECT DISTINCT sourceApp FROM clips WHERE deleted=0 AND sourceApp IS NOT NULL") {
      if let id = self.text($0, 0) { ids.append(id) }
    }
    return ids.filter { AppNames.name($0)?.lowercased().contains(name) == true }
  }

  /// One GROUP BY over the visible clips (T25). ponytail: the url count is `kind=url` only, while
  /// `type:url` alone also lists text with a link inside (T22); add a second count if it confuses.
  func facets(now: Int64 = nowMs()) throws -> Facets {
    var f = Facets()
    var apps: [String: Int] = [:]
    try run(
      """
      SELECT clips.kind, clips.sourceApp, clips.pinned, clips.lastUsedAt >= ?, count(*)
      FROM clips WHERE \(Self.visible) GROUP BY 1, 2, 3, 4
      """, [SearchQuery.startOfToday(now: now), now]
    ) { st in
      let n = Int(sqlite3_column_int64(st, 4))
      f.kinds[self.text(st, 0) ?? "", default: 0] += n
      if let a = self.text(st, 1), !a.isEmpty { apps[a, default: 0] += n }
      if sqlite3_column_int(st, 2) != 0 { f.pinned += n }
      if sqlite3_column_int(st, 3) != 0 { f.today += n }
    }
    f.apps = apps.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(8).map {
      Facets.App(id: $0.key, name: AppNames.name($0.key), count: $0.value)
    }
    return f
  }
}
