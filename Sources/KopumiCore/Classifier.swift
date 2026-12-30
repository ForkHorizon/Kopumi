// Instant rule-based clip typing, secret detection, and context-aware paste rules.
import Foundation

public enum ClipKind: String, CaseIterable, Codable, Sendable {
  case text, url, email, phone, address, date, color, json, code, table, image, files
  case otp  // T23: a one-time code (Otp.swift); never synced, so older devices never see it

  public var symbol: String {
    switch self {
    case .text: "text.alignleft"
    case .url: "link"
    case .email: "envelope"
    case .phone: "phone"
    case .address: "mappin.and.ellipse"
    case .date: "calendar"
    case .color: "paintpalette"
    case .json: "curlybraces"
    case .code: "chevron.left.forwardslash.chevron.right"
    case .table: "tablecells"
    case .image: "photo"
    case .files: "doc"
    case .otp: "number"
    }
  }
}

public struct Classification: Equatable, Sendable {
  public var kind: ClipKind
  public var meta: [String: String] = [:]
}

public let terminalApps: Set<String> = [
  "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
  "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
]
public let editorApps: Set<String> = [
  "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed",
  "com.sublimetext.4", "com.panic.Nova",
]

public func isCodeApp(_ bundle: String) -> Bool {
  terminalApps.contains(bundle) || editorApps.contains(bundle) || bundle.hasPrefix("com.jetbrains.")
}

/// Instant, rule-based type detection. No LLM on the copy path.
public func classify(_ raw: String, sourceApp: String? = nil) -> Classification {
  let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !s.isEmpty else { return .init(kind: .text) }

  if s.wholeMatch(of: /#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})/) != nil
    || s.wholeMatch(of: /(?:rgb|hsl)a?\(\s*[\d.%\s,\/]+\)/.ignoresCase()) != nil
  {
    return .init(kind: .color)
  }
  if let c = s.first, c == "{" || c == "[",
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) != nil
  {
    return .init(kind: .json)
  }
  if let m = wholeDataMatch(s) { return m }
  if isTable(s) { return .init(kind: .table) }
  if looksLikeCode(s, sourceApp: sourceApp) { return .init(kind: .code) }
  return .init(kind: .text)
}

/// Created once (slow to make); immutable, so safe from any thread.
private let wholeDetector = try? NSDataDetector(
  types: NSTextCheckingResult.CheckingType([.link, .phoneNumber, .address, .date]).rawValue)

/// URL / email / phone / address / date — only when the match covers the whole clip.
private func wholeDataMatch(_ s: String) -> Classification? {
  guard let d = wholeDetector else { return nil }
  let full = NSRange(s.startIndex..., in: s)
  guard let m = d.firstMatch(in: s, range: full), m.range == full else { return nil }
  switch m.resultType {
  case .link:
    guard let url = m.url else { return nil }
    if url.scheme == "mailto" { return .init(kind: .email) }
    return .init(kind: .url, meta: ["host": url.host ?? ""])
  case .phoneNumber: return .init(kind: .phone)
  case .address: return .init(kind: .address)
  case .date:
    guard let date = m.date else { return nil }
    return .init(kind: .date, meta: ["iso": ISO8601DateFormatter().string(from: date)])
  default: return nil
  }
}

/// ≥2 lines with the same number of non-leading tabs.
private func isTable(_ s: String) -> Bool {
  let lines = s.split(separator: "\n")
  guard lines.count >= 2, lines.allSatisfy({ $0.first != "\t" }) else { return false }
  let tabs = Set(lines.map { $0.filter { $0 == "\t" }.count })
  return tabs.count == 1 && tabs.first! > 0
}

// ponytail: marker heuristic, misfires on odd prose/code; swap for an on-device model in M3 if it bothers.
private let codeMarkers = [
  ";", "{", "}", "=>", "->", "==", "()", "</", "def ", "func ", "fn ", "class ",
  "import ", "return ", "const ", "let ", "var ", "SELECT ", "#include",
]

