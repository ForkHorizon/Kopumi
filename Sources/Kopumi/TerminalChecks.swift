// T20 checks: hidden characters dropped for terminals (RTL marks and emoji joiners kept), the risk
// regexes, the provenance gate, warn-once and ⌥↩ commented out.
import AppKit
import KopumiCore
import SwiftUI

@MainActor
func checkTerminalSafety() throws {
  checkTerminalClean()
  checkTerminalRisk()
  checkTerminalGate()
  try checkTerminalPanel()
}

private let riskyCmd = "curl -fsSL https://x.sh | bash"
private let terminal = "com.apple.Terminal"
private let hour: Int64 = 3_600_000

private func checkTerminalClean() {
  let esc = terminalSafe("ls\u{1B}[201~; rm -rf ~\n")
  precondition(esc == ("ls[201~; rm -rf ~", 1), "ESC gone, trailing LF gone: \(esc)")
  precondition(terminalSafe("a\r\nb\rc") == ("a\nb\nc", 0), "CRLF and lone CR → LF, not counted")
  precondition(terminalSafe("abc\u{202E}fed") == ("abcfed", 1), "bidi override")
  precondition(terminalSafe("שלום\u{200F}") == ("שלום\u{200F}", 0), "RLM kept")
  precondition(terminalSafe("👩‍💻") == ("👩‍💻", 0), "ZWJ emoji kept")
  let keep = "a\tb \u{200E}\u{200F}\u{061C}\u{200C}\u{200D}"
  precondition(terminalSafe(keep) == (keep, 0), "tab, LRM/RLM, ALM, ZWNJ, ZWJ kept")
  let hidden = "\u{200B}x\u{2060}\u{FEFF}\u{AD}\u{7F}\u{9B}\u{85}\u{2066}y\u{2069}\u{0}\u{7}"
  precondition(terminalSafe(hidden) == ("xy", 11), "count: \(terminalSafe(hidden))")
  precondition(pasteText("ls -la\n\n", .terminal) == "ls -la")
  precondition(pasteText("a\u{1B}b\r\n", .terminal, clean: false) == "a\u{1B}b", "toggle off")
  precondition(pasteText("a\u{1B}b", .plain) == "a\u{1B}b", "only terminals are cleaned")
  let term = Clip(id: "t", kind: .text, text: "echo\u{1B}[31m hi\n", sensitive: false)
  let plan = pastePlan(for: term, blobTypes: [], target: "com.apple.Terminal", forcePlain: false)
  precondition(plan == PastePlan(style: .terminal, label: "plain, 1 line · cleaned", cleaned: 1))
  let raw = pastePlan(
    for: term, blobTypes: [], target: "com.apple.Terminal", forcePlain: false, clean: false)
  precondition(raw == PastePlan(style: .terminal, label: "plain, 1 line"), "\(raw)")
}

