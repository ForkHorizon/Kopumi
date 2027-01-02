// A4 self-checks: saved searches through the panel's own key handling, on a scratch store and scratch
// preferences. `week` itself is in SearchChecks.swift.
import AppKit
import KopumiCore
import SwiftUI

private let suite = "kopumi-check-saved"
private let links = SavedSearch(name: "Safari links", query: "type:url app:safari week")
private let cats = SavedSearch(name: "Cats", query: "cat")

/// Empty preferences of our own, never the app's, until the returned closure puts those back.
@MainActor
private func scratchPrefs() -> () -> Void {
  let scratch = UserDefaults(suiteName: suite)!
  scratch.removePersistentDomain(forName: suite)
  let was = Prefs.savedDefaults
  Prefs.savedDefaults = scratch
  return {
    Prefs.savedDefaults = was
    scratch.removePersistentDomain(forName: suite)
  }
}

@MainActor
func checkSavedSearches() throws {
  let restore = scratchPrefs()
  defer { restore() }
  try withSearches(checkSaveAndOpen)
  try withSearches(checkSavedLimits)
  try withSearches(checkSavedKeys)
  try withSearches(checkSavedElsewhere)
  try withSearches(checkSavedRow)
  checkSearchParts()
}

/// Links from Safari (today, and 8 days ago), one from Zebra and a Safari text about a cat.
@MainActor
private func withSearches(_ body: (Store, PanelController, PanelModel) throws -> Void) throws {
  Prefs.savedSearches = []
  AppNames.cache.withLock { $0["dev.kopumi.zebra"] = "Zebra Notes" }
  try withTempStore { s in
    let now = nowMs()
    func clip(_ text: String, _ kind: ClipKind, _ app: String, _ at: Int64) throws {
      var c = textClip(text)
      (c.kind, c.sourceApp) = (kind, app)
      _ = try s.upsert(c, now: at)
    }
    try clip("https://old.example.com", .url, "com.apple.Safari", now - 8 * 86_400_000)
    try clip("a cat", .text, "com.apple.Safari", now - 3)
    try clip("https://zebra.example.com", .url, "dev.kopumi.zebra", now - 2)
    try clip("https://new.example.com", .url, "com.apple.Safari", now - 1)
    let panel = PanelController(store: s, embedder: Embedder())
    panel.model.postPaste = false
    panel.model.reset()
    try body(s, panel, panel.model)
  }
}

extension PanelController {
  fileprivate func control(_ n: Int, _ flags: NSEvent.ModifierFlags = .control) -> Bool {
    handleKey(PanelModel.digitRow[n - 1], flags, "\(n)")
  }

  /// ⌘D, the name, ↩.
  fileprivate func save(_ name: String) {
    expect(handleKey(KeyLayout.dKey, .command, "d") && model.pin.naming != nil, "⌘D asks a name")
    model.fieldText = name
    expect(handleKey(36, [], "\r"), "↩")
  }
}

/// Criteria 3, 4 and 5.
@MainActor
private func checkSaveAndOpen(_ s: Store, _ panel: PanelController, _ m: PanelModel) throws {
  m.query = links.query
  let typed = m.clips.map(\.id)
  expect(typed.count == 1 && m.clips[0].text == "https://new.example.com", "typed: \(m.clips)")
  panel.save(links.name)
  expect(m.pin.naming == nil && m.query == links.query, "saved, and the search stays")
  // also from pills, and what was typed with them
  m.reset()
  m.togglePill("today")
  m.query = " cat "
  panel.save(cats.name)
  expect(
    Prefs.savedSearches == [links, SavedSearch(name: "Cats", query: "today cat")], "as one query")
  m.reset()
  expect(m.clips.count == 4 && panel.control(1), "a fresh opening, ⌃1")
  expect(m.clips.map(\.id) == typed, "the rows that typing it gives")
  expect(
    m.filter.pills.map(\.token) == ["type:url", "app:safari", "week"] && m.query.isEmpty,
    "its filters are pills")
  m.reset()
  expect(panel.control(2) && m.query == "cat", "its words are in the field")
  expect(m.filter.pills.map(\.token) == ["today"], "beside the pill")
  // a copy made since
  var c = textClip("https://later.example.com")
  (c.kind, c.sourceApp) = (.url, "com.apple.Safari")
  let later = try s.upsert(c, now: nowMs())
  m.reset()
  expect(panel.control(1) && m.clips.map(\.id) == [later] + typed, "a live list")
  // Clear History, then another run of the app: a new panel, and the preferences read anew
  try s.clearHistory()
  let again = PanelController(store: s, embedder: Embedder()).model
  again.reset()
  expect(again.clips.isEmpty && again.savedRow.map(\.name) == ["Safari links", "Cats"], "kept")
  let stored = UserDefaults(suiteName: suite)!.string(forKey: "savedSearches") ?? ""
  expect(SavedSearch.list(stored) == Prefs.savedSearches && stored.hasPrefix("["), stored)
  again.applySaved(0)
  expect(again.clips.isEmpty && !again.searched.isEmpty, "nothing matches: No matches")
}