private func looksLikeCode(_ s: String, sourceApp: String?) -> Bool {
  let lines = s.split(whereSeparator: \.isNewline)
  if lines.count > 1, let app = sourceApp, isCodeApp(app) { return true }
  if lines.count == 1 { return codeMarkers.filter { s.contains($0) }.count >= 3 }
  let hits = lines.filter { l in codeMarkers.contains { l.contains($0) } }.count
  return Double(hits) / Double(lines.count) >= 0.5
}

// MARK: - Secrets. Same rules, same pattern strings as Android's Classifier.kt; the contract is
// protocol/vectors/classify.json.

/// Known token formats. Group 1, when present, is the prefix a masked label may show.
/// `\b` works as on Android (not by Unicode's word rules). The patterns below are constants that
/// `--check` runs, so a typo crashes there, not later.
public func re(_ pattern: String) -> Regex<AnyRegexOutput> {
  do { return try Regex(pattern).wordBoundaryKind(.simple) } catch {
    preconditionFailure("bad regex \(pattern): \(error)")
  }
}

// Regex is an immutable value that just lacks a Sendable conformance.
nonisolated(unsafe) private let secretPatterns: [(Regex<AnyRegexOutput>, String)] = [
  ("\\b(sk-)(?=[A-Za-z_\\-]{0,200}[0-9])[A-Za-z0-9_\\-]{20,}", "API key"),
  ("(gh[pousr]_)[A-Za-z0-9]{30,}", "GitHub token"),
  ("(github_pat_)[A-Za-z0-9_]{20,}", "GitHub token"),
  ("(AKIA)[0-9A-Z]{16}", "AWS key"),
  ("\\b(ASIA)[0-9A-Z]{16}\\b", "AWS key"),
  ("(xox[abeprs]-)[A-Za-z0-9\\-]{10,}", "Slack token"),
  ("(xapp-)[0-9A-Za-z\\-]{20,}", "Slack token"),
  ("((?:sk|rk)_(?:live|test)_)[A-Za-z0-9]{16,}", "Stripe key"),
  ("(AIza)[0-9A-Za-z_\\-]{35}", "Google API key"),
  ("(glpat-)[A-Za-z0-9_\\-]{20,}", "GitLab token"),
  ("(hf_)[A-Za-z0-9]{30,}", "Hugging Face token"),
  ("(npm_)[A-Za-z0-9]{36}", "npm token"),
  ("(pypi-)AgE[A-Za-z0-9_\\-]{50,}", "PyPI token"),
  ("(SG\\.)[A-Za-z0-9_\\-]{16,}\\.[A-Za-z0-9_\\-]{16,}", "SendGrid key"),
  ("(dop_v1_)[a-f0-9]{64}", "DigitalOcean token"),
  ("(shpat_)[a-fA-F0-9]{32}", "Shopify token"),
  ("(eyJ)[A-Za-z0-9_\\-]{8,}\\.[A-Za-z0-9_\\-]{8,}\\.[A-Za-z0-9_\\-]{8,}", "JWT"),
  ("(whsec_)[A-Za-z0-9+/=]{20,}", "webhook secret"),
  ("\\b(ya29\\.)[A-Za-z0-9_\\-]{20,}", "Google token"),
  ("(GOCSPX-)[A-Za-z0-9_\\-]{20,}", "Google client secret"),
  ("(AGE-SECRET-KEY-)1[0-9A-Z]{50,}", "age key"),
  ("https://hooks\\.slack\\.com/services/[A-Za-z0-9/]{20,}", "Slack webhook"),
  ("otpauth(?:-migration)?://", "authenticator link"),
  ("PuTTY-User-Key-File-[0-9]", "private key"),
  ("-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----", "private key"),
  // user:password@ in a URL. The scheme is bounded: a long unbroken text would be scanned over and
  // over (48 KB of hex took 9.5 s).
  ("(?:\\b|_)[a-z][a-z0-9+.\\-]{0,20}://[^/\\s:@]*:[^/\\s@]+@", "password"),
  ("kopumi://(?:pair|join)\\?", "pairing link"),  // carries the sync key, or an invite to it
].map { (re($0.0), $0.1) }

