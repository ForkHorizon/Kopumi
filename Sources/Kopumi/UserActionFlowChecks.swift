// T44 checks: the panel flow (chains, Ask, save, output, chords) and snapshots. No real model and
// no real CLI.
import AppKit
import KopumiCore

// MARK: - The panel

/// `body` with the Actions folder in a temporary place.
@MainActor
private func withActions(_ body: (URL) async throws -> Void) async throws {
  let dir = try tempDir()
  let link = dir.appendingPathExtension("link")  // as with a dotfiles repo
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
  UserActions.shared.start(link)
  defer {
    UserActions.shared.stop()
    try? FileManager.default.removeItem(at: link)
    try? FileManager.default.removeItem(at: dir)
  }
  try await body(dir)
}

@MainActor
private func wait(_ what: String, _ done: () -> Bool) async throws {
  for _ in 0..<1200 where !done() { try await Task.sleep(for: .milliseconds(25)) }
  expect(done(), "timed out: " + what)
}

@MainActor
func checkUserActionsFlow() async throws {
  let (command, pasteboard) = (CloudAI.command, Paster.pasteboard)
  let pb = NSPasteboard(name: .init("kopumi-check-actions-\(UUID())"))
  Paster.pasteboard = pb
  defer {
    CloudAI.command = command
    Paster.pasteboard = pasteboard
    pb.releaseGlobally()
    (Paster.recentWrites, Paster.lastWrite) = (EchoRing(), -1)
  }
  CloudAI.command = ""
  try await withActions { dir in
    try await withTempStores { store, capturer in
      let panel = PanelController(store: store, embedder: Embedder())
      let model = panel.model
      model.postPaste = false
      try await checkFolderWatch(dir)
      try await checkChainRuns(store, model)
      try await checkAsk(store, panel)
      try await checkOutputs(store, capturer, model)
      try await checkCloudChain(store, model)
      try checkChords(store, panel)
      try checkImport(dir)
      try await checkAskAgain(store, panel)
      try checkUsageSwitch(store, model)
    }
  }
  print("user actions flow passed")
}

