// T33: where a clip came from, kept in its `meta` as `src`, `srcTitle` and `srcLabel`: cleaning,
// labels, storing and syncing it. The Mac reads it through Accessibility (SourceReading.swift).
import Foundation
import SQLite3

public struct SourceContext: Equatable, Sendable {
  /// `sanitize`d: a web page or a file URL.
  public var url: String?
  public var title: String?
  /// A private browser window: nothing of it is kept, not even what the pasteboard says.
  public var isPrivate = false

  public init(
    url: String? = nil, title: String? = nil, isPrivate: Bool = false
  ) {
    self.url = url
    self.title = title
    self.isPrivate = isPrivate
  }

  public static let keys = ["src", "srcTitle", "srcLabel"]

  public static let syncTitlesKey = "syncSourceTitles"
  /// Only the Mac reads window titles, and only it holds them back (off by default). The iPhone sends
  /// on what it received, like Android, or an edit there would lose them elsewhere.
  public static var syncTitles: Bool {
    #if os(macOS)
      UserDefaults.standard.bool(forKey: syncTitlesKey)
    #else
      true
    #endif
  }

  /// The clip's meta keys. A title or URL that itself holds a secret is left out.
  public var meta: [String: String] {
    var m: [String: String] = [:]
    let t = title.map(Self.oneLine).flatMap { $0.isEmpty || isSensitive($0) ? nil : $0 }
    m["srcTitle"] = t.map { String($0.prefix(200)) }
    if let url {
      m["src"] = url
      m["srcLabel"] = Self.label(for: url, title: t)
    }
    return m
  }

  public static func oneLine(_ s: String) -> String {
    s.split { $0.isWhitespace || $0.isNewline }.joined(separator: " ")
  }
}

// MARK: - Cleaning and labels (pure)

extension SourceContext {
  /// Query keys worth keeping: a search, an item id, a video, a page. The rest may track or
  /// identify the user.
  static let queryKeys: Set<String> = ["q", "id", "v", "p"]

  /// A web URL without fragment, login and unknown query keys, or a file URL. Nil for anything else,
  /// and for a URL that still holds a token.
  public static func sanitize(_ raw: String) -> String? {
    func clean(_ s: String) -> String? {
      // not card numbers: one long id in ten (a tweet's) passes their checksum
      // nor "sk-" inside a word: "flask-login-tutorial-for-beginners" (P-24)
      let secret = secretMatch(s.replacing(/[A-Za-z0-9]sk-/, with: "-"), sourceApp: nil)
      return secret == nil || secret?.kind == "card" ? s : nil
    }
    if raw.hasPrefix("/") { return sanitize(URL(fileURLWithPath: raw).absoluteString) }
    guard raw.utf8.count <= 8192, var c = URLComponents(string: raw) else { return nil }
    let scheme = c.scheme?.lowercased()
    if scheme == "file" { return clean(raw) }
    guard scheme == "http" || scheme == "https", c.host?.isEmpty == false else { return nil }
    (c.fragment, c.user, c.password) = (nil, nil, nil)
    let kept = (c.percentEncodedQueryItems ?? []).filter { queryKeys.contains($0.name) }
    c.percentEncodedQueryItems = kept.isEmpty ? nil : kept
    return c.string.flatMap(clean)
  }

  /// "github.com › apple/swift › PR #123". `title`: the window's, for the few sites whose URL says
  /// nothing (YouTube, Google Docs); nil makes a label from the URL alone.
  public static func label(for url: String, title: String?) -> String? {
    guard let u = URL(string: url) else { return nil }
    if u.isFileURL { return u.lastPathComponent }
    guard let host = u.host()?.lowercased().replacing(/^www\./, with: "") else { return nil }
    let parts = [host] + site(host, u.pathComponents.filter { $0 != "/" }, title: title)
    return String(oneLine(parts.joined(separator: " › ")).prefix(120))
  }

