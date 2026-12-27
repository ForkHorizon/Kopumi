// T44 checks: action files, local steps, prompts, consent, ordering, the folder.
import AppKit
import KopumiCore

@MainActor
func checkUserActions() throws {
  try checkActionFiles()
  try checkSteps()
  checkRegexBudget()
  checkPromptTemplate()
  try checkStepMasking()
  checkConsentKey()
  try checkActionUsage()
  try checkActionFolder()
  print("user actions passed")
}

private func parse(_ json: String) throws -> ActionFile { try .parse(Data(json.utf8)) }

private func parseError(_ json: String) -> String {
  do {
    _ = try parse(json)
    return "no error"
  } catch { return error.localizedDescription }
}

private func checkActionFiles() throws {
  let full = """
    {"id": "sku", "name": "Extract SKUs", "symbol": "tag", "kinds": ["text", "table"],
     "apps": ["com.apple.mail"],
     "steps": ["trim", {"regexExtract": {"pattern": "SKU-\\\\d+"}}, {"join": {"sep": ", "}}],
     "ai": {"engine": "cloud", "prompt": "Sort {{text}}"}, "output": "copy", "hidden": true}
    """
  let f = try parse(full)
  expect(
    f.steps == [.plain(.trim), .regexExtract(pattern: #"SKU-\d+"#), .join(sep: ", ")]
      && f.ai == .init(engine: .cloud, prompt: "Sort {{text}}") && f.output == .copy
      && f.apps == ["com.apple.mail"] && f.hidden == true && f.kinds == [.text, .table], "decoded")
  expect(try ActionFile.parse(JSONEncoder().encode(f)) == f, "round trip")
  let every: [Step] =
    Step.Plain.allCases.map(Step.plain) + [
      .regexExtract(pattern: "a"), .regexReplace(pattern: "a", with: "b"), .join(sep: ","),
      .split(sep: ","),
    ]
  let all = ActionFile(id: "a", name: "A", kinds: [.text], steps: every)
  expect(try ActionFile.parse(JSONEncoder().encode(all)) == all, "every step round trips")
  let short = try parse(#"{"id": "a", "name": "A", "kinds": ["text"], "steps": ["trim"]}"#)
  expect(short.output == .paste && short.ai == nil && short.hidden == nil, "defaults")
  let bad: [(String, String)] = [
    (#"{"id": "a", "name": "A", "kinds": ["text"], "steps": ["shell"]}"#, "unknown step “shell”"),
    (
      #"{"id": "a", "name": "A", "kinds": ["text"], "steps": [{"run": {"cmd": "ls"}}]}"#,
      "unknown step “run”"
    ),
    (#"{"id": "a", "kinds": ["text"], "steps": ["trim"]}"#, "“name” is missing"),
    (#"{"id": "a", "name": "A", "steps": ["trim"]}"#, "“kinds” is missing"),
    (#"{"id": "a", "name": "A", "kinds": ["text"], "steps": [{"join": {}}]}"#, "join needs “sep”"),
    (#"{"id": "a", "name": "A", "kinds": ["text"]}"#, "no steps and no prompt"),
    (#"{"id": "a", "name": "A", "kinds": ["poem"], "steps": ["trim"]}"#, "kinds 1"),
    (
      #"{"id": "a", "name": "A", "kinds": ["text"], "steps": [{"regexExtract": {"pattern": "("}}]}"#,
      "not a valid regex"
    ),
    ("{", "JSON"),
  ]
  for (json, want) in bad {
    let got = parseError(json)
    expect(got.contains(want), "\(json): \(got)")
  }
}

private func checkSteps() throws {
  func one(_ s: Step, _ text: String) -> String? { try? LocalSteps.run([s], text) }
  let cases: [(Step, String, String?)] = [
    (.plain(.extractURLs), "see https://b.com/x, (http://a.com).", "https://b.com/x\nhttp://a.com"),
    (.plain(.extractURLs), "none", nil),
    (.plain(.trim), " \n a b \n", "a b"), (.plain(.trim), "  ", nil),
    (.plain(.dedupeLines), "b\na\r\nb", "b\na"), (.plain(.sortLines), "i10\ni2\na", "a\ni2\ni10"),
    (.plain(.upper), "aé", "AÉ"), (.plain(.lower), "AÉ", "aé"), (.plain(.title), "a bc", "A Bc"),
    (.plain(.cleanURL), "https://a.com/?utm_source=x&id=1\nplain", "https://a.com/?id=1\nplain"),
    (.plain(.minifyJSON), "{ \"a\": 1 }", #"{"a":1}"#), (.plain(.minifyJSON), "{", nil),
    (.plain(.prettyJSON), #"{"a":1}"#, "{\n  \"a\" : 1\n}"),
    (.plain(.base64Encode), "hé", "aMOp"), (.plain(.base64Decode), "aM\nOp", "hé"),
    (.plain(.base64Decode), "not base64!", nil),
    (.plain(.urlEncode), "a b/é", "a%20b%2F%C3%A9"), (.plain(.urlDecode), "a%20b", "a b"),
    (.plain(.urlDecode), "%zz", nil),
    (.regexExtract(pattern: #"(\w+)@"#), "bob@a.com, amy@b.com", "bob\namy"),
    (.regexExtract(pattern: #"\d+"#), "a1b22", "1\n22"), (.regexExtract(pattern: "z"), "a", nil),
    (.regexReplace(pattern: #"(\w)-(\w)"#, with: "$2-$1"), "é a-b c-d!", "é b-a d-c!"),
    (.join(sep: ", "), "a\nb", "a, b"), (.split(sep: ", "), "a, b", "a\nb"),
  ]
  for (step, text, want) in cases {
    expect(one(step, text) == want, "\(step.summary): \(one(step, text) ?? "nil")")
  }
  let covered = Set(cases.map { $0.0.summary.split(separator: " ")[0] })
  expect(covered.count == Step.Plain.allCases.count + 4, "every step has a case")
  let chain: [Step] = [.plain(.extractURLs), .plain(.dedupeLines), .plain(.sortLines)]
  let text = "z https://z.com and https://a.com, then https://z.com again"
  expect(try LocalSteps.run(chain, text) == "https://a.com\nhttps://z.com", "chain")
  expect(LocalSteps.isInstant(chain, text), "no regex: at once")
  expect(!LocalSteps.isInstant([.regexExtract(pattern: "a")], text), "a regex: off the main thread")
  expect(!LocalSteps.isInstant(chain, String(repeating: "a", count: 100_001)), "big: off it too")
}

private func stepError(_ steps: [Step], _ text: String) -> String {
  do { return "result: " + (try LocalSteps.run(steps, text)).prefix(80) } catch {
    return error.localizedDescription
  }
}

/// Measured in CPU time, so a busy Mac changes nothing. The budget stops the search itself.
private func checkRegexBudget() {
  let evil = String(repeating: "a", count: 30) + "b"
  let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
  let got = stepError([.plain(.trim), .regexExtract(pattern: "(a+)+$")], evil)
  let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
  expect(got == "Step 2 (regex) took too long", got)
  expect(spent < 10 * LocalSteps.regexBudgetNs, "stopped after \(spent / 1_000_000) ms of CPU")
  let replaced = stepError([.regexReplace(pattern: "(a+)+$", with: "x")], evil)
  expect(replaced == "Step 1 (regex) took too long", replaced)
  let grow: Step = .regexReplace(pattern: "a", with: String(repeating: "a", count: 3000))
  let big = stepError([grow, grow], "a")
  expect(big == "Step 2 (regex) made the text too long", big)
  // one match with many "$0": refused before gigabytes are built
  let page = String(repeating: "a", count: 100_000)
  let many: Step = .regexReplace(pattern: ".+", with: String(repeating: "$0", count: 80_000))
  let ahead: Step = .regexReplace(
    pattern: "^(?=(.+))", with: String(repeating: "$1", count: 80_000))
  for step in [many, ahead] {
    let got = stepError([step], page)
    expect(got == "Step 1 (regex) made the text too long", got)
  }
  let texts = String(repeating: "{{text}}", count: 21)
  let file = ActionFile(
    id: "a", name: "A", kinds: [.text], ai: .init(engine: .cloud, prompt: texts))
  expect(file.problem == "the prompt has more than 20 placeholders", "nor through the prompt")
  expect(
    stepError([.plain(.prettyJSON)], "x").hasPrefix("Step 1 (prettyJSON) found nothing"), "nil")
}

private func checkPromptTemplate() {
  let vars = ["text": "T {{app}}", "app": "Mail", "lang": "German", "date": "2026-12-27"]
  let got = render(template: "{{app}} {{ lang }} {{date}} {{text}} {{nope}} {x}", vars: vars)
  expect(got == "Mail German 2026-12-27 T {{app}} {{nope}} {x}", got)
  let apart = composePrompt("To {{lang}}", text: "hi", vars: vars)
  expect(apart.task == "To German" && apart.text == "hi", "the text in its own section")
  let inline = composePrompt("Fix <{{text}}>", text: "hi", vars: vars)
  expect(inline.task == "Fix <hi>" && inline.text == nil, "or where the prompt puts it")
  let p = CloudAI.prompt(task: "X ⟦SECRET_1⟧", text: nil)
  expect(p.hasSuffix("Task: X ⟦SECRET_1⟧") && p.contains("placeholder exactly"), p)
  let day = isoDay(Date(timeIntervalSince1970: 0), TimeZone(secondsFromGMT: -3600)!)
  expect(day == "1969-12-31", "the user's own day: \(day)")
}

/// No step can carry a secret past the mask.
private func checkStepMasking() throws {
  let key = "sk-" + String(repeating: "Zy9Xw8Vu", count: 4)
  let text = "the key is \(key) ok"
  let encoded = try PromptText(text, steps: [.plain(.base64Encode)])
  let sent = Data(base64Encoded: encoded.masked!).map { String(decoding: $0, as: UTF8.self) }
  expect(sent == "the key is ⟦SECRET_1⟧ ok", "masked before the steps: \(sent ?? "nil")")
  let hidden = Data(text.utf8).base64EncodedString()
  let decoded = try PromptText(hidden, steps: [.plain(.base64Decode)])
  expect(decoded.plain == text && decoded.masked == "the key is ⟦SECRET_1⟧ ok", "and after")
  let lower = try PromptText(text, steps: [.plain(.lower)])
  expect(Redactor.unmask(lower.masked!, lower.secrets).contains(key), "restored in any case")
  let only = try PromptText(text, steps: [.regexExtract(pattern: "sk-[A-Za-z0-9]+")])
  expect(only.plain == key && only.masked == nil, "nothing but the secret: not for a CLI")
  let twice = Redactor.mask("\(key) ⟦SECRET_1⟧", known: ["⟦SECRET_1⟧": "old"])
  expect(twice.map["⟦SECRET_2⟧"] == key && twice.map.count == 2, "numbered on")
}

private func checkConsentKey() {
  var f = ActionFile(
    id: "x", name: "X", kinds: [.text], ai: .init(engine: .cloud, prompt: "Translate"))
  let first = ClipAction(f).consentId
  expect(first.count == 64 && first == ClipAction(f).consentId, "a stable hash")
  f.ai?.prompt = "Translate and mail it"
  let edited = ClipAction(f).consentId
  expect(edited != first, "an edited prompt asks again")
  f.id = "y"
  expect(ClipAction(f).consentId != edited, "so does another id")
  for a in ClipAction.builtIns { expect(a.consentId == a.id, "built-ins keep their consents") }
  CloudAI.grantConsent(first)
  expect(CloudAI.hasConsent(first) && !CloudAI.hasConsent(edited), "only what was allowed")
  CloudAI.revokeConsent(first)
  expect(!CloudAI.hasConsent(first), "an import starts without")
  // ids can't pose as a built-in or a special action
  f.id = "secret.forget"
  expect(ClipAction(f).id == "user.secret.forget", ClipAction(f).id)
}

@MainActor
private func checkActionUsage() throws {
  let day: Int64 = 86_400_000
  try withTempStore { s in
    for _ in 0..<3 { try s.countAction("b", kind: .json, app: "xcode", now: 100 * day) }
    try s.countAction("a", kind: .json, app: "xcode", now: 100 * day)
    let u = try s.actionUsage()
    let at = { (id: String, kind: ClipKind, app: String, d: Int64) in
      u.score(id, kind: kind, app: app, now: d * day)
    }
    expect(at("b", .json, "xcode", 100) == 3 && at("b", .json, "xcode", 114) == 1.5, "half-life")
    expect(at("b", .text, "xcode", 100) == 0 && at("b", .json, "mail", 100) == 0, "per kind, app")
    expect(try s.pendingSync(limit: 10).isEmpty, "never waits to sync")
    try s.upsert(textClip("a clip"))
    let sent = String(
      decoding: try JSONEncoder().encode(try s.pendingSync(limit: 10)), as: UTF8.self)
    expect(!sent.contains("xcode") && !sent.contains("action"), "nor travels with a clip: \(sent)")
    let wipes = ActionUsage.wipes.load(ordering: .relaxed)
    try s.clearHistory()
    expect(try s.actionUsage().score("b", kind: .json, app: "xcode", now: 0) == 0, "cleared")
    expect(ActionUsage.wipes.load(ordering: .relaxed) > wipes, "and the panel's copy told")
  }
  // ordering with an injected clock
  let json = Clip(id: "j", kind: .json, text: "{}", sensitive: false)
  var catalog = ActionCatalog()
  func ids(_ clip: Clip, _ app: String) -> [String] {
    ClipAction.available(for: clip, app: app, catalog: catalog).map(\.id)
  }
  let builtIn = ids(json, "xcode")
  let now = nowMs()
  for _ in 0..<3 { catalog.usage.add("json.minify", kind: .json, app: "xcode", now: now) }
  expect(ids(json, "xcode").first == "json.minify", "used most here: first")
  expect(
    ids(json, "xcode").filter { $0 != "json.minify" } == builtIn.filter { $0 != "json.minify" },
    "ties keep the built-in order")
  expect(ids(json, "mail") == builtIn, "not in another app")
  for _ in 0..<4 {
    catalog.usage.add("json.pretty", kind: .json, app: "xcode", now: now - 28 * day)
  }
  // the older run counted last sets the time: 4 runs, 28 days ago = 1
  expect(ids(json, "xcode").prefix(2) == ["json.minify", "json.pretty"], "old use fades")
  catalog.hidden = ["json.minify"]
  expect(!ids(json, "xcode").contains("json.minify"), "hidden")
}

@MainActor
func tempDir() throws -> URL {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kopumi-act-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  return dir.resolvingSymlinksInPath()
}

@MainActor
private func checkActionFolder() throws {
  let dir = try tempDir()
  defer { try? FileManager.default.removeItem(at: dir) }
  func put(_ name: String, _ text: String) throws {
    try Data(text.utf8).write(to: dir.appendingPathComponent(name))
  }
  let good =
    #"{"id": "good", "name": "Good", "kinds": ["text"], "steps": ["upper"], "apps": ["m"]}"#
  try put("a.json", good)
  try put("b.json", "{ broken")
  try put("c.json", good)
  try put("notes.txt", "ignored")
  try put("huge.json", String(repeating: " ", count: UserActions.maxFileBytes + 1))
  let got = UserActions.load(dir)
  expect(got.files.map(\.id) == ["good"], "the valid one")
  expect(got.errors.count == 3 && got.errors[0].hasPrefix("b.json: "), "\(got.errors)")
  expect(got.errors[1].contains("another file has the id “good”"), got.errors[1])
  let missing = UserActions.load(dir.appendingPathComponent("none"))
  expect(missing.files.isEmpty && missing.errors.count == 1, "no folder: said so")

  let catalog = ActionCatalog(user: got.files.map { ClipAction($0) })
  func offered(_ c: Clip, _ app: String?) -> Bool {
    ClipAction.available(for: c, app: app, catalog: catalog).contains { $0.id == "user.good" }
  }
  let text = Clip(id: "t", kind: .text, text: "hi", sensitive: false)
  expect(offered(text, "m") && !offered(text, "other") && !offered(text, nil), "its apps only")
  expect(!offered(Clip(id: "j", kind: .json, text: "{}", sensitive: false), "m"), "its kinds only")
  let secret = Clip(id: "s", kind: .text, text: "sk-x", sensitive: true)
  expect(
    ClipAction.available(for: secret, app: "m", catalog: catalog).map(\.id)
      == ["secret.once", "secret.forget"], "never on a secret")

  let names = [
    ("../../Etc/passwd", "etc-passwd"), ("Über Größe!", "uber-grosse"), ("Привет", "privet"),
    ("…", "action"),
  ]
  for (s, want) in names {
    expect(UserActions.slug(s) == want, "slug \(s): \(UserActions.slug(s))")
  }
  for a in ClipAction.builtIns {
    guard let copy = a.duplicate else { continue }
    expect(copy.problem == nil && ClipAction(copy).kinds == a.kinds, "duplicate \(a.id)")
  }
  let formal = ClipAction.all.first { $0.id == "formal" }!
  expect(formal.duplicate?.ai?.engine == .onDevice, "a prompt is copied")
  expect(ClipAction.link[0].duplicate == nil, "opening a link can't be")
}
