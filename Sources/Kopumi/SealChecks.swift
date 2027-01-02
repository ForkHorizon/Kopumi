// F12 self-checks: no secret is readable in the database files, and every way in and out of `sealed`.
// The key is a made-up one in memory; the Keychain check uses a service of its own.
import AppKit
import KopumiCore
import SQLite3
import Synchronization

/// Every mode that makes a history of its own gets a fixed key. The app itself, and `--diagnostics`
/// (which shows no text), never do.
func useTestKey(for arguments: [String]) {
  guard
    arguments.dropFirst().contains(where: {
      $0.hasPrefix("--check") || ["--snapshot", "--bench"].contains($0)
    })
  else { return }
  Store.secrets.withLock { $0 = testKey(1) }
}

private func testKey(_ n: UInt8) -> SecretBox? { SecretBox(key: Data(repeating: n, count: 32)) }

@MainActor
func checkSealing() async throws {
  let dir = checkTemp + "kopumi-f12-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try checkSealedOnDisk(dir + "/disk.sqlite")
  try checkSealedConversions(dir + "/converted.sqlite")
  try checkSealedLeftovers(dir + "/leftovers.sqlite")
  try checkSealedFiles(dir + "/files.sqlite")
  try checkSealMigration(dir + "/old.sqlite")
  try checkSealRoundTrips(dir + "/trips.sqlite")
  try checkSealedRemote(dir + "/remote.sqlite")
  try checkSealedTwice(dir + "/twice.sqlite")
  try await checkSealNoKey(dir + "/locked.sqlite")
  try checkSealKeyLost(dir + "/lost.sqlite")
  checkHistoryKeychain()
  print("sealing checks passed")
}

/// Runs `body` with another key (nil: the Keychain can't be read).
@MainActor
private func withKey(_ key: SecretBox?, _ body: () throws -> Void) rethrows {
  let old = Store.secrets.withLock { $0 }
  Store.secrets.withLock { $0 = key }
  defer { Store.secrets.withLock { $0 = old } }
  try body()
}

/// Which of `needles` are anywhere in the three files of a database.
private func onDisk(_ path: String, _ needles: [Data]) -> [Data] {
  let files = ["", "-wal", "-shm"].compactMap { FileManager.default.contents(atPath: path + $0) }
  expect(files.count == 3, "three files to look in")
  return needles.filter { n in files.contains { $0.range(of: n) != nil } }
}

private func hash(_ text: String) -> String { contentHash(prefix: "text", data: Data(text.utf8)) }

/// A text, as the search index would have it too, and its unkeyed hash.
private func traces(_ texts: String...) -> [Data] {
  texts.flatMap { [$0, $0.lowercased(), String(hash($0).dropFirst(5))] }.map { Data($0.utf8) }
}

private func entry(_ text: String, secret: Bool) -> NewClip {
  NewClip(kind: .text, text: text, contentHash: hash(text), sensitive: secret)
}

private func remote(_ id: String, _ text: String, at: Int64 = nowMs()) -> SyncRecord {
  SyncRecord(id: id, deviceId: "phone", at: at, text: text, contentHash: hash(text))
}

private func liveRows(_ s: Store) throws -> Int64 {
  try s.int("SELECT count(*) FROM clips WHERE deleted=0")
}

private func sealedBytes(_ s: Store, _ id: String) throws -> Data {
  var d = Data()
  try s.run("SELECT sealed FROM clips WHERE id=?", [id]) { d = s.blob($0, 0) }
  return d
}

private func fill(_ s: Store, _ n: Int = 200) throws {
  for i in 0..<n {
    let size = (i * 37) % 900
    try s.upsert(entry("filler \(i) " + String(repeating: "x", count: size), secret: false))
  }
}

private let card = "4111 1111 1111 1111"
private let password = "Tr0ub4dor&3xyzQ"

