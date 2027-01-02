// Search: the filter grammar (protocol/SEARCH.md, T25) and its suggestions; meaning-based search
// is VectorIndex.swift.
import Foundation
import SQLite3
import Synchronization

#if os(macOS)
  import AppKit
#endif

/// Search box syntax: free text plus `type:url`, `app:xcode`, `today`, `pinned`, `-` negation.
/// Anything not understood stays free text (protocol/SEARCH.md is the contract, Kotlin twin:
/// Search.kt).
public struct SearchQuery: Equatable, Sendable {
  public enum Day: String, Sendable { case today, yesterday, week }

  public var text = ""
  public var kind: ClipKind?
  public var notKinds: Set<ClipKind> = []
  public var app: String?
  public var notApp: String?
  public var day: Day?
  public var notDay: Day?
  public var pinned: Bool?  // true: pinned only, false: `-pinned`
  public var from: String?  // T33: words of the source's label, URL or window title
  public var notFrom: String?
  public var named = false  // T47: `;`, only named pins, the words are looked up in their names

  public init(_ raw: String) {
    var words: [Substring] = []
    for w in raw.split(whereSeparator: \.isWhitespace) where !apply(w.lowercased()) {
      guard w.hasPrefix(";") else {
        words.append(w)
        continue
      }
      named = true
      if w.count > 1 { words.append(w.dropFirst()) }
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
    } else if f.hasPrefix("from:"), f.count > 5 {
      if neg { notFrom = String(f.dropFirst(5)) } else { from = String(f.dropFirst(5)) }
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
  public static func implicitKind(_ raw: String) -> ClipKind? {
    kindWord(raw.trimmingCharacters(in: .whitespaces))
  }

  /// `[start, end)` in ms for a day; today and the week (7 days, today included) have no end.
  static func range(_ d: Day, startOfToday: Int64) -> (Int64, Int64?) {
    func start(daysAgo: Int) -> Int64 {  // by the calendar: a day may have 23 or 25 hours
      let today = Date(timeIntervalSince1970: Double(startOfToday) / 1000)
      let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: today) ?? today
      return Int64(Calendar.current.startOfDay(for: day).timeIntervalSince1970 * 1000)
    }
    return switch d {
    case .today: (startOfToday, nil)
    case .yesterday: (start(daysAgo: 1), startOfToday)
    case .week: (start(daysAgo: 6), nil)
    }
  }

  public func matches(_ c: Clip, startOfToday: Int64) -> Bool {
    func on(_ d: Day) -> Bool {
      let (a, b) = Self.range(d, startOfToday: startOfToday)
      return c.lastUsedAt >= a && b.map { c.lastUsedAt < $0 } != false
    }
    func source(_ w: String) -> Bool {
      SourceContext.keys.contains { c.meta[$0]?.lowercased().contains(w) == true }
    }
    func inApp(_ a: String) -> Bool {
      let id = c.sourceApp ?? ""
      return id.lowercased().contains(a) || AppNames.name(id)?.lowercased().contains(a) == true
    }
    return (kind == nil || c.kind == kind) && !notKinds.contains(c.kind)
      && (app.map(inApp) ?? true) && !(notApp.map(inApp) ?? false)
      && (from.map(source) ?? true) && !(notFrom.map(source) ?? false)
      && (day.map(on) ?? true) && !(notDay.map(on) ?? false)
      && (pinned.map { $0 == c.pinned } ?? true) && (!named || (c.pinned && c.name != nil))
  }

  /// Local midnight of the day `now` (ms) falls on.
  public static func startOfToday(now: Int64 = nowMs()) -> Int64 {
    let d = Date(timeIntervalSince1970: Double(now) / 1000)
    return Int64(Calendar.current.startOfDay(for: d).timeIntervalSince1970 * 1000)
  }

  /// `%`, `_` and `\` typed in `app:` are literal (bound with `ESCAPE '\'`).
  static func likeEscaped(_ s: String) -> String {
    s.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_")
  }
}

/// T45: the `sourceApp` of a clip an AI agent added is this and the agent's name.
public let agentAppPrefix = "agent:"

/// An installed app's name (macOS; iOS can't look one up).
public func appDisplayName(_ bundle: String?) -> String? {
  if let bundle, bundle.hasPrefix(agentAppPrefix) {
    return bundle.dropFirst(agentAppPrefix.count) + " (agent)"
  }
  #if os(macOS)
    guard let bundle, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    else { return nil }
    return appDisplayName(url: url)
  #else
    return nil
  #endif
}

public func appDisplayName(url: URL) -> String {
  FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
}

/// Bundle id → display name, cached: LaunchServices is slow and `app:` filters ask per keystroke.
public enum AppNames: Sendable {
  public static let cache = Mutex<[String: String?]>([:])  // checks seed it
  public static func name(_ bundle: String) -> String? {
    guard !bundle.isEmpty else { return nil }
    if let hit = cache.withLock({ $0[bundle] }) { return hit }
    let n = appDisplayName(bundle)
    cache.withLock { $0[bundle] = n }
    return n
  }
}

/// What the history holds (T25), read once per panel open: counts per kind, the top 8 apps, and
/// the pinned and today counts.
public struct Facets: Decodable, Equatable, Sendable {
  public struct App: Decodable, Equatable, Sendable {
    public var id: String
    public var name: String?
    public var count: Int
  }
  public var kinds: [String: Int] = [:]
  public var apps: [App] = []
  public var pinned = 0
  public var today = 0

