// T21: removes trackers from links when they're pasted (the original stays in history). Pure.
// The same rules, literally, as LinkCleaner.kt on Android; protocol/vectors/links.json is the
// contract. Works on the raw string: a kept query pair is never re-encoded, so signed or encoded
// links come out byte for byte. Never makes a network request (short links are never followed).
import Foundation
import KopumiCore

enum LinkCleaner {
  /// Removed on every site (plus every `utm_*`). Keys are compared percent-decoded and lowercased.
  static let global: Set<String> = [
    "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "mc_eid", "_hsenc", "_hsmi",
    "mkt_tok", "igshid", "yclid", "ysclid", "twclid", "ttclid", "li_fat_id",
    "igsh", "srsltid", "gad_source",
  ]
  /// Any of these (or `expires` with `key-pair-id`) marks a signed link: it's never touched.
  static let signed: Set<String> = [
    "x-amz-signature", "x-amz-credential", "signature", "sig", "token",
  ]
  /// Links in a text are looked for in its first 20k UTF-16 units only.
  static let scanLimit = linkScanLimit
  /// The link finder, character for character the same as LinkCleaner.kt's (ICU on both): http(s)
  /// not inside another URL or word, then URL characters only (ASCII), stopping before a second link
  /// glued on with a separator. NSDataDetector isn't used: it swallows text after a link (`**`,
  /// CJK punctuation, NBSP), and a dropped tracker would take that text with it. One compiled
  /// pattern for the app (immutable, thread-safe); T22 can reuse it.
  static let pattern =
    #"(?i)(?<![a-z0-9/=&?%#@.+\-])https?://(?:(?![,;!'()*\[\]]https?://)[a-z0-9\-._~:/?#\[\]@!$&'()*+,;=%])+"#
  static let finder = try? NSRegularExpression(pattern: pattern)

  /// The link without its trackers and redirect wrappers, and what went (a wrapper counts as its
  /// host). Nil when nothing changed, or the link must not be touched.
  static func clean(_ url: String) -> (url: String, removed: [String])? {
    var cur = url
    var removed: [String] = []
    for _ in 0..<3 {
      guard let p = parse(cur), let target = unwrap(p, cur) else { break }
      removed.append(p.host)
      cur = target
    }
    if let p = parse(cur), !isPrivate(p.host), let (out, gone) = strip(p) {
      cur = out
      removed += gone
    }
    return removed.isEmpty || cur == url ? nil : (cur, removed)
  }

  /// Cleans every http(s) link found in `text` (its first 20k units), from the end backwards so the
  /// ranges stay valid. Nil when no link changed.
  static func cleanText(_ text: String) -> (text: String, removed: Int)? {
    guard let finder else { return nil }
    let ns = NSMutableString(string: text)
    let scan = NSRange(location: 0, length: min(ns.length, scanLimit))
    var total = 0
    for m in finder.matches(in: text, range: scan).reversed() {
      // a link cut by the scan limit isn't whole: leave it
      if NSMaxRange(m.range) == scan.length, scan.length < ns.length { continue }
      if runsOn(text, after: NSMaxRange(m.range)) { continue }
      let r = NSRange(
        location: m.range.location, length: trimLinkEnd(ns, m.range) - m.range.location)
      guard let (url, removed) = clean(ns.substring(with: r)) else { continue }
      ns.replaceCharacters(in: r, with: url)
      total += removed.count
    }
    return total == 0 ? nil : (ns as String, total)
  }

