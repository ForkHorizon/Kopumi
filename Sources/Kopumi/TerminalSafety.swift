// T20 terminal paste safety: hidden-character cleaning, the risk regexes, the provenance gate,
// the panel's badge state and its preview.
import SwiftUI

/// What a terminal gets: CRLF and lone CR become LF (a lone CR is Enter), then C0 controls but tab
/// and LF, DEL, C1 (8-bit CSI), bidi embeddings/overrides/isolates, ZWSP, word joiner, BOM and soft
/// hyphen are dropped, then trailing newlines. LRM/RLM, ALM, ZWJ and ZWNJ stay (RTL text, emoji).
/// `removed` counts dropped scalars (line-ending conversions aren't counted).
func terminalSafe(_ text: String) -> (text: String, removed: Int) {
  var out = String.UnicodeScalarView()
  var removed = 0
  var afterCR = false
  for s in text.unicodeScalars {
    defer { afterCR = s == "\r" }
    switch s.value {
    case 0x0A where afterCR: continue  // CRLF: its LF is already out
    case 0x0D: out.append("\n")
    case 0x09, 0x0A: out.append(s)
    case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069, 0x200B, 0x2060, 0xFEFF, 0xAD:
      removed += 1
    default: out.append(s)
    }
  }
  return (dropTrailingNewlines(String(out)), removed)
}

/// Why a command is risky, and its first matching line (0-based, in `terminalSafe`'s output).
struct TerminalRisk: Equatable {
  var reason: String
  var line: Int
}

/// A command word counts only where a shell would run it: at a line start, after `; & | ( \``, an
/// opening brace or `$(`, or inside `sh -c "…"`, optionally behind `sudo [-flags]`. So
/// `git commit -m "chmod 777"` (a quoted argument) is not flagged.
private let cmd = #"(?:^|[;&|(\x7B`]|\$\(|-c[ \t]+["'])[ \t]*(?:sudo[ \t]+(?:-\S+[ \t]+)*)?"#
private let shell = #"\|\s*(?:sudo\s+(?:-\S+\s+)*)?"#

// ponytail: line-level regexes, linear (no nested ambiguous quantifiers, bounded flag runs). A
// command split by `\` line continuations or hidden behind variables isn't seen; the badge is a hint.
/// An interpreter that runs what it reads: any shell, or python/perl/ruby/node with no script
/// argument (`| python3 -m json.tool` only formats, it isn't flagged).
private let runs =
  #"(?:\S*/)?(?:(?:ba|z|da|k)?sh\b|(?:python[0-9.]*|perl|ruby|node)(?:[ \t]+-(?:[ \t]|$)|[ \t]*(?:$|[;&|)])))"#
private let fetch = #"(?:\S*/)?(?:curl|wget)\b"#