/// Criteria 1 and 7: a captured secret is in none of the files, still pastes, and a deleted or expired
/// one leaves nothing of its sealed form either.
@MainActor
private func checkSealedOnDisk(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  try fill(s)
  let big = "sk_live_" + (0..<2500).map { "Q\($0 * 7919)" }.joined()
  let code = "Your login code is 739154"
  let snaps = [card, password, big, code].map {
    PasteSnapshot(changeCount: 1, sourceApp: nil, payload: .text($0, rich: []))
  }
  let built = snaps.map { Watcher.build($0)! }
  expect(built.allSatisfy(\.sensitive) && big.utf8.count > 15_000, "all four are secrets")
  let ids = try built.map { try s.upsert($0) }
  let secrets = traces(card, password, big, "739154") + [Data(big.utf8.prefix(60))]
  expect(onDisk(path, secrets).isEmpty, "not written")
  try s.checkpoint()
  expect(onDisk(path, secrets).isEmpty, "nor by a checkpoint")
  let back = try s.clips(ids: ids)
  expect(back.map(\.text) == [card, password, big, "739154"], "read back whole")
  expect(back[0].label.hasSuffix("1111") && back[3].label == "Code 739 154", "and labelled")
  let pb = NSPasteboard.withUniqueName()
  defer { pb.releaseGlobally() }
  Paster.write(back[1], blobs: [], style: .asCopied, to: pb)
  expect(pb.string(forType: .string) == password, "and pasted")

  let sealed = try ids.map { try sealedBytes(s, $0).prefix(40) }
  try s.checkpoint()
  expect(onDisk(path, sealed).count == 4, "the sealed form is there")
  expect(try s.historyBytes() > Int64(big.utf8.count), "and counts as history")
  try s.delete(id: ids[1])
  try s.checkpoint()
  expect(onDisk(path, [sealed[1]]).isEmpty, "not once deleted")
  try s.prune(maxItems: 1000, now: nowMs() + Store.sensitiveTTL + 1)
  expect(onDisk(path, sealed + secrets).isEmpty, "nor expired")
}

/// A plain clip that becomes a secret, in each of the ways there are, leaves the files too.
@MainActor
private func checkSealedConversions(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  try fill(s)
  let texts = ["Zanzibar7marked", "Quokka8recopied", "Yttrium9received"]
  let ids = try texts.map { try s.upsert(entry($0, secret: false)) }
  _ = try s.labelUniversalClipboard(contentHash: hash(texts[1]), since: 0)
  try s.checkpoint()
  let found = onDisk(path, traces(texts[0], texts[1], texts[2])).count
  expect(found == 9, "readable while plain (else this proves nothing): \(found)")

  let marked = try s.setSecret(id: ids[0], true)!
  expect(onDisk(path, traces(texts[0])).isEmpty, "marked by hand")
  expect(try s.clip(id: marked)?.text == texts[0], "and read back")
  expect(try s.upsert(entry(texts[1], secret: true)) == ids[1], "the same row")
  expect(onDisk(path, traces(texts[1])).isEmpty, "copied again as a secret")
  // This row is a secret here; its next version comes from a device that doesn't think so.
  let other = try s.setSecret(id: ids[2], true)!
  var r = remote(other, texts[2], at: nowMs() + 1000)
  (r.title, r.titleAt) = ("Yttrium9received by mail", nowMs())
  try s.applyRemote(r)
  expect(onDisk(path, traces(texts[2])).isEmpty, "and received again as a plain clip")
  expect(try s.clip(id: other)?.text == texts[2], "still readable here")
  try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
  if Store.trigramOK {
    try s.run("INSERT INTO clips_tri(clips_tri) VALUES('integrity-check')")
  }
}

/// A copy from a page: its text is in its rich text and its meta too.
private func rich(_ text: String, secret: Bool = false) -> NewClip {
  var c = entry(text, secret: secret).with(meta: ["host": text, "iso": text, "srcTitle": text])
  c.blobs = [
    ("public.html", Data("<b>\(text)</b>".utf8)),
    ("public.rtf", Data((String(repeating: "rtf ", count: 3000) + text).utf8)),
  ]
  return c
}