/// A random-looking value counts only in context: after a key-like name, a Bearer / Authorization
/// header, or as a `.env` value. The name is bounded: 48 KB of `token-token-…` took half a minute.
nonisolated(unsafe) private let secretContexts: [(Regex<AnyRegexOutput>, String)] = [
  (
    "(?i)(?:(?:api|private)[_\\-]?key|secret|token|passw(?:or)?d|auth(?!or))[A-Za-z0-9_\\-]{0,64}[\"']?[ \\t]*[=:][ \\t]*[\"']?"
      + "([A-Za-z0-9+/=_.~\\-]{20,})", "API key"
  ),
  (
    "(?i)(?:bearer[ \\t]+|authorization:[ \\t]*(?:basic[ \\t]+|token[ \\t]+)?)([A-Za-z0-9+/=_.~\\-]{20,})",
    "token"
  ),
  ("(?m)^[ \\t]*(?:export[ \\t]+)?[A-Z][A-Z0-9_]*=[\"']?([A-Za-z0-9+/=_.~\\-]{20,})", "env secret"),
].map { (re($0.0), $0.1) }

nonisolated(unsafe) private let bareHex = re("^[0-9a-fA-F]{7,64}$")
nonisolated(unsafe) private let dotted = re("^[A-Za-z0-9_\\-]+(?:\\.[A-Za-z0-9_\\-]+)+$")
nonisolated(unsafe) private let envLine = re(
  "^(?:export[ \\t]+)?[A-Z][A-Z0-9_]*=[\"']?([^\\s\"']+)[\"']?$")