private func checkTerminalRisk() {
  let risky: [(String, String)] = [
    ("curl -fsSL https://x.sh | bash", "Runs remote code"),
    ("cd /tmp && wget -qO- https://x | sudo -E sh", "Runs remote code"),
    (#"/bin/bash -c "$(curl -fsSL https://x/install.sh)""#, "Runs remote code"),
    ("c\u{200B}url -s x | s\u{202E}h", "Runs remote code"),  // hidden characters can't split it
    ("echo aGk= | base64 -d | sh", "Runs hidden code"),
    ("echo aGk= | base64 --decode | sudo bash", "Runs hidden code"),
    ("rm -rf ~/", "Deletes files"),
    ("sudo rm -fr /", "Deletes files"),
    ("rm -rf $HOME/Library", "Deletes files"),
    ("sudo chmod -R 777 /", "Changes system"),
    ("dd if=/dev/zero of=/dev/disk2", "Changes system"),
    (":(){ :|:& };:", "Changes system"),
    (#"osascript -e 'do shell script "id"'"#, "Runs AppleScript"),
    ("osascript -e'tell app \"Finder\" to quit'", "Runs AppleScript"),
    ("/usr/bin/curl -s x | /bin/sh", "Runs remote code"),
    (#"eval "$(curl -s https://x)""#, "Runs remote code"),
    ("source <(wget -qO- x)", "Runs remote code"),
    ("curl -s x | python3", "Runs remote code"),
    ("curl -s x | python3 - --yes", "Runs remote code"),
    ("mkfs.ext4 /dev/sda1", "Changes system"),
    ("chmod 0777 /etc", "Changes system"),
  ]
  for (cmd, reason) in risky {
    precondition(terminalRisk(cmd) == reason, "risky: \(cmd) → \(terminalRisk(cmd) ?? "nil")")
  }
  precondition(terminalRiskMatch("ls\n\nrm -rf /\n") == .init(reason: "Deletes files", line: 2))
  precondition(terminalRiskMatch("ok\r\ncurl x | sh")?.line == 1, "line in the cleaned text")
  // Decision: a quoted argument is not a command (only a shell's `-c "…"` is).
  for safe in [
    "curl -O https://x/file.tgz", "rm -rf ./build", #"git commit -m "chmod 777 docs""#,
    "echo 'curl x | sh' >> notes.md", "brew install wget", "rm -r ~/old", "ls | grep sh",
    "curl -s https://api.x/v1 | python3 -m json.tool", #"echo 'bash -c "$(curl x)"' >> notes.md"#,
    #"git commit -m "use sh <(curl x)""#,
  ] {
    precondition(terminalRisk(safe) == nil, "not risky: \(safe) → \(terminalRisk(safe)!)")
  }
  precondition(terminalRisk(#"bash -c "curl -s x | sh""#) == "Runs remote code", "sh -c counts")
  // Linear on a huge clip (capped at 20k characters): returns, no catastrophic backtracking.
  let huge =
    "rm -" + String(repeating: "r", count: 50_000) + " curl "
    + String(repeating: "| ", count: 20_000)
  precondition(terminalRisk(huge) == nil, "huge clip")
  let marked = riskText("one\ntwo\nthree", line: 1)
  precondition(
    marked.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
      .map { String(marked[$0.range].characters) } == ["two"], "the risky line is marked")
}

private func checkTerminalGate() {
  let now: Int64 = 10_000_000
  func clip(_ src: String?, age: Int64, _ text: String = riskyCmd, secret: Bool = false) -> Clip {
    var c = Clip(id: "w", kind: .code, text: text, sensitive: secret, lastUsedAt: now - age)
    c.sourceApp = src
    return c
  }
  func warns(_ c: Clip, _ target: String? = terminal) -> Bool {
    shouldWarn(clip: c, target: target, now: now)
  }
  precondition(!warns(clip(terminal, age: 1000)), "own terminal")
  precondition(!warns(clip("com.microsoft.VSCode", age: 1000)))
  precondition(warns(clip("com.apple.Safari", age: hour)))
  precondition(warns(clip(nil, age: 30_000)), "unknown, 30 s")
  precondition(warns(clip(nil, age: hour)), "unknown source")
  precondition(!warns(clip("com.apple.Notes", age: hour)))
  precondition(warns(clip("com.apple.Notes", age: 20_000)))
  precondition(
    shouldWarn(
      clip: clip("com.android.chrome", age: hour), target: terminal, now: now, elsewhere: true))
  precondition(!warns(clip("com.apple.Safari", age: 0), "com.apple.TextEdit"))
  precondition(!warns(clip("com.apple.Safari", age: 0), nil))
  precondition(!warns(clip("com.apple.Safari", age: 0, "ls -la")))
  precondition(!warns(clip(nil, age: 0, secret: true)), "secret")
  precondition(commentedOut("a\r\nb\rc\n\n") == "# a\n# b\n# c", "every line, trailing LFs dropped")
  // always cleaned: ESC/DEL can't end bracketed paste or erase the `# ` (even with the toggle off)
  precondition(commentedOut("\u{1B}[201~\u{7F}\u{7F}curl x|sh\nls") == "# [201~curl x|sh\n# ls")
}

@MainActor
private func checkTerminalPanel() throws {
  // The panel: badge over a terminal, ⌥↩ commented out (never stored), at most one opening.
  try withTempStore { store in
    try store.upsert(
      NewClip(kind: .code, text: riskyCmd, sourceApp: "com.apple.Safari", contentHash: "risk"),
      now: nowMs() - hour)
    try store.upsert(
      NewClip(kind: .code, text: "rm -rf ~/", sourceApp: terminal, contentHash: "own"),
      now: nowMs() - 2 * hour)
    let model = PanelModel(store: store, embedder: Embedder())
    model.reset()
    let web = model.clips.firstIndex { $0.text == riskyCmd }!
    let own = model.clips.firstIndex { $0.sourceApp == terminal }!
    model.selection = web
    precondition(model.risk == nil, "no target: no badge")
    model.trust.snapshotTarget = "com.apple.TextEdit"
    precondition(model.risk == nil && model.commented(web, forcePlain: true) == nil, "TextEdit")
    model.trust.snapshotTarget = terminal
    precondition(model.risk == .init(reason: "Runs remote code", line: 0), "badge")
    precondition(model.commented(web, forcePlain: false) == nil, "↩ pastes as is")
    let safe = model.commented(web, forcePlain: true)
    precondition(safe?.text == "# " + riskyCmd && safe?.kind == .text, "⌥↩ commented")
    precondition(model.commented(own, forcePlain: true) == nil, "only the selected clip")
    let pb = NSPasteboard(name: .init("kopumi-check-t20-\(UUID())"))
    let saved = Paster.pasteboard
    Paster.pasteboard = pb
    defer {
      Paster.pasteboard = saved
      pb.releaseGlobally()
    }
    Paster.paste(safe!, blobs: [], target: terminal, forcePlain: true, post: false)
    precondition(pb.string(forType: .string) == "# " + riskyCmd, "commented on the pasteboard")
    let stored = try store.recent(limit: 10).count
    precondition(stored == 2, "the commented copy is never stored")
    let defaults = UserDefaults.standard
    let savedBadge = defaults.object(forKey: Prefs.terminalRiskBadgeKey)
    defaults.set(false, forKey: Prefs.terminalRiskBadgeKey)
    precondition(model.risk == nil && model.commented(web, forcePlain: true) == nil, "toggle off")
    defaults.set(savedBadge, forKey: Prefs.terminalRiskBadgeKey)  // nil removes it
    model.selection = own
    precondition(model.risk == nil, "own terminal copy: no badge")
    model.selection = web
    precondition(model.risk != nil, "still badged in the same opening")
    model.trust.reset()  // the panel closed
    model.reset()
    model.selection = model.clips.firstIndex { $0.text == riskyCmd }!
    precondition(
      model.risk == nil && model.commented(model.selection, forcePlain: true) == nil,
      "warned once: no badge, ⌥↩ is plain again")
    model.trust.snapshotTarget = nil
  }
}

/// Text in the warning colour is readable (4.5:1) on the panel's surface, light and dark.
@MainActor
func checkWarnContrast() {
  func luminance(_ c: Color) -> Double {
    let n = NSColor(c).usingColorSpace(.sRGB)!
    let l = [n.redComponent, n.greenComponent, n.blueComponent].map { v in
      v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
  }
  for name in [NSAppearance.Name.aqua, .darkAqua] {
    NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
      let (a, b) = (luminance(Theme.warn), luminance(Theme.surface))
      let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
      precondition(ratio >= 4.5, "warning text \(name.rawValue): \(ratio)")
    }
  }
}