/// A new file, an edit in place (no rename) and a broken file are all picked up while running.
@MainActor
private func checkFolderWatch(_ dir: URL) async throws {
  let shared = UserActions.shared
  let url = dir.appendingPathComponent("w.json")
  func text(_ name: String) -> Data {
    Data(#"{"id": "w", "name": "\#(name)", "kinds": ["text"], "steps": ["trim"]}"#.utf8)
  }
  try await Task.sleep(for: .milliseconds(500))  // the stream is up
  try text("One").write(to: url)
  try await wait("a dropped file") { shared.files.map(\.name) == ["One"] }
  let h = try FileHandle(forWritingTo: url)
  try h.truncate(atOffset: 0)
  try h.write(contentsOf: text("Two"))
  try h.close()
  try await wait("an edit in place") { shared.files.map(\.name) == ["Two"] }
  try Data("{".utf8).write(to: url)
  try await wait("a broken file") { shared.files.isEmpty && shared.errors.count == 1 }
  try FileManager.default.removeItem(at: url)
  try await wait("a removed file") { shared.errors.isEmpty }
}

@MainActor
private func open(_ model: PanelModel, _ text: String) {
  model.reset()
  model.selection = model.clips.firstIndex { $0.text == text }!
  model.enterActions()
}

@MainActor
private func runNamed(_ model: PanelModel, _ id: String) {
  model.runAction(model.actions.firstIndex { $0.id == "user." + id }!)
}

@MainActor
private func checkChainRuns(_ store: Store, _ model: PanelModel) async throws {
  let add = UserActions.shared.add
  _ = try add(
    ActionFile(
      id: "links", name: "Links", kinds: [.text],
      steps: [.plain(.extractURLs), .plain(.dedupeLines), .plain(.sortLines)]))
  _ = try add(
    ActionFile(id: "evil", name: "Evil", kinds: [.text], steps: [.regexExtract(pattern: "(a+)+$")]))
  let links = "https://z.com then https://a.com and https://z.com"
  let evil = String(repeating: "a", count: 30) + "b"
  try store.upsert(textClip(links))
  try store.upsert(textClip(evil))
  open(model, links)
  runNamed(model, "links")
  expect(model.result == "https://a.com\nhttps://z.com" && model.running == nil, "at once, no AI")
  open(model, evil)
  runNamed(model, "evil")
  expect(model.running == "Evil", "a regex runs off the main thread")
  try await wait("the regex stops") { model.running == nil }
  expect(model.error == "Step 1 (regex) took too long", model.error ?? "nil")
  open(model, evil)
  runNamed(model, "evil")
  _ = model.back()  // Esc
  try await Task.sleep(for: .milliseconds(400))
  expect(model.error == nil && model.result == nil, "a cancelled chain says nothing")
}

@MainActor
private func checkAsk(_ store: Store, _ panel: PanelController) async throws {
  let model = panel.model
  let text = "Good morning, everyone"
  try store.upsert(textClip(text))
  let seen = Seen()
  model.onDeviceSeam = { prompt in
    await seen.add(prompt)
    return "Guten Morgen"
  }
  defer { model.onDeviceSeam = nil }
  open(model, text)
  expect(model.actionSelection == 0 && model.field == .ask, "⇥↩ still runs the first action")
  model.move(-1)
  expect(model.actionSelection == PanelModel.askRow, "↑ reaches the Ask row")
  model.move(-1)
  expect(model.actionSelection == PanelModel.askRow, "and stops there")
  for n in 1...2 {
    open(model, text)
    model.setAsk("Translate to German")
    // typing digits and ⌫ edits the prompt; nothing runs and nothing is deleted
    expect(!panel.handleKey(19, [], "2") && !panel.handleKey(51, .command, ""), "keys are typed")
    expect(model.clips.contains { $0.text == text }, "the clip stays")
    model.enter(forcePlain: false)
    try await wait("the answer") { model.result != nil }
    expect(model.offersSave == (n == 2), "the save hint from the 2nd time on")
  }
  let prompts = await seen.all
  expect(
    prompts == Array(repeating: "Translate to German\n\nText:\n" + text, count: 2), "\(prompts)")
  expect(panel.handleKey(KeyLayout.sKey, .command, "s"), "⌘S opens the form")
  let form = model.skill.form
  expect(
    form?.name == "Translate to German" && form?.kinds == [.text] && form?.ai.engine == .onDevice,
    "filled in")
  expect(!panel.handleKey(51, .command, ""), "⌘⌫ edits the name")
  expect(!panel.handleKey(18, [], "1"), "digits too")
  try await wait("the keyboard is in the name") { panel.focusedText == "Translate to German" }
  let (folder, files) = (UserActions.shared.dir!, FileManager.default)
  try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
  model.enter(forcePlain: false)
  try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
  expect(model.skill.form?.error != nil && model.result != nil, "a failed save keeps both")
  model.enter(forcePlain: false)
  let saved = UserActions.shared.files.first { $0.id == "translate-to-german" }
  expect(
    saved?.ai == .init(engine: .onDevice, prompt: "Translate to German") && saved?.kinds == [.text]
      && model.skill.saved == "Translate to German" && model.result != nil, "saved")
  expect(model.actions.contains { $0.id == "user.translate-to-german" }, "and in the list")
  open(model, text)
  model.setAsk("x")
  model.enter(forcePlain: true)
  expect(model.error?.contains("Choose a CLI") == true, "⌥↩ without a CLI says so")
}

/// A second question over an answer, and what ⌘V, ⌫ and Esc do while one is written.
@MainActor
private func checkAskAgain(_ store: Store, _ panel: PanelController) async throws {
  let model = panel.model
  let text = "Good morning, everyone"
  model.onDeviceSeam = { "answer to " + $0.prefix(3) }
  defer { model.onDeviceSeam = nil }
  var pasted = Paster.pasteboard.changeCount
  open(model, text)
  model.setAsk("One")
  try await wait("the keyboard is in the Ask row") { panel.focusedText == "One" }
  model.enter(forcePlain: false)
  try await wait("the 1st answer") { model.result == "answer to One" }
  model.setAsk("Two")
  expect(model.result == nil, "typing drops the last answer")
  model.enter(forcePlain: false)
  try await wait("the 2nd answer") { model.result == "answer to Two" }
  CloudAI.command = "cat"
  _ = await CloudAI.check(CloudAI.command)
  expect(model.retryInCloud() && model.consent != nil, "asks")
  expect(
    model.back() && model.consent == nil && model.result == "answer to Two", "Esc: answer kept")
  CloudAI.command = ""
  _ = model.back()
  // ⌘V writes into the field; releasing ⌘ then pastes no clip and closes nothing
  try await wait("the keyboard is in the Ask row") { panel.focusedText == "Two" }
  Paster.pasteboard.clearContents()
  Paster.pasteboard.setString(" three", forType: .string)
  pasted = Paster.pasteboard.changeCount
  model.step(0)
  try await wait("⌘V types the clipboard") { model.skill.ask.contains(" three") }
  expect(!model.armed && model.focus == .actions, "and isn't a cycle")
  model.setAsk("")
  expect(!panel.handleKey(51, .command, "") && !panel.handleKey(51, [], ""), "⌘⌫ when empty")
  expect(model.clips.contains { $0.text == text }, "deletes no clip")
  expect(model.back() && model.focus == .clips, "Esc leaves the empty row")
  expect(Paster.pasteboard.changeCount == pasted, "nothing was pasted")
}

/// "Suggest clips you often paste" off, or a password field: no usage is recorded.
@MainActor
private func checkUsageSwitch(_ store: Store, _ model: PanelModel) throws {
  func runs() throws -> Int64 { try store.int("SELECT COALESCE(SUM(count), 0) FROM action_usage") }
  let text = "https://z.com then https://a.com and https://z.com"
  func once() {
    open(model, text)
    runNamed(model, "links")
  }
  let saved = UserDefaults.standard.object(forKey: Prefs.suggestionsKey)
  defer { UserDefaults.standard.set(saved, forKey: Prefs.suggestionsKey) }
  let before = try runs()
  UserDefaults.standard.set(false, forKey: Prefs.suggestionsKey)
  once()
  UserDefaults.standard.set(true, forKey: Prefs.suggestionsKey)
  model.secureField = true
  once()
  model.secureField = false
  expect(try runs() == before, "not recorded")
  once()
  expect(try runs() == before + 1, "recorded")
}

private actor Seen {
  private(set) var all: [String] = []
  func add(_ s: String) { all.append(s) }
}

/// copy: only on the pasteboard, never captured again; clip: only in the history.
@MainActor
private func checkOutputs(_ store: Store, _ capturer: Capturer, _ model: PanelModel) async throws {
  let pb = Paster.pasteboard
  let text = "make me loud"
  let id = try store.upsert(textClip(text))
  let watcher = Watcher(store: store, capturer: capturer)
  watcher.pasteboard = pb
  for output in [ActionFile.Output.copy, .clip, .paste] {
    let step: Step = .regexReplace(pattern: "$", with: " " + output.rawValue)
    try UserActions.shared.add(
      ActionFile(
        id: "out-\(output.rawValue)", name: output.rawValue, kinds: [.text], steps: [step],
        output: output))
    open(model, text)
    runNamed(model, "out-\(output.rawValue)")
    try await wait("the result") { model.result != nil }
    let (before, count) = (pb.changeCount, try store.search(SearchQuery(""), limit: 99).count)
    model.enter(forcePlain: false)
    let want = text + " " + output.rawValue
    expect((pb.changeCount != before) == (output != .clip), "\(output): pasteboard")
    if output != .clip { expect(pb.string(forType: .string) == want, "\(output): the result") }
    watcher.tick()
    await watcher.settled()
    let clips = try store.search(SearchQuery(""), limit: 99)
    expect(clips.count == count + 1, "\(output): one new clip")
    let new = clips.first { $0.text == want }
    var from: String?
    try store.run("SELECT derivedFrom FROM clips WHERE id=?", [new?.id]) {
      from = store.text($0, 0)
    }
    expect(from == id, "\(output): linked to its source")
  }
  // a step that leaves only a key makes a secret, not a clip that syncs
  let key = "sk-" + String(repeating: "Zy9Xw8Vu", count: 4)
  try store.upsert(textClip("the key is \(key) ok"))
  try UserActions.shared.add(
    ActionFile(
      id: "key", name: "Key", kinds: [.text], steps: [.regexExtract(pattern: "sk-[A-Za-z0-9]+")],
      output: .clip))
  open(model, "the key is \(key) ok")
  runNamed(model, "key")
  try await wait("the key") { model.result == key }
  model.enter(forcePlain: false)
  let pending = try store.pendingSync(limit: 99)
  expect(!pending.contains { $0.text == key }, "a lone key never syncs")
}

@MainActor
private func checkCloudChain(_ store: Store, _ model: PanelModel) async throws {
  let seen = NSTemporaryDirectory() + "kopumi-chain-\(UUID())"
  CloudAI.command = "tee \(seen)"
  let tee = await CloudAI.check(CloudAI.command)
  expect(tee, "tee is installed")
  let shared = UserActions.shared
  var file = try shared.add(
    ActionFile(
      id: "sum", name: "Sum", kinds: [.text], steps: [.plain(.upper)],
      ai: .init(engine: .cloud, prompt: "Sum up for {{app}}: {{text}}")))
  let text = "quarterly numbers"
  try store.upsert(textClip(text))
  open(model, text)
  let action = model.actions.first { $0.id == "user.sum" }!
  expect(action.badge(for: model.selected!) == "tee ↗", "the badge")
  defer {
    try? FileManager.default.removeItem(atPath: seen)
    CloudAI.revokeConsent(action.consentId)
  }
  runNamed(model, "sum")
  expect(model.consent != nil && model.running == nil, "asks first")
  model.confirmCloud()
  try await wait("the CLI") { model.result != nil }
  let sent = try String(contentsOfFile: seen, encoding: .utf8)
  expect(sent.hasSuffix("Task: Sum up for : QUARTERLY NUMBERS"), sent)
  open(model, text)
  runNamed(model, "sum")
  expect(model.consent == nil && model.running != nil, "remembered")
  _ = model.back()
  file.ai?.prompt = "Sum up and list every name: {{text}}"
  try JSONEncoder().encode(file).write(to: shared.dir!.appendingPathComponent("sum.json"))
  try await wait("the edit") { shared.files.contains { $0.id == "sum" && $0.ai == file.ai } }
  open(model, text)
  runNamed(model, "sum")
  expect(model.consent != nil, "an edited prompt asks again")
  _ = model.back()
  // declined over an older answer: that one is gone, so ↩ can't deliver it the wrong way
  runNamed(model, "out-copy")
  try await wait("the older answer") { model.result != nil }
  runNamed(model, "sum")
  expect(
    model.consent != nil && model.back() && model.result == nil, "no answer without its action")
  // Retry in the CLI: from an on-device answer, always asked
  model.onDeviceSeam = { _ in "short" }
  defer { model.onDeviceSeam = nil }
  open(model, text)
  model.setAsk("Shorten")
  model.enter(forcePlain: false)
  try await wait("the answer") { model.result != nil }
  expect(model.canRetry && model.retryInCloud(), "offered")
  expect(model.consent?.escalated != nil, "and asks every time")
  _ = model.back()
  CloudAI.command = ""
  open(model, text)
  expect(!model.actions.contains { $0.id == "user.sum" }, "no CLI: no cloud action")
}

@MainActor
private func checkChords(_ store: Store, _ panel: PanelController) throws {
  let model = panel.model
  let json = #"{"b":1}"#
  try store.upsert(NewClip(kind: .json, text: json, contentHash: "json"))
  model.trust.snapshotTarget = "com.apple.dt.Xcode"
  defer { model.trust.snapshotTarget = nil }
  let cmdShift: NSEvent.ModifierFlags = [.command, .shift]
  model.reset()
  model.selection = model.clips.firstIndex { $0.text == json }!
  expect(model.focus == .clips && model.actions[1].id == "json.minify", "the 2nd action")
  for _ in 0..<3 {
    expect(panel.handleKey(19, cmdShift, "@"), "⌘⇧2")
    expect(model.ran?.action.id == "json.minify" && model.result == json, "ran the 2nd action")
    expect(model.actions[1].id == "json.minify", "rows don't move while the panel is open")
  }
  func first(_ app: String, _ text: String) -> String? {
    model.trust.snapshotTarget = app
    model.reset()
    model.selection = model.clips.firstIndex { $0.text == text }!
    return model.actions.first?.id
  }
  expect(first("com.apple.dt.Xcode", json) == "json.minify", "used 3 times: first in Xcode")
  expect(first("com.apple.mail", json) == "json.pretty", "not in Mail")
  expect(first("com.apple.dt.Xcode", "quarterly numbers") == "fix", "nor for text")
  let again = PanelModel(store: store, embedder: Embedder())
  again.trust.snapshotTarget = "com.apple.dt.Xcode"
  again.reset()
  again.selection = again.clips.firstIndex { $0.text == json }!
  expect(again.actions.first?.id == "json.minify", "kept in the database")
  // ⌘2 still pastes the 2nd clip; on AZERTY ⇧ types the digit, so ⌘⇧2 does too
  for flags in [NSEvent.ModifierFlags.command, cmdShift] {
    model.reset()
    let want = model.clips[1].text
    expect(panel.handleKey(19, flags, "2"), "⌘2")
    expect(Paster.pasteboard.string(forType: .string) == want, "the 2nd clip")
  }
}

@MainActor
private func checkImport(_ dir: URL) throws {
  let shared = UserActions.shared
  let out = try tempDir()
  defer { try? FileManager.default.removeItem(at: out) }
  let file = ActionFile(
    id: "links", name: "Links 2", kinds: [.text], ai: .init(engine: .cloud, prompt: "P"),
    hidden: true)
  let (good, bad) = (out.appendingPathComponent("g.json"), out.appendingPathComponent("b.json"))
  try JSONEncoder().encode(file).write(to: good)
  try Data("[]".utf8).write(to: bad)
  var renamed = file
  renamed.id = "links-2"
  let consent = ClipAction(renamed).consentId
  CloudAI.grantConsent(consent)
  let before = try Data(contentsOf: dir.appendingPathComponent("links.json"))
  shared.review([good, bad])
  expect(shared.importing?.files == [file] && shared.importing?.errors.count == 1, "reviewed first")
  expect(!shared.files.contains { $0.name == "Links 2" }, "nothing copied yet")
  shared.confirmImport()
  expect(shared.files.contains { $0.id == "links-2" && $0.name == "Links 2" }, "a suffix")
  expect(try Data(contentsOf: dir.appendingPathComponent("links.json")) == before, "none replaced")
  expect(!CloudAI.hasConsent(consent), "without consent")
}

// MARK: - Snapshots

@MainActor
func snapshotUserActions(_ store: Store, _ model: PanelModel, _ dir: String) throws {
  let text = "Could you send me the numbers for the north region before Thursday?"
  try store.upsert(textClip(text))
  model.reset()
  model.selection = model.clips.firstIndex { $0.text == text } ?? 0
  model.enterActions()
  try render(panel(model), "\(dir)/panel-ask-empty-light.png", .aqua)
  model.setAsk("Rewrite as a Jira ticket")
  try render(panel(model), "\(dir)/panel-ask-light.png", .aqua)
  try render(panel(model), "\(dir)/panel-ask-dark.png", .darkAqua)
  let ai = ActionFile.AI(engine: .onDevice, prompt: "Rewrite as a Jira ticket")
  let ask = ClipAction(
    id: ClipAction.askId, title: ai.prompt, symbol: "sparkles", kinds: [.text],
    engine: .chain([], ai))
  model.skill.asked[ai.prompt] = 2
  model.actionClip = model.selected?.id
  model.ran = RanAction(action: ask, ai: ai, text: PromptText(text))
  model.finish("**Summary:** Send the north region's numbers\n**Due:** Thursday", else: "")
  try render(panel(model), "\(dir)/panel-ask-result-light.png", .aqua)
  _ = model.startSave()
  try render(panel(model), "\(dir)/panel-ask-save-light.png", .aqua)
  try render(panel(model), "\(dir)/panel-ask-save-dark.png", .darkAqua)
  model.reset()
  let files = [
    ActionFile(
      id: "sku", name: "Extract SKUs", kinds: [.text, .table],
      steps: [.regexExtract(pattern: #"SKU-\d+"#), .plain(.dedupeLines), .join(sep: ", ")]),
    ActionFile(
      id: "jira", name: "Jira ticket", kinds: [.text],
      ai: .init(engine: .cloud, prompt: "Rewrite as a Jira ticket in {{lang}}:\n{{text}}")),
  ]
  let sheet = ImportSheet(
    actions: .shared,
    review: ImportReview(files: files, errors: ["old.json: steps 1: unknown step “shell”"]))
  try render(sheet.background(.background), "\(dir)/settings-import-light.png", .aqua)
}