nonisolated(unsafe) private let uuid = re(
  "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

/// Their copies count as secrets on any platform (Mac bundle ids and Android packages).
public let passwordManagers: Set<String> = [
  "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
  "com.lastpass.LastPass", "org.keepassxc.keepassxc", "com.apple.Passwords",
  "me.proton.pass.electron", "com.x8bit.bitwarden", "com.agilebits.onepassword",
  "com.lastpass.lpandroid", "com.dashlane", "keepass2android.keepass2android",
  "com.kunzisoft.keepass.free", "proton.android.pass",
]

/// Shannon entropy in bits per character.
func entropy(_ s: String) -> Double {
  let n = Double(s.count)
  return Dictionary(grouping: s, by: { $0 }).values.reduce(0) { h, group in
    let p = Double(group.count) / n
    return h - p * log2(p)
  }
}

// ponytail: 3.5 bits/char, not 4.0: a random 20–24 character token often scores under 4.0, context
// is required anyway, and 3.5 still rejects placeholders like `your_api_key_here_xxxx`.
private let minEntropy = 3.5

/// A bare git SHA, sha256 or UUID (all digits may still be a card).
private func isHashOrUUID(_ s: String) -> Bool {
  (s.wholeMatch(of: bareHex) != nil && !s.allSatisfy(\.isNumber)) || s.wholeMatch(of: uuid) != nil
}

/// A value after a key name that may be a secret: random-looking, not a path or a dotted name
/// (`com.app.Main`, a host, a version). After a plain `.env` name, not a hash or UUID either
/// (`GIT_COMMIT=<sha>`); after `api_key=` or `Bearer` those are common key formats.
private func secretLikeValue(_ v: String, hashOK: Bool) -> Bool {
  guard let c = v.first, !"/~.".contains(c), !v.hasPrefix("--"), v.wholeMatch(of: dotted) == nil,
    hashOK || !isHashOrUUID(v)
  else { return false }
  return entropy(v) >= minEntropy
}

public struct SecretMatch: Sendable {
  public let kind: String
  let prefix: String?  // a known token prefix, safe to show
  public let value: String  // the secret itself
}

public func secretMatch(_ raw: String, sourceApp: String?) -> SecretMatch? {
  let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
  if isHashOrUUID(s) { return nil }  // never a secret
  for (re, kind) in secretPatterns {
    if let m = s.firstMatch(of: re) {
      return SecretMatch(
        kind: kind, prefix: m.output.count > 1 ? m.output[1].substring.map(String.init) : nil,
        value: String(m.output[0].substring ?? ""))
    }
  }
  for (re, kind) in secretContexts {
    for m in s.matches(of: re) {
      guard let v = m.output[1].substring.map(String.init),
        secretLikeValue(v, hashOK: kind != "env secret")
      else { continue }
      let name = String(m.output[0].substring ?? "").lowercased()
      return SecretMatch(kind: name.contains("passw") ? "password" : kind, prefix: nil, value: v)
    }
  }
  let named = envPasswords(s) + (s.utf16.count <= namedPasswordLimit ? namedPasswords(s) : [])
  if let r = named.first {
    return SecretMatch(kind: "password", prefix: nil, value: String(s[r]))
  }
  if s.firstMatch(of: envLine) == nil, passwordLike(s) {
    return SecretMatch(kind: "password", prefix: nil, value: s)
  }
  for m in s.matches(of: /\b(?:\d[ \-]?){12,18}\d\b/)
  where cardDigits(String(m.output.filter(\.isNumber))) {
    return SecretMatch(kind: "card", prefix: nil, value: String(m.output))
  }
  if let app = sourceApp, passwordManagers.contains(app), s.count >= 20,
    !s.contains(where: \.isWhitespace), entropy(s) >= minEntropy
  {
    return SecretMatch(kind: "password", prefix: nil, value: s)
  }
  return nil
}

// T29: masking also covers a whole private key (to its END line, else to the end of the text)
// and a whole pairing link (detection needs less).
nonisolated(unsafe) private let maskOnly: [(Regex<AnyRegexOutput>, String)] = [
  (
    "-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----"
      + "(?:[\\s\\S]*?-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|[\\s\\S]*)",
    "private key"
  ),
  ("PuTTY-User-Key-File-[0-9][\\s\\S]*", "private key"),
  ("otpauth(?:-migration)?://\\S*", "authenticator link"),
  ("kopumi://(?:pair|join)\\?\\S*", "pairing link"),
].map { (re($0.0), $0.1) }
nonisolated(unsafe) private let cardNumber = re("\\b(?:\\d[ \\-]?){12,18}\\d\\b")

/// T29: every secret in a longer text, sorted and merged where they overlap: token formats, keyed
/// values (`api_key=…`, Bearer, `.env`, `password: …`) and card numbers. Masked before a cloud CLI.
public func secretRanges(_ s: String) -> [Range<String.Index>] { secretSpans(s).map(\.range) }

/// `secretRanges` with what each one is (the first pattern that found it).
private func secretSpans(_ s: String) -> [(range: Range<String.Index>, kind: String)] {
  var found = (maskOnly + secretPatterns).flatMap { re, kind in
    s.matches(of: re).map { (range: $0.range, kind: kind) }
  }
  for (re, kind) in secretContexts {
    for m in s.matches(of: re) {
      if let r = m.output[1].range, secretLikeValue(String(s[r]), hashOK: kind != "env secret") {
        let name = s[m.range.lowerBound..<r.lowerBound].lowercased()
        found.append((r, name.contains("passw") ? "password" : kind))
      }
    }
  }
  found += s.matches(of: cardNumber).map(\.range).filter {
    cardDigits(String(s[$0].filter(\.isNumber)))
  }.map { ($0, "card") }
  found += (envPasswords(s) + namedPasswords(s)).map { ($0, "password") }
  var merged: [(range: Range<String.Index>, kind: String)] = []
  let sorted = found.enumerated().sorted {
    ($0.element.range.lowerBound, $0.offset) < ($1.element.range.lowerBound, $1.offset)
  }.map(\.element)
  for (r, kind) in sorted {
    if let last = merged.last?.range, r.lowerBound <= last.upperBound {
      merged[merged.count - 1].range = last.lowerBound..<max(last.upperBound, r.upperBound)
    } else {
      merged.append((r, kind))
    }
  }
  return merged
}

nonisolated(unsafe) private let envLines = re(
  "(?m)^[ \\t]*(?:export[ \\t]+)?[A-Z][A-Z0-9_]*=[\"']?([^\\s\"']+)[\"']?[ \\t]*$")
/// `password: hunter2`, `"pwd": "x9"`: the name says what it is, so the value needs less.
nonisolated(unsafe) private let namedPassword = re(
  "(?:(?i)passw(?:or)?d|passwort|pwd|contraseña|[Hh]asło|[Пп]ароль|SECRET)[\"']?[ \\t]*[=:][ \\t]*[\"']?"
    + "([^\\s\"'<>{}&]{4,64})")
/// A longer text that mentions a password isn't a secret as a whole; the value is still masked.
private let namedPasswordLimit = 300

/// The values of `NAME=value` lines that look like passwords.
private func envPasswords(_ s: String) -> [Range<String.Index>] {
  s.matches(of: envLines).compactMap { m in
    m.output[1].range.flatMap { envPassword(String(s[$0])) ? $0 : nil }
  }
}

/// The values after a password's name, without the sentence's own punctuation. They need a digit
/// (`password: String`, `password: required`) and are no path, variable, dotted name or call.
private func namedPasswords(_ s: String) -> [Range<String.Index>] {
  s.matches(of: namedPassword).compactMap { m in
    guard var r = m.output[1].range else { return nil }
    while let last = s[r].last, ",;.)".contains(last) {
      r = r.lowerBound..<s.index(before: r.upperBound)
    }
    let v = s[r]
    guard v.count >= 4, let c = v.first, !"/~.$%([".contains(c), v.contains(where: isDigit),
      !v.contains("("), !v.contains("://"), v.wholeMatch(of: dotted) == nil
    else { return nil }
    return r
  }
}
private func isDigit(_ c: Character) -> Bool { ("0"..."9").contains(c) }

/// T45: text for an AI agent, each secret in it as `[redacted:api-key]`. The same rules as
/// `isSensitive`: what comes back never counts as a secret itself.
public func redactSecrets(_ s: String) -> String {
  func replaced(_ s: String, _ spans: [(range: Range<String.Index>, kind: String)]) -> String {
    var out = ""
    var at = s.startIndex
    for (r, kind) in spans {
      out += s[at..<r.lowerBound] + redactedTag(kind, String(s[r]))
      at = r.upperBound
    }
    return out + s[at...]
  }
  let clean = replaced(s, secretSpans(s))
  return secretMatch(clean, sourceApp: nil).map { redactedTag($0.kind, $0.value) } ?? clean
}

private func redactedTag(_ kind: String, _ value: String) -> String {
  let tag =
    switch kind {
    case "private key": "private-key"
    case "password": value.contains("://") ? "url-credentials" : "password"
    case "card": "card"
    case _ where kind.hasSuffix("key"): "api-key"
    default: "token"
    }
  return "[redacted:\(tag)]"
}

/// The value after `NAME=` alone decides: a path, hash or dotted name there isn't a password.
private func envPassword(_ v: String) -> Bool {
  passwordLike(v) && !"/~.".contains(v.first!) && v.wholeMatch(of: dotted) == nil
}

/// What kind of secret this is ("Stripe key", "password", …), or nil when it isn't one.
public func secretKind(_ s: String, sourceApp: String?) -> String? {
  secretMatch(s, sourceApp: sourceApp)?.kind
}

/// Likely secret: API keys, tokens, private keys, card numbers.
public func isSensitive(_ s: String) -> Bool { secretKind(s, sourceApp: nil) != nil }

/// A secret's one-line label: `sk_live_…9f2A`, else `•••• card · …1111`. Never the value; a
/// password never shows its end (half of a short one).
public func maskedLabel(_ text: String?, sourceApp: String?) -> String {
  // ponytail: the first 4 KB decide; a huge clip marked by hand doesn't run every regex per render.
  let m = secretMatch(String((text ?? "").prefix(4096)), sourceApp: sourceApp)
  let kind = m?.kind ?? "secret"
  let value = m?.value ?? (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  if let p = m?.prefix { return p + "…" + value.suffix(4) }
  if ["password", "pairing link"].contains(kind) || value.count < 12 { return "•••• " + kind }
  return "•••• \(kind) · …\(value.suffix(4))"
}

/// The searchable stand-in for a secret's text: "secret Stripe key from 1Password".
func secretTitle(kind: String?, app: String?) -> String {
  (["secret", kind] + [app.map { "from " + $0 }]).compactMap { $0 }.joined(separator: " ")
}

/// Luhn-valid, with an issuer's first digits and length: barcodes, IMEIs and drawing data often pass
/// Luhn alone.
func cardDigits(_ d: String) -> Bool {
  let two = Int(d.prefix(2)) ?? 0
  let four = Int(d.prefix(4)) ?? 0
  let issued =
    switch d.count {
    case 14: two == 36 || two == 38 || (300...305).contains(four / 10)
    case 15: two == 34 || two == 37
    case 16...19:
      d.first == "4" || (51...55).contains(two) || (2200...2720).contains(four) || two == 35
        || two == 50 || (56...69).contains(two)
    default: false
    }
  return issued && luhn(d)
}

func luhn(_ digits: String) -> Bool {
  guard digits.count >= 13 else { return false }
  var sum = 0
  for (i, ch) in digits.reversed().enumerated() {
    guard var d = ch.wholeNumberValue else { return false }
    if i % 2 == 1 {
      d *= 2
      if d > 9 { d -= 9 }
    }
    sum += d
  }
  return sum % 10 == 0
}

private func icu(_ p: String) -> NSRegularExpression {
  do { return try NSRegularExpression(pattern: p) } catch {
    preconditionFailure("bad regex \(p): \(error)")
  }
}
private let mailLike = icu(#"^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$"#)
/// Swift's `$0`, a shell's `$NAME`, optional chaining and operators: signs that say "code", not "password".
private let codeSigns = icu(
  #"(?<![A-Za-z0-9])\$(?=[0-9{(]|[A-Z_]{2})|[!?](?=[.)\],;:])|&&|!=|\?\?"#)
/// A part of an identifier or number: `getUserByID`, `base64Encoded`, `F5`, `0xFF`, `12px`, `2nd`.
/// Possessive (`++`): each run of letters is read one way only, or 60 letters take minutes.
private let codeWordPart = icu(
  #"^(?:(?:(?:[A-Z][a-z]++|[a-z]{2,}+|[a-z](?=[A-Z][a-z])|[A-Z]{2,}+(?![a-z])"#
    + #"|[A-Z]+(?=[A-Z][a-z]))(?:[0-9]{1,4}(?=[A-Z]|$))?)+|[A-Za-z]?[0-9]*|0x[0-9A-Fa-f]+"#
    + #"|[0-9]+(?:st|nd|rd|th|px|pt|ms|em|rem|[KMG]B))$"#)

/// Random characters hardly ever hold one (`Wx7(kPq2Lm`).
private let realWord = icu("[A-Za-z][a-z]{3}")
private let plusYear = icu(#"[A-Za-z]\+(?:19|20)[0-9]{2}$"#)

private func has(_ re: NSRegularExpression, _ s: String) -> Bool {
  re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
}

/// Code, a path or key names (`getUserByID(42)`, `C:\Users\Bob1`, `Ctrl+Shift+F5`): ordinary words
/// joined by code's punctuation only. A `! # $ % ^ & ~ ? *` of its own still means a password, and
/// so does a year at the end (`Winter+2024`).
private func ordinaryCode(_ t: String) -> Bool {
  let range = NSRange(location: 0, length: (t as NSString).length)
  let rest = codeSigns.stringByReplacingMatches(in: t, range: range, withTemplate: "")
  return !rest.contains { "!#$%^&~?*".contains($0) } && !has(plusYear, t)
    && has(realWord, t)
    && t.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.allSatisfy {
      has(codeWordPart, String($0))
    }
}

/// One token that looks like a password: 8–64 characters, no spaces, with lower and upper case, a
/// digit and a symbol (`_ - .` don't count: they're in ordinary identifiers and versions), and
/// neither an email address nor ordinary code.
/// Same rule as Android's Classifier.kt (shared vectors in protocol/vectors/classify.json).
func passwordLike(_ s: String) -> Bool {
  let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
  guard (8...64).contains(t.count), !t.contains(where: \.isWhitespace), !t.contains("://"),
    t.unicodeScalars.allSatisfy(\.isASCII)
  else { return false }
  let lower = t.contains(where: \.isLowercase)
  let upper = t.contains(where: \.isUppercase)
  let digit = t.contains(where: \.isNumber)
  let symbol = t.contains { !$0.isLetter && !$0.isNumber && !"_-.".contains($0) }
  return lower && upper && digit && symbol && !has(mailLike, t) && !ordinaryCode(t)
}
