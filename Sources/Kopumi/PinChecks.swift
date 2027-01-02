// T47 self-checks: pin names (store, search, sync, the panel's ⌘R).
import AppKit
import KopumiCore

/// Takes v14, v15 and v16 (F12) off again, for checks that rebuild an older database.
let undoPinMigrations = """
  DROP TRIGGER clips_name_gone; DROP TRIGGER clips_template_gone; DROP TRIGGER clips_tpl_gone;
  DROP TRIGGER clips_tpl_dropped; DROP INDEX clips_name;
  ALTER TABLE clips DROP COLUMN name; ALTER TABLE clips DROP COLUMN nameAt;
  ALTER TABLE clips DROP COLUMN template; ALTER TABLE clips DROP COLUMN templateAt;
  ALTER TABLE clips DROP COLUMN sealed;
  """

@MainActor
func checkPinNames() throws {
  try checkNaming()
  try checkNameSearch()
  try checkNameMigration()
  try checkNameSync()
  try checkRenameInPanel()
}

@MainActor
private func checkNaming() throws {
  expect(pinName("  home \n addr ") == "home addr" && pinName(" \t") == nil, "one line")
  expect(pinName(String(repeating: "é", count: 40))?.count == 32, "32 characters")
  try withTempStore { s in
    let id = try s.upsert(textClip("1 Main Street\nSpringfield"), now: 1)
    func clip() throws -> Clip { try s.clip(id: id)! }
    try s.run("UPDATE clips SET dirty=0, title='A postal address'")
    let before = try s.record(id: id)!.updatedAt
    try s.setName(id: id, " addr ", now: 10)
    var r = try s.record(id: id)!
    expect(r.name == "addr" && r.pinned, "named, and pinned with it")
    expect(r.nameAt == r.updatedAt && r.pinnedAt == r.updatedAt && r.updatedAt > before, "stamped")
    expect(try s.pendingSync(limit: 9).map(\.id) == [id], "goes out")
    expect(try clip().label == "📌 addr — 1 Main Street", "label")
    let (nameAt, pinnedAt) = (r.nameAt, r.pinnedAt)
    try s.setName(id: id, "addr", now: 20)
    expect(try s.record(id: id)!.nameAt == nameAt, "the same name again changes nothing")
    try s.setName(id: id, "", now: 30)
    r = try s.record(id: id)!
    expect(r.name == nil && r.nameAt > nameAt, "taken off")
    expect(r.pinned && r.pinnedAt == pinnedAt, "the pin stays")
    expect(try clip().label == "📌 A postal address", "the title again")
    // copied again: the name stays
    try s.setName(id: id, "addr", now: 40)
    try s.upsert(textClip("1 Main Street\nSpringfield"), now: 50)
    expect(try clip().name == "addr", "a re-copy keeps the name")
    // a secret never has one, and never keeps one
    let secret = try s.upsert(textClip("hunter2", secret: true), now: nowMs())
    try s.setName(id: secret, "pw")
    expect(try s.record(id: secret)!.name == nil, "a secret isn't named")
    let marked = try s.setSecret(id: id, true)!
    for x in [id, marked] {
      let r = try s.record(id: x)!
      expect(r.name == nil && !r.template, "marked as secret: no name")
    }
    let gone = try s.upsert(textClip("bye"), now: nowMs())
    try s.setName(id: gone, "bye")
    try s.delete(id: gone)
    expect(try s.record(id: gone)!.name == nil, "a deleted clip keeps no name")
  }
}

@MainActor
private func checkNameSearch() throws {
  try withTempStore { s in
    func add(_ text: String, _ name: String?, _ now: Int64) throws -> String {
      let id = try s.upsert(textClip(text), now: now)
      if let name { try s.setName(id: id, name, now: now) }
      return id
    }
    let long = try add("work", "Address of work", 10)
    let exact = try add("home", "Addr", 20)
    let newer = try add("office", "address", 30)
    let twin = try add("second home", "addr", 40)
    let other = try add("post", "my addr", 45)
    let loose = try add("addr in a text", nil, 50)
    func hits(_ q: String) throws -> [String] { try s.search(q, limit: 50).map(\.id) }
    expect(try hits("ADDR") == [twin, exact, newer, long, loose], "exact, prefix, then the text")
    expect(try hits("ad").prefix(4) == [twin, exact, newer, long], "a 2-letter prefix")
    expect(try hits("a").first != long && !hits("a").contains(exact), "not from one letter")
    expect(try hits("address of w") == [long], "several words")
    expect(try s.search("addr", limit: 2).map(\.id) == [twin, exact], "within the limit")
    expect(try hits("addr type:text") == [loose], "no boost with a filter")
    expect(try hits(";") == [other, twin, newer, exact, long], "all named, the last used first")
    expect(try hits(";addr") == [twin, exact, newer, long, other], "in the names only")
    expect(try hits(";home").isEmpty, "never in the text")
    expect(try hits("; -today").count == 5 && hits("; type:url").isEmpty, "with other filters")
    try s.setPinned(id: twin, false, now: 60)
    expect(try !hits(";").contains(twin) && hits("addr").first == exact, "only while pinned")
  }
}