private let riskSources: [(String, String)] = [
  ("(?m)" + cmd + fetch + #"[^|\n]*"# + shell + runs, "Runs remote code"),
  (
    "(?m)" + cmd
      + #"(?:(?:\S*/)?(?:ba|z)?sh[ \t]+(?:-c[ \t]+)?|eval[ \t]+|source[ \t]+)["']?(?:\$\(|<\()[ \t]*"#
      + fetch, "Runs remote code"
  ),
  ("(?m)" + cmd + #"base64\b[^|\n]*"# + shell + runs, "Runs hidden code"),
  (
    "(?m)" + cmd
      + #"rm\s+-(?=[a-zA-Z]{0,8}[rR])(?=[a-zA-Z]{0,8}f)[a-zA-Z]{1,9}\s+(?:-\S+\s+)*(?:/|~|\*|"?\$\x7B?HOME\b)"#,
    "Deletes files"
  ),
  ("(?m)" + cmd + #"(?:chmod\s+(?:-R\s+)?0?777\b|mkfs|dd\s+if=)"#, "Changes system"),
  (#":\(\)\s*\x7B\s*:\s*\|\s*:\s*&\s*\x7D\s*;\s*:"#, "Changes system"),  // fork bomb
  ("(?m)" + cmd + #"osascript\s+(?:\S+\s+){0,4}?-e"#, "Runs AppleScript"),
]
nonisolated(unsafe) private let riskPatterns = riskSources.map { (re($0.0), $0.1) }

/// The first risky shell command in `text` (first ~20k characters), on the cleaned text so hidden
/// characters can't split a keyword. Nil when nothing matches.
func terminalRiskMatch(_ text: String) -> TerminalRisk? {
  let t = terminalSafe(String(text.prefix(20_000))).text
  for (re, reason) in riskPatterns {
    if let m = t.firstMatch(of: re) {
      return TerminalRisk(reason: reason, line: t[..<m.range.lowerBound].count { $0 == "\n" })
    }
  }
  return nil
}

func terminalRisk(_ text: String) -> String? { terminalRiskMatch(text)?.reason }

/// Where a clip copied from the web usually comes from (browsers, messengers, mail).
let webSourceApps: Set<String> = [
  "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome",
  "company.thebrowser.Browser", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser",
  "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram", "org.telegram.desktop", "com.hnc.Discord",
  "net.whatsapp.WhatsApp", "desktop.WhatsApp", "com.apple.MobileSMS", "com.apple.mail",
]

/// The badge's provenance gate: a risky command, pasted into a terminal, not copied in the user's own
/// terminal or editor, and from the web, copied under a minute ago, or of unknown origin (no source,
/// or another device: `elsewhere`). Nil = no badge.
func warning(clip: Clip, target: String?, now: Int64, elsewhere: Bool = false) -> TerminalRisk? {
  guard pasteStyle(for: target, forcePlain: false) == .terminal, !clip.sensitive,
    clip.kind != .image, let text = clip.text
  else { return nil }
  let src = clip.sourceApp
  if let src, isCodeApp(src) { return nil }
  let untrusted =
    src == nil || elsewhere || webSourceApps.contains(src!) || now - clip.lastUsedAt < 60_000
  return untrusted ? terminalRiskMatch(text) : nil
}

func shouldWarn(clip: Clip, target: String?, now: Int64, elsewhere: Bool = false) -> Bool {
  warning(clip: clip, target: target, now: now, elsewhere: elsewhere) != nil
}

/// ⌥↩ on a badged clip: every line commented out, so the terminal shows it and runs nothing. Always
/// cleaned first (whatever the toggle says): an ESC or DEL could otherwise undo the `# `.
// ponytail: `# ` per the brief. zsh without INTERACTIVE_COMMENTS (macOS default) reads `#` as a
// command, so pressing ↩ on it can still run what follows `;` or `$(…)`; a `: <<'END'` wrapper if
// that matters. Pasting alone runs nothing (no trailing newline, bracketed paste).
func commentedOut(_ text: String) -> String {
  terminalSafe(text).text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    .map { "# " + $0 }.joined(separator: "\n")
}

// MARK: - The panel's badge

extension TrustCues {
  /// Panel closed: a clip badged in this opening is never badged again this app session.
  func riskOpeningEnded() {
    warned.formUnion(badged)
    badged = []
    riskCache = nil
  }
}

extension PanelModel {
  /// T20: the risk badge for the selected clip: only over a terminal, only for a risky command from
  /// the web (or of unknown origin), at most one opening per clip. Never on any other row.
  var risk: TerminalRisk? {
    guard Prefs.terminalRiskBadge, let c = selected, !trust.warned.contains(c.id) else {
      return nil
    }
    let bundle = targetBundle
    let key = c.id + "|" + (bundle ?? "")
    if trust.riskCache?.key != key {
      trust.riskCache = (
        key, warning(clip: c, target: bundle, now: nowMs(), elsewhere: fromElsewhere(c))
      )
    }
    if trust.riskCache?.value != nil { trust.badged.insert(c.id) }
    return trust.riskCache?.value
  }

  /// ⌥↩ on the badged clip: a transient copy with every line commented out, never stored. Its
  /// rich blobs, if any, never land: the target is a terminal, which gets the string only.
  func commented(_ i: Int, forcePlain: Bool) -> Clip? {
    guard forcePlain, i == selection, risk != nil, let text = clips[i].text else { return nil }
    let c = clips[i]
    return Clip(
      id: c.id, kind: .text, text: commentedOut(text), title: nil, sourceApp: c.sourceApp,
      sensitive: false, lastUsedAt: c.lastUsedAt)
  }
}

// MARK: - The preview

/// T20: an amber chip with the reason, then the cleaned text (a bidi override can't disguise it;
/// the first 20k characters, as checked) with the risky line marked.
func riskPreview(_ text: String, _ risk: TerminalRisk) -> some View {
  VStack(alignment: .leading, spacing: 10) {
    Label(risk.reason, systemImage: "exclamationmark.triangle.fill")
      .font(.system(size: 11, weight: .semibold)).foregroundStyle(.black)
      .padding(.horizontal, 8).padding(.vertical, 3).background(Theme.warn, in: .capsule)
      .help("Copied from the web, just now, or elsewhere. ⌥↩ pastes it commented out to read.")
    ScrollView {
      Text(riskText(terminalSafe(String(text.prefix(20_000))).text, line: risk.line))
        .font(.system(size: 12, design: .monospaced)).lineSpacing(3).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .scrollIndicators(.never)
  }
}

/// `text` with line `line` (0-based, split on LF) on an amber background, in bold.
func riskText(_ text: String, line: Int) -> AttributedString {
  var a = AttributedString(text)
  let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
  guard lines.indices.contains(line),
    let lo = AttributedString.Index(lines[line].startIndex, within: a),
    let hi = AttributedString.Index(lines[line].endIndex, within: a)
  else { return a }
  a[lo..<hi].backgroundColor = Theme.warn.opacity(0.35)
  a[lo..<hi].inlinePresentationIntent = .stronglyEmphasized
  return a
}
