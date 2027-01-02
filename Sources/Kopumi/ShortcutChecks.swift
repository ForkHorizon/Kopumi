// A8 self-checks: what Kopumi's Shortcuts actions read, save, refuse and log.
import Foundation
import KopumiCore
import Synchronization

@MainActor
func checkShortcuts() async throws {
  checkShortcutsSwitch()
  try await withTempStores { store, capturer in
    let scope = Mutex(AgentScope(ignored: ["com.example.diary"]))
    let on = Mutex(false)
    var (reads, saves) = (0, 0)
    let access = ShortcutsAccess(
      capturer: capturer, allowed: { on.withLock { $0 } }, scope: { scope.withLock { $0 } },
      onRead: { reads += 1 }, onSaved: { saves += 1 })
    try fillShortcutStore(store)

    // off: nothing is read, saving works
    await expectOff { try await access.recent(n: 3) }
    await expectOff { try await access.find("fox", n: 3) }
    try await access.save("hello")
    expect(saves == 1 && reads == 0, "off: \(saves) saved, \(reads) read")

    on.withLock { $0 = true }
    try await checkShortcutReads(access, store)
    try await checkShortcutSaves(access, store)
    expect(saves == 5, "every save syncs: \(saves)")

    let before = reads
    scope.withLock { $0.paused = true }
    let paused = try await (access.recent(n: 9), access.find("fox", n: 9))
    expect(paused.0.isEmpty && paused.1.isEmpty, "paused: \(paused)")
    expect(reads == before, "no dot while paused")

    let log = await capturer.agentLog()
    expect(log.allSatisfy { $0.client == "Shortcuts" }, "the log's caller")
    expect(log.filter { $0.count != nil }.count == reads, "a dot and a line per read")
    // newest first: two while paused, …, two while off
    let ends = Array(log.prefix(2) + log.suffix(2))
    expect(
      ends.map(\.tool) == ["search", "recent", "search", "recent"]
        && ends.allSatisfy { $0.count == nil }, "refused: \(log)")
    expect(log.contains { $0.args == "limit=30 query=fox" && $0.count == 5 }, "a find: \(log)")
    expect(!log.contains { $0.args.contains("uvwxyz") }, "a whole secret in the log")
  }
  print("shortcuts: reads, saves, scope and log passed")
}

/// Off by default, and the real settings reach it (only this process sees the argument domain).
private func checkShortcutsSwitch() {
  let suite = "kopumi-check-shortcuts-\(UUID())"
  let fresh = UserDefaults(suiteName: suite)!
  defer { fresh.removePersistentDomain(forName: suite) }
  expect(!Prefs.shortcutsAccess(fresh), "off by default")
  let d = UserDefaults.standard
  let was = d.volatileDomain(forName: UserDefaults.argumentDomain)
  defer { d.setVolatileDomain(was, forName: UserDefaults.argumentDomain) }
  d.setVolatileDomain([Prefs.shortcutsAccessKey: true], forName: UserDefaults.argumentDomain)
  expect(Prefs.shortcutsAccess, "the switch in Settings")
  expect(
    "\(String(localized: ShortcutsError.off.localizedStringResource))"
      == "Turn on Shortcuts access in Kopumi's Settings.", "what Shortcuts shows")
}

@MainActor
private func expectOff(_ read: () async throws -> [String]) async {
  do {
    let got = try await read()
    expect(false, "read while off: \(got)")
  } catch {
    guard case ShortcutsError.off = error else { return expect(false, "off: \(error)") }
  }
}

