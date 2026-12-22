// T32: rich text ↔ Markdown, deterministic and local. Pure (no UI), never on the capture path:
// conversions run lazily, when the panel previews or pastes a clip.
import AppKit

/// Inputs bigger than this are never converted: the paste stays as before.
let markdownMaxBytes = 2_000_000

let browserApps: Set<String> = [
  "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome",
  "com.google.Chrome.canary", "company.thebrowser.Browser", "company.thebrowser.dia",
  "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser", "com.vivaldi.Vivaldi",
  "com.kagi.kagimacOS", "com.operasoftware.Opera",
]
/// Apps that format pasted rich text but show Markdown source as is; the value: rich by default.
let markdownToRichApps: [String: Bool] = [
  "com.apple.mail": true, "com.apple.iWork.Pages": false, "com.apple.TextEdit": false,
]

enum MarkdownOffer: Equatable { case toMarkdown, toRich }
/// What ⌥M pastes instead: Markdown alone, or formatted text made from Markdown (`text`: its
/// links already cleaned, so the paste keeps the rich copy).
enum MarkdownResult: Equatable, Sendable {
  case markdown(String)
  case rich(html: Data, rtf: Data, text: String)
}

/// T32, the one decision: what ⌥M offers for `clip` pasted into `target`, and whether it's on
/// until toggled. nil leaves the paste exactly as before: rich-capable apps (Slack, Notion, Linear,
/// Bear, Obsidian, Mail with a rich clip…), secrets, pictures and files, an unknown target.
/// `remembered`: the user picked Markdown twice on this browser + site.
func markdownOffer(for clip: Clip, target: String?, remembered: Bool) -> (
  offer: MarkdownOffer, on: Bool
)? {
  guard let target, !clip.sensitive, [.text, .code, .table].contains(clip.kind) else { return nil }
  let rich = !clip.blobTypes.isDisjoint(with: richTypes)
  // never .code: an editor's HTML is one div per line with styled tokens (garbled, indents lost)
  if isCodeApp(target) || browserApps.contains(target), clip.kind != .code,
    rich || clip.kind == .table
  {
    return (.toMarkdown, remembered)
  }
  if let on = markdownToRichApps[target], !rich { return (.toRich, on) }
  return nil
}

/// The conversion behind an offer; nil when it would change nothing (the hint stays hidden).
func convertForPaste(
  _ offer: MarkdownOffer, text: String, kind: ClipKind, blobs: [Blob], cleanLinks: Bool
) -> MarkdownResult? {
  switch offer {
  case .toMarkdown:
    guard let md = clipToMarkdown(text: text, kind: kind, blobs: blobs, cleanLinks: cleanLinks),
      addsStructure(md, over: text)
    else { return nil }
    return .markdown(md)
  case .toRich:
    // code needs a fence or a link too: YAML and Python comments look like headings
    guard looksLikeMarkdown(text),
      kind != .code || text.contains(markdownSigns[3])
        || text.contains(markdownSigns[4])
    else { return nil }
    let t = cleanLinks ? LinkCleaner.cleanText(text)?.text ?? text : text
    return markdownToRich(t).map { .rich(html: $0.html, rtf: $0.rtf, text: t) }
  }
}

/// The clip and blobs a paste writes with ⌥M on: the Markdown as the only string (`.plain` /
/// `.terminal` / string-only `.asCopied`), or RTF + HTML + the Markdown text.
func markdownVariant(_ clip: Clip, _ r: MarkdownResult) -> (Clip, [Blob]) {
  let (text, blobs): (String, [Blob]) =
    switch r {
    case .markdown(let md): (md, [])
    case .rich(let html, let rtf, let t): (t, [("public.rtf", rtf), ("public.html", html)])
    }
  let c = Clip(
    id: clip.id, kind: clip.kind, text: text, title: nil, sourceApp: clip.sourceApp,
    sensitive: false, lastUsedAt: clip.lastUsedAt)
  return (c, blobs)
}

