// T33 in the panel: the source in the preview header, ⌘O opens it at the passage, ⌥⇧↩ pastes the
// clip with a citation. Reading and cleaning the source: SourceContext.swift.
import AppKit
import UniformTypeIdentifiers

extension Clip {
  /// Where it's from, in words: the page or file, else the window's title.
  var sourceLabel: String? {
    guard !sensitive, let s = meta["srcLabel"] ?? meta["srcTitle"], !s.isEmpty else { return nil }
    return s
  }
  /// The page or file itself. Meta may come from another device: only these schemes are opened.
  var sourceURL: URL? {
    guard !sensitive, let u = meta["src"].flatMap(URL.init(string:)),
      ["http", "https", "file"].contains(u.scheme?.lowercased())
    else { return nil }
    return u
  }
  /// Text that can be quoted with where it's from.
  var canCite: Bool {
    sourceLabel != nil && text?.isEmpty == false && ![.image, .files, .otp].contains(kind)
  }
}

// MARK: - Opening it (pure)

/// `url` with a scroll-to-text fragment for `text`: the passage if it's short, else its first and
/// last words. A page that changed since just opens.
func textFragmentURL(url: String, text: String) -> URL? {
  let base = String(url.prefix { $0 != "#" })
  // a match may not cross blocks (lines, table cells) unless it's given as start,end
  let blocks = text.split { $0.isNewline || $0 == "\t" }
    .map { $0.split(whereSeparator: \.isWhitespace) }.filter { !$0.isEmpty }
  guard let first = blocks.first, let last = blocks.last else { return URL(string: base) }
  let whole = first.joined(separator: " ")
  let parts: [String]
  // start and end must not overlap: ten words or 200 characters are always enough for both
  if blocks.count == 1, first.count <= 10, whole.count <= 200 {
    parts = [whole]
  } else {
    // ponytail: 80 characters cut a longer text without spaces (Chinese, a token) mid-word
    parts = [
      String(first.prefix(5).joined(separator: " ").prefix(80)),
      String(last.suffix(5).joined(separator: " ").suffix(80)),
    ]
  }
  let safe = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~")
  let encoded = parts.compactMap { $0.addingPercentEncoding(withAllowedCharacters: safe) }
  return URL(string: base + "#:~:text=" + encoded.joined(separator: ","))
}

enum SourceOpening: Equatable {
  case open(URL)
  case openWith(URL, app: String)
  case reveal(URL)
}

/// Documents that start or point to something else when opened.
private let launchers: Set<String> = [
  "terminal", "term", "saver", "jnlp", "fileloc", "inetloc", "webloc", "url", "workflow", "action",
  "shortcut", "jar",
  "pkg", "mpkg", "dmg", "mobileconfig", "configprofile", "prefpane",
]

/// How ⌘O opens a clip's source. A script or an app is never run: its editor opens it, else Finder
/// shows it.
func sourceOpening(_ clip: Clip) -> SourceOpening? {
  guard let url = clip.sourceURL else { return nil }
  guard url.isFileURL else {
    let passage = [.image, .files, .url].contains(clip.kind) ? "" : clip.text ?? ""
    return textFragmentURL(url: url.absoluteString, text: passage).map { .open($0) }
  }
  let v = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey, .isPackageKey])
  let isFolder = v?.isDirectory == true && v?.isPackage != true
  let type = v?.contentType
  let runs =
    !isFolder
    && (launchers.contains(url.pathExtension.lowercased())
      || [UTType.application, .executable, .script, .aliasFile].contains {
        type?.conforms(to: $0) == true
      }
      || (v?.isDirectory != true && FileManager.default.isExecutableFile(atPath: url.path)))
  guard runs else { return .open(url) }
  if let app = clip.sourceApp, editorApps.contains(app) || app == "com.apple.TextEdit" {
    return .openWith(url, app: app)
  }
  return .reveal(url)
}

// MARK: - Citing it (pure)

enum CiteStyle: Equatable {
  case markdown, rich
  case comment(open: String, close: String)
  /// A comment the shell can't run anything from, even one that ignores `#`.
  case shell
}