/// What a secret has besides its text (rich text, meta, its unkeyed hash in kv) is in none of the files
/// either, on any way to become one.
@MainActor
private func checkSealedLeftovers(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  try fill(s)
  func gone(_ text: String, _ id: String, _ how: String) throws {
    expect(onDisk(path, traces(text)).isEmpty, "\(how): nothing readable")
    let c = try s.clip(id: id)!
    expect(c.sensitive && c.text == text && c.meta.isEmpty, "\(how): a secret, \(c.meta)")
    expect(try s.blobs(id: id).isEmpty, "\(how): no rich text")
  }
  func plain(_ text: String) throws -> String {
    let id = try s.upsert(rich(text))
    try s.checkpoint()
    expect(onDisk(path, traces(text)).count == 3, "readable while plain")
    expect(try s.blobs(id: id).count == 2, "with its rich text")
    return id
  }
  let (a, b, c, d) = ("Aardvark1marked", "Bandicoot2recopied", "Capybara3new", "Dromedary4allowed")
  try gone(a, s.setSecret(id: plain(a), true)!, "marked")
  let recopied = try plain(b)
  expect(try s.upsert(rich(b, secret: true)) == recopied, "the same row")
  try gone(b, recopied, "copied again")
  _ = try s.upsert(rich(b))
  expect(try !s.saveBlob(id: recopied, uti: "public.html", data: Data(b.utf8)), "refused")
  try gone(b, recopied, "and once more as a plain copy")
  try gone(c, s.upsert(rich(c, secret: true)), "captured")

  // From another device, which doesn't flag it: a newer version, and the same content as another clip.
  let tokens = ["q8ZtR2mVx7LpN4sKw9", "w3HsD6kQz1TbM8nRj5", "x2YcF7pGv4WdK9tBq6"].map {
    "ghp_\($0)YbC3dF6hJ1gU5eA0oI"
  }
  let ids = try [plain(tokens[0]), plain(tokens[1]), "1-new"]
  for (t, id) in zip(tokens, [ids[0], "00-twin", ids[2]]) {
    var r = remote(id, t, at: nowMs() + 1000)
    r.meta = #"{"host":"\#(t)","via":"universal-clipboard"}"#
    try s.applyRemote(r)
    expect(try s.clip(id: id)?.meta == ["via": "universal-clipboard"], "how it came is kept")
    expect(onDisk(path, traces(t)).isEmpty && !r.deleted, "received: nothing readable")
    expect(try s.clip(id: id)?.text == t && s.blobs(id: id).isEmpty, "sealed, no rich text")
    expect(try s.applyRemote(r) == nil, "the same version again changes nothing")
  }

  // Many, so that SQLite moves rows while their meta goes.
  for i in 0..<400 {
    let meta = ["host": "fossa\(i).example " + String(repeating: "h", count: (i * 53) % 700)]
    try s.upsert(entry("Fossa captured \(i)", secret: true).with(meta: meta))
    var r = remote("2-\(i)", "ghp_\(100_000 + i)q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU")
    r.meta = String(decoding: try JSONEncoder().encode(meta), as: UTF8.self)
    try s.applyRemote(r)
  }
  try s.checkpoint()
  let hosts = onDisk(path, (0..<400).map { Data("fossa\($0).example".utf8) })
  expect(hosts.isEmpty, "\(hosts.count) hosts of new secrets readable")

  let snap = PasteSnapshot(changeCount: 1, sourceApp: nil, payload: .text("739154", rich: []))
  let code = try s.upsert(Watcher.build(snap)!)
  try s.expireSoon(id: code)
  _ = try s.upsert(Watcher.build(snap)!)
  expect(try s.clip(id: code)?.pasted == true, "a pasted code still shows as pasted")

  // kv: the label of a clip that is gone, and a "Not a secret" that no longer holds.
  let e = "Echidna5labelled"
  let labelled = try s.upsert(entry(e, secret: false))
  expect(try s.labelUniversalClipboard(contentHash: hash(e), since: 0), "labelled")
  expect(try s.kv("via:" + labelled) != nil, "by its id")
  try s.delete(id: labelled)
  try s.maintain(budgetMs: .max, full: true)  // as the app does: the plain clip itself goes (T09)
  try gone(e, s.upsert(entry(e, secret: true)), "labelled, deleted, captured")
  let allowed = try s.setSecret(id: s.upsert(entry(d, secret: true)), false)!
  expect(try s.kv(Store.notSecretKey(hash(d))) != nil, "allowed")
  try s.delete(id: allowed)
  try s.maintain(budgetMs: .max, full: true)
  try gone(d, s.upsert(entry(d, secret: true)), "allowed, deleted, copied as concealed")
}