  public init(
    kinds: [String: Int] = [:], apps: [App] = [], pinned: Int = 0, today: Int = 0
  ) {
    self.kinds = kinds
    self.apps = apps
    self.pinned = pinned
    self.today = today
  }
}

/// A filter offered for the token being typed: "App: Safari (42)" adds `app:com.apple.safari`.
public struct FilterSuggestion: Equatable, Sendable {
  public var label: String
  public var token: String

  public init(
    label: String, token: String
  ) {
    self.label = label
    self.token = token
  }
}

extension ClipKind {
  public var label: String {
    switch self {
    case .url: "Link"
    case .json: "JSON"
    case .otp: "One-time code"
    default: rawValue.capitalized
    }
  }
}

/// protocol/SEARCH.md "Facets and suggestions"; Kotlin twin: `filterSuggestions` in Search.kt.
public func filterSuggestions(_ lastToken: String, _ f: Facets) -> [FilterSuggestion] {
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
    for (w, neg) in [(q.from, false), (q.notFrom, true)] {  // T33
      guard let w else { continue }
      let any = SourceContext.keys.map {
        "has_ci(json_extract(clips.meta, '$.\($0)'), ?)"
      }.joined(separator: " OR ")
      conds.append("\(neg ? "NOT " : "")(CASE WHEN json_valid(clips.meta) THEN \(any) ELSE 0 END)")
      args += SourceContext.keys.map { _ in w }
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
  public func appIds(named name: String) throws -> [String] {
    var ids: [String] = []
    try run("SELECT DISTINCT sourceApp FROM clips WHERE deleted=0 AND sourceApp IS NOT NULL") {
      if let id = self.text($0, 0) { ids.append(id) }
    }
    return ids.filter { AppNames.name($0)?.lowercased().contains(name) == true }
  }

  /// One GROUP BY over the visible clips (T25). ponytail: the url count is `kind=url` only, while
  /// `type:url` alone also lists text with a link inside (T22); add a second count if it confuses.
  public func facets(now: Int64 = nowMs()) throws -> Facets {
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

// MARK: - Substring search (T26)

/// Search normal form, the same in Search.kt (protocol/vectors/search.json `norm` is the contract):
/// NFKC, lowercase, ё→е, ς→σ (Kotlin's lowercase writes a final sigma, Swift's doesn't), quotes
/// folded, whitespace runs → one space, trimmed. Whitespace is a spelled-out set: after NFKC every
/// other space is U+0020, and Swift's and Java's own whitespace sets differ.
public func searchNorm(_ s: String) -> String {
  var out = String.UnicodeScalarView()
  var gap = false
  for u in s.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
    if normSpaces.contains(u) {
      gap = !out.isEmpty
      continue
    }
    if gap { out.append(" ") }
    gap = false
    out.append(normFold[u] ?? u)
  }
  return String(out)
}

private let normSpaces = Set("\t\n\u{0B}\u{0C}\r \u{85}\u{1680}\u{2028}\u{2029}".unicodeScalars)
private let normFold: [Unicode.Scalar: Unicode.Scalar] = [
  "ё": "е", "ς": "σ", "‘": "'", "’": "'", "‚": "'", "‛": "'", "′": "'",
  "“": "\"", "”": "\"", "„": "\"", "‟": "\"", "″": "\"",
]

extension Store {
  /// clips_tri needs `contentless_delete` (SQLite 3.43); below it search scans instead.
  public static let trigramOK = sqlite3_libversion_number() >= 3_043_000
  public static let searchTextCap = 65_536  // bytes of UTF-8 indexed per clip
  static let scanRows = 500  // the scan looks at this many most recent clips

  /// Never edit: databases already hold it (a change needs a new migration).
  public static let trigramSQL = """
    CREATE VIRTUAL TABLE clips_tri USING fts5(t, content='', contentless_delete=1, tokenize='trigram');
    CREATE TRIGGER clips_tri_ai AFTER INSERT ON clips
      WHEN new.searchText IS NOT NULL AND new.sensitive=0 AND new.deleted=0 BEGIN
      INSERT INTO clips_tri(rowid, t) VALUES (new.rowid, new.searchText);
    END;
    CREATE TRIGGER clips_tri_ad AFTER DELETE ON clips BEGIN DELETE FROM clips_tri WHERE rowid=old.rowid; END;
    CREATE TRIGGER clips_tri_au AFTER UPDATE OF searchText, sensitive, deleted ON clips BEGIN
      DELETE FROM clips_tri WHERE rowid=old.rowid;
      INSERT INTO clips_tri(rowid, t) SELECT new.rowid, new.searchText
        WHERE new.searchText IS NOT NULL AND new.sensitive=0 AND new.deleted=0;
    END;
    """
  /// From scratch, with the FTS index (`reindex`): after a migration or a VACUUM only.
  static let trigramFillSQL = """
    INSERT INTO clips_tri(clips_tri) VALUES('delete-all');
    INSERT INTO clips_tri(rowid, t) SELECT rowid, searchText FROM clips
      WHERE searchText IS NOT NULL AND sensitive=0 AND deleted=0;
    """

  /// What substring search reads for a clip: nil for a secret (and a tombstone); else the normal
  /// form of text, title and OCR, the first 64 KB only.
  public static func searchTextFor(text: String?, title: String?, ocr: String?, sensitive: Bool)
    -> String?
  {
    let parts = [text, title, ocr].compactMap { $0 }
    guard !sensitive, !parts.isEmpty else { return nil }
    let raw = parts.joined(separator: "\n")
    // 4× the cap before normalizing (it can shrink the text: whitespace runs, compositions)
    let s = searchNorm(String(raw.unicodeScalars.prefix(4 * searchTextCap)))
    guard s.utf8.count > searchTextCap else { return s }
    var end = s.utf8.index(s.utf8.startIndex, offsetBy: searchTextCap)
    while s.utf8[end] & 0xC0 == 0x80 { s.utf8.formIndex(before: &end) }  // not mid-character
    return String(s.unicodeScalars[..<end])
  }

  /// Recomputes one clip's searchText after a write of its text, title, OCR or secret flag. A clip
  /// that became a secret on the way (a re-copy, a synced record) loses its source here too (T33).
  func refreshSearchText(id: String) throws {
    var st: String?
    try run("SELECT text, title, ocr, sensitive OR deleted FROM clips WHERE id=?", [id]) {
      st = Self.searchTextFor(
        text: self.text($0, 0), title: self.text($0, 1), ocr: self.text($0, 2),
        sensitive: sqlite3_column_int($0, 3) != 0)
    }
    try run("UPDATE clips SET searchText=?1 WHERE id=?2 AND searchText IS NOT ?1", [st, id])
    try run(
      "UPDATE clips SET meta=\(Self.metaWithoutSource) WHERE id=? AND sensitive=1 AND instr(meta, '\"src')",
      [id])
  }

  /// At open: fills searchText once after the migration that added it (v10 leaves a kv flag, so a
  /// crash before the fill retries it), and creates clips_tri if missing, asking for the `reindex`
  /// that fills it in the same transaction (a crash in between still fills it next launch).
  func setUpSubstring() throws {
    if try kv(Self.backfillKey) != nil { try backfillSearchText() }
    guard Self.trigramOK else { return }
    var exists = false
    try run("SELECT 1 FROM sqlite_master WHERE name='clips_tri'") { _ in exists = true }
    if !exists {
      try exec(
        """
        BEGIN; \(Self.trigramSQL)
        INSERT OR REPLACE INTO kv(key, value) VALUES('\(Self.reindexPendingKey)', '1'); COMMIT;
        """)
    }
  }

  public static let backfillKey = "searchText.backfill"

  /// One transaction over the live, non-secret clips; clears the v10 flag.
  private func backfillSearchText() throws {
    try run("BEGIN IMMEDIATE")
    do {
      try run("DELETE FROM kv WHERE key=?", [Self.backfillKey])
      var rows: [(Int64, String?)] = []
      try run("SELECT rowid, text, title, ocr FROM clips WHERE deleted=0 AND sensitive=0") {
        let t = Self.searchTextFor(
          text: self.text($0, 1), title: self.text($0, 2), ocr: self.text($0, 3), sensitive: false)
        rows.append((sqlite3_column_int64($0, 0), t))
      }
      for r in rows { try run("UPDATE clips SET searchText=? WHERE rowid=?", [r.1, r.0]) }
      try run("COMMIT")
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }

  /// Tiers (T26): A = word-prefix FTS (`prefixSearch`), unchanged and first; B = substring hits
  /// below it, de-duplicated (trigram, and a bounded scan for short CJK, identifier-like or
  /// otherwise empty queries). The panel adds meaning-based hits (tier C) below both.
  public func search(_ q: SearchQuery, limit: Int, now: Int64 = nowMs()) throws -> [Clip] {
    if q.named { return try Array(namedPins(q, now: now).prefix(limit)) }
    let n = searchNorm(q.text)
    var bare = SearchQuery("")
    bare.text = q.text
    // T47: a pin called what was typed (no filters) goes above everything
    let pins = q == bare && !n.isEmpty ? try namedPins(q, now: now) : []
    let first = Set(pins.map(\.id))
    let words = try prefixSearch(q, limit: limit, now: now).filter { !first.contains($0.id) }
    let a = Array((pins + words).prefix(limit))
    guard !n.isEmpty, a.count < limit else { return a }
    var conds = [Self.visible]
    var args: [Any?] = [now]
    if let k = q.kind {
      conds.append("clips.kind=?")
      args.append(k.rawValue)
    }
    let f = try filterSQL(q, now: now)
    conds += f.conds
    args += f.args
    let tail =
      " AND \(conds.joined(separator: " AND "))"
      + " ORDER BY clips.pinned DESC, clips.lastUsedAt DESC LIMIT ?"
    var seen = Set(a.map(\.id))
    var out = a
    // A broken substring index never costs the word-prefix rows: logged, tier A still shows.
    func take(_ sql: String) {
      do {
        try run("SELECT \(Self.cols) \(sql)\(tail)", [n as Any?] + args + [limit + seen.count]) {
          let c = self.clip($0)
          if out.count < limit, seen.insert(c.id).inserted { out.append(c) }
        }
      } catch { print("substring search:", error) }
    }
    let tri = Self.trigramOK && n.unicodeScalars.count >= 3
    if tri {
      take(
        """
        FROM clips_tri JOIN clips ON clips.rowid = clips_tri.rowid
          WHERE clips_tri MATCH '"' || replace(?, '"', '""') || '"'
        """)
    }
    if !Self.trigramOK || Self.wantsScan(n) || words.isEmpty {
      take(
        """
        FROM clips WHERE clips.rowid IN (SELECT rowid FROM clips WHERE deleted=0 AND sensitive=0
          ORDER BY lastUsedAt DESC LIMIT \(Self.scanRows)) AND instr(clips.searchText, ?) > 0
        """)
    }
    return out
  }

  /// A 1–2 character query with CJK in it, or one that looks like an identifier, hash or path.
  static func wantsScan(_ n: String) -> Bool {
    let u = n.unicodeScalars
    if u.count <= 2, u.contains(where: isCJK) { return true }
    let marks = "0123456789_./".unicodeScalars
    let ident = u.allSatisfy {
      $0.isASCII && ($0.properties.isAlphabetic || $0 == "-" || marks.contains($0))
    }
    return ident && u.contains { marks.contains($0) }
  }

  static func isCJK(_ u: Unicode.Scalar) -> Bool {
    switch u.value {
    case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x3FFFF:
      return true
    default: return false
    }
  }
}

extension Store {
  /// `type:url` alone also finds clips with a link inside (never a secret, a picture or files), after
  /// the real links.
  static let kindOrLink = """
    (clips.kind=? OR (clips.sensitive=0 AND clips.kind NOT IN ('image','files') \
    AND (clips.text LIKE '%http://%' OR clips.text LIKE '%https://%')))
    """
  static let linksFirst = "clips.kind='url' DESC, "
}
