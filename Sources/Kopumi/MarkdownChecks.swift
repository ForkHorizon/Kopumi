// T32 checks: the fixture suite, TSV tables, Markdown detection, Markdown → rich, the per-target
// defaults (every rich app byte-identical to before) and the panel's ⌥M.
import AppKit

@MainActor
func checkMarkdown() throws {
  for f in markdownFixtures {
    let got = htmlToMarkdown(Data(f.html.utf8), cleanLinks: true)
    precondition(
      got == f.markdown, "fixture \(f.name):\n\(got ?? "nil")\n--- want ---\n\(f.markdown)")
  }
  checkMarkdownPieces()
  checkHostileHTML()
  checkHostileSize()
  checkMarkdownToRich()
  checkMarkdownOffers()
  try checkMarkdownPanel()
}

private func checkMarkdownPieces() {
  precondition(
    tsvToMarkdownTable("Name\tQty\r\nApple\t3\nPear|x\t") == """
      | Name | Qty |
      | --- | --- |
      | Apple | 3 |
      | Pear\\|x |  |
      """, "TSV → GFM table")
  precondition(tsvToMarkdownTable("one line\tonly") == nil && tsvToMarkdownTable("a\nb") == nil)
  for md in [
    "# Plan\n\n- ship it", "Use **bold** and [docs](https://x.com)",
    "```swift\nlet a = 1\n```\n1. run",
  ] {
    precondition(looksLikeMarkdown(md), "markdown: \(md)")
  }
  for plain in [
    "Hello there, see you at 5.", "- just one dash line", "Price is 5*3 = 15 [approx]",
    "#hashtag not a heading\n**", String(repeating: "# a\n- b\n", count: 300_000),
  ] {
    precondition(!looksLikeMarkdown(plain), "not markdown: \(plain.prefix(40))")
  }
  // code is never escaped; a code span with a backtick gets double ticks
  precondition(
    htmlToMarkdown(Data("<p><code>a_b*c</code> and <code>x`y</code></p>".utf8))
      == "`a_b*c` and `` x`y ``")
  precondition(htmlToMarkdown(Data("<pre>let ``` = 1</pre>".utf8)) == "````\nlet ``` = 1\n````")
  // over 2 MB, nothing parses: a table's text, then the RTF, then nil (plain)
  let huge = Data(("<p>" + String(repeating: "word ", count: 600_000) + "</p>").utf8)
  precondition(htmlToMarkdown(huge) == nil && rtfToMarkdown(huge) == nil, "3 MB → nil")
  precondition(markdownToRich(String(repeating: "**a** ", count: 400_000)) == nil, "3 MB md")
  let bold = NSMutableAttributedString(string: "Hi ")
  bold.append(.init(string: "there", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
  bold.append(.init(string: " docs", attributes: [.link: URL(string: "https://e.com/a")!]))
  bold.append(.init(string: "\n\t•\tone\n\t•\ttwo"))
  let rtf = bold.rtf(from: NSRange(location: 0, length: bold.length))!
  let blobs: [Blob] = [("public.html", huge), ("public.rtf", rtf)]
  let fromRTF = clipToMarkdown(text: "Hi there docs", kind: .text, blobs: blobs, cleanLinks: false)
  precondition(
    fromRTF == "Hi **there** [docs](https://e.com/a)\n\n- one\n- two",
    "RTF fallback: \(fromRTF ?? "nil")")
  precondition(
    clipToMarkdown(text: "x", kind: .text, blobs: [("public.html", huge)], cleanLinks: false) == nil
  )
  precondition(
    clipToMarkdown(text: "a\tb\n1\t2", kind: .table, blobs: [], cleanLinks: false)
      == "| a | b |\n| --- | --- |\n| 1 | 2 |")
  // broken HTML still converts (tidy repairs it); "adds structure" ignores whitespace and escapes
  precondition(htmlToMarkdown(Data("<p>x <b>bold <i>it</p><td>a".utf8)) != nil, "tidy repairs")
  precondition(!addsStructure("Hello\n\nworld a\\_b", over: "Hello world a_b"))
  precondition(addsStructure("Hello **world**", over: "Hello world"))
}

/// Clipboard HTML is untrusted: no local file read (XXE), no entity bomb, no stack overflow on deep
/// nesting, no Markdown injected through text (line starts, raw tags), UTF-16 decoded.
private func checkHostileHTML() {
  let xxe = """
    <?xml version="1.0"?><!DOCTYPE html [<!ENTITY x SYSTEM "file:///etc/hosts">]>\
    <html><body><h2>Notes</h2><p>&x;</p></body></html>
    """
  let out = htmlToMarkdown(Data(xxe.utf8)) ?? ""
  precondition(!out.contains("localhost") && !out.contains("Host Database"), "XXE: \(out)")
  let bomb = """
    <?xml version="1.0"?><!DOCTYPE l [<!ENTITY a "lol"><!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;">\
    <!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;"><!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;">]><p>&d;</p>
    """
  precondition(!(htmlToMarkdown(Data(bomb.utf8)) ?? "").contains("lollol"), "entities not expanded")
  let deep =
    String(repeating: "<div><ul><li><span>", count: 1_500) + "deep"
    + String(repeating: "</span></li></ul></div>", count: 1_500)
  precondition(htmlToMarkdown(Data(deep.utf8))?.contains("deep") == true, "deep nesting flattened")
  precondition(
    htmlToMarkdown(Data("<p># not a heading<br>1. nor a list</p><p>&lt;b&gt;tag `tick`</p>".utf8))
      == "\\# not a heading\n1\\. nor a list\n\n\\<b>tag \\`tick\\`", "line starts, raw tags")
  let tricky = "<p>Title<br>---<br>~~~<br>a \\*b\\* &amp;copy;</p>"
  precondition(
    htmlToMarkdown(Data(tricky.utf8)) == "Title\n\\---\n\\~~~\na \\\\\\*b\\\\\\* \\&copy;",
    "setext, fence, \\, &")
  // a declaration split around a decoy is rebuilt by a one-pass strip: still never XML
  let split = """
    <?x<?xml ?>ml version="1.0"?><!DOC<!DOCTYPE z>TYPE l [<!ENTITY a "lol"><!ENTITY b "&a;&a;&a;&a;">\
    <!ENTITY c "&b;&b;&b;&b;">]><p>&c;</p>
    """
  precondition(!(htmlToMarkdown(Data(split.utf8)) ?? "").contains("lollol"), "split bomb")
  let nested =
    "<table><tr><td>outer<table><tr><td>inner</td><td>b</td></tr></table></td></tr></table>"
  precondition(
    htmlToMarkdown(Data(nested.utf8)) == "| outer inner b |\n| --- |", "nested table: own rows only"
  )
  precondition(htmlToMarkdown(Data("<i><b>both</b></i>".utf8)) == "***both***")
  precondition(
    htmlToMarkdown(
      Data(#"<a href="https://e.com/a?utm_source=x">https://e.com/a?utm_source=x</a>"#.utf8),
      cleanLinks: true)
      == "https://e.com/a", "a bare dirty link stays bare, cleaned")
  var u16 = Data([0xFF, 0xFE])
  u16.append("<p><b>hi</b></p>".data(using: .utf16LittleEndian)!)
  precondition(htmlToMarkdown(u16) == "**hi**", "UTF-16 HTML")
}

/// Unclosed openers stay linear (20 KB of "[a](" or "[" took over 25 s, 5 KB 4.7 s), and one wide row
/// doesn't pad every other one. The limit is loose on purpose: a busy Mac must still pass.
private func checkHostileSize() {
  let fill = { (s: String) in String(repeating: s, count: 20_000 / s.utf8.count) }
  let start = ContinuousClock.now
  for s in ["[", "[a](", "**a", " "] {
    precondition(!looksLikeMarkdown(fill(s)), "not markdown: \(s)")
  }
  for s in ["<span ", "<?xml ", "<!DOCTYPE [", "<table><tr><td>", "<b>"] {
    _ = htmlToMarkdown(Data(fill(s).utf8))
  }
  let took = ContinuousClock.now - start
  precondition(took < .seconds(15), "hostile clips took \(took)\n\(loadNote())")
  let wide = "<table><tr>" + fill("<td>a") + fill("<tr><td>b") + "</table>"
  let out = htmlToMarkdown(Data(wide.utf8)) ?? ""
  precondition(
    out.contains("| b |") && out.utf8.count < 100_000, "wide table: \(out.utf8.count) bytes")
}

private func checkMarkdownToRich() {
  let md =
    "# Plan\n\nShip **today**, see [docs](https://e.com/d).\n\n- one\n- two\n\n```\nlet a = 1\n```"
  guard let r = markdownToRich(md),
    let back = try? NSAttributedString(
      data: r.rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
      documentAttributes: nil)
  else { preconditionFailure("markdownToRich") }
  precondition(
    back.string == "Plan\n\nShip today, see docs.\n\n• one\n• two\n\nlet a = 1",
    "rich text: \(back.string.debugDescription)")
  let s = back.string as NSString
  let font = { (w: String) in
    back.attribute(.font, at: s.range(of: w).location, effectiveRange: nil) as? NSFont
  }
  precondition(font("today")?.fontDescriptor.symbolicTraits.contains(.bold) == true, "bold")
  precondition(font("Ship")?.fontDescriptor.symbolicTraits.contains(.bold) == false, "plain")
  precondition(font("Plan")?.fontDescriptor.symbolicTraits.contains(.bold) == true, "heading")
  precondition(font("let a")?.isFixedPitch == true, "code block")
  let link = back.attribute(.link, at: s.range(of: "docs").location, effectiveRange: nil)
  precondition((link as? URL)?.absoluteString == "https://e.com/d", "link in RTF")
  let html = String(decoding: r.html, as: UTF8.self)
  precondition(html.contains("https://e.com/d") && html.contains("today"), "HTML too")
}

private func richClip(
  _ text: String, kind: ClipKind = .text, types: Set<String> = richTypes, secret: Bool = false
) -> Clip {
  var c = Clip(
    id: "c", kind: kind, text: text, title: nil, sourceApp: nil, sensitive: secret, lastUsedAt: 0)
  c.blobTypes = types
  return c
}

/// Every default stays as before: rich apps never get an offer; editors, terminals and browsers
/// get it off; only Mail turns Markdown text into formatted text by default.
@MainActor
private func checkMarkdownOffers() {
  let rich = richClip("Hello")
  let md = richClip("# Plan\n\n- **one**", types: [])
  for app in [
    "com.tinyspeck.slackmacgap", "notion.id", "com.linear", "net.shinyfrog.bear", "md.obsidian",
    "com.apple.mail", "com.apple.iWork.Pages", "com.apple.TextEdit", "com.apple.Notes",
  ] {
    precondition(markdownOffer(for: rich, target: app, remembered: true) == nil, "rich into \(app)")
  }
  for app in ["com.tinyspeck.slackmacgap", "notion.id", "com.linear", "md.obsidian"] {
    precondition(markdownOffer(for: md, target: app, remembered: true) == nil, "md into \(app)")
  }
  for app in [
    "com.microsoft.VSCode", "com.apple.Terminal", "com.jetbrains.intellij", "com.apple.Safari",
  ] {
    precondition(
      markdownOffer(for: rich, target: app, remembered: false)! == (.toMarkdown, false), app)
  }
  precondition(
    markdownOffer(for: rich, target: "com.google.Chrome", remembered: true)! == (.toMarkdown, true))
  precondition(
    markdownOffer(for: md, target: "com.apple.mail", remembered: false)! == (.toRich, true))
  precondition(
    markdownOffer(for: md, target: "com.apple.iWork.Pages", remembered: false)! == (.toRich, false))
  precondition(
    markdownOffer(
      for: richClip("a\tb\nc\td", kind: .table, types: []), target: "dev.zed.Zed", remembered: false
    ) != nil)
  // no offer: secrets, plain text into an editor, a link, an unknown target
  precondition(
    markdownOffer(
      for: richClip("Hello", secret: true), target: "com.microsoft.VSCode", remembered: true) == nil
  )
  precondition(
    markdownOffer(
      for: richClip("# Plan\n- **a**", secret: true), target: "com.apple.mail", remembered: true)
      == nil)
  precondition(markdownOffer(for: md, target: "com.microsoft.VSCode", remembered: true) == nil)
  precondition(
    markdownOffer(
      for: richClip("https://e.com", kind: .url), target: "com.microsoft.VSCode", remembered: true)
      == nil)
  precondition(markdownOffer(for: rich, target: nil, remembered: true) == nil)
  // code: an editor's HTML garbles it; into Mail only with a fence or a link (not YAML comments)
  precondition(
    markdownOffer(
      for: richClip("let a = 1", kind: .code), target: "com.apple.Safari", remembered: true) == nil)
  precondition(
    convertForPaste(.toRich, text: "# config\n- item: 1", kind: .code, blobs: [], cleanLinks: false)
      == nil)
  precondition(
    convertForPaste(.toRich, text: "# Run\n```\nls\n```", kind: .code, blobs: [], cleanLinks: false)
      != nil)
  precondition(
    convertForPaste(.toRich, text: "# config\n- item: 1", kind: .text, blobs: [], cleanLinks: false)
      != nil)
  precondition(
    !ClipAction.available(for: richClip("let a = 1", kind: .code)).contains {
      $0.id == ClipAction.markdownId
    })
  // checkPasteAndActions/PasteChecks keep the old pastePlan labels; the action list:
  precondition(ClipAction.available(for: rich).contains { $0.id == ClipAction.markdownId })
  precondition(!ClipAction.available(for: md).contains { $0.id == ClipAction.markdownId })
  precondition(
    !ClipAction.available(for: richClip("x", secret: true)).contains {
      $0.id == ClipAction.markdownId
    })
}

/// The panel: hint only when the conversion changes something, ⌥M toggles, ↩ writes exactly the
/// preview, a site remembers two picks, rich apps paste byte-identical blobs.
@MainActor
private func checkMarkdownPanel() throws {
  let pb = NSPasteboard(name: .init("kopumi-check-markdown"))
  let sites = UserDefaults(suiteName: "kopumi-check-markdown")!
  sites.removePersistentDomain(forName: "kopumi-check-markdown")
  let saved = (Paster.pasteboard, MarkdownSites.defaults, Paster.hudDefaults)
  defer {
    (Paster.pasteboard, MarkdownSites.defaults, Paster.hudDefaults) = saved
    pb.releaseGlobally()
    sites.removePersistentDomain(forName: "kopumi-check-markdown")
  }
  (Paster.pasteboard, MarkdownSites.defaults, Paster.hudDefaults) = (pb, sites, sites)
  sites.set(3, forKey: "cleanedLinkHUDs")  // no toast windows from checks
  let html = "<h2>Install</h2><ul><li>run <code>make</code></li></ul>"
  let same = "<p>just words</p>"
  try withTempStore { store in
    let id = try store.upsert(
      NewClip(
        kind: .text, text: "Install\nrun make", sourceApp: nil, contentHash: "md1",
        blobs: [("public.html", Data(html.utf8)), ("public.rtf", Data("{\\rtf1 x}".utf8))]), now: 1)
    let flat = try store.upsert(
      NewClip(
        kind: .text, text: "just words", sourceApp: nil, contentHash: "md2",
        blobs: [("public.html", Data(same.utf8))]), now: 2)
    let model = PanelModel(store: store, embedder: Embedder())
    model.postPaste = false
    model.reset()
    let pick = { (id: String) in
      model.selection = model.clips.firstIndex { $0.id == id }!
      model.prepareMarkdown()
    }
    // rich apps: no hint, and ↩ writes the stored blobs exactly as before T32
    model.trust.snapshotTarget = "com.tinyspeck.slackmacgap"
    pick(id)
    precondition(model.markdownHint == nil && !model.toggleMarkdown(), "Slack: nothing")
    model.paste()
    precondition(
      pb.data(forType: .html) == Data(html.utf8)
        && pb.string(forType: .string) == "Install\nrun make", "Slack bytes")
    // VS Code: plain by default, ⌥M Markdown; the hint hides when Markdown adds nothing
    model.trust.snapshotTarget = "com.microsoft.VSCode"
    model.reset()
    pick(flat)
    precondition(model.markdownHint == nil, "no structure, no hint")
    pick(id)
    precondition(model.markdownHint == "Markdown" && model.pastePlans?.main.label == "plain text")
    let blobs = try store.blobs(id: id)  // off: the clip and its blobs go to Paster untouched
    let (asIs, asIsBlobs) = model.markdownPaste(model.selected!, blobs)
    precondition(
      asIs.text == "Install\nrun make" && asIsBlobs.map(\.uti) == blobs.map(\.uti), "default")
    pick(id)
    precondition(model.toggleMarkdown() && model.markdownHint == "No Markdown")
    precondition(
      model.pastePlans?.main.label == "Markdown" && model.pastePlans?.plain?.label == "plain text")
    let want = "## Install\n\n- run `make`"
    precondition(model.markdown?.result.preview == want, "preview = what lands")
    model.paste()
    precondition(
      pb.string(forType: .string) == want && pb.data(forType: .html) == nil, "↩ Markdown")
    model.paste(forcePlain: true)
    precondition(pb.string(forType: .string) == "Install\nrun make", "⌥↩ still the plain original")
    try checkMarkdownSites(model, store, pb, id, want)
  }
}

/// A browser site: two picks make Markdown its default; turning it off forgets it. Markdown text
/// into Mail: formatted by default, ⌥M keeps the text.
@MainActor
private func checkMarkdownSites(
  _ model: PanelModel, _ store: Store, _ pb: NSPasteboard, _ id: String, _ want: String
) throws {
  let pick = { (id: String) in
    model.selection = model.clips.firstIndex { $0.id == id }!
    model.prepareMarkdown()
  }
  model.trust.snapshotTarget = "com.apple.Safari"
  for n in 1...3 {
    model.reset()
    model.md.host = "github.com"
    pick(id)
    precondition(model.markdown?.on == (n == 3), "site default after 2 picks (\(n))")
    if n < 3 { _ = model.toggleMarkdown() }
    model.paste()
    precondition(pb.string(forType: .string) == want, "browser Markdown \(n)")
  }
  model.reset()
  model.md.host = "github.com"
  pick(id)
  _ = model.toggleMarkdown()  // off
  model.paste()
  precondition(
    pb.string(forType: .string) == "Install\nrun make" && pb.data(forType: .html) != nil,
    "rich as before")
  precondition(!MarkdownSites.remembered("com.apple.Safari", "github.com"), "forgotten")
  let md = try store.upsert(
    NewClip(kind: .text, text: "# Plan\n\nShip **today**", contentHash: "md3"), now: 3)
  model.trust.snapshotTarget = "com.apple.mail"
  model.reset()
  pick(md)
  precondition(
    model.markdownHint == "Keep Markdown text" && model.pastePlans?.main.label == "formatted")
  model.paste()
  precondition(
    pb.data(forType: .rtf) != nil && pb.string(forType: .string) == "# Plan\n\nShip **today**",
    "Mail rich")
  pick(md)
  _ = model.toggleMarkdown()
  model.paste()
  precondition(pb.data(forType: .rtf) == nil && pb.data(forType: .html) == nil, "Mail: ⌥M off")
}

/// The app's path (a Capturer: blobs and conversion off the main thread), deep HTML included; a result
/// that lands after a reopen is dropped; ↩ before the conversion is ready converts small clips only.
@MainActor
func checkMarkdownOffMain() async throws {
  let sites = UserDefaults(suiteName: "kopumi-check-markdown-async")!
  let saved = (Capturer.shared, MarkdownSites.defaults)
  defer {
    (Capturer.shared, MarkdownSites.defaults) = saved
    sites.removePersistentDomain(forName: "kopumi-check-markdown-async")
  }
  MarkdownSites.defaults = sites
  try await withTempStores { store, capturer in
    Capturer.shared = capturer
    let deep =
      "<p><b>top</b></p>" + String(repeating: "<div>", count: 1_500) + "deep"
      + String(repeating: "</div>", count: 1_500)
    let id = try store.upsert(
      NewClip(
        kind: .text, text: "top\ndeep", contentHash: "off",
        blobs: [("public.html", Data(deep.utf8))]), now: 1)
    let model = PanelModel(store: store, embedder: Embedder())
    model.trust.snapshotTarget = "com.apple.Safari"
    model.reset()
    model.selection = model.clips.firstIndex { $0.id == id }!
    model.prepareMarkdown()
    precondition(model.markdownHint == nil && model.md.loading == [id], "converting, no hint yet")
    for _ in 0..<1_000 where model.md.done[id] == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(model.markdownHint == "Markdown" && model.md.loading.isEmpty, "ready: hint")
    precondition(model.markdown?.result == .markdown("**top**\n\ndeep"), "off-main result")
    // reopened while converting: the old result is dropped
    model.md = MarkdownState()
    model.prepareMarkdown()
    model.reset()
    try await Task.sleep(for: .milliseconds(500))
    precondition(model.md.done.isEmpty, "stale result dropped")
    // ↩ right away on a remembered site: small converts now, over 100 KB pastes as before
    for _ in 0..<2 { MarkdownSites.picked("com.apple.Safari", "github.com", on: true) }
    model.md.host = "github.com"
    let clip = model.selected!
    let small: [Blob] = [("public.html", Data("<b>deep</b>".utf8))]
    precondition(model.markdownPaste(clip, small).0.text == "**deep**", "quick ↩, small")
    let big: [Blob] = [
      ("public.html", Data(("<b>deep</b>" + String(repeating: " ", count: 100_000)).utf8))
    ]
    precondition(model.markdownPaste(clip, big).1.count == 1, "quick ↩, big: as before")
  }
}

/// `--snapshot`: a rich clip into VS Code (⌥M offered, then on: the preview shows the Markdown) and
/// Markdown text into Mail (formatted by default).
@MainActor
func snapshotMarkdown(_ store: Store, _ model: PanelModel, _ dir: String) throws {
  let html =
    "<h2>Install</h2><p>Run <code>swift build</code>, see <a href=\"https://swift.org\">docs</a>.</p>"
  let id = try store.upsert(
    NewClip(
      kind: .text, text: "Install\nRun swift build, see docs.", sourceApp: "com.apple.Safari",
      contentHash: "t32", blobs: [("public.html", Data(html.utf8))]), now: nowMs())
  let saved = model.trust.snapshotTarget
  defer { model.trust.snapshotTarget = saved }
  model.trust.snapshotTarget = "com.microsoft.VSCode"
  model.reset()
  model.selection = model.clips.firstIndex { $0.id == id } ?? 0
  model.prepareMarkdown()
  try render(panel(model), "\(dir)/panel-markdown-offer-light.png", .aqua)
  _ = model.toggleMarkdown()
  try render(panel(model), "\(dir)/panel-markdown-on-dark.png", .darkAqua)
  let md = try store.upsert(
    NewClip(
      kind: .text, text: "# Plan\n\n- Ship **today**\n- See [notes](https://e.com)",
      contentHash: "t32md"),
    now: nowMs())
  model.trust.snapshotTarget = "com.apple.mail"
  model.reset()
  model.selection = model.clips.firstIndex { $0.id == md } ?? 0
  model.prepareMarkdown()
  try render(panel(model), "\(dir)/panel-markdown-mail-light.png", .aqua)
}
