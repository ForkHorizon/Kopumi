// T33 self-checks: cleaning, labels, fragments, citations, `from:`, what is stored and synced, and
// the capture path with a stand-in for Accessibility (part of `Kopumi --check`), plus snapshots.
import AppKit
import KopumiCore

private let prURL = "https://github.com/apple/swift/pull/123"
private let prLabel = "github.com › apple/swift › PR #123"

@MainActor
func checkSourceContext() throws {
  checkSourceCleaning()
  checkSourceLabels()
  checkSourceOfSnapshot()
  checkTextFragments()
  try checkSourceOpening()
  checkCitations()
  try checkSourceStore()
  try checkSourceSecrets()
  try checkSourceSync()
  try checkPasteWithSource()
}

private func checkSourceCleaning() {
  let cases: [(String, String?)] = [
    (prURL + "?utm_source=x&fbclid=1#issuecomment-9", prURL),
    ("https://www.youtube.com/watch?v=abc&t=10s&si=z", "https://www.youtube.com/watch?v=abc"),
    ("https://user:pass@example.com/a?q=caf%C3%A9&token=1", "https://example.com/a?q=caf%C3%A9"),
    ("https://example.com/?ref=1", "https://example.com/"),
    ("file:///Users/me/My%20notes.txt", "file:///Users/me/My%20notes.txt"),
    ("/Users/me/My notes.txt", "file:///Users/me/My%20notes.txt"),
    ("https://x.com/a/status/4111111111111111", "https://x.com/a/status/4111111111111111"),
    ("https://example.com/reset/ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI", nil),
    ("file:///Users/me/ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI.txt", nil),
    ("https://e.com/flask-login-for-all-beginners", "https://e.com/flask-login-for-all-beginners"),
    ("https://e.com/k/sk-abcdefghij0123456789abcd", nil),
    ("about:blank", nil), ("vscode-file://vscode-app/x", nil), ("favorites://", nil), ("", nil),
    ("javascript:alert(1)", nil), ("https://", nil),
  ]
  for (raw, want) in cases {
    let got = SourceContext.sanitize(raw)
    expect(got == want, "sanitize \(raw): \(got ?? "nil")")
  }
  for t in [
    "Bank — Private Browsing", "x - Google Chrome (Incognito)", "a - [InPrivate] - Edge",
    "Bank — Navegação privada", "銀行 — プライベートブラウズ",
  ] {
    expect(SourceContext.isPrivateTitle(t), "private: \(t)")
  }
  for t in [
    "Bank – Google Chrome (anonym)", "Banco (Modo anônimo)", "Банк (Анонімний перегляд)",
    "Banka (Gizli mod)", "Ngân hàng (Ẩn danh)", "בנק (גלישה בסתר)",
  ] {
    expect(SourceContext.isPrivateTitle(t), "Chrome, private: \(t)")
  }
  for t in ["Private property - Wikipedia", "Anonym - Wikipedia"] {
    expect(!SourceContext.isPrivateTitle(t), "an ordinary page: \(t)")
  }
}