/// Criterion 6, and names.
@MainActor
private func checkSavedLimits(_ s: Store, _ panel: PanelController, _ m: PanelModel) throws {
  m.query = "cat"
  for blank in ["", "  "] {
    panel.save(blank)
    expect(m.pin.naming != nil && Prefs.savedSearches.isEmpty, "no name: the field stays")
    _ = m.back()
  }
  for n in 1...9 { panel.save(" Search \(n) ") }
  let nine = Prefs.savedSearches
  expect(nine.map(\.name) == (1...9).map { "Search \($0)" } && m.pin.naming == nil, "nine")
  panel.save("Search 10")
  let note = m.pin.naming?.note ?? ""
  expect(note.hasPrefix("9 searches are saved already") && !note.contains("\n"), "refused: \(note)")
  expect(Prefs.savedSearches == nine && m.pin.naming?.name == "Search 10", "the name stays typed")
  m.fieldText = "Search 2"
  expect(m.pin.naming?.note == nil, "the note goes with the next key")
  expect(panel.handleKey(53, [], "") && m.pin.naming == nil && m.query == "cat", "esc")
  expect(Prefs.savedSearches == nine, "saves nothing")
  m.query = "zebra"
  panel.save("Search 2")
  var want = nine
  want[1].query = "zebra"
  expect(Prefs.savedSearches == want && m.filter.saved == want, "the same name replaces, in place")
  m.deleteSaved("Search 1")
  expect(m.filter.saved == Array(want.dropFirst()) && Prefs.savedSearches == m.filter.saved, "gone")
}

/// Criteria 7 and 8, with the search focused.
@MainActor
private func checkSavedKeys(_ s: Store, _ panel: PanelController, _ m: PanelModel) throws {
  for blank in ["", "  "] {
    m.query = blank
    _ = panel.handleKey(KeyLayout.dKey, .command, "d")
    expect(m.pin.naming == nil, "⌘D with nothing searched")
  }
  Prefs.savedSearches = [links, cats]
  m.reset()
  expect(panel.handleKey(18, .control, "&") && m.filter.pills.count == 3, "⌃1, on AZERTY too")
  expect(panel.control(1) && m.searched.isEmpty && m.clips.count == 4, "⌃1 again clears it")
  expect(panel.control(1) && panel.control(2), "⌃1, then ⌃2")
  expect(m.query == "cat" && m.filter.pills.isEmpty && m.clips.count == 1, "the other one")
  m.query = "cats"
  expect(panel.control(2) && m.query == "cat", "changed since: opened again, not cleared")
  expect(panel.control(3) && panel.control(9) && m.query == "cat", "none there: nothing")
  m.reset()
  for flags: NSEvent.ModifierFlags in [[], [.control, .shift], [.control, .option], .option] {
    _ = panel.control(1, flags)
    expect(m.searched.isEmpty, "only ⌃: \(flags.rawValue)")
  }
  expect(panel.handleKey(KeyLayout.pKey, .control, "p") && m.searched == "pinned", "⌃P")
  expect(panel.handleKey(KeyLayout.tKey, .control, "t") && m.searched == "pinned today", "⌃T")
  m.query = "today"
  m.filter.facets = try s.facets()
  expect(!m.ghost.isEmpty && m.saveHint.map(\.0) == ["⌘D"], "a filter to accept, and the hint")
  m.startSaveSearch()
  expect(m.ghost.isEmpty, "its line is the name field's now")
  _ = m.back()
  let d = KeyLayout.dKey
  KeyLayout.dKey = 4  // ⌘D by the layout's key, like the others
  expect(panel.handleKey(4, .command, "d") && m.pin.naming != nil && m.back(), "another layout")
  KeyLayout.dKey = d
  expect(!panel.handleKey(KeyLayout.sKey, .command, "s") && m.pin.naming == nil, "⌘S isn't ⌘D")
  m.reset()
  expect(m.saveHint.isEmpty, "no hint with nothing to save")
}