/// A rich clip as Markdown: a table's TSV, then its HTML, then its RTF; nil if none converts.
func clipToMarkdown(text: String, kind: ClipKind, blobs: [Blob], cleanLinks: Bool) -> String? {
  if kind == .table, let t = tsvToMarkdownTable(text) { return t }
  let blob = { (uti: String) in blobs.first { $0.uti == uti }?.data }
  return blob("public.html").flatMap { htmlToMarkdown($0, cleanLinks: cleanLinks) }
    ?? blob("public.rtf").flatMap(rtfToMarkdown)
}

/// Markdown that differs from the plain text beyond whitespace (and escapes).
func addsStructure(_ md: String, over plain: String) -> Bool {
  let squash = { (s: String) in s.filter { !$0.isWhitespace && $0 != "\\" } }
  return squash(md) != squash(plain)
}

/// At least 2 of: a heading, a list item, **bold**, a code fence, [a](link).
func looksLikeMarkdown(_ s: String) -> Bool {
  guard s.utf8.count <= markdownMaxBytes else { return false }
  return markdownSigns.lazy.filter { s.contains($0) }.prefix(2).count == 2
}
nonisolated(unsafe) private let markdownSigns = [
  #/(?m)^#{1,6} \S/#, #/(?m)^[ \t]*+(?:[-*+]|\d{1,3}\.) \S/#, #/\*\*[^*\n]+\*\*/#, #/(?m)^```/#,
  #/\[[^\[\]\n]+\]\([^()\s]+\)/#,  // no opener inside: a run of "[" or "[a](" stays linear
]

/// Tab-separated rows → a GitHub table (first row = header); nil without 2 rows and a tab.
func tsvToMarkdownTable(_ tsv: String) -> String? {
  guard tsv.utf8.count <= markdownMaxBytes else { return nil }
  let rows = tsv.split(whereSeparator: \.isNewline).map {
    $0.split(separator: "\t", omittingEmptySubsequences: false).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
  }
  guard rows.count >= 2, rows.contains(where: { $0.count > 1 }) else { return nil }
  return gfmTable(rows)
}

/// Only the header is padded: GFM fills short rows itself (and one wide row can't blow up the rest).
private func gfmTable(_ rows: [[String]]) -> String {
  let n = rows.map(\.count).max() ?? 1
  let line = { (r: [String]) in
    "| " + r.map { $0.replacing("|", with: "\\|") }.joined(separator: " | ") + " |"
  }
  let head = rows[0] + Array(repeating: "", count: n - rows[0].count)
  let rule = "|" + String(repeating: " --- |", count: n)
  return ([line(head), rule] + rows.dropFirst().map(line)).joined(separator: "\n")
}

// MARK: - HTML → Markdown

/// Walks the tidied DOM: headings, paragraphs, emphasis, code and fences, links, images, nested
/// lists, quotes and tables. Docs/Word wrappers, styles and scripts are dropped. nil: unparsable.
func htmlToMarkdown(_ html: Data, cleanLinks: Bool = false) -> String? {
  guard html.count <= markdownMaxBytes else { return nil }
  let utf16 = html.starts(with: [0xFF, 0xFE]) || html.starts(with: [0xFE, 0xFF])
  let text =
    utf16 ? String(data: html, encoding: .utf16) ?? "" : String(decoding: html, as: UTF8.self)
  // Input that starts with <?xml is parsed as XML, not tidied: its doctype could load local files
  // (XXE) or expand entities without end. The leading space means tidy, always: it never expands
  // them. Patterns here can't cross a "<", so unclosed tags don't make them quadratic.
  // tidy is HTML 4: it drops <section>, <figure>… and glues their text together, so they become <div>
  let source = (" " + text).replacing(
    /(?i)<(\/?)(?:section|article|main|header|footer|nav|aside|figure|figcaption|details|summary)\b/
  ) { "<\($0.1)div" }
  // …and drops empty spans, such as Slack's paragraph break
  .replacing(/<span[^<>]*data-stringify-type="paragraph-break"[^<>]*>\s*<\/span>/, with: "<br>")
  guard
    let doc = try? XMLDocument(
      xmlString: source, options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever]),
    let root = doc.rootElement()
  else { return nil }
  let body = root.elements(forName: "body").first ?? root
  let md = HTMLWalker(cleanLinks: cleanLinks).blocks(body).joined(separator: "\n\n")
  return md.isEmpty ? nil : md
}

