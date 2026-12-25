// What a paste writes for an app: rich, plain or terminal-safe (T19, T20).
import Foundation
import KopumiCore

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