  /// A letter right behind the link (`utm_campaign=весна`): the link may well go on, so cutting a
  /// tracker out of the part found would leave a broken one.
  private static func runsOn(_ text: String, after end: Int) -> Bool {
    let i = String.Index(utf16Offset: end, in: text)
    guard i < text.endIndex else { return false }
    switch text.unicodeScalars[i].properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
      .decimalNumber:
      return true
    default: return false
    }
  }

  /// Kinds never cleaned: pictures, files, and code/JSON (a URL in code or config is meant as is).
  static let skipKinds: Set<ClipKind> = [.image, .files, .code, .json]

  /// What pasting `clip` cleans: never a secret or a skipped kind, and only with the pref on.
  static func forPaste(_ clip: Clip, enabled: Bool = Prefs.cleanLinksOnPaste) -> (
    text: String, removed: Int
  )? {
    guard enabled, !clip.sensitive, !skipKinds.contains(clip.kind), let t = clip.text
    else { return nil }
    return cleanText(t)
  }

  // MARK: - Parts of a raw URL string

  struct Parts {
    var head: Substring  // scheme://authority
    var host: String  // lowercased, no port; IPv6 keeps its brackets
    var path: Substring
    var query: Substring?  // after "?", before "#"
    var fragment: Substring  // "#…" or empty
  }

  /// http(s) only, with a host and no `user:pass@` (that's a secret's business, never ours).
  static func parse(_ url: String) -> Parts? {
    guard let sep = url.range(of: "://") else { return nil }
    let scheme = url[..<sep.lowerBound].lowercased()
    guard scheme == "http" || scheme == "https" else { return nil }
    let rest = url[sep.upperBound...]
    let authEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
    let authority = rest[..<authEnd]
    guard !authority.isEmpty, !authority.contains("@"),
      !authority.contains(where: { $0.isWhitespace })
    else { return nil }
    var host = authority.lowercased()
    if let close = host.firstIndex(of: "]") {
      host = String(host[...close])
    } else if let colon = host.lastIndex(of: ":") {
      host = String(host[..<colon])
    }
    guard !host.isEmpty else { return nil }
    let tail = rest[authEnd...]
    let hash = tail.firstIndex(of: "#") ?? tail.endIndex
    let beforeHash = tail[..<hash]
    let q = beforeHash.firstIndex(of: "?")
    return Parts(
      head: url[..<authEnd], host: host, path: beforeHash[..<(q ?? beforeHash.endIndex)],
      query: q.map { beforeHash[beforeHash.index(after: $0)...] }, fragment: tail[hash...])
  }

  /// localhost, *.local, single-label intranet names, private, link-local and CGNAT IPv4, and IPv6
  /// loopback, unique-local, link-local and IPv4-mapped. A trailing dot doesn't hide one.
  static func isPrivate(_ host: String) -> Bool {
    var host = host
    while host.hasSuffix(".") { host.removeLast() }
    if host.hasPrefix("[") {
      let ip = host.dropFirst().hasSuffix("]") ? host.dropFirst().dropLast() : host.dropFirst()
      return ip == "::1"
        || ["fc", "fd", "fe8", "fe9", "fea", "feb", "::ffff:"].contains {
          ip.hasPrefix($0)
        }
    }
    if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
      || !host.contains(".")
    {
      return true
    }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    let o = parts.compactMap { Int($0) }.filter { (0...255).contains($0) }
    guard parts.count == 4, o.count == 4 else { return false }
    return o[0] == 10 || o[0] == 127 || (o[0] == 172 && (16...31).contains(o[1]))
      || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
      || (o[0] == 100 && (64...127).contains(o[1]))
  }

  /// `host` is `domain` or a subdomain of it.
  static func on(_ host: String, _ domain: String) -> Bool {
    host == domain || host.hasSuffix("." + domain)
  }

  /// google.com, www.google.co.uk, amazon.de: a `brand` label followed by 1–2 short (TLD) labels.
  static func isBrand(_ host: String, _ brand: String) -> Bool {
    let labels = host.split(separator: ".", omittingEmptySubsequences: false)
    guard let i = labels.lastIndex(where: { $0 == brand }) else { return false }
    let tld = labels[(i + 1)...]
    return (1...2).contains(tld.count) && tld.allSatisfy { (1...3).contains($0.count) }
  }

  /// Per-site trackers: exact keys and key prefixes.
  private static func siteRule(_ host: String) -> (keys: Set<String>, prefixes: [String]) {
    if on(host, "youtube.com") || on(host, "youtu.be") || on(host, "spotify.com") {
      return (["si"], [])
    }
    if isBrand(host, "amazon") { return (["ref", "ref_"], ["pd_rd_", "pf_rd_"]) }
    if on(host, "x.com") || on(host, "twitter.com") { return (["s", "t"], []) }
    if on(host, "facebook.com") { return (["__tn__"], ["__cft__"]) }
    if on(host, "linkedin.com") { return (["trk", "trackingid"], []) }
    return ([], [])
  }

  private static func pairs(_ p: Parts) -> [Substring] {
    p.query.map { $0.split(separator: "&", omittingEmptySubsequences: false) } ?? []
  }

  /// A pair's key, percent-decoded (as is if that fails) and lowercased.
  private static func key(_ pair: Substring) -> String {
    let raw = String(pair[..<(pair.firstIndex(of: "=") ?? pair.endIndex)])
    return (raw.removingPercentEncoding ?? raw).lowercased()
  }

  /// The redirect's target, if `p` is a known redirect wrapping an http(s) link.
  private static func unwrap(_ p: Parts, _ url: String) -> String? {
    let h = p.host
    let params: [String]
    if isBrand(h, "google"), p.path.hasPrefix("/amp/s/") {
      let target = "https://" + url[url.index(p.path.startIndex, offsetBy: 7)...]
      return parse(target) == nil ? nil : target
    } else if isBrand(h, "google"), p.path == "/url" {
      params = ["q", "url"]  // search results send an empty q= and the link in url=
    } else if (h == "l.facebook.com" || h == "lm.facebook.com") && p.path == "/l.php"
      || h == "l.instagram.com"
    {
      params = ["u"]
    } else if h == "out.reddit.com" || h.hasSuffix(".safelinks.protection.outlook.com")
      || (h == "slack-redir.net" && p.path == "/link")
      || (h == "steamcommunity.com" && p.path.hasPrefix("/linkfilter"))
    {
      params = ["url"]
    } else {
      return nil
    }
    for param in params {
      guard let pair = pairs(p).first(where: { key($0) == param }),
        let eq = pair.firstIndex(of: "="),
        let target = String(pair[pair.index(after: eq)...]).removingPercentEncoding,
        !target.contains(where: { $0.isWhitespace || $0.isNewline }), parse(target) != nil
      else { continue }
      return target
    }
    return nil
  }

  /// Drops tracker pairs (and Amazon's `/ref=…` path segment); kept pairs are rejoined byte for byte.
  private static func strip(_ p: Parts) -> (String, [String])? {
    let all = pairs(p)
    let keys = all.map(key)
    if keys.contains(where: signed.contains)
      || (keys.contains("expires") && keys.contains("key-pair-id"))
    {
      return nil
    }
    let site = siteRule(p.host)
    var removed: [String] = []
    var path = String(p.path)
    if isBrand(p.host, "amazon"), let r = path.range(of: "/ref=") {
      path.removeSubrange(
        r.lowerBound..<(path[r.upperBound...].firstIndex(of: "/") ?? path.endIndex))
      removed.append("ref")
    }
    var kept: [Substring] = []
    for (pair, k) in zip(all, keys) {
      if k.hasPrefix("utm_") || global.contains(k) || site.keys.contains(k)
        || site.prefixes.contains(where: { k.hasPrefix($0) })
      {
        removed.append(k)
      } else {
        kept.append(pair)
      }
    }
    guard !removed.isEmpty else { return nil }
    let query = kept.allSatisfy(\.isEmpty) ? "" : "?" + kept.joined(separator: "&")
    return (p.head + path + query + p.fragment, removed)
  }
}