private final class HTMLWalker {
  let cleanLinks: Bool
  /// Nesting depth: past `maxDepth` a node is flattened to its text (no stack overflow).
  private var depth = 0
  static let maxDepth = 64
  init(cleanLinks: Bool) { self.cleanLinks = cleanLinks }
  static let blockTags: Set<String> = [
    "p", "div", "body", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "pre",
    "blockquote", "table", "hr", "dl", "dt", "dd",
  ]
  static let skip: Set<String> = [
    "head", "style", "script", "noscript", "template", "title", "meta", "button", "svg", "input",
  ]

  /// The block-level Markdown of `node`'s children; inline runs between blocks are paragraphs.
  func blocks(_ node: XMLNode) -> [String] {
    depth += 1
    defer { depth -= 1 }
    if depth > Self.maxDepth { return [flat(node)].filter { !$0.isEmpty } }
    var out: [String] = []
    var run = ""
    func flush() {
      if case let p = escapeLineStarts(tidyLines(run)), !p.isEmpty { out.append(p) }
      run = ""
    }
    for c in node.children ?? [] {
      guard let e = c as? XMLElement, let tag = tagName(c), Self.blockTags.contains(tag) else {
        run += inline(c)
        continue
      }
      flush()
      out += block(e, tag)
    }
    flush()
    return out
  }

  private func block(_ e: XMLElement, _ tag: String) -> [String] {
    if tag.count == 2, tag.first == "h", let n = Int(tag.dropFirst()), (1...6).contains(n) {
      let t = tidyLines(inline(e)).replacing("\n", with: " ")
      return t.isEmpty ? [] : [String(repeating: "#", count: n) + " " + t]
    }
    switch tag {
    case "ul", "ol": return list(e, ordered: tag == "ol").map { [$0] } ?? []
    case "pre": return [fence(e)]
    case "hr": return ["---"]
    case "table": return table(e).map { [$0] } ?? []
    case "blockquote":
      let inner = blocks(e).joined(separator: "\n\n")
      guard !inner.isEmpty else { return [] }
      return [
        inner.split(separator: "\n", omittingEmptySubsequences: false).map {
          $0.isEmpty ? ">" : "> " + $0
        }.joined(separator: "\n")
      ]
    case "p" where attr(e, "style").contains("mso-list"), "li":  // Word's list paragraphs, stray li
      let t = blocks(e).joined(separator: "\n")
      return t.isEmpty ? [] : ["- " + t]
    default: return blocks(e)
    }
  }

  /// Items joined tight; nested lists and an item's extra lines indented under its marker.
  private func list(_ e: XMLElement, ordered: Bool) -> String? {
    var n = Int(attr(e, "start")) ?? 1
    var items: [String] = []
    for c in e.children ?? [] {
      guard let li = c as? XMLElement, let tag = tagName(c) else { continue }
      if tag == "ul" || tag == "ol" {  // a list right in a list (Docs, Notion): under the last item
        if let sub = list(li, ordered: tag == "ol") { items.append(indent(sub, "  ")) }
        continue
      }
      guard tag == "li" else { continue }
      let marker = ordered ? "\(n). " : "- "
      n += 1
      let body = blocks(li).joined(separator: "\n")
      guard !body.isEmpty else { continue }
      items.append(marker + indent(body, String(repeating: " ", count: marker.count), first: false))
    }
    return items.isEmpty ? nil : items.joined(separator: "\n")
  }

  private func fence(_ e: XMLElement) -> String {
    var code = preText(e).replacing("\u{a0}", with: " ")
    while code.last?.isNewline == true { code.removeLast() }
    while code.first?.isNewline == true { code.removeFirst() }
    let tick = code.contains("```") ? "````" : "```"
    return tick + language(e) + "\n" + code + "\n" + tick
  }