/// Criterion 7: another field has the keyboard.
@MainActor
private func checkSavedElsewhere(_ s: Store, _ panel: PanelController, _ m: PanelModel) throws {
  Prefs.savedSearches = [cats]
  m.reset()
  m.togglePill("today")
  /// ⌃1 and ⌘D change nothing, and what is typed stays.
  @MainActor func quiet(_ what: String, _ typing: () -> Bool) {
    expect(typing(), what)
    _ = panel.control(1)
    m.applySaved(0)  // a click on its chip
    expect(typing() && m.searched == "today", "⌃1 in \(what)")
    _ = panel.handleKey(KeyLayout.dKey, .command, "d")
    expect(typing() && m.searched == "today", "⌘D in \(what)")
  }
  expect(m.startEdit(), "⌘E")
  m.pin.edit?.text = "changed"
  quiet("the editor") { m.pin.edit?.text == "changed" && m.pin.naming == nil }
  expect(!panel.control(1), "the key is the editor's")
  _ = m.back()
  expect(m.startRename(), "⌘R")
  m.pin.rename?.text = "changed"
  quiet("a pin's name") { m.pin.rename?.text == "changed" && m.pin.naming == nil }
  _ = m.back()
  m.startSaveSearch()
  m.fieldText = "changed"
  quiet("the search's own name") { m.pin.naming?.name == "changed" }
  expect(panel.handleKey(48, [], "\t"), "⇥ doesn't leave the field")
  // what else would end it, or work on the history behind it
  let count = m.clips.count
  for (code, flags) in [
    (125, []), (126, []), (51, .command), (51, []), (18, .command),
    (KeyLayout.pKey, .command), (KeyLayout.pKey, .control), (KeyLayout.zKey, .command),
  ] as [(UInt16, NSEvent.ModifierFlags)] {
    _ = panel.handleKey(code, flags, code == 18 ? "1" : "")
    expect(m.pin.naming?.name == "changed" && m.searched == "today", "\(code) \(flags.rawValue)")
  }
  expect(m.clips.count == count && !m.clips.contains { $0.pinned }, "the clips are untouched")
  _ = m.back()
  m.selection = m.clips.firstIndex { $0.kind == .url }!
  m.toggleActions()
  expect(m.field == .ask && !m.typesText, "the Ask field has the keyboard, still empty")
  expect(panel.control(1) && m.searched == "today" && m.focus == .actions, "⌃1 in the Ask row")
  m.setAsk("why")
  quiet("a question") { m.skill.ask == "why" && m.pin.naming == nil }
}

/// Criterion 9.
@MainActor
private func checkSavedRow(_ s: Store, _ panel: PanelController, _ m: PanelModel) throws {
  expect(m.savedRow.isEmpty, "none saved: no row")
  Prefs.savedSearches = [links, cats]
  m.reset()
  expect(m.savedRow == [links, cats] && m.ghost.isEmpty, "shown")
  m.query = "c"
  expect(m.savedRow.isEmpty, "not over a query")
  m.query = ""
  m.togglePill("pinned")
  expect(m.savedRow.isEmpty, "nor a pill")
  m.togglePill("pinned")
  expect(m.savedRow.count == 2, "back")
  m.demo = [Clip(id: "demo", kind: .text, text: "demo", sensitive: false)]
  m.reset()
  expect(m.savedRow.isEmpty && panel.control(1), "not in the practice")
  _ = panel.handleKey(KeyLayout.dKey, .command, "d")
  expect(m.searched.isEmpty && m.pin.naming == nil, "nor its keys")
  m.demo = nil
}

private func checkSearchParts() {
  let p = searchParts("-type:image cat IS:Today -is:pinned App:dev.kopumi.zebra ;addr Today x")
  expect(
    p.pills.map(\.label) == ["Not type: Image", "Not pinned", "App: Zebra Notes", "Today"],
    "\(p.pills.map(\.label))")
  expect(
    p.pills.map(\.token) == ["-type:image", "-pinned", "app:dev.kopumi.zebra", "today"],
    "one pill each, by the token ⌃T knows: \(p.pills.map(\.token))")
  expect(p.words == "cat ;addr x", p.words)
  for q in ["today week", "-app:a -app:b type:json", "from:github pinned -pinned", "\"week\" x"] {
    let parts = searchParts(q)
    let joined = (parts.pills.map(\.token) + [parts.words]).joined(separator: " ")
    expect(SearchQuery(joined) == SearchQuery(q), "the same search: \(q) → \(joined)")
  }
}

