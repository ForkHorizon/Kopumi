// Instant rule-based clip typing, secret detection, and context-aware paste rules.
import Foundation

enum ClipKind: String, CaseIterable {
  case text, url, email, phone, address, date, color, json, code, table, image, files
  case otp  // T23: a one-time code (Otp.swift); never synced, so older devices never see it

  var symbol: String {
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

struct Classification: Equatable {
  var kind: ClipKind
  var meta: [String: String] = [:]
}

let terminalApps: Set<String> = [
  "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
  "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
]
let editorApps: Set<String> = [
  "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed",
  "com.sublimetext.4", "com.panic.Nova",
]

func isCodeApp(_ bundle: String) -> Bool {
  terminalApps.contains(bundle) || editorApps.contains(bundle) || bundle.hasPrefix("com.jetbrains.")
}

enum PasteStyle: Equatable {
  case asCopied  // every representation we stored (rich text etc.)
  case plain  // string only
  case terminal  // string only, trailing newlines dropped so a paste never runs a command
}

// Rich apps (Slack, Notion, Mail…) take the rich copy as is; Markdown (T32) is never automatic there:
// it is ⌥M in the panel, on by default only where `markdownOffer` says so (Markdown.swift).
func pasteStyle(for bundle: String?, forcePlain: Bool) -> PasteStyle {
  guard let bundle else { return forcePlain ? .plain : .asCopied }
  if terminalApps.contains(bundle) { return .terminal }
  return forcePlain || isCodeApp(bundle) ? .plain : .asCopied
}

/// T19: the one paste decision. `Paster.paste` writes `style`; the panel shows `label` (what lands).
struct PastePlan: Equatable {
  var style: PasteStyle
  var label: String
  /// T20: hidden characters a terminal paste drops (the HUD and "· cleaned" say so).
  var cleaned = 0
}

let richTypes: Set<String> = ["public.rtf", "public.html"]

func pastePlan(
  for clip: Clip, blobTypes: Set<String>, target: String?, forcePlain: Bool,
  clean: Bool = Prefs.terminalClean
) -> PastePlan {
  let style = pasteStyle(for: target, forcePlain: forcePlain)
  // Mirrors Paster.write's branches: pictures always go as pictures, secrets as their string.
  if clip.kind == .image { return .init(style: style, label: "image") }
  if style == .terminal {
    let t = clip.text ?? ""
    let safe = clean ? terminalSafe(t) : (text: dropTrailingNewlines(t), removed: 0)
    let n = safe.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
    let label = n == 1 ? "plain, 1 line" : "plain, \(n) lines"
    return .init(
      style: style, label: label + (safe.removed > 0 ? " · cleaned" : ""), cleaned: safe.removed)
  }
  if style == .plain { return .init(style: style, label: "plain text") }
  if clip.sensitive { return .init(style: style, label: "") }
  if clip.kind == .files, let paths = clip.text {
    let n = paths.split(separator: "\n").count
    return .init(style: style, label: n == 0 ? "" : n == 1 ? "file" : "\(n) files")
  }
  return .init(style: style, label: blobTypes.isDisjoint(with: richTypes) ? "" : "formatted")
}

/// ⌥↩'s plan, only when it changes what lands: an empty label means only the string is written,
/// the same as plain.
func plainAlternative(for clip: Clip, blobTypes: Set<String>, target: String?) -> PastePlan? {
  let main = pastePlan(for: clip, blobTypes: blobTypes, target: target, forcePlain: false)
  let plain = pastePlan(for: clip, blobTypes: blobTypes, target: target, forcePlain: true)
  return main.label.isEmpty || main.label == plain.label ? nil : plain
}

/// "Paste to Slack · formatted"; just "Paste" when the target is unknown (no promise we can't keep).
func pasteHint(app: String?, _ plan: PastePlan) -> String {
  guard let app else { return "Paste" }
  return "Paste to \(app)" + (plan.label.isEmpty ? "" : " · \(plan.label)")
}

/// `clean`: T20's hidden-character filter for terminals (Settings can turn it off).
func pasteText(_ text: String, _ style: PasteStyle, clean: Bool = Prefs.terminalClean) -> String {
  guard style == .terminal else { return text }
  return clean ? terminalSafe(text).text : dropTrailingNewlines(text)
}

func dropTrailingNewlines(_ text: String) -> String {
  var t = Substring(text)
  while let last = t.last, last.isNewline { t.removeLast() }
  return String(t)
}

/// Instant, rule-based type detection. No LLM on the copy path.
func classify(_ raw: String, sourceApp: String? = nil) -> Classification {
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
/// The patterns below are constants that `--check` runs, so a typo crashes there, not later.
func re(_ pattern: String) -> Regex<AnyRegexOutput> {
  do { return try Regex(pattern) } catch { preconditionFailure("bad regex \(pattern): \(error)") }
}

// Regex is an immutable value that just lacks a Sendable conformance.
nonisolated(unsafe) private let secretPatterns: [(Regex<AnyRegexOutput>, String)] = [
  ("(sk-)[A-Za-z0-9_\\-]{20,}", "API key"),
  ("(gh[pousr]_)[A-Za-z0-9]{30,}", "GitHub token"),
  ("(github_pat_)[A-Za-z0-9_]{20,}", "GitHub token"),
  ("(AKIA)[0-9A-Z]{16}", "AWS key"),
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
  ("-----BEGIN [A-Z ]*PRIVATE KEY-----", "private key"),
  ("[a-z][a-z0-9+.\\-]*://[^/\\s:@]+:[^/\\s@]+@", "password"),  // user:password@ in a URL
  ("kopumi://(?:pair|join)\\?", "pairing link"),  // carries the sync key, or an invite to it
].map { (re($0.0), $0.1) }

/// A random-looking value counts only in context: after a key-like name, a Bearer / Authorization
/// header, or as a `.env` value.
nonisolated(unsafe) private let secretContexts: [(Regex<AnyRegexOutput>, String)] = [
  (
    "(?i)(?:api[_\\-]?key|secret|token|passw(?:or)?d|auth(?!or))[A-Za-z0-9_\\-]*[\"']?[ \\t]*[=:][ \\t]*[\"']?"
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
let passwordManagers: Set<String> = [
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
  guard let c = v.first, !"/~.".contains(c), v.wholeMatch(of: dotted) == nil,
    hashOK || !isHashOrUUID(v)
  else { return false }
  return entropy(v) >= minEntropy
}

struct SecretMatch {
  let kind: String
  let prefix: String?  // a known token prefix, safe to show
  let value: String  // the secret itself
}

func secretMatch(_ raw: String, sourceApp: String?) -> SecretMatch? {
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
  // `NAME=value`: the value alone decides (a path, hash or dotted name there isn't a password).
  if let v = s.firstMatch(of: envLine)?.output[1].substring.map(String.init) {
    if passwordLike(v), !"/~.".contains(v.first!), v.wholeMatch(of: dotted) == nil {
      return SecretMatch(kind: "password", prefix: nil, value: v)
    }
  } else if passwordLike(s) {
    return SecretMatch(kind: "password", prefix: nil, value: s)
  }
  for m in s.matches(of: /\b(?:\d[ \-]?){12,18}\d\b/)
  where luhn(String(m.output.filter(\.isNumber))) {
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
nonisolated(unsafe) private let maskOnly = [
  re("-----BEGIN [A-Z ]*PRIVATE KEY-----(?:[\\s\\S]*?-----END [A-Z ]*PRIVATE KEY-----|[\\s\\S]*)"),
  re("kopumi://(?:pair|join)\\?\\S*"),
]
nonisolated(unsafe) private let cardNumber = re("\\b(?:\\d[ \\-]?){12,18}\\d\\b")

/// T29: every secret in a longer text, sorted and merged where they overlap: token formats, keyed
/// values (`api_key=…`, Bearer, `.env`) and Luhn-valid card numbers. Masked before a cloud CLI.
func secretRanges(_ s: String) -> [Range<String.Index>] {
  var found = (maskOnly + secretPatterns.map(\.0)).flatMap { s.matches(of: $0).map(\.range) }
  for (re, kind) in secretContexts {
    for m in s.matches(of: re) {
      if let r = m.output[1].range, secretLikeValue(String(s[r]), hashOK: kind != "env secret") {
        found.append(r)
      }
    }
  }
  found += s.matches(of: cardNumber).map(\.range).filter {
    luhn(String(s[$0].filter(\.isNumber)))
  }
  var merged: [Range<String.Index>] = []
  for r in found.sorted(by: { $0.lowerBound < $1.lowerBound }) {
    if let last = merged.last, r.lowerBound <= last.upperBound {
      merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
    } else {
      merged.append(r)
    }
  }
  return merged
}

/// What kind of secret this is ("Stripe key", "password", …), or nil when it isn't one.
func secretKind(_ s: String, sourceApp: String?) -> String? {
  secretMatch(s, sourceApp: sourceApp)?.kind
}

/// Likely secret: API keys, tokens, private keys, card numbers.
func isSensitive(_ s: String) -> Bool { secretKind(s, sourceApp: nil) != nil }

/// A secret's one-line label: `sk_live_…9f2A`, else `•••• card · …1111`. Never the value; a
/// password never shows its end (half of a short one).
func maskedLabel(_ text: String?, sourceApp: String?) -> String {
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

/// One token that looks like a password: 8–64 characters, no spaces, with lower and upper case, a
/// digit and a symbol (`_ - .` don't count: they're in ordinary identifiers and versions).
/// Same rule as Android's Classifier.kt (shared vectors in protocol/vectors/classify.json).
func passwordLike(_ s: String) -> Bool {
  let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
  guard (8...64).contains(t.count), !t.contains(where: \.isWhitespace), !t.contains("://") else {
    return false
  }
  let ascii = t.unicodeScalars.allSatisfy { $0.isASCII }
  guard ascii else { return false }
  let lower = t.contains(where: \.isLowercase)
  let upper = t.contains(where: \.isUppercase)
  let digit = t.contains(where: \.isNumber)
  let symbol = t.contains { !$0.isLetter && !$0.isNumber && !"_-.".contains($0) }
  return lower && upper && digit && symbol && !t.contains("@")
}