  /// `language-x`, `lang-x` or GitHub's `highlight-source-x` on the pre, its code or its wrapper.
  private func language(_ e: XMLElement) -> String {
    let code = e.elements(forName: "code").first
    let parent = e.parent as? XMLElement
    let classes = [e, code, parent].compactMap { $0.map { attr($0, "class") } }.joined(
      separator: " ")
    if let m = classes.firstMatch(of: /(?:language|lang|highlight-source)-([A-Za-z0-9_+#-]+)/) {
      return String(m.1).lowercased()
    }
    return [e, code].compactMap { $0.map { attr($0, "lang") } }.first { !$0.isEmpty }?.lowercased()
      ?? ""
  }

  private func preText(_ n: XMLNode) -> String {
    if n.kind == .text { return n.stringValue ?? "" }
    if tagName(n) == "br" { return "\n" }
    return (n.children ?? []).map(preText).joined()
  }

  private func table(_ e: XMLElement) -> String? {
    let rows = ((try? e.nodes(forXPath: "./tr | ./thead/tr | ./tbody/tr | ./tfoot/tr")) ?? []).map {
      tr in
      (tr.children ?? []).filter { ["td", "th"].contains(tagName($0)) }.map {
        tidyLines(inline($0)).replacing("\n", with: " ")
      }
    }.filter { !$0.isEmpty }
    return rows.isEmpty ? nil : gfmTable(rows)
  }

  /// Inline Markdown: text escaped, whitespace collapsed; line breaks kept as "\n".
  private func inline(_ n: XMLNode) -> String {
    if n.kind == .text { return escapeMarkdown(collapse(n.stringValue ?? "")) }
    depth += 1
    defer { depth -= 1 }
    if depth > Self.maxDepth { return flat(n) }
    guard let e = n as? XMLElement, let tag = tagName(n), !Self.skip.contains(tag) else {
      return ""
    }
    let style = attr(e, "style").lowercased().replacing(" ", with: "")
    // Word's list bullets, hidden text
    if style.contains("mso-list:ignore") || style.contains("display:none") { return "" }
    let inner = { (e.children ?? []).map(self.inline).joined() }
    switch tag {
    case "br": return "\n"  // ponytail: a soft break; GitHub comments and editors show it as a line
    case "strong", "b":  // Docs wraps everything in <b style="font-weight:normal">
      return style.contains("font-weight:normal") || style.contains("font-weight:400")
        ? inner() : wrap(inner(), "**")
    case "em", "i", "cite": return wrap(inner(), "*")
    case "s", "del", "strike": return wrap(inner(), "~~")
    case "code", "kbd", "samp", "tt":
      let t = collapse(e.stringValue ?? "").trimmingCharacters(in: .whitespaces)
      return t.isEmpty ? "" : t.contains("`") ? "`` \(t) ``" : "`\(t)`"
    case "a": return link(e, inner())
    case "img":
      let src = attr(e, "src")
      let alt = escapeMarkdown(collapse(attr(e, "alt")))
      return src.isEmpty || src.hasPrefix("data:") ? alt : "![\(alt)](\(urlPart(src)))"
    case "span", "font":  // Docs and Word style their runs instead of using tags
      var s = inner()
      if style.contains("font-style:italic") { s = wrap(s, "*") }
      if style.contains(/font-weight:(?:bold|[6-9]00)/) { s = wrap(s, "**") }
      return s
    default: return inner()
    }
  }

  private func link(_ e: XMLElement, _ text: String) -> String {
    var href = attr(e, "href").trimmingCharacters(in: .whitespacesAndNewlines)
    let t = text.trimmingCharacters(in: .whitespaces)
    guard !t.isEmpty, !href.isEmpty, !href.hasPrefix("#"),
      !href.lowercased().hasPrefix("javascript:")
    else { return text }
    let raw = href
    if cleanLinks, let c = LinkCleaner.clean(href) { href = c.url }
    return around(text) {  // a bare URL stays bare (cleaned too)
      [raw, href].map(escapeMarkdown).contains($0) ? href : "[\($0)](\(urlPart(href)))"
    }
  }

  private func flat(_ n: XMLNode) -> String {
    escapeMarkdown(collapse(n.stringValue ?? "")).trimmingCharacters(in: .whitespaces)
  }

  private func tagName(_ n: XMLNode) -> String? { (n as? XMLElement)?.localName?.lowercased() }
  private func attr(_ e: XMLElement, _ name: String) -> String {
    e.attribute(forName: name)?.stringValue ?? ""
  }
}

// MARK: - RTF → Markdown (the fallback)

/// Runs → bold, italic and links; paragraphs split by blank lines; "•" bullets → "- ".
func rtfToMarkdown(_ rtf: Data) -> String? {
  guard rtf.count <= markdownMaxBytes,
    let a = try? NSAttributedString(
      data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
      documentAttributes: nil)
  else { return nil }
  var out = ""
  a.enumerateAttributes(in: NSRange(location: 0, length: a.length)) { attrs, range, _ in
    let traits = (attrs[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
    let link = (attrs[.link] as? URL)?.absoluteString ?? attrs[.link] as? String
    out += a.attributedSubstring(from: range).string.split(
      separator: "\n", omittingEmptySubsequences: false
    ).map { piece in
      var s = escapeMarkdown(String(piece))
      if traits.contains(.italic) { s = wrap(s, "*") }
      if traits.contains(.bold) { s = wrap(s, "**") }
      if let link { s = around(s) { "[\($0)](\(urlPart(link)))" } }
      return s
    }.joined(separator: "\n")
  }
  let lines = out.split(whereSeparator: \.isNewline).map {
    $0.replacing(/^[ \t]*[•◦▪‣·][ \t]+/, with: "- ").trimmingCharacters(in: .whitespaces)
  }.filter { !$0.isEmpty }
  guard !lines.isEmpty else { return nil }
  var md = lines[0]
  for (prev, line) in zip(lines, lines.dropFirst()) {
    md += (prev.hasPrefix("- ") && line.hasPrefix("- ") ? "\n" : "\n\n") + line
  }
  return md
}

// MARK: - Markdown → rich text

/// Markdown source → formatted text (RTF + HTML) for Mail, Pages and TextEdit: headings, bold,
/// italic, code, links, lists, fences; table cells tab-separated. nil: over the size limit.
func markdownToRich(_ md: String) -> (html: Data, rtf: Data)? {
  guard md.utf8.count <= markdownMaxBytes,
    let parsed = try? AttributedString(
      markdown: md,
      options: .init(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible))
  else { return nil }
  let out = NSMutableAttributedString()
  var lastBlock: Int?
  var lastItem: Int?
  for run in parsed.runs {
    let parts = run.presentationIntent?.components ?? []
    let itemAt = parts.firstIndex(where: isItem)
    if let block = parts.first, block.identity != lastBlock {
      if lastBlock == nil {
      } else if case .tableCell(let col) = block.kind, col > 0 {
        out.append(.init(string: "\t"))
      } else {
        let tight = (lastItem != nil && itemAt != nil) || isItem(block) || isCell(block)
        out.append(.init(string: tight ? "\n" : "\n\n"))
      }
      if let i = itemAt, parts[i].identity != lastItem, case .listItem(let n) = parts[i].kind {
        let ordered = parts.indices.contains(i + 1) && parts[i + 1].kind == .orderedList
        let pad = String(repeating: "    ", count: parts.filter(isItem).count - 1)
        out.append(
          .init(string: pad + (ordered ? "\(n). " : "• "), attributes: [.font: richFont(parts, [])])
        )
      }
      lastBlock = block.identity
      lastItem = itemAt.map { parts[$0].identity }
    }
    let block = parts.first
    var text = String(parsed[run.range].characters)
    if case .codeBlock? = block?.kind { while text.last?.isNewline == true { text.removeLast() } }
    var attrs: [NSAttributedString.Key: Any] = [
      .font: richFont(parts, run.inlinePresentationIntent ?? [])
    ]
    if run.inlinePresentationIntent?.contains(.strikethrough) == true {
      attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
    }
    if let url = run.link { attrs[.link] = url }
    out.append(NSAttributedString(string: text, attributes: attrs))
  }
  let all = NSRange(location: 0, length: out.length)
  guard
    let rtf = try? out.data(
      from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]),
    let html = try? out.data(
      from: all,
      documentAttributes: [
        .documentType: NSAttributedString.DocumentType.html,
        .characterEncoding: String.Encoding.utf8.rawValue,
      ])
  else { return nil }
  return (html, rtf)
}

private func isItem(_ c: PresentationIntent.IntentType) -> Bool {
  if case .listItem = c.kind { true } else { false }
}
private func isCell(_ c: PresentationIntent.IntentType) -> Bool {
  if case .tableCell = c.kind { true } else { false }
}

/// Helvetica 12 (Mail's default) in bold, italic, a heading size or Menlo for code.
private func richFont(_ parts: [PresentationIntent.IntentType], _ inline: InlinePresentationIntent)
  -> NSFont
{
  let code =
    inline.contains(.code)
    || parts.contains { if case .codeBlock = $0.kind { true } else { false } }
  if code {
    return NSFont(name: "Menlo", size: 11) ?? .monospacedSystemFont(ofSize: 11, weight: .regular)
  }
  var size: CGFloat = 12
  var traits: NSFontDescriptor.SymbolicTraits = []
  if case .header(let level)? = parts.first?.kind {
    size = [20, 17, 15, 13, 12, 12][min(max(level, 1), 6) - 1]
    traits.insert(.bold)
  }
  if inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
  if inline.contains(.emphasized) { traits.insert(.italic) }
  let base = NSFont(name: "Helvetica", size: size) ?? .systemFont(ofSize: size)
  return NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(traits), size: size) ?? base
}

// MARK: - Text helpers

/// Whitespace runs (no-break spaces and newlines too) → one space.
// Constants: a regex literal is parsed again at every use, once per text node (half the time).
nonisolated(unsafe) private let blanks = /[\s\u{a0}]+/
nonisolated(unsafe) private let special = /[\\*_\[\]`<]|&(?=#?[A-Za-z0-9]+;)/
nonisolated(unsafe) private let lineStart =
  /(?m)^(?:#{1,6}(?= |$)|[-+](?= |$)|>|~~~|=+[ \t]*$|-{2,}[ \t]*$)/
nonisolated(unsafe) private let numbered = /(?m)^(\d{1,9})([.)])(?= |$)/

private func collapse(_ s: String) -> String { s.replacing(blanks, with: " ") }

/// `*`, `_`, `[`, `]`, `` ` ``, `<` in text nodes; never inside code (code spans and fences skip this).
private func escapeMarkdown(_ s: String) -> String {
  s.replacing(special) { "\\" + $0.output }
}

/// A paragraph line that would read as a heading, list item or quote: `\# not a heading`.
private func escapeLineStarts(_ s: String) -> String {
  s.replacing(lineStart) { "\\" + $0.output }
    .replacing(numbered) { "\($0.1)\\\($0.2)" }  // 1\. (a digit can't be escaped)
}

/// `f` of the text, its outer spaces kept outside (`**word** `, never `**word **`); blank: as is.
private func around(_ s: String, _ f: (String) -> String) -> String {
  let t = s.trimmingCharacters(in: .whitespaces)
  guard !t.isEmpty else { return s }
  return s.prefix { $0 == " " } + f(t) + String(s.reversed().prefix { $0 == " " })
}

/// Emphasis; the same emphasis twice (<b><b>x</b></b>) is wrapped once, <i><b>x</b></i> is ***x***.
private func wrap(_ s: String, _ mark: String) -> String {
  around(s) {
    let twice =
      $0.hasPrefix(mark) && $0.hasSuffix(mark) && $0.count > mark.count * 2
      && !$0.hasPrefix(mark + "*")
    return twice ? $0 : mark + $0 + mark
  }
}

/// Trims every line and drops empty ones at the edges.
private func tidyLines(_ s: String) -> String {
  s.split(separator: "\n", omittingEmptySubsequences: false)
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
}

private func indent(_ s: String, _ pad: String, first: Bool = true) -> String {
  s.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map {
    $1.isEmpty || ($0 == 0 && !first) ? String($1) : pad + $1
  }.joined(separator: "\n")
}

/// A URL safe inside `(…)`.
private func urlPart(_ s: String) -> String {
  s.replacing(" ", with: "%20").replacing("(", with: "%28").replacing(")", with: "%29")
}
