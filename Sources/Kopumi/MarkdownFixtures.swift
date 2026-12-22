// T32 fixtures: clipboard HTML as these apps write it (trimmed), and the Markdown it must become.
// They define "done" for the converter (MarkdownChecks.swift); not a CommonMark suite.

struct MarkdownFixture {
  let name: String
  let html: String
  let markdown: String
}

let markdownFixtures: [MarkdownFixture] = [
  .init(
    name: "Google Docs",
    html: """
      <meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-4c1a2b3c-7fff-1234-abcd-0123456789ab">\
      <p dir="ltr" style="line-height:1.38;margin-top:0pt;margin-bottom:0pt;"><span style="font-size:11pt;\
      font-family:Arial,sans-serif;color:#000000;background-color:transparent;font-weight:400;font-style:normal;\
      font-variant:normal;text-decoration:none;vertical-align:baseline;white-space:pre;white-space:pre-wrap;">\
      Ship the </span><span style="font-size:11pt;font-family:Arial,sans-serif;color:#000000;font-weight:700;\
      font-style:normal;">release</span><span style="font-size:11pt;font-family:Arial,sans-serif;font-weight:400;">\
       notes, see </span><a href="https://example.com/notes?utm_source=docs" style="text-decoration:none;">\
      <span style="font-size:11pt;font-family:Arial,sans-serif;color:#1155cc;font-weight:400;\
      text-decoration:underline;">the plan</span></a><span style="font-size:11pt;font-weight:400;">.</span></p>\
      </b><br class="Apple-interchange-newline">
      """,
    markdown: "Ship the **release** notes, see [the plan](https://example.com/notes)."),
  .init(
    name: "Notion",
    html: """
      <meta charset="utf-8"><h2>Launch checklist</h2><ul><li>Write <strong>tests</strong></li>\
      <li>Update the <a href="https://github.com/acme/app">repo</a><ul><li>tag v2</li></ul></li></ul>\
      <ol start="3"><li>Deploy</li><li>Announce</li></ol>\
      <pre><code class="language-JavaScript">const a = 1;
      console.log(a * 2);</code></pre><blockquote>Ship it</blockquote>
      """,
    markdown: """
      ## Launch checklist

      - Write **tests**
      - Update the [repo](https://github.com/acme/app)
        - tag v2

      3. Deploy
      4. Announce

      ```javascript
      const a = 1;
      console.log(a * 2);
      ```

      > Ship it
      """),
  .init(
    name: "GitHub README (Safari)",
    html: """
      <meta charset="UTF-8"><div class="markdown-heading" dir="auto"><h2 tabindex="-1" class="heading-element" \
      dir="auto">Install</h2><a id="user-content-install" class="anchor" aria-label="Permalink: Install" \
      href="#install"><svg class="octicon octicon-link" viewBox="0 0 16 16"><path d="M7.775"></path></svg></a></div>\
      <p dir="auto">Run <code>swift build</code> or see the <a href="https://www.swift.org/install/">Swift docs</a>.</p>\
      <div class="highlight highlight-source-shell notranslate position-relative overflow-auto" dir="auto">\
      <pre><span class="pl-c1">cd</span> app
      swift run <span class="pl-k">--</span>check</pre></div>\
      <ul dir="auto"><li>macOS 26</li><li>Apple Silicon</li></ul>
      """,
    markdown: """
      ## Install

      Run `swift build` or see the [Swift docs](https://www.swift.org/install/).

      ```shell
      cd app
      swift run --check
      ```

      - macOS 26
      - Apple Silicon
      """),
  .init(
    name: "Safari article",
    html: """
      <meta charset="UTF-8"><style>p{margin:0}</style><h1 style="font-size:32px;">Why <em>small</em> tools win</h1>\
      <p style="color:rgb(0,0,0);">Most snake_case [notes] say <i>less</i>.<br>New line here.</p>\
      <figure><img src="https://cdn.example.com/a.png" alt="A chart"><figcaption>Fig. 1</figcaption></figure>\
      <script>alert(1)</script><p>Read <a href="https://example.com/more">https://example.com/more</a></p><hr>\
      <table><thead><tr><th>Tool</th><th>Size</th></tr></thead><tbody><tr><td>cat</td><td>1 | 2</td></tr></tbody></table>
      """,
    markdown: """
      # Why *small* tools win

      Most snake\\_case \\[notes\\] say *less*.
      New line here.

      ![A chart](https://cdn.example.com/a.png)

      Fig. 1

      Read https://example.com/more

      ---

      | Tool | Size |
      | --- | --- |
      | cat | 1 \\| 2 |
      """),
  .init(
    name: "Word",
    html: """
      <html xmlns:o="urn:schemas-microsoft-com:office:office" xmlns:w="urn:schemas-microsoft-com:office:word">\
      <head><meta charset="utf-8"><style><!-- p.MsoNormal {mso-style-parent:""; margin:0in;} --></style></head>\
      <body lang=EN-US><div class=WordSection1><p class=MsoNormal><b><span style='mso-bidi-font-weight:normal'>\
      Agenda</span></b><o:p></o:p></p><p class=MsoListParagraphCxSpFirst style='text-indent:-.25in;mso-list:l0 level1 lfo1'>\
      <span style='font-family:Symbol;mso-list:Ignore'>·<span style='font:7.0pt "Times New Roman"'>&nbsp;&nbsp; </span>\
      </span>Budget<o:p></o:p></p><p class=MsoListParagraphCxSpLast style='text-indent:-.25in;mso-list:l0 level1 lfo1'>\
      <span style='font-family:Symbol;mso-list:Ignore'>·<span style='font:7.0pt "Times New Roman"'>&nbsp;&nbsp; </span>\
      </span><i>Hiring</i><o:p></o:p></p></div></body></html>
      """,
    markdown: """
      **Agenda**

      - Budget

      - *Hiring*
      """),
  .init(
    name: "Slack",
    html: """
      <meta charset='utf-8'><div class="p-rich_text_section">Deploy is <b data-stringify-type="bold">done</b>, \
      logs at <a target="_blank" class="c-link" data-stringify-link="https://logs.example.com/run/42" \
      href="https://logs.example.com/run/42" rel="noopener noreferrer">run 42</a><span class="c-mrkdwn__br" \
      data-stringify-type="paragraph-break"></span>Run <code data-stringify-type="code" class="c-mrkdwn__code">make test</code> \
      first</div><pre class="c-mrkdwn__pre" data-stringify-type="pre">npm ci<br>npm test</pre>\
      <ul data-stringify-type="unordered-list" class="p-rich_text_list p-rich_text_list__bullet">\
      <li data-stringify-indent="0" data-stringify-border="0">one</li><li data-stringify-indent="0">two</li></ul>
      """,
    markdown: """
      Deploy is **done**, logs at [run 42](https://logs.example.com/run/42)
      Run `make test` first

      ```
      npm ci
      npm test
      ```

      - one
      - two
      """),
]