private func checkSourceLabels() {
  let so = "https://stackoverflow.com/questions/11227809/why-is-processing-a-sorted-array-faster"
  let docs = "https://docs.google.com/document/d/1AbC/edit"
  let cases: [(String, String?, String)] = [
    (prURL + "/files", nil, prLabel),
    ("https://github.com/apple/swift/issues/7", nil, "github.com › apple/swift › issue #7"),
    ("https://github.com/apple/swift", "t", "github.com › apple/swift"),
    ("https://github.com/a/b/blob/main/src/x.swift", nil, "github.com › a/b › x.swift"),
    ("https://github.com/a/b/commit/0123456789abcdef", nil, "github.com › a/b › commit 0123456"),
    ("https://github.com/features", nil, "github.com › features"),
    (so, nil, "stackoverflow.com › why is processing a sorted array faster"),
    (
      "https://www.youtube.com/watch?v=abc", "(3) A Talk - YouTube - Google Chrome",
      "youtube.com › A Talk"
    ),
    ("https://www.youtube.com/watch?v=abc", nil, "youtube.com › watch"),
    (docs, "Q3 plan - Google Docs", "docs.google.com › Q3 plan"),
    (docs, nil, "docs.google.com › document"),
    (
      "https://www.notion.so/acme/Launch-plan-0123456789abcdef0123456789abcdef", nil,
      "notion.so › Launch plan"
    ),
    ("https://linear.app/acme/issue/ENG-42/fix-it", nil, "linear.app › ENG-42"),
    ("https://acme.atlassian.net/browse/OPS-7", nil, "acme.atlassian.net › OPS-7"),
    ("https://en.wikipedia.org/wiki/Alan_Turing", nil, "en.wikipedia.org › Alan Turing"),
    (
      "https://www.reddit.com/r/swift/comments/1a/hello_world/", nil,
      "reddit.com › r/swift › hello world"
    ),
    ("https://www.example.com/blog/post", "T", "example.com › blog"),
    ("https://example.com", nil, "example.com"),
    ("file:///Users/me/My%20notes.txt", nil, "My notes.txt"),
  ]
  for (url, title, want) in cases {
    let got = SourceContext.label(for: url, title: title)
    expect(got == want, "label \(url): \(got ?? "nil")")
  }
  let m = SourceContext(url: prURL, title: "  a\nb " + String(repeating: "x", count: 300)).meta
  expect(m["srcTitle"]?.hasPrefix("a b x") == true && m["srcTitle"]?.count == 200, "title capped")
  let secret = SourceContext(url: nil, title: "ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI").meta
  expect(secret.isEmpty, "a title with a token is dropped")
}

private func snap(
  _ text: String = "some words", page: String? = nil, window: SourceContext?, hinted: Bool = true
) -> PasteSnapshot {
  var s = PasteSnapshot(
    changeCount: 1, sourceApp: "com.apple.Safari", payload: .text(text, rich: []), page: page)
  (s.source, s.hinted) = (window, hinted)
  return s
}

/// Which source a copy gets: the pasteboard's page, the window, or none.
private func checkSourceOfSnapshot() {
  let window = SourceContext(url: prURL, title: "PR")
  func src(_ s: PasteSnapshot) -> [String?] {
    let m = Watcher.build(s)?.meta ?? [:]
    return [m["src"], m["srcTitle"]]
  }
  expect(src(snap(window: window)) == [prURL, "PR"], "the window")
  expect(src(snap(page: prURL + "?utm_source=a", window: window)) == [prURL, "PR"], "same page")
  expect(
    src(snap(page: "https://e.com/a", window: window)) == ["https://e.com/a", nil],
    "the pasteboard wins; another page's title doesn't stick to it")
  expect(src(snap(page: prURL, window: nil)) == [nil, nil], "unread window: maybe private")
  let priv = SourceContext(isPrivate: true)
  expect(src(snap(page: prURL, window: priv)) == [nil, nil], "private window")
  expect(src(snap(window: window, hinted: false)) == [nil, nil], "a menu copy: no guess")
  expect(src(snap(page: prURL, window: window, hinted: false)) == [prURL, nil], "menu copy, page")
  expect(
    src(snap(page: "https://e.com/a", window: window, hinted: false)) == [nil, nil],
    "menu copy, then another window came to the front: the first may be private")
  let token = "ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI"
  expect(src(snap(token, page: prURL, window: window)) == [nil, nil], "never for a secret")
  expect(src(snap("Your code is 482913", window: window)) == [nil, nil], "nor a code")
  var phone = snap(window: window)
  phone.via = "universal-clipboard"
  expect(src(phone) == [nil, nil], "a copy from another device isn't from this window")
  let link = Watcher.build(snap("https://e.com/x", page: "https://e.com/x", window: window))
  expect(link?.meta["src"] == prURL && link?.meta["host"] == "e.com", "a copied link: its page")
  func lone(_ s: String) -> String? { SourceContext.loneLink(Data(s.utf8)) }
  expect(
    lone("<meta charset='utf-8'><a class=\"k\" href=\"https://e.com/?a=1&amp;b=2\"><b>x</b></a>")
      == "https://e.com/?a=1&b=2", "lone link")
  expect(lone("<p>see <a href=\"https://e.com\">x</a></p>") == nil, "a link inside text")
  expect(
    lone("<a href=\"https://e.com\">x</a> <a href=\"https://f.com\">y</a>") == nil, "two links")
  // hostile clipboards: these took seconds as one regex each
  let t0 = Date()
  expect(lone(String(repeating: "<a href=\"http:x\"", count: 480)) == nil, "unclosed links")
  expect(lone("<a href=\"http:x\">" + String(repeating: "<", count: 8_000)) == nil, "open tags")
  expect(
    commentStyle(
      String(repeating: "\n", count: 20_000) + "x" + String(repeating: "\n", count: 20_000) + "y")
      != .shell, "blank lines")
  expect(Date().timeIntervalSince(t0) < 5, "linear, not minutes")
}