/// The field itself: the keyboard stays in it, and the query is there again afterwards.
@MainActor
func checkNameField() async throws {
  let restore = scratchPrefs()
  defer { restore() }
  let path = checkTemp + "kopumi-saved-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let s = try Store(path: path, deviceId: "check")
  _ = try s.upsert(textClip("a cat"), now: 1)
  let panel = PanelController(store: s, embedder: Embedder())
  let m = panel.model
  m.reset()
  m.query = "cat"
  func wait(_ what: String, _ done: () -> Bool) async throws {
    for _ in 0..<3000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    expect(done(), what + ": \(panel.focusedText ?? "nil")")
  }
  func type(_ text: String) {
    panel.focusedEditor?.insertText(
      text, replacementRange: NSRange(location: NSNotFound, length: 0))
  }
  // off screen the focus only lands when it moves: to the editor and back
  expect(m.startEdit(), "⌘E")
  try await wait("the keyboard is in the editor") { panel.focusedText == "a cat" }
  _ = m.back()
  try await wait("the keyboard is in the search") { panel.focusedText == "cat" }
  _ = panel.handleKey(KeyLayout.dKey, .command, "d")
  try await wait("the field is empty for the name") { panel.focusedText == "" }
  type("Cats")
  try await wait("typing names it") { m.pin.naming?.name == "Cats" }
  expect(m.query == "cat" && m.clips.count == 1, "the search stays")
  type(String(repeating: "x", count: 40))
  let most = "Cats" + String(repeating: "x", count: 28)
  try await wait("32 characters at most") {
    m.pin.naming?.name == most && panel.focusedText == most
  }
  panel.focusedEditor?.setMarkedText(
    "か", selectedRange: NSRange(location: 1, length: 0),
    replacementRange: NSRange(location: 0, length: 32))
  expect(!panel.handleKey(53, [], "") && !panel.handleKey(36, [], "\r"), "the input method's")
  expect(m.pin.naming != nil && Prefs.savedSearches.isEmpty, "still typing")
  type("か")  // the input method is done
  try await wait("what it made") { m.pin.naming?.name == "か" }
  expect(panel.handleKey(53, [], "") && m.pin.naming == nil, "esc")
  try await wait("the query is back") { panel.focusedText == "cat" && m.query == "cat" }
  _ = panel.handleKey(KeyLayout.dKey, .command, "d")
  try await wait("an empty name again") { panel.focusedText == "" }
  type("Cats")
  try await wait("the name") { m.pin.naming?.name == "Cats" }
  expect(panel.handleKey(36, [], "\r") && Prefs.savedSearches == [cats], "↩ saves")
  try await wait("the query is back after ↩") { panel.focusedText == "cat" && m.query == "cat" }
}

/// `--snapshot`: the saved row, one open, naming one, a tenth refused, and the Settings rows.
@MainActor
func snapshotSaved(to dir: String) throws {
  let restore = scratchPrefs()
  defer { restore() }
  try withSearches { _, _, m in
    @MainActor func shoot(_ name: String) throws {
      try render(panel(m), "\(dir)/panel-saved-\(name)-light.png", .aqua)
      try render(panel(m), "\(dir)/panel-saved-\(name)-dark.png", .darkAqua)
    }
    Prefs.savedSearches = [links, cats, SavedSearch(name: "Work", query: "app:slack -type:image")]
    m.reset()
    try shoot("row")
    m.applySaved(0)
    try shoot("open")
    m.applySaved(2)
    try shoot("none")  // "No matches", not "Nothing copied yet"
    m.applySaved(0)
    m.startSaveSearch()
    try shoot("naming")
    let rows = Form { SavedSearchRows() }.formStyle(.grouped).frame(width: 520)
      .fixedSize(horizontal: false, vertical: true)
    try render(rows, "\(dir)/settings-saved-light.png", .aqua)
    try render(rows, "\(dir)/settings-saved-dark.png", .darkAqua)
    Prefs.savedSearches = (1...9).map { .init(name: "A longer name, number \($0)", query: "cat") }
    m.fieldText = "One too many"
    m.saveSearch()
    try shoot("full")
    m.reset()
    try shoot("nine")
  }
}