  private static func site(_ host: String, _ p: [String], title: String?) -> [String] {
    func words(_ slug: String) -> String { slug.replacing(/[-_]+/, with: " ") }
    func before(_ marker: String) -> [String]? {  // "(3) Title - YouTube - Google Chrome"
      title.flatMap { t in t.range(of: marker).map { String(t[..<$0.lowerBound]) } }
        .map { [$0.replacing(#/^\(\d+\) /#, with: "")] }
    }
    func after(_ key: String) -> String? {
      p.firstIndex(of: key).flatMap { p.indices.contains($0 + 1) ? p[$0 + 1] : nil }
    }
    let first = Array(p.prefix(1))
    switch host {
    case "github.com" where p.count >= 2:
      let repo = "\(p[0])/\(p[1])"
      guard p.count >= 4 else { return [repo] }
      switch p[2] {
      case "pull": return [repo, "PR #\(p[3])"]
      case "issues": return [repo, "issue #\(p[3])"]
      case "commit": return [repo, "commit \(p[3].prefix(7))"]
      case "blob", "tree": return [repo, p.last!]
      default: return [repo, p[2]]
      }
    case "stackoverflow.com" where p.count >= 3 && p[0] == "questions": return [words(p[2])]
    case "youtube.com": return before(" - YouTube") ?? first
    case "docs.google.com":
      return before(" - Google ") ?? first
    case "notion.so", "app.notion.com":
      return p.last.map { [words($0.replacing(/-?[0-9a-f]{32}$/, with: ""))] } ?? []
    case "linear.app": return after("issue").map { [$0] } ?? first
    case "reddit.com" where p.count >= 2 && p[0] == "r":
      return ["r/\(p[1])"] + (p.count >= 5 ? [words(p[4])] : [])
    case _ where host.hasSuffix(".atlassian.net"): return after("browse").map { [$0] } ?? first
    case _ where host.hasSuffix("wikipedia.org"): return after("wiki").map { [words($0)] } ?? first
    default: return first
    }
  }
}

// MARK: - Storing and syncing it

extension Store {
  /// SQL `has_ci(text, word)`: the same test as `SearchQuery.matches`. LIKE folds ASCII case only.
  func addSourceMatch() {
    sqlite3_create_function(
      db, "has_ci", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil,
      { ctx, _, args in
        guard let a = sqlite3_value_text(args![0]), let b = sqlite3_value_text(args![1]) else {
          return sqlite3_result_int(ctx, 0)
        }
        let found = String(cString: a).lowercased().contains(String(cString: b))
        sqlite3_result_int(ctx, found ? 1 : 0)
      }, nil, nil)
  }

  /// A clip's meta without its source: a secret never keeps where it came from.
  static let metaWithoutSource = """
    CASE WHEN json_valid(meta) THEN nullif(json_remove(meta, '$.src', '$.srcTitle', '$.srcLabel'), '{}') END
    """

  /// The row's meta as strings (column 15 of `cols`, without the thumbnail).
  public func meta(_ st: OpaquePointer, _ i: Int32) -> [String: String] {
    text(st, i).flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
      ?? [:]
  }
}

extension SyncRecord {
  /// The record as it leaves this Mac. Window titles stay here unless the user turned them on, and
  /// so do file paths and what a label took from a title. (SYNC.md, "Source in meta")
  public func withoutLocalSource(titles: Bool = SourceContext.syncTitles) -> SyncRecord {
    guard !titles, var m = metaObject, m["src"] != nil || m["srcTitle"] != nil else { return self }
    m["srcTitle"] = nil
    if case .string(let url)? = m["src"] {
      let isWeb = url.lowercased().hasPrefix("http")
      if !isWeb { m["src"] = nil }
      m["srcLabel"] = isWeb ? SourceContext.label(for: url, title: nil).map(AnyJSON.string) : nil
    }
    var r = self
    r.metaObject = m
    return r
  }

  /// An incoming record with this Mac's own source keys put back before the merge: what was held
  /// back above is neither lost here nor seen as a difference (which would push it forever).
  /// A device that holds nothing back merges `meta` whole.
  func keepingSource(of local: SyncRecord?) -> SyncRecord {
    #if !os(macOS)
      return self
    #else
      guard !deleted, let local, !local.deleted, let mine = local.metaObject else { return self }
      var m = metaObject ?? [:]
      for k in SourceContext.keys { m[k] = mine[k] ?? m[k] }
      var r = self
      if m == mine { r.meta = local.meta } else if m != metaObject ?? [:] { r.metaObject = m }
      return r
    #endif
  }

  private var metaObject: [String: AnyJSON]? {
    get {
      meta.flatMap { try? JSONDecoder().decode([String: AnyJSON].self, from: Data($0.utf8)) }
    }
    set {
      let e = JSONEncoder()
      e.outputFormatting = .sortedKeys  // the same string every time: merges compare it
      meta =
        newValue?.isEmpty == false
        ? (try? e.encode(newValue)).flatMap { String(data: $0, encoding: .utf8) } : nil
    }
  }
}