private func checkTextFragments() {
  func f(_ t: String) -> String? { textFragmentURL(url: prURL + "#x", text: t)?.absoluteString }
  let base = prURL + "#:~:text="
  expect(
    f("a well-known, fact & more") == base + "a%20well%2Dknown%2C%20fact%20%26%20more", "encoded")
  expect(
    f("one two three four five six seven eight nine ten eleven twelve")
      == base + "one%20two%20three%20four%20five,eight%20nine%20ten%20eleven%20twelve", "start,end")
  expect(f("Title\n\nlast line here") == base + "Title,last%20line%20here", "across blocks")
  expect(f("é") == base + "%C3%A9", "UTF-8")
  expect(f(" \n ") == prURL, "nothing to find: just the page")
  let cjk = f(String(repeating: "漢", count: 300))!
  expect(cjk.count < 2_000 && cjk.contains(","), "long text without spaces is cut")
  let sentence = f(String(repeating: "漢", count: 120))!
  expect(!sentence.dropFirst(base.count).contains(","), "start and end never overlap")
}

@MainActor
private func checkSourceOpening() throws {
  func clip(_ src: String, app: String? = nil, kind: ClipKind = .text) -> Clip {
    var c = Clip(id: "1", kind: kind, text: "hi there", sensitive: false)
    (c.sourceApp, c.meta) = (app, ["src": src])
    return c
  }
  expect(
    sourceOpening(clip(prURL)) == .open(URL(string: prURL + "#:~:text=hi%20there")!), "web")
  expect(sourceOpening(clip(prURL, kind: .image)) == .open(URL(string: prURL)!), "a picture")
  expect(sourceOpening(clip("javascript:alert(1)")) == nil, "only http(s) and files")
  let dir = URL(filePath: checkTemp).appending(path: "kopumi-src-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let (doc, script) = (dir.appending(path: "a b.txt"), dir.appending(path: "run.command"))
  for f in [doc, script] { try Data("x".utf8).write(to: f) }
  let d = URL(string: doc.absoluteString)!
  expect(sourceOpening(clip(doc.absoluteString)) == .open(d), "a document opens")
  let s = URL(string: script.absoluteString)!
  expect(
    sourceOpening(clip(script.absoluteString, app: "com.apple.Terminal")) == .reveal(s), "never run"
  )
  expect(
    sourceOpening(clip(script.absoluteString, app: "com.microsoft.VSCode"))
      == .openWith(s, app: "com.microsoft.VSCode"), "back to its editor")
  for name in ["x.terminal", "x.fileloc", "x.inetloc"] {
    let f = dir.appending(path: name)
    try Data("x".utf8).write(to: f)
    let u = URL(string: f.absoluteString)!
    expect(sourceOpening(clip(f.absoluteString)) == .reveal(u), "\(name) may start something")
  }
  let folder = URL(string: dir.absoluteString)!
  expect(sourceOpening(clip(dir.absoluteString)) == .open(folder), "a folder (Terminal)")
}

private func checkCitations() {
  func cite(_ t: String, _ s: CiteStyle, src: String? = prURL, label: String = prLabel) -> String {
    withSource(text: t, src: src, label: label, style: s).text
  }
  expect(cite("a\n\nb\n", .markdown) == "> a\n>\n> b\n>\n> — [\(prLabel)](\(prURL))", "markdown")
  expect(
    cite("a", .markdown, src: "https://e.com/x_(y)", label: "e [1]")
      == "> a\n>\n> — [e \\[1\\]](https://e.com/x_%28y%29)", "markdown escapes")
  let r = withSource(text: "1 < 2\nb", src: prURL + "?a=1&b=2", label: "<i>", style: .rich)
  expect(r.text == "1 < 2\nb\n\n— <i> (\(prURL)?a=1&b=2)", "rich: plain fallback \(r.text)")
  expect(
    r.html?.contains("<blockquote>1 &lt; 2<br>b</blockquote>") == true
      && r.html?.contains("<a href=\"\(prURL)?a=1&amp;b=2\">&lt;i&gt;</a>") == true, "rich: escaped"
  )
  let slashes = CiteStyle.comment(open: "//", close: "")
  expect(cite("let a = 1", slashes) == "// source: \(prURL)\nlet a = 1", "code")
  expect(
    cite("<p>", .comment(open: "<!--", close: "-->"), src: nil, label: "a --> b")
      == "<!-- source: a - b -->\n<p>", "a title can't close the comment")
  let html = CiteStyle.comment(open: "<!--", close: "-->")
  let sly = cite("x", html, src: nil, label: "---->>x") + cite("x", html, src: "https://e.com/-->y")
  expect(sly.ranges(of: "-->").count == 2, "nor can what's left of one, or a URL: \(sly)")
  expect(
    cite("ls", .shell, src: "https://e.com/;reboot$(x)`&'")
      == "# source: https://e.com/%3Breboot%24%28x%29%60%26%27\nls",
    "nothing for the shell to run")
  expect(
    cite("ls", .shell, src: nil, label: "x; rm -rf ~ $(y)") == "# source: x rm -rf  y\nls", "title")
  expect(
    cite("a", .markdown, src: "file:///Users/me/n.txt", label: "n.txt") == "> a\n>\n> — n.txt",
    "a file: its name, never its path")
  func style(_ app: String?, _ t: String = "x", site: Bool = false) -> CiteStyle {
    citeStyle(target: app, text: t, markdownSite: site)
  }
  expect(style("com.apple.Terminal") == .shell && style("md.obsidian") == .markdown, "targets")
  expect(
    style("com.apple.Safari", site: true) == .markdown && style("com.apple.mail") == .rich, "rich")
  let hash = CiteStyle.comment(open: "#", close: "")
  let vs = "com.microsoft.VSCode"
  expect(
    style(vs, "def f(x):\n  return x") == hash && style(vs, "#!/bin/sh\nls") == hash, "python, sh")
  expect(style(vs, "import numpy as np") == hash && style(vs, "export A=1") == hash, "python, sh")
  for t in [
    "import SwiftUI", "import kotlin.math.max", "export const x = 1", "export function f() {}",
  ] {
    expect(style(vs, t) == slashes, "not a # language: \(t)")
  }
  expect(style(vs, "func f() { return }") == slashes, "swift")
  expect(style(vs, "if (a) {\n  b()\n}") == slashes, "C-like")
  expect(style(vs, "<div>x</div>") == .comment(open: "<!--", close: "-->"), "html")
}

private func sourced(_ text: String, _ s: SourceContext) -> NewClip {
  var c = NewClip(kind: .text, text: text, contentHash: Watcher.hash("text", Data(text.utf8)))
  c.meta = s.meta
  return c
}

@MainActor
private func checkSourceStore() throws {
  let q = SearchQuery("from:GitHub foo -from:docs")
  expect(q.from == "github" && q.notFrom == "docs" && q.text == "foo", "from: parsed")
  expect(SearchQuery("from: x").text == "from: x", "no value: text")
  try withTempStore { s in
    let pr = try s.upsert(sourced("alpha words", .init(url: prURL, title: "Fix 100%")), now: 1)
    let win = try s.upsert(sourced("beta words", .init(title: "general - Slack")), now: 2)
    var bare = textClip("gamma words")
    let none = try s.upsert(bare, now: 3)
    let clip = try s.clip(id: pr)!
    expect(clip.meta["src"] == prURL && clip.sourceLabel == prLabel, "meta comes back")
    var template = clip
    template.template = true
    expect(
      clip.canCite && !template.canCite, "T47: a template is never pasted unfilled, with its source"
    )
    expect(try s.clip(id: win)?.sourceLabel == "general - Slack", "title only")
    func ids(_ q: String) throws -> Set<String> {
      let found = Set(try s.search(q, limit: 9).map(\.id))
      // the same rule for meaning-only hits
      let all = try s.recent(limit: 9)
      let (parsed, today) = (SearchQuery(q), SearchQuery.startOfToday())
      let same = Set(all.filter { parsed.matches($0, startOfToday: today) }.map(\.id))
      if parsed.text.isEmpty { expect(found == same, "\(q): SQL and matches agree") }
      return found
    }
    expect(try ids("from:github") == [pr] && ids("from:PR") == [pr], "label")
    expect(try ids("from:apple/swift/pull") == [pr] && ids("from:slack") == [win], "url, title")
    expect(
      try ids("-from:github") == [win, none] && ids("from:100%") == [pr], "negated, literal %")
    expect(try ids("from:github beta").isEmpty && ids("from:nowhere").isEmpty, "both must match")
    let ru = try s.upsert(sourced("epsilon", .init(title: "Заметки — Проект")), now: 4)
    expect(try ids("from:Заметки") == [ru] && ids("from:проект") == [ru], "any script, any case")
    try s.run("UPDATE clips SET meta='not json' WHERE id=?", [none])
    expect(try ids("from:github") == [pr] && s.clip(id: none)?.meta == [:], "odd meta is harmless")
    // copied again elsewhere: the first source stays
    _ = try s.upsert(sourced("alpha words", .init(url: "https://e.com", title: "e")), now: 4)
    expect(try s.clip(id: pr)?.meta["src"] == prURL, "first source wins")
    // ⌘C⌘C on one page keeps the page
    bare.meta = SourceContext(url: prURL, title: "x").meta
    let more = try s.clip(id: try s.upsert(sourced("delta", .init(url: prURL)), now: 5))!
    expect(Watcher.appended(try s.clip(id: pr)!, to: more)?.meta["src"] == prURL, "merged")
    let other = try s.clip(id: win)!
    expect(Watcher.appended(other, to: more)?.meta.isEmpty == true, "two sources: none")
  }
}

/// A clip that becomes a secret, on any path, loses its source and what was made from its text.
@MainActor
private func checkSourceSecrets() throws {
  let from = SourceContext(url: prURL, title: "PR")
  func raw(_ s: Store, _ id: String) throws -> String? { try s.record(id: id)?.meta }
  try withTempStore { s in
    var c = sourced("plain one", from)
    c.meta["host"] = "h"
    let id = try s.upsert(c, now: 1)
    let secret = try s.setSecret(id: id, true, now: 2)!
    expect(try raw(s, secret) == nil && raw(s, id) == nil, "⌘U: nor its host (F12)")
    let two = try s.upsert(sourced("plain two", from), now: 3)
    var again = sourced("plain two", from)
    (again.sensitive, again.meta) = (true, [:])
    _ = try s.upsert(again, now: 4)
    expect(try raw(s, two) == nil, "copied again as a secret")
    let token = "ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI"
    var r = try s.record(id: s.upsert(sourced("plain three", from), now: 5))!
    (r.id, r.text, r.contentHash) = ("zz", token, Watcher.hash("text", Data(token.utf8)))
    try s.applyRemote(r)  // now: a secret expires
    expect(try s.clip(id: "zz")?.sensitive == true && raw(s, "zz") == nil, "synced from another")
  }
}

/// Window titles and file paths stay here unless allowed, come back unharmed, and never bounce.
@MainActor
private func checkSourceSync() throws {
  let docs = "https://docs.google.com/document/d/1AbC/edit"
  try withTempStore { mac in
    try withTempStore { other in
      let t = nowMs()
      let web = try mac.upsert(sourced("web", .init(url: docs, title: "Pay - Google Docs")), now: t)
      let file = try mac.upsert(
        sourced("file", .init(url: "file:///Users/me/n.txt", title: "n.txt")), now: t + 1)
      let win = try mac.upsert(sourced("win", .init(title: "Pay review")), now: t + 2)
      let full = try mac.record(id: web)!
      expect(full.meta?.contains("srcTitle") == true, "kept here")
      expect(full.withoutLocalSource(titles: true) == full, "allowed: sent as is")
      let out = try mac.pendingSync(limit: 9)
      func sent(_ id: String) -> String? { out.first { $0.id == id }?.meta }
      expect(out.count == 3 && !out.contains { $0.meta?.contains("srcTitle") == true }, "no titles")
      expect(sent(web)?.contains("Pay") == false && sent(web)?.contains("1AbC") == true, "web page")
      expect(sent(file) == nil && sent(win) == nil, "no paths, no windows")
      for r in out { try other.applyRemote(r, now: t + 3) }
      try mac.markSynced(out)
      expect(
        try other.clip(id: web)?.sourceLabel == "docs.google.com › document", "label from the URL")
      // our own records come back from the relay: nothing changes, nothing is pushed again
      for r in out { expect(try mac.applyRemote(r, now: t + 4) == nil, "echo") }
      expect(try mac.pendingSync(limit: 9).isEmpty, "no bounce")
      // pinned there, comes back without the title: it stays here, and still no bounce
      try other.setPinned(id: web, true, now: t + 5)
      for r in try other.pendingSync(limit: 9) { try mac.applyRemote(r, now: t + 6) }
      let back = try mac.record(id: web)!
      expect(back.pinned && back.meta == full.meta, "pinned, title kept")
      expect(try mac.pendingSync(limit: 9).isEmpty, "no bounce after an edit")
      // newer here than there: one push settles it
      try mac.touch(id: web, now: t + 7)
      let newer = try mac.pendingSync(limit: 9)
      try mac.markSynced(newer)
      for r in newer { try other.applyRemote(r, now: t + 8) }
      let seen = try other.record(id: web)!
      try mac.applyRemote(seen, now: t + 9)
      expect(
        try mac.pendingSync(limit: 9).isEmpty
          && !other.pendingSync(limit: 9).contains { $0.id == web },
        "settled")
      // deleted there: gone here, source and all
      var gone = seen
      gone.updatedAt += 1_000
      gone.makeTombstone()
      try mac.applyRemote(gone, now: t + 10)
      expect(try mac.record(id: web)?.meta == nil, "a tombstone keeps nothing")
    }
  }
}

/// ⌥⇧↩ through the panel, onto a private pasteboard.
@MainActor
private func checkPasteWithSource() throws {
  let saved = Paster.pasteboard
  let pb = NSPasteboard(name: .init("kopumi-check-source-paste-\(UUID())"))
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = saved
    pb.releaseGlobally()
  }
  try withTempStore { s in
    let id = try s.upsert(sourced("quoted words", .init(url: prURL, title: "PR")), now: 1)
    _ = try s.upsert(textClip("no source"), now: 2)
    let model = PanelModel(store: s, embedder: Embedder())
    model.postPaste = false
    @MainActor func paste(_ app: String) -> String? {
      model.trust.snapshotTarget = app
      model.reset()
      model.selection = model.clips.firstIndex { $0.id == id }!
      model.enter(forcePlain: true, shift: true)
      return pb.string(forType: .string)
    }
    expect(paste("md.obsidian") == "> quoted words\n>\n> — [\(prLabel)](\(prURL))", "Markdown app")
    expect(pb.data(forType: .html) == nil, "Markdown alone")
    expect(paste("com.apple.mail") == "quoted words\n\n— \(prLabel) (\(prURL))", "rich: text")
    expect(pb.string(forType: .html)?.contains("<blockquote>") == true, "rich: HTML")
    expect(paste("com.apple.dt.Xcode") == "// source: \(prURL)\nquoted words", "code")
    expect(paste("com.apple.Terminal") == "# source: \(prURL)\nquoted words", "terminal")
    expect(model.sourceHints.map(\.0) == ["⌥⇧↩", "⌘O"], "hints")
    // the whole label, and a code clip's own link untouched
    let tracked = "let u = \"https://e.com/a?utm_source=x\""
    let so =
      "https://stackoverflow.com/questions/1/"
      + Array(repeating: "word", count: 20).joined(separator: "-")
    var code = sourced(tracked, .init(url: so))
    code.kind = .code
    let codeId = try s.upsert(code, now: 3)
    model.trust.snapshotTarget = "com.apple.mail"
    model.reset()
    model.selection = model.clips.firstIndex { $0.id == codeId }!
    model.enter(forcePlain: true, shift: true)
    let cited = pb.string(forType: .string) ?? ""
    expect(cited.hasPrefix(tracked) && !cited.contains("…"), "code, long label: \(cited)")
    expect(pb.string(forType: .html)?.contains("<blockquote>") == true, "its quote is kept")
    model.reset()
    model.selection = model.clips.firstIndex { $0.text == "no source" }!
    expect(model.sourceHints.isEmpty && !model.openSource(), "no source: no hints, ⌘O is typed")
    model.enter(forcePlain: true, shift: true)
    expect(pb.string(forType: .string) == "no source", "no source: a plain ⌥↩")
  }
}