/// By last use, newest first; what Shortcuts never gets is among the newest.
@MainActor
private func fillShortcutStore(_ store: Store) throws {
  let now = nowMs()
  let day: Int64 = 86_400_000
  func add(_ clip: NewClip, age: Int64) throws -> String {
    let id = try store.upsert(clip, now: now)
    try store.run("UPDATE clips SET lastUsedAt=? WHERE id=?", [now - age, id])
    return id
  }
  func text(_ t: String, _ app: String = "com.apple.Safari") -> NewClip {
    capturedText(t, sourceApp: app)
  }
  _ = try add(text("ghp_" + String(repeating: "b", count: 36)), age: 1000)
  _ = try add(
    NewClip(kind: .otp, text: "482913", contentHash: "text:otp", sensitive: false), age: 2000)
  _ = try add(text("fox in my diary", "com.example.diary"), age: 3000)
  _ = try add(NewClip(kind: .image, contentHash: "image:1"), age: 4000)
  _ = try add(NewClip(kind: .files, text: "/tmp/fox.pdf", contentHash: "files:1"), age: 5000)
  _ = try add(text("https://fox.example/safari-tips"), age: 6000)
  _ = try add(text("quick brown fox"), age: 7000)
  // stored before it counted as a secret, or marked "Not a secret"
  let key = try add(text("fox key"), age: 8000)
  try store.run(
    "UPDATE clips SET text=? WHERE id=?", ["fox key sk-ant-api03-abcdefghijklmnopqrstuvwxyz", key])
  _ = try add(text(String(repeating: "fox ", count: 10_000)), age: 9000)
  _ = try add(text("fox from last week"), age: 7 * day)
  try store.setPinned(id: try add(text("fox pinned long ago"), age: 9 * day), true)
}

@MainActor
private func checkShortcutReads(_ access: ShortcutsAccess, _ store: Store) async throws {
  let link = "https://fox.example/safari-tips"
  let key = "fox key [redacted:api-key]"
  let long = String(repeating: "fox ", count: 10_000)
  // "hello" was just saved
  let three = try await access.recent(n: 3)
  expect(three == ["hello", link, "quick brown fox"], "three newest: \(three)")
  let one = try await access.recent(n: 0)
  expect(one == ["hello"], "at least one: \(one)")
  let all = try await access.recent(n: 999)
  expect(
    all == ["hello", link, "quick brown fox", key, long, "fox pinned long ago"],
    "all, whole, by last use: \(all.map { $0.prefix(40) })")

  for query in ["type:url safari", "fox", "fox -type:url", "is:pinned"] {
    let panel = try store.search(SearchQuery(query), limit: 50).compactMap(\.text)
    let hidden = [
      "fox in my diary", "/tmp/fox.pdf", "fox from last week",
      "fox key sk-ant-api03-abcdefghijklmnopqrstuvwxyz",
    ]
    let got = try await access.find(query, n: 30)
    expect(
      got.filter { $0 != key } == panel.filter { !hidden.contains($0) } && !got.isEmpty,
      "find \(query): \(got.map { $0.prefix(40) })")
  }
  let found = try await access.find("type:url safari", n: 10)
  expect(found == [link], "a link: \(found)")
  let first = try await access.find("fox", n: 1)
  expect(first == ["fox pinned long ago"], "the panel's order, cut: \(first)")
  for guess in ["sk-ant-api03-ab", "sk-ant-api03-abcdefghijklmnopqrstuvwxyz"] {
    let got = try await access.find(guess, n: 10)
    expect(got.isEmpty, "a search can't confirm a secret")
  }
}

@MainActor
private func checkShortcutSaves(_ access: ShortcutsAccess, _ store: Store) async throws {
  func clips(_ text: String) throws -> [Clip] {
    try store.search(SearchQuery(""), limit: 50).filter { $0.text == text }
  }
  let hello = try clips("hello")
  expect(
    hello.count == 1 && hello[0].kind == .text && hello[0].sourceApp == "shortcuts"
      && !hello[0].sensitive, "saved: \(hello)")
  let old = hello[0].lastUsedAt - 60_000
  try store.run("UPDATE clips SET lastUsedAt=? WHERE id=?", [old, hello[0].id])
  try await access.save("hello")
  let again = try clips("hello")
  expect(again.map(\.id) == hello.map(\.id), "the same text is one clip: \(again)")
  expect(again[0].lastUsedAt > old, "used again just now")

  let password = "ghp_" + String(repeating: "c", count: 36)
  try await access.save(password)
  let secret = try clips(password)
  expect(
    secret.count == 1 && secret[0].sensitive && secret[0].expiresAt ?? 0 > nowMs(),
    "a secret that expires: \(secret.map(\.expiresAt))")
  let seen = try await access.recent(n: 50)
  expect(!seen.contains(password) && seen.first == "hello", "a saved secret is read back")

  try await access.save(" two\nlines ")
  expect(try clips(" two\nlines ").count == 1, "kept as it is")
  try await access.save("from a shortcut")
  do {
    try await access.save(" \n")
    expect(false, "blank text saved")
  } catch { expect(error is ShortcutsError, "blank: \(error)") }
}