/// A file whose name looks like a password still opens, like a picture: it keeps its name, its size and
/// its bytes, whether they come after it was flagged or were here before. Only its text is sealed.
@MainActor
private func checkSealedFiles(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  let bytes = Data("%PDF-1.7 the file itself".utf8)
  func opens(_ id: String, _ name: String, _ how: String) throws {
    let c = try s.clip(id: id)!
    expect(c.sensitive && c.text == "/Users/me/Documents/\(name)", "\(how): flagged, text sealed")
    expect(c.meta == ["file": name, "bytes": "\(bytes.count)"], "\(how): meta kept, \(c.meta)")
    expect(try s.blobs(id: id).map(\.data) == [bytes], "\(how): its bytes are here")
  }
  func file(_ id: String, _ name: String, at: Int64 = nowMs()) -> SyncRecord {
    var r = remote(id, "/Users/me/Documents/\(name)", at: at)
    (r.kind, r.meta) = ("files", #"{"bytes":"\#(bytes.count)","file":"\#(name)"}"#)
    return r
  }
  let name = "Invoice#1234.pdf"
  try s.applyRemote(file("1-file", name))
  expect(try s.missingBlobs(since: 0, limit: 9, files: true).map(\.id) == ["1-file"], "to download")
  expect(try s.saveBlob(id: "1-file", uti: "com.adobe.pdf", data: bytes), "taken")
  try opens("1-file", name, "received")
  try s.applyRemote(file("1-file", name, at: nowMs() + 1000))
  try opens("1-file", name, "a newer version")
  try s.checkpoint()
  expect(onDisk(path, [Data("Documents/\(name)".utf8)]).isEmpty, "its path isn't readable")

  try s.applyRemote(file("2-file", "plan.pdf"))
  expect(try s.clip(id: "2-file")?.sensitive == false, "an ordinary name")
  expect(try s.saveBlob(id: "2-file", uti: "com.adobe.pdf", data: bytes), "taken")
  try s.applyRemote(file("2-file", "R&D-Plan2026.pdf", at: nowMs() + 1000))
  try opens("2-file", "R&D-Plan2026.pdf", "flagged later")
}

/// A file as version 15 left it: plain secrets among clips that were added, grew and were deleted in
/// between, so that SQLite moved rows from page to page. The same file each time.
private func makeV15(_ path: String, _ secrets: [String]) throws {
  _ = try Store(path: path, deviceId: "mac")
  var db: OpaquePointer?
  expect(sqlite3_open(path, &db) == SQLITE_OK, "raw open")
  defer { sqlite3_close_v2(db) }
  func sql(_ q: String) {
    let ok = sqlite3_exec(db, q, nil, nil, nil) == SQLITE_OK
    expect(ok, String(cString: sqlite3_errmsg(db)))
  }
  var seed: UInt32 = 29  // one of those where sealing alone, without the VACUUM, leaves text behind
  func random(_ n: Int) -> Int {
    seed = seed &* 1_664_525 &+ 1_013_904_223
    return Int(seed >> 8) % n
  }
  func insert(_ id: String, _ text: String, secret: Bool) {
    sql(
      """
      INSERT INTO clips(id, createdAt, updatedAt, lastUsedAt, deviceId, kind, text, title,
          contentHash, sensitive, expiresAt)
        VALUES('\(id)', 1, 1, 1, 'mac', 'text', '\(text)', 'a title', '\(hash(text))', \(secret),
          \(secret ? "\(nowMs() + 600_000)" : "NULL"))
      """)
  }
  sql("PRAGMA secure_delete=ON; ALTER TABLE clips DROP COLUMN sealed; PRAGMA user_version=15")
  for (i, t) in secrets.enumerated() {
    insert("secret\(i)", t, secret: true)
    for j in 0..<10 {
      let text =
        "plain \(i) \(j) " + String(repeating: "x", count: [0, 5, 60, 200, 900][random(5)])
      insert("plain\(i * 10 + j)", text, secret: false)
      let other = "'plain\(random(i * 10 + j + 1))'"
      switch random(3) {
      case 0: sql("UPDATE clips SET meta=printf('%.*c', \(random(400)), 'm') WHERE id=\(other)")
      case 1: sql("UPDATE clips SET text=NULL, contentHash='deleted:' || id WHERE id=\(other)")
      default: sql("DELETE FROM clips WHERE id=\(other)")
      }
    }
  }
  // plain once, when it got these, and a label whose clip is gone
  for (i, t) in secrets.enumerated() {
    sql("INSERT INTO blobs VALUES('secret\(i)', 'public.html', CAST('<b>\(t)</b>' AS BLOB))")
    sql("INSERT INTO kv VALUES('via:\(hash(t))', 'universal-clipboard')")
  }
  sql("UPDATE clips SET meta=json_object('host', substr(text, 1, 30)) WHERE id='secret1'")
}

/// Criterion 2: one open cleans a file with plain secrets, whatever their size, and the damaged copies
/// next to it, which may hold some too.
@MainActor
private func checkSealMigration(_ path: String) throws {
  let secrets =
    [card, "Z" + String(repeating: "longSecret9", count: 1900)]
    + (0..<120).map {
      "Tr0ub4dor-\(1000 + $0)-" + String(repeating: "w\($0)", count: ($0 * 7) % 200)
    }
  try makeV15(path, secrets)
  for ext in ["", "-wal"] {
    try Data("x".utf8).write(to: .init(filePath: path + ".corrupt-1" + ext))
  }
  let needles = secrets.flatMap { [Data($0.utf8.prefix(15)), Data(hash($0).utf8.dropFirst(5))] }
  expect(onDisk(path, needles).count == needles.count, "readable before")
  // Locked at the upgrade: the secrets stay as they are, for the next open.
  try withKey(nil) {
    let s = try Store(path: path, deviceId: "mac")
    expect(try s.int("PRAGMA user_version") == Int64(Store.migrations.count), "upgraded")
    expect(try s.clip(id: "secret0")?.text == card, "nothing lost without the key")
  }
  let s = try Store(path: path, deviceId: "mac")
  let left = onDisk(path, needles)
  expect(left.isEmpty, "\(left.count) of \(needles.count) still readable after one open")
  for (i, t) in secrets.enumerated() {
    let c = try s.clip(id: "secret\(i)")
    expect(c?.text == t && c?.meta == [:], "secret \(i) reads back")
  }
  expect(try s.int("SELECT count(*) FROM blobs") == 0, "no rich text")
  let names = try FileManager.default.contentsOfDirectory(
    atPath: (path as NSString).deletingLastPathComponent)
  expect(!names.contains { $0.contains(".corrupt-") }, "damaged copies gone")
}

/// Criterion 3: each way in and out of being a secret works twice over and leaves one row.
@MainActor
private func checkSealRoundTrips(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  let reader = try Store(path: path, deviceId: "mac", readOnly: true)
  let id = try s.upsert(entry(password, secret: true))
  expect(try s.upsert(entry(password, secret: true)) == id, "copied again: the same row")
  expect(try reader.clip(id: id)?.text == password, "another connection reads it")
  expect(try s.has(contentHash: hash(password)), "found by content")
  expect(try s.liveId(contentHash: hash(password)) == id, "and by an agent")
  for round in 1...2 {
    expect(try s.setSecret(id: live(s), false) == live(s), "not a secret")
    var row: (String?, String?, Bool)?
    try s.run("SELECT text, contentHash, sealed IS NULL FROM clips WHERE deleted=0") {
      row = (s.text($0, 0), s.text($0, 1), sqlite3_column_int($0, 2) == 1)
    }
    expect(row! == (password, hash(password), true), "as if it never was one")
    expect(try s.search("Tr0ub4dor", limit: 9).count == 1, "found by its text")
    expect(try s.pendingSync(limit: 9).contains { $0.contentHash == hash(password) }, "and sent")
    let marked = try s.setSecret(id: live(s), true)!
    expect(try s.clip(id: marked)?.text == password && liveRows(s) == 1, "marked, round \(round)")
    expect(try s.upsert(entry(password, secret: false)) == marked, "a plain copy finds it")
    expect(try s.clip(id: marked)?.sensitive == true && liveRows(s) == 1, "and leaves it one")
    expect(try s.search("Tr0ub4dor", limit: 9).isEmpty, "not found by its text")
    expect(try s.pendingSync(limit: 9).allSatisfy(\.deleted), "nor sent")
  }
  // ⌘K: a code becomes a normal clip, and its next copy stays one.
  let snap = PasteSnapshot(changeCount: 1, sourceApp: nil, payload: .text("739154", rich: []))
  let code = try s.upsert(Watcher.build(snap)!)
  try s.keep(id: code)
  let kept = try s.clip(id: code)!
  expect(kept.text == "739154" && !kept.sensitive && kept.kind == .text, "kept")
  expect(try s.search("739154", limit: 9).map(\.id) == [code], "searchable")
  expect(try s.upsert(s.notSecretApplied(Watcher.build(snap)!)) == code, "the same row")
  expect(try s.clip(id: code)?.sensitive == false && liveRows(s) == 2, "and still kept")

  func live(_ s: Store) throws -> String { try s.liveId(contentHash: hash(password))! }
}

/// Criterion 4: a record that counts as a secret here is sealed, later versions of it too, and a plain
/// one with the content of a local secret meets it.
@MainActor
private func checkSealedRemote(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  let token = "ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI"
  var r = remote("0-phone", token)
  try s.applyRemote(r)
  expect(try s.clip(id: r.id)?.text == token, "received")
  (r.pinned, r.pinnedAt, r.updatedAt) = (true, r.updatedAt + 5, r.updatedAt + 5)
  try s.applyRemote(r)
  expect(try s.clip(id: r.id)?.pinned == true && s.clip(id: r.id)?.text == token, "pinned there")
  expect(try s.applyRemote(r) == nil, "the same version again changes nothing")
  expect(onDisk(path, traces(token)).isEmpty, "never written")
  try s.saveEnrichment(id: r.id, title: nil, ocr: nil, embedding: nil)
  (r.pinnedAt, r.updatedAt) = (r.updatedAt + 9, r.updatedAt + 9)
  try s.applyRemote(r)
  expect(try s.nextToEnrich() == nil, "not read again after every version")

  let byHand = "the spare key is under the pot"
  let local = try s.upsert(entry(byHand, secret: true))
  for phone in ["00-before", "zzz-after"] {  // whichever id is smaller stays
    try s.applyRemote(remote(phone, byHand))
    let live = try s.liveId(contentHash: hash(byHand))!
    expect(live == "00-before", "\(phone): the smaller id stays, \(live)")
    let c = try s.clip(id: live)!
    expect(c.sensitive && c.text == byHand, "a secret still")
    expect(try liveRows(s) == 2, "one row of it")
  }
  expect(try s.clip(id: local) == nil && onDisk(path, traces(byHand)).isEmpty, "nowhere plain")
  try s.applyRemote(remote("2-gone", "unrelated"))
  var gone = remote("00-before", "", at: nowMs() + 9000)
  gone.makeTombstone()
  try s.applyRemote(gone)
  expect(try sealedBytes(s, "00-before").isEmpty && liveRows(s) == 2, "deleted there, gone here")
}

/// The same content sealed and plain (an older version wrote the second): one row after the next open
/// or the next ⌘U, and no error.
@MainActor
private func checkSealedTwice(_ path: String) throws {
  do {
    let s = try Store(path: path, deviceId: "mac")
    try s.upsert(entry(password, secret: true))
    try withKey(nil) { _ = try s.upsert(entry(password, secret: false)) }  // can't know
    try s.run(
      "UPDATE clips SET sensitive=1, expiresAt=? WHERE text IS NOT NULL", [nowMs() + 99_999])
    expect(try liveRows(s) == 2, "twice")
  }
  let s = try Store(path: path, deviceId: "mac")
  expect(try liveRows(s) == 1 && s.recent(limit: 9).first?.text == password, "one at the next open")
  for secret in [true, false] {
    try withKey(nil) { _ = try s.upsert(entry(password, secret: false)) }
    expect(try liveRows(s) == 2, "twice again")
    var id = ""
    try s.run("SELECT id FROM clips WHERE deleted=0 AND sensitive=?", [!secret]) {
      id = s.text($0, 0)!
    }
    expect(try s.setSecret(id: id, secret) != nil, "marked or unmarked")
    expect(try liveRows(s) == 1 && s.recent(limit: 9).first?.text == password, "one row")
    if secret { continue }
    try s.setSecret(id: s.recent(limit: 1)[0].id, true)
  }
}

/// Criterion 5: no key, no plain text, nothing lost, and the user is told once.
@MainActor
private func checkSealNoKey(_ path: String) async throws {
  let s = try Store(path: path, deviceId: "mac")
  let here = try s.upsert(entry(password, secret: true))
  let code = try s.upsert(
    Watcher.build(.init(changeCount: 1, sourceApp: nil, payload: .text("739154", rich: [])))!)
  let received = "ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI"
  let old = Store.secrets.withLock { $0 }
  Store.secrets.withLock { $0 = nil }
  defer { Store.secrets.withLock { $0 = old } }

  let again = try Store(path: path, deviceId: "mac")
  for id in [here, code] {
    let c = try again.clip(id: id)!
    expect(c.text == nil && c.label == "•••• secret", "listed, masked: \(c.label)")
    expect(try again.setSecret(id: id, false) == nil, "and can't be opened")
  }
  try again.keep(id: code)
  expect(try again.clip(id: code)?.kind == .otp, "nor kept")
  let told = Mutex<[String]>([])
  let capturer = Capturer(store: again) { text in told.withLock { $0.append(text) } }
  for text in [card, "sk_live_abcdefghijkl9f2A"] {
    let saved = await capturer.ingest(
      PasteSnapshot(changeCount: 1, sourceApp: nil, payload: .text(text, rich: [])))
    expect(saved == nil, "not stored")
  }
  expect(
    told.withLock { $0 }
      == ["Secrets aren't being saved: Kopumi can't read its key in the Keychain."], "told once")
  let plain = await capturer.ingest(
    PasteSnapshot(changeCount: 2, sourceApp: nil, payload: .text("plain words", rich: [])))
  expect(plain != nil, "plain copies still are")
  expect((try? again.setSecret(id: plain!.id, true)) == nil, "can't be marked as a secret")
  expect(try again.clip(id: plain!.id)?.text == "plain words", "and stays whole")
  var r = remote("phone-1", received)
  try again.applyRemote(r)
  (r.pinned, r.pinnedAt, r.updatedAt) = (true, r.updatedAt + 5, r.updatedAt + 5)
  try again.applyRemote(r)
  let c = try again.clip(id: r.id)!
  expect(c.sensitive && c.text == nil && c.pinned, "a received one is listed without its text")
  // A new version of one that is sealed here.
  try again.applyRemote(remote(here, password, at: nowMs() + 9000))
  try again.checkpoint()
  let secrets = traces(card, "sk_live_abcdefghijkl9f2A", received, password, "739154")
  expect(onDisk(path, secrets).isEmpty, "nothing readable was written")

  Store.secrets.withLock { $0 = old }
  let unlocked = try Store(path: path, deviceId: "mac")
  expect(try unlocked.clips(ids: [here, code]).map(\.text) == [password, "739154"], "all back")
  expect(try unlocked.upsert(entry(password, secret: true)) == here, "and found by content")
}

/// Criterion 6: sealed with a key that is gone: removed at open, and a new key works.
@MainActor
private func checkSealKeyLost(_ path: String) throws {
  let ids: [String]
  let sealed: Data
  do {
    let s = try Store(path: path, deviceId: "mac")
    ids = try [s.upsert(entry(password, secret: true)), s.upsert(entry("plain", secret: false))]
    sealed = try sealedBytes(s, ids[0])
  }
  try withKey(testKey(2)) {
    let s = try Store(path: path, deviceId: "mac")
    expect(try s.int("SELECT count(*) FROM clips WHERE id='\(ids[0])'") == 0, "removed")
    expect(onDisk(path, [sealed]).isEmpty, "from the files too")
    expect(try s.clip(id: ids[1])?.text == "plain", "only that")
    let new = try s.upsert(entry(password, secret: true))
    expect(try s.clip(id: new)?.text == password, "the new key works")
  }
}

/// The key is made once and never replaced; no other Keychain item is touched.
private func checkHistoryKeychain() {
  let service = "test.\(UUID())"
  let keys = SyncKeychain(service: service)
  let q =
    [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service,
      kSecAttrAccount: "historyKey",
    ] as [CFString: Any]
  defer { SecItemDelete(q as CFDictionary) }
  guard let one = keys.historyKey() else {
    return print("keychain: not available, check skipped")
  }
  var stored: AnyObject?
  SecItemCopyMatching(q.merging([kSecReturnData: true]) { $1 } as CFDictionary, &stored)
  expect((stored as? Data)?.count == 32, "32 bytes")
  let two = keys.historyKey()
  let other = SyncKeychain(service: service).historyKey()
  expect(two == one && other == one, "one key")
}