/// The capture path: the read started at ⌘C reaches the clip it belongs to, off the main thread, and
/// a hung app doesn't hold the copy back.
@MainActor
func checkSourceCapture() async throws {
  let pb = NSPasteboard(name: .init("kopumi-check-source-\(UUID())"))
  defer { pb.releaseGlobally() }
  let paused = Prefs.pausedUntil
  defer { Prefs.pausedUntil = paused }
  Prefs.pausedUntil = nil
  try await withTempStores { store, capturer in
    let w = Watcher(store: store, capturer: capturer)
    w.pasteboard = pb
    w.lastCount = pb.changeCount
    nonisolated(unsafe) var window: SourceContext? = SourceContext(url: prURL, title: "PR")
    var starts = 0
    let hang = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var hangs = false
    w.startSource = { app, at in
      starts += 1
      return SourceRead(app: app, at: at) {
        precondition(!Thread.isMainThread, "never read on the main thread")
        if hangs { hang.wait() }
        return window
      }
    }
    @MainActor func copy(
      _ text: String, app: String? = "com.apple.Safari", age: TimeInterval = 0, page: String? = nil
    ) async throws -> [String: String]? {
      if let app {
        w.stashSource(app: app, at: ProcessInfo.processInfo.systemUptime - age)
      }
      pb.clearContents()
      pb.setString(text, forType: .string)
      if let page { pb.setString(page, forType: .init("org.chromium.source-url")) }
      // the snapshot names the app (no real app switch in a check)
      let read = Watcher.read
      w.read = { pb, _ in read(pb, "com.apple.Safari") }
      w.tick()
      await w.settled()
      return try store.recent(limit: 9).first { $0.text == text }?.meta
    }
    expect(try await copy("one")?["srcLabel"] == prLabel, "⌘C: the window's page")
    expect(try await copy("two", age: 2)?["src"] == nil, "a stale read isn't used")
    expect(try await copy("three", app: "com.apple.Notes")?["src"] == nil, "nor another app's")
    let n = starts
    expect(try await copy("four", app: nil)?["src"] == nil && starts == n, "menu copy: no read")
    let menu = try await copy("five", app: nil, page: prURL + "?utm_source=x")
    expect(menu?["src"] == prURL && menu?["srcTitle"] == nil && starts == n + 1, "its page counts")
    window = SourceContext(isPrivate: true)
    expect(try await copy("six", page: prURL)?["src"] == nil, "private window")
    window = SourceContext(url: prURL, title: "PR")
    hangs = true
    let held = try await copy("seven", page: prURL)
    expect(held != nil && held?["src"] == nil, "a hung app: stored while its read still hangs")
    hangs = false
    hang.signal()
    // paused or ignored: the window isn't even read
    let before = starts
    w.stashSource(app: "com.apple.Passwords", at: 0)
    expect(starts == before && w.pendingSource == nil, "ignored app")
    Prefs.pausedUntil = Date() + 60
    w.stashSource(app: "com.apple.Safari", at: 0)
    expect(starts == before && w.pendingSource == nil, "paused")
    Prefs.pausedUntil = nil
  }
}

/// `--snapshot`: a clip with a page as its source, the hints with ⌥ held, and the `from:` filter.
@MainActor
func snapshotSource(to dir: String) throws {
  try withTempStore { s in
    let text =
      "Fix a crash when a macro expands inside a result builder with an opaque return type."
    var c = sourced(text, SourceContext(url: prURL, title: "PR"))
    c.sourceApp = "com.apple.Safari"
    _ = try s.upsert(textClip("Groceries: oat milk, lemons"), now: nowMs() - 120_000)
    try s.upsert(c, now: nowMs() - 60_000)
    let model = PanelModel(store: s, embedder: Embedder())
    model.trust.snapshotTarget = "com.apple.mail"
    model.reset()
    _ = (model.appName("com.apple.Safari"), model.appName("com.apple.mail"))
    let end = Date() + 3
    while model.appsLoading, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
    try render(panel(model), "\(dir)/panel-source-light.png", .aqua)
    model.trust.heldModifier = .option
    try render(panel(model), "\(dir)/panel-source-held-opt-dark.png", .darkAqua)
    model.trust.heldModifier = nil
    model.query = "from:github"
    try render(panel(model), "\(dir)/panel-source-from-light.png", .aqua)
  }
}