/// A v13 database, with a name an app that didn't know the field kept in `extra`.
@MainActor
private func checkNameMigration() throws {
  let path = checkTemp + "kopumi-names-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  var s: Store? = try Store(path: path, deviceId: "mac")
  let ids = try ["a", "b", "c", "d"].map { try s!.upsert(textClip($0), now: 1) }
  try s!.exec("\(undoPinMigrations) PRAGMA user_version = 13;")
  for (id, extra) in zip(
    ids,
    [
      #"{"name":"addr","nameAt":7,"template":true,"templateAt":8}"#,
      #"{"name":"sig","nameAt":9,"other":[1],"v":3}"#, #"{"nameAt":5}"#,
    ])
  { try s!.run("UPDATE clips SET extra=? WHERE id=?", [extra, id]) }
  s = nil
  s = try Store(path: path, deviceId: "mac")
  let r = try ids.map { try s!.record(id: $0)! }
  expect(r[0].name == "addr" && r[0].nameAt == 7 && r[0].template && r[0].templateAt == 8, "moved")
  expect(r[1].name == "sig" && r[1].extra == ["other": .array([.int(1)])], "the rest stays")
  expect(try s!.int("SELECT count(*) FROM clips WHERE extra IS NULL") == 3, "emptied")
  expect(r[2].name == nil && r[2].nameAt == 5 && !r[2].template, "a name taken off")
  expect(r[3].name == nil && r[3].nameAt == 0, "nothing there")
}

/// Over the wire and back, also by way of an app that keeps the fields as unknown ones, or drops them.
@MainActor
private func checkNameSync() throws {
  let mac = try Store(path: ":memory:", deviceId: "mac")
  let phone = try Store(path: ":memory:", deviceId: "phone")
  func send(
    _ a: Store, _ b: Store, now: Int64, _ edit: (inout [String: AnyJSON]) -> Void = { _ in }
  )
    throws
  {
    let out = try a.pendingSync(limit: 9)
    for r in out {
      var json = try JSONDecoder().decode([String: AnyJSON].self, from: JSONEncoder().encode(r))
      edit(&json)
      try b.applyRemote(
        try JSONDecoder().decode(SyncRecord.self, from: JSONEncoder().encode(json)), now: now)
    }
    try a.markSynced(out)
  }
  let id = try mac.upsert(textClip("Hi {input:Name}"), now: 10)
  try send(mac, phone, now: 11) { json in
    for k in ["name", "nameAt", "template", "templateAt"] {
      expect(json[k] == nil, "\(k) is left out while unset")
    }
  }
  try mac.setName(id: id, "hi", now: 20)
  try mac.setTemplate(id: id, true, now: 21)
  try send(mac, phone, now: 30)
  expect(try phone.clip(id: id)?.name == "hi" && phone.clip(id: id)?.template == true, "arrived")
  // the phone pins and pastes it, and its app drops both fields
  try phone.setPinned(id: id, false, now: 40)
  try phone.touch(id: id, now: 41)
  try send(phone, mac, now: 50) { json in
    for k in ["name", "nameAt", "template", "templateAt"] { json[k] = nil }
  }
  var c = try mac.clip(id: id)!
  expect(c.name == "hi" && c.template && !c.pinned, "kept, the unpin merged")
  try send(mac, phone, now: 60)
  c = try phone.clip(id: id)!
  expect(c.name == "hi" && c.template && !c.pinned, "and the phone has them again")
  // text this Mac takes for a secret: neither is stored
  let key = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz"
  var r = SyncRecord(id: "s", deviceId: "phone", at: 70, text: key, contentHash: "text:k")
  (r.name, r.nameAt, r.template, r.templateAt) = ("key", 70, true, 70)
  try mac.applyRemote(r, now: 71)
  let stored = try mac.record(id: "s")!
  expect(stored.name == nil && !stored.template, "a secret keeps neither")
  expect(try mac.pendingSync(limit: 9).isEmpty, "and nothing goes back")
}

/// ⌘R, typing, ↩ and Esc, through the panel's own key handling.
@MainActor
private func checkRenameInPanel() throws {
  try withTempStore { s in
    let a = try s.upsert(textClip("first"), now: 1)
    _ = try s.upsert(textClip("second"), now: 2)
    let panel = PanelController(store: s, embedder: Embedder())
    let m = panel.model
    m.reset()
    m.selection = 1
    expect(m.selected?.id == a, "the older one")
    expect(panel.handleKey(KeyLayout.rKey, .command, "r"), "⌘R")
    expect(m.pin.rename == .init(id: a, text: "") && m.field == .rename && m.typesText, "editing")
    expect(!panel.handleKey(51, .command, "") && !panel.handleKey(18, [], "1"), "keys are typed")
    m.pin.rename?.text = "addr"
    expect(panel.handleKey(53, [], "") && m.pin.rename == nil, "esc cancels")
    expect(try s.clip(id: a)?.name == nil, "nothing saved")
    expect(m.selection == 1 && m.startRename(), "again")
    m.pin.rename?.text = "addr"
    m.enter(forcePlain: false)
    expect(try s.clip(id: a)?.name == "addr" && s.clip(id: a)?.pinned == true, "↩ saves")
    expect(m.selected?.id == a && m.selection == 0 && m.pin.rename == nil, "it moved up, selected")
    expect(m.startRename() && m.pin.rename?.text == "addr", "starts from the name")
    m.selection = 1
    expect(m.pin.rename == nil, "another row ends it")
    m.query = "ad"
    expect(m.selected?.id == a, "found by its name")
    m.query = ";"
    expect(m.clips.map(\.id) == [a], "named pins only")
    let secret = try s.upsert(textClip("hunter2", secret: true), now: nowMs())
    m.query = ""
    m.selection = m.clips.firstIndex { $0.id == secret }!
    expect(m.startRename() && m.pin.rename == nil && m.error != nil, "never a secret")
  }
}