/// `text` with its source: a Markdown quote, a blockquote (`html`, with a plain fallback), or a
/// comment above it. A file or a window has no link to give: its name alone.
func withSource(text: String, src: String?, label: String, style: CiteStyle) -> (
  text: String, html: String?
) {
  let link = src.flatMap { $0.lowercased().hasPrefix("http") ? $0 : nil }
  let label = SourceContext.oneLine(label)
  let text = dropTrailingNewlines(text)
  let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
  switch style {
  case .markdown:
    let name = label.replacing(/[\\\[\]*_`<>]/) { "\\" + $0.output }
    let url = link?.replacing("(", with: "%28").replacing(")", with: "%29")
    let quote = lines.map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
    return (quote + "\n>\n> — " + (url.map { "[\(name)](\($0))" } ?? name), nil)
  case .rich:
    func esc(_ s: some StringProtocol) -> String {
      String(s).replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(
        ">", with: "&gt;"
      )
      .replacing("\"", with: "&quot;")
    }
    let name = link.map { "<a href=\"\(esc($0))\">\(esc(label))</a>" } ?? esc(label)
    let html =
      "<meta charset=\"utf-8\"><blockquote>\(lines.map(esc).joined(separator: "<br>"))</blockquote>"
      + "<p>— \(name)</p>"
    return ("\(text)\n\n— \(label)" + (link.map { " (\($0))" } ?? ""), html)
  case .comment(let open, let close):
    // nothing in a URL or a window title can end an HTML comment early
    let s =
      close.isEmpty
      ? link ?? label
      : link?.replacing("--", with: "-%2D").replacing(">", with: "%3E")
        ?? label.replacing(/[<>]/, with: "").replacing(/-{2,}/, with: "-")
    return ("\(open) source: \(s)\(close.isEmpty ? "" : " " + close)\n\(text)", nil)
  case .shell:
    // zsh without INTERACTIVE_COMMENTS (the macOS default) reads a `#` line as a command
    let ok = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789:/._~%=-+@,?")
    let s =
      link.map { $0.addingPercentEncoding(withAllowedCharacters: ok) ?? "" }
      ?? label.filter { $0.isLetter || $0.isNumber || " .-_".contains($0) }
    return ("# source: \(s)\n\(text)", nil)
  }
}

private let markdownApps: Set<String> = [
  "md.obsidian", "net.shinyfrog.bear", "abnerworks.Typora", "pro.writer.mac",
  "com.uranusjr.macdown", "com.logseq.logseq",
]

/// How a source is cited in `target`. `markdownSite`: a browser page that takes Markdown.
func citeStyle(target: String?, text: String, markdownSite: Bool) -> CiteStyle {
  guard let target else { return .rich }
  if terminalApps.contains(target) { return .shell }
  if isCodeApp(target) { return commentStyle(text) }
  return markdownApps.contains(target) || markdownSite ? .markdown : .rich
}

/// ponytail: the language is guessed from the clip, not read from the editor; `//` when unsure.
func commentStyle(_ text: String) -> CiteStyle {
  let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
  if t.hasPrefix("<"), t.contains("</") || t.hasSuffix("/>") {
    return .comment(open: "<!--", close: "-->")
  }
  // A bare `import x` isn't enough (Swift, Kotlin), nor `export` without `=` (JavaScript).
  // Its first lines tell, and `[ \t]` never runs over them: a long clip can't hold up the paste
  let hash =
    #/(?m)^#!|^\$ |^[ \t]*(?:def |class |if |for |while |elif |else).*:[ \t]*$|^from [\w.]+ import .+$|^import [\w.]+ as \w+$|^[ \t]*(?:fi|done|esac)$|^export \w+=|^(?:sudo|echo|cd|git|npm|brew|pip3?|curl) /#
  return .comment(open: t.prefix(4_000).firstMatch(of: hash) != nil ? "#" : "//", close: "")
}

// MARK: - The panel

extension PanelModel {
  /// ⌘O: false when the clip has no source to open.
  func openSource() -> Bool {
    guard focus == .clips, let c = selected, let how = sourceOpening(c) else { return false }
    cancelDownload()  // a picture still on its way isn't pasted over what opens
    close()
    let ws = NSWorkspace.shared
    switch how {
    case .open(let u) where u.isFileURL && !FileManager.default.fileExists(atPath: u.path),
      .reveal(let u) where !FileManager.default.fileExists(atPath: u.path):
      Toast.show(text: "\(u.lastPathComponent) isn't on this Mac anymore")
    case .open(let u): ws.open(u)
    case .reveal(let u): ws.activateFileViewerSelecting([u])
    case .openWith(let u, let app):
      guard let editor = ws.urlForApplication(withBundleIdentifier: app) else {
        ws.activateFileViewerSelecting([u])
        break
      }
      ws.open([u], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }
    return true
  }

  /// ⌥⇧↩: pastes the clip with its source; false when it has none (then it's a plain ⌥↩).
  func pasteWithSource() -> Bool {
    guard let c = selected, c.canCite, let label = c.sourceLabel, let raw = c.text else {
      return false
    }
    let site =
      MarkdownSites.remembered(targetBundle, md.host)
      || ["github.com", "gitlab.com"].contains(md.host ?? "")
    let r = withSource(
      text: LinkCleaner.forPaste(c)?.text ?? raw, src: c.sourceURL?.absoluteString,
      label: label,
      style: citeStyle(target: targetBundle, text: raw, markdownSite: site))
    // links are cleaned above, by the clip's own kind; `.code` keeps `paste` from doing it again
    let out = Clip(
      id: c.id, kind: .code, text: r.text, title: nil, sourceApp: c.sourceApp, sensitive: false,
      lastUsedAt: c.lastUsedAt)
    cancelDownload()
    close()
    used(c)
    Paster.paste(
      out, blobs: r.html.map { [("public.html", Data($0.utf8))] } ?? [], target: targetBundle,
      post: postPaste)
    learn(c, skips: true)
    return true
  }

  /// The hint bar's part, only for what the selected clip can do.
  var sourceHints: [(String, String)] {
    guard let c = selected else { return [] }
    return (c.canCite ? [("⌥⇧↩", "With source")] : [])
      + (c.sourceURL != nil ? [("⌘O", "Open source")] : [])
  }
}
