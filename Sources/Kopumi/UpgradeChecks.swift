// F4 self-checks: the copy before an upgrade, what removes it, going back to it, and who may upgrade.
// The next version is played with a migration list that has one more entry. Scratch files only.
import AppKit
import KopumiCore
import SQLite3

private let next = Store.migrations + ["CREATE TABLE f4probe(x);"]
private let thisVersion = Int64(Store.migrations.count)
private let day: Int64 = 86_400_000
private var fm: FileManager { .default }

@MainActor
func checkUpgrades() throws {
  let dir = checkTemp + "kopumi-f4-\(UUID())/"
  try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(atPath: dir) }
  // These move and replace files: never where the real history is, whatever the path says.
  let real = URL(filePath: dir).resolvingSymlinksInPath().path
  precondition(!real.contains("/Application Support/"), "not a scratch folder: \(real)")
  try checkUpgradeCopyMade(dir + "made.sqlite")
  try checkUpgradeCopyNoSecrets(dir)
  try checkUpgradeCopyFails(dir + "fails.sqlite")
  try checkUpgradeDamaged(dir)
  try checkUpgradeCopyNotForNew(dir + "new.sqlite")
  try checkUpgradeCopyDropped(dir)
  try checkUpgradeCopyDroppedPruned(dir)
  try checkUpgradeCopyAge(dir)
  try checkNewerRefused(dir)
  try checkUpgradeRestore(dir + "restore.sqlite")
  try checkUpgradeRestoreRefused(dir + "refused.sqlite")
  try checkUpgradeOnlyByApp(dir + "app.sqlite")
  checkUpgradeAlerts()
  print("upgrade checks passed")
}

private func copyOf(_ path: String) -> String { path + ".before-upgrade" }

/// What is next to the database, without its own WAL and index.
private func beside(_ path: String) throws -> [String] {
  let (dir, name) = (
    (path as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent
  )
  return try fm.contentsOfDirectory(atPath: dir)
    .filter { $0.hasPrefix(name) && ![name, name + "-wal", name + "-shm"].contains($0) }
    .map { String($0.dropFirst(name.count)) }.sorted()
}

private func bytes(_ path: String) -> [Data?] {
  ["", "-wal"].map { fm.contents(atPath: path + $0) }
}

private func version(_ path: String) throws -> Int64 {
  try Store(path: path, deviceId: "look", readOnly: true, migrations: next).int(
    "PRAGMA user_version")
}

/// The live clips that are no secrets, with their pictures.
private func plain(_ s: Store) throws -> [String] {
  try s.recent(limit: 1000).filter { !$0.sensitive }.map { c in
    try "\(c.id) \(c.text ?? "-") "
      + s.blobs(id: c.id).map { "\($0.uti) \($0.data.hashValue)" }
      .joined()
  }.sorted()
}

private func refusal(_ body: () throws -> Void) -> Refused? {
  do { try body() } catch { return (error as? DBError)?.refused }
  return nil
}

private func picture(_ key: String) -> NewClip {
  let data = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
  return NewClip(kind: .image, text: nil, contentHash: key, blobs: [("public.png", data)])
}

/// A history of this version and, opened by the next one, its copy.
@discardableResult
private func upgraded(_ path: String, _ texts: [String] = ["one", "two"]) throws -> [String] {
  let ids = try { () throws -> [String] in
    let s = try Store(path: path, deviceId: "mac")
    return try texts.map { try s.upsert(textClip($0)) }
  }()
  _ = try Store(path: path, deviceId: "mac", migrations: next)
  expect(try beside(path) == [".before-upgrade"], "one copy, nothing else: \(try beside(path))")
  return ids
}

/// Criteria 1 and 3: made before anything is migrated, from the WAL too, with all there was.
@MainActor
private func checkUpgradeCopyMade(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  try s.upsert(textClip("first words"))
  let gone = try s.upsert(textClip("deleted words"))
  try s.upsert(picture("image:f4"))
  try s.delete(id: gone)
  try s.setKV("cursor:a", "7")
  try s.checkpoint()
  let last = "written just before"
  try s.upsert(textClip(last))
  expect(bytes(path)[0]!.range(of: Data(last.utf8)) == nil, "in the WAL only")
  let before = try plain(s)

  let broken = Store.migrations + ["not SQL;"]
  let failed = try? Store(path: path, deviceId: "mac", migrations: broken)
  expect(failed == nil, "an upgrade that fails")
  expect(try version(path) == thisVersion && version(copyOf(path)) == thisVersion, "copied first")
  let made = fm.contents(atPath: copyOf(path))

  let up = try Store(path: path, deviceId: "mac", migrations: next)
  expect(!Store.upgradedUncopied.withLock { $0 }, "nothing to tell")
  expect(try up.int("PRAGMA user_version") == thisVersion + 1 && plain(up) == before, "upgraded")
  expect(try beside(path) == [".before-upgrade"], "one copy: \(try beside(path))")
  expect(made != nil, "the second upgrade found the first's copy")
  // The copy, opened by this version as a restore does.
  let other = path + "-opened"
  try fm.copyItem(atPath: copyOf(path), toPath: other)
  let c = try Store(path: other, deviceId: "mac")
  expect(try c.int("PRAGMA user_version") == thisVersion, "of the old version")
  expect(before.count == 3 && before.contains { $0.contains(last) }, "set up")
  expect(try plain(c) == before, "the same clips, the last one and the picture too")
  expect(try c.search("just before", limit: 9).count == 1, "searchable")
  expect(try c.search("ritten jus", limit: 9).count == 1, "by a part of a word too")
  expect(try c.int("SELECT count(*) FROM clips WHERE deleted=1") == 1, "deletions are kept")
  try c.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
  let triggers = "SELECT count(*) FROM sqlite_master WHERE type='trigger'"
  expect(try c.int(triggers) == s.int(triggers), "its triggers are there")
}

private func raw(_ path: String, _ sql: [String]) {
  var db: OpaquePointer?
  expect(sqlite3_open(path, &db) == SQLITE_OK, "raw open")
  defer { sqlite3_close_v2(db) }
  for q in sql {
    let ok = sqlite3_exec(db, q, nil, nil, nil) == SQLITE_OK
    expect(ok, String(cString: sqlite3_errmsg(db)))
  }
}

/// Criterion 2: nothing of a secret in the copy's bytes, for a file from before F12 (in the clear, with
/// rich text, in the search index of an even older version, in kv) and one of F12 (sealed).
@MainActor
private func checkUpgradeCopyNoSecrets(_ dir: String) throws {
  let (secret, id, hash) = ("Xylophone4hidden", "secret-id-4", "f00dfacef00dface")
  for sealed in [false, true] {
    let path = dir + "secrets-\(sealed).sqlite"
    let fingerprint: Data
    do {
      let s = try Store(path: path, deviceId: "mac")
      for i in 0..<300 {
        try s.upsert(textClip("filler \(i) " + String(repeating: "x", count: (i * 37) % 900)))
      }
      var c = textClip(secret, secret: true)
      c.contentHash = "text:" + hash
      try s.upsert(c, id: id)
      var d = Data()
      try s.run("SELECT sealed FROM clips WHERE id=?", [id]) { d = s.blob($0, 0) }
      fingerprint = d.prefix(40)
      try s.run("INSERT INTO embeddings VALUES(?, 'm', ?)", [id, Data("vector of \(secret)".utf8)])
      try s.run("INSERT INTO blobs VALUES(?, 'public.html', ?)", [id, Data("<b>\(secret)".utf8)])
      try s.run("INSERT INTO usage(clipId, pastes) VALUES(?, 1)", [id])
      for key in ["tpl:\(id):name", "blob:a:\(id)", "notSecret:text:" + hash, "via:text:" + hash] {
        try s.setKV(key, "1")
      }
      try s.setKV("notSecret:text:filler 5 " + String(repeating: "x", count: 185), "1")
      try s.run("INSERT INTO clips_fts(rowid, text) VALUES(99999, ?)", [secret])
      if Store.trigramOK {
        try s.run("INSERT INTO clips_tri(rowid, t) VALUES(99999, ?)", [secret.lowercased()])
      }
    }
    if !sealed {
      raw(
        path,
        [
          "UPDATE clips SET text='\(secret)', contentHash='text:\(hash)' WHERE id='\(id)'",
          "ALTER TABLE clips DROP COLUMN sealed; PRAGMA user_version=15",
        ])
    }
    raw(path, ["PRAGMA wal_checkpoint(TRUNCATE)"])
    let needles = [secret, secret.lowercased(), id, hash].map { Data($0.utf8) } + [fingerprint]
    let was = fm.contents(atPath: path)!
    // the sealed bytes are only in the newer file, and there the text only in what was left of it
    let there = needles.dropLast(sealed ? 0 : 1).filter { was.range(of: $0) == nil }
    expect(there.isEmpty, "\(there.count) not in the file (else this proves nothing)")
    _ = try Store(path: path, deviceId: "mac", migrations: next)
    let copy = fm.contents(atPath: copyOf(path))!
    for n in needles { expect(copy.range(of: n) == nil, "in the copy: \(n as NSData)") }
    expect(copy.range(of: Data("filler 299".utf8)) != nil, "the rest is there")
    expect(try beside(path) == [".before-upgrade"], "no temporary file: \(try beside(path))")
    let c = try Store(path: copyOf(path), deviceId: "mac", readOnly: true)
    expect(try c.int("PRAGMA user_version") == (sealed ? thisVersion : 15), "the old version")
    expect(try c.int("SELECT count(*) FROM clips WHERE sensitive=1") == 0, "no secret rows")
    expect(try c.int("PRAGMA freelist_count") == 0, "written anew without them, not emptied")
    expect(try c.int("SELECT count(*) FROM clips WHERE deleted=0") == 300, "all others")
    let allowed = try c.int("SELECT count(*) FROM kv WHERE key LIKE 'notSecret:%'")
    expect(allowed == 1, "“Not a secret” of a clip that is there is kept: \(allowed)")
  }
}

/// Criterion 4: no copy, no upgrade; and nothing is lost when that happens during a repair.
@MainActor
private func checkUpgradeCopyFails(_ path: String) throws {
  let before: [String]
  do {
    let s = try Store(path: path, deviceId: "mac")
    try s.upsert(textClip("still here"))
    try s.setKV("cursor:a", "7")
    before = try plain(s)
  }
  func fails(_ how: String) throws {
    let why = refusal { _ = try Store(path: path, deviceId: "mac", migrations: next) }
    expect(why == .noCopy, "\(how): the open fails")
    expect(try version(path) == thisVersion, "\(how): not upgraded")
    expect(try plain(Store(path: path, deviceId: "mac", readOnly: true)) == before, "\(how): whole")
  }
  try fm.createDirectory(atPath: copyOf(path) + "/x", withIntermediateDirectories: true)
  try fails("the copy can't be put in place")
  expect(try beside(path) == [".before-upgrade"], "no temporary file: \(try beside(path))")
  try fm.removeItem(atPath: copyOf(path))
  try Store.$freeDisk.withValue(10) { try fails("a full disk") }
  expect(try beside(path).isEmpty, "nothing left: \(try beside(path))")

  // A repair of a file that needs the upgrade too.
  raw(path, ["ALTER TABLE clips DROP COLUMN sealed; PRAGMA user_version=15"])
  fm.createFile(atPath: path + ".needs-repair", contents: nil)
  let why = Store.$freeDisk.withValue(10) {
    refusal { _ = try Store.openRepairing(path: path, deviceId: "mac") }
  }
  expect(why == .noCopy && fm.fileExists(atPath: path), "the repaired file is kept")
  let s = try Store.openRepairing(path: path, deviceId: "mac").store
  expect(try plain(s) == before, "and opened once there is room")
  expect(try s.kv("cursor:a") == nil, "pulling everything again")
}

/// An older file with one damaged page, in the middle of a picture: nothing copies it whole, but all the
/// clips are there. They stay, and the upgrade runs. SQLite calls the last of these a full disk.
@MainActor
private func checkUpgradeDamaged(_ dir: String) throws {
  var x: UInt64 = 1
  let data = Data(
    (0..<400_000).map { _ in
      x = x &* 6_364_136_223_846_793_005 &+ 1
      return UInt8(x >> 56)
    })
  for (i, pointer) in [[0, 0, 0, 0], [0, 255, 255, 255], [255, 255, 255, 255]].enumerated() {
    let path = dir + "damaged-\(i).sqlite"
    let before: [String]
    do {
      let s = try Store(path: path, deviceId: "mac")
      try s.upsert(
        NewClip(kind: .image, text: nil, contentHash: "image:big", blobs: [("public.png", data)]))
      for n in 0..<200 { try s.upsert(textClip("words \(n)")) }
      before = try s.recent(limit: 999).map(\.id)
    }
    raw(path, ["ALTER TABLE clips DROP COLUMN sealed; PRAGMA user_version=15"])
    raw(path, ["PRAGMA wal_checkpoint(TRUNCATE)"])
    var file = fm.contents(atPath: path)!
    let page = file.range(of: data.subdata(in: 200_000..<200_032))!.lowerBound / 4096 * 4096
    file.replaceSubrange(page..<page + 4, with: pointer.map { UInt8($0) })
    try file.write(to: URL(filePath: path))
    for open in ["the upgrade", "the next open"] {
      let (s, repaired) = try Store.openRepairing(path: path, deviceId: "mac")
      let left = try s.recent(limit: 999).map(\.id)
      expect(left == before && !repaired, "\(pointer), \(open): \(left.count) clips of 201")
      expect(try s.int("PRAGMA user_version") == thisVersion, "\(pointer), \(open): upgraded")
      expect(Store.upgradedUncopied.withLock { $0 }, "\(pointer): the user is told")
    }
    expect(try beside(path).isEmpty, "no copy, nothing aside: \(try beside(path))")
  }
}

/// Criterion 5: nothing to go back to, no copy.
@MainActor
private func checkUpgradeCopyNotForNew(_ path: String) throws {
  do {
    let s = try Store(path: path, deviceId: "mac", migrations: next)
    expect(try beside(path).isEmpty, "a new history")
    try s.upsert(textClip("soon gone"))
    try s.clearHistory()
  }
  raw(path, ["DROP TABLE f4probe; PRAGMA user_version=\(thisVersion)"])
  _ = try Store(path: path, deviceId: "mac", migrations: next)
  expect(try beside(path).isEmpty && version(path) == thisVersion + 1, "an empty one")
}

private func deletion(_ id: String) -> SyncRecord {
  var r = SyncRecord(id: id, deviceId: "phone", at: nowMs() + 1000, contentHash: "deleted:" + id)
  r.deleted = true
  return r
}

private func received(_ id: String, _ text: String) -> SyncRecord {
  SyncRecord(
    id: id, deviceId: "phone", at: nowMs() + 1000, text: text, contentHash: "text:" + text)
}

/// What is left of the copies after `body`, with a newer file kept by a restore next to the copy.
private func after(
  _ dir: String, _ how: String, goes: Bool, _ body: (Store, [String]) throws -> Void
) throws {
  let path = dir + "dropped-\(UUID()).sqlite"
  let ids = try upgraded(path, ["one", "two", "three"])
  let newer = ".newer-\(nowMs() / 1000)"
  try fm.copyItem(atPath: path, toPath: path + newer)
  fm.createFile(atPath: path + newer + "-wal", contents: nil)
  let s = try Store(path: path, deviceId: "mac", migrations: next)
  try body(s, ids)
  let left = try beside(path).filter { !$0.hasSuffix("-shm") && !$0.hasSuffix("-wal") }
  expect(left == (goes ? [] : [".before-upgrade", newer]), "after \(how): \(left)")
  let notes = try s.int("SELECT count(*) FROM kv WHERE key LIKE 'upgradeCopy.%'")
  expect(!goes || notes == 0, "after \(how): \(notes) notes left")
}

/// Criterion 6: gone after every deletion the user asked for.
@MainActor
private func checkUpgradeCopyDropped(_ dir: String) throws {
  try after(dir, "Clear History", goes: true) { s, _ in try s.clearHistory() }
  try after(dir, "Forget", goes: true) { s, ids in
    try s.forget([ids[1]], copiedUpTo: nowMs() + 1)
  }
  try after(dir, "deleting a clip", goes: true) { s, ids in try s.delete(id: ids[1]) }
  try after(dir, "⌘⌫", goes: true) { s, ids in
    try s.commitDelete(id: ids[1], usedUpTo: nowMs() + 1)
  }
  try after(dir, "Mark as secret", goes: true) { s, ids in _ = try s.setSecret(id: ids[1], true) }
  try after(dir, "a deletion elsewhere", goes: true) { s, ids in try s.applyRemote(deletion(ids[1]))
  }
  try after(dir, "one of a clip that only the copies still have", goes: true) { s, ids in
    try s.prune(maxItems: 1)
    try s.maintain(budgetMs: .max)
    expect(try s.int("SELECT count(*) FROM clips WHERE id='\(ids[0])'") == 0, "purged here")
    try s.applyRemote(deletion(ids[0]))
  }
  try after(dir, "the same text copied as a secret", goes: true) { s, _ in
    try s.upsert(textClip("two", secret: true))
  }

  try after(dir, "a prune by count", goes: false) { s, _ in
    try s.prune(maxItems: 1)
    expect(try s.liveCount() == 1, "pruned")
  }
  try after(dir, "a prune by size", goes: false) { s, _ in
    let out = URL(filePath: dir + "archive")
    expect(try s.enforceSize(maxBytes: 1, onFull: .remove, archiveDir: out) > 0, "pruned")
  }
  try after(dir, "the same content from another device", goes: false) { s, ids in
    try s.applyRemote(received("0-smaller", "two"))
    expect(try s.clip(id: ids[1]) == nil && s.clip(id: "0-smaller") != nil, "the twin gave way")
    try s.applyRemote(received("zzz-bigger", "one"))
  }
  try after(dir, "a deletion of a clip never seen", goes: false) { s, _ in
    try s.applyRemote(deletion("unknown"))
  }
  try after(dir, "everyday use", goes: false) { s, ids in
    try s.upsert(textClip("a new password", secret: true).with(meta: ["host": "a.example"]))
    try s.upsert(textClip("two"))
    try s.touch(id: ids[0])
    try s.maintain(budgetMs: .max, full: true)
    try s.prune(maxItems: 100, now: nowMs() + Store.sensitiveTTL + 1)  // a secret expires
  }
}

/// Criterion 6, for clips that were pruned here before they were deleted elsewhere.
@MainActor
private func checkUpgradeCopyDroppedPruned(_ dir: String) throws {
  // The copy has the text under an id that was given up, and the one it has now was pruned here.
  for purged in [false, true] {
    try after(dir, "one of a clip that took over one in the copies", goes: true) { s, ids in
      try s.applyRemote(received("0-smaller", "two"))
      expect(try s.clip(id: ids[1]) == nil, "the twin gave way")
      try s.upsert(textClip("newest"), now: nowMs() + 5000)
      try s.prune(maxItems: 1)
      if purged { try s.maintain(budgetMs: .max) }
      expect(try s.liveCount() == 1 && s.clip(id: "0-smaller") == nil, "pruned")
      try s.applyRemote(deletion("0-smaller"))
    }
  }
  try after(dir, "one of a clip pruned and copied again", goes: true) { s, ids in
    try s.prune(maxItems: 0)
    try s.maintain(budgetMs: .max)
    let again = try s.upsert(textClip("two"))
    try s.prune(maxItems: 0)
    try s.maintain(budgetMs: .max)
    try s.applyRemote(deletion(again))
  }
  try after(dir, "a deletion of a pruned clip that no copy has", goes: false) { s, _ in
    let id = try s.upsert(textClip("made since"))
    try s.prune(maxItems: 0)
    try s.applyRemote(deletion(id))
  }
}

/// Criterion 6: after 7 days, or the age limit for clips if that is shorter: at every open, in the
/// maintenance and with a prune.
@MainActor
private func checkUpgradeCopyAge(_ dir: String) throws {
  for (i, old) in [".before-upgrade", ".newer-\(nowMs() / 1000)"].enumerated() {
    let path = dir + "age-\(i).sqlite"
    func make() throws -> Store {
      for f in try beside(path) { try fm.removeItem(atPath: path + f) }
      for ext in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: path + ext) }
      try upgraded(path)
      if i == 1 {
        try fm.moveItem(atPath: copyOf(path), toPath: path + old)
        // what was last written long ago was moved aside today
        try fm.setAttributes(
          [.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: path + old)
      }
      return try Store(path: path, deviceId: "mac", migrations: next)
    }
    let now = nowMs()
    var s = try make()
    try s.maintain(budgetMs: 0, now: now + 7 * day - day / 24)
    try s.prune(maxItems: 100, maxAgeDays: 30, now: now + 7 * day - day / 24)
    expect(try beside(path) == [old], "\(old) is kept for 7 days")
    try s.maintain(budgetMs: 0, now: now + 7 * day + day / 24)
    expect(try beside(path).isEmpty, "\(old) is gone after 7 days")
    s = try make()
    try s.prune(maxItems: 100, maxAgeDays: 1, now: now + day - day / 24)
    expect(try beside(path) == [old], "\(old) is kept for a day")
    try s.prune(maxItems: 100, maxAgeDays: 1, now: now + day + day / 24)
    expect(try beside(path).isEmpty, "\(old) is gone after the age limit")
  }
  // At an open: by the file's own date, and by the one in the name.
  let path = dir + "age-open.sqlite"
  try upgraded(path)
  let eightDaysAgo = Date(timeIntervalSinceNow: -8 * 86_400)
  try fm.copyItem(atPath: path, toPath: path + ".newer-\(Int(eightDaysAgo.timeIntervalSince1970))")
  try fm.setAttributes([.modificationDate: eightDaysAgo], ofItemAtPath: copyOf(path))
  for part in ["-full", "-full-journal", "-clean"] {  // what a crash while copying leaves
    fm.createFile(atPath: copyOf(path) + part, contents: Data("secret".utf8))
  }
  _ = try Store(path: path, deviceId: "mac", migrations: next)
  expect(try beside(path).isEmpty, "gone at the next open: \(try beside(path))")
}

/// Criterion 7: refused and not a byte changed, also with writes in its WAL that nobody moved into the
/// database, and also when it is marked as damaged.
@MainActor
private func checkNewerRefused(_ dir: String) throws {
  let path = dir + "newer.sqlite"
  do {
    let live = try Store(path: dir + "newer-live.sqlite", deviceId: "mac", migrations: next)
    try live.upsert(textClip("moved"))
    try live.checkpoint()
    try live.upsert(textClip("in the WAL"))
    for ext in ["", "-wal"] {
      try fm.copyItem(atPath: live.path + ext, toPath: path + ext)
    }
  }
  let before = bytes(path)
  expect(before[1]!.range(of: Data("in the WAL".utf8)) != nil, "set up")
  func refused(_ how: String, _ body: () throws -> Void) {
    expect(refusal(body) == .newer, "\(how): refused")
    expect(bytes(path) == before, "\(how): not a byte changed")
  }
  refused("an open") { _ = try Store(path: path, deviceId: "mac") }
  refused("read-only") { _ = try Store(path: path, deviceId: "mac", readOnly: true) }
  refused("an extension") { _ = try Store(path: path, deviceId: "mac", upgrade: false) }
  refused("the app") { _ = try Store.openRepairing(path: path, deviceId: "mac") }
  fm.createFile(atPath: path + ".needs-repair", contents: nil)
  refused("a repair") { _ = try Store.openRepairing(path: path, deviceId: "mac") }
  expect(try beside(path) == [".needs-repair"], "nothing added: \(try beside(path))")
  let s = try Store(path: path, deviceId: "mac", migrations: next)
  expect(try s.recent(limit: 9).count == 2, "the newer version still opens it")
}

/// Criterion 8: back to the old version and its clips, and the newer file is kept until a deletion.
@MainActor
private func checkUpgradeRestore(_ path: String) throws {
  do {
    let s = try Store(path: path, deviceId: "mac")
    try s.upsert(textClip("before the upgrade"))
    try s.upsert(picture("image:f4"))
    try s.upsert(textClip("a secret of then", secret: true))
    try s.setKV("cursor:a", "7")
    try s.setKV("upgradeCopy.pruned:x", "1")
  }
  let old: [String]
  do {
    let s = try Store(path: path, deviceId: "mac", migrations: next)
    old = try plain(s)
    try s.upsert(textClip("made since"))
    try s.setKV("cursor:a", "9")
  }
  expect(refusal { _ = try Store(path: path, deviceId: "mac") } == .newer, "refused first")
  expect(Store.upgradeCopyDate(path: path)!.timeIntervalSinceNow > -3600, "a copy to go back to")
  fm.createFile(atPath: path + ".needs-repair", contents: nil)
  try Store.restoreUpgradeCopy(path: path)
  let (s, repaired) = try Store.openRepairing(path: path, deviceId: "mac")
  expect(!repaired, "the newer file's damage isn't the copy's")
  expect(try s.int("PRAGMA user_version") == thisVersion, "the old version")
  expect(try old.count == 2 && plain(s) == old && s.recent(limit: 9).count == 2, "the old clips")
  expect(try s.kv("cursor:a") == nil, "everything is pulled again")
  try s.applyRemote(deletion("x"))
  expect(Store.upgradeCopyDate(path: path) != nil, "also old deletions: the copy stays")
  expect(try s.search("before the", limit: 9).count == 1, "searchable")
  let id = try s.upsert(textClip("goes on"))
  let asides = try beside(path).filter { $0.hasPrefix(".newer-") && !$0.contains("-wal") }
    .filter { !$0.contains("-shm") }
  expect(asides.count == 1, "the newer file is kept: \(try beside(path))")
  do {
    let newer = try Store(
      path: path + asides[0], deviceId: "mac", readOnly: true, migrations: next)
    expect(try newer.search("made since", limit: 9).count == 1, "whole")
  }
  try s.delete(id: id)
  expect(try beside(path).isEmpty, "a deletion removes both: \(try beside(path))")

  // Ended between its last two steps: the next open does the last one, and doesn't start afresh.
  try upgraded(path, ["before the crash"])
  try fm.moveItem(atPath: copyOf(path), toPath: path + ".restoring")
  for ext in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: path + ext) }
  let back = try Store(path: path, deviceId: "mac")
  expect(try back.recent(limit: 9).map(\.text).contains("before the crash"), "finished")
}

/// Nothing is moved when there is no copy that this build can open.
@MainActor
private func checkUpgradeRestoreRefused(_ path: String) throws {
  let long = "a page of its own " + String(repeating: "z", count: 3000)
  try upgraded(path, ["one", long])
  func refused(_ how: String) throws {
    let before = bytes(path)
    let (was, ok) = (try beside(path), (try? Store.restoreUpgradeCopy(path: path)) != nil)
    expect(!ok && bytes(path) == before, "\(how): nothing is moved")
    expect(try beside(path) == was, "\(how): nor left: \(try beside(path))")
  }
  let whole = fm.contents(atPath: copyOf(path))!
  var damaged = whole
  let page = whole.range(of: Data(long.utf8))!.lowerBound / 4096 * 4096
  damaged.replaceSubrange(page..<page + 64, with: Data(repeating: 0xFF, count: 64))
  try damaged.write(to: URL(filePath: copyOf(path)))
  expect(Store.upgradeCopyDate(path: path) != nil, "damage inside shows only when all is read")
  try refused("a copy with a damaged page")
  try whole.write(to: URL(filePath: copyOf(path)))
  raw(copyOf(path), ["PRAGMA user_version=\(thisVersion + 1)"])
  expect(Store.upgradeCopyDate(path: path) == nil, "a copy of a newer version isn't offered")
  try refused("a newer copy")
  try Data("not a database".utf8).write(to: URL(filePath: copyOf(path)))
  expect(Store.upgradeCopyDate(path: path) == nil, "nor a damaged one")
  try refused("a damaged copy")
  try fm.removeItem(atPath: copyOf(path))
  expect(Store.upgradeCopyDate(path: path) == nil, "nor none")
  try refused("no copy")
}

/// Criterion 9: an extension leaves an older file to the app.
@MainActor
private func checkUpgradeOnlyByApp(_ path: String) throws {
  _ = try Store(path: path, deviceId: "mac", upgrade: false).upsert(textClip("a first start"))
  raw(path, ["PRAGMA wal_checkpoint(TRUNCATE)"])
  let before = bytes(path)
  func open(_ upgrade: Bool) -> Refused? {
    refusal { _ = try Store(path: path, deviceId: "mac", upgrade: upgrade, migrations: next) }
  }
  expect(open(false) == .needsApp, "refused")
  expect(try bytes(path) == before && beside(path).isEmpty, "and not changed or copied")
  expect(try open(true) == nil && version(path) == thisVersion + 1, "the app upgrades it")
  expect(open(false) == nil, "then the extension opens it")
}

/// The texts (a modal alert can't be drawn here).
@MainActor
private func checkUpgradeAlerts() {
  let date = Date(timeIntervalSince1970: 1_800_000_000)
  let shown = date.formatted(date: .abbreviated, time: .shortened)
  let a = newerHistoryAlert("format 17", copy: date)
  expect(a.messageText == "Kopumi can't open your history" && a.informativeText == "format 17", "")
  expect(a.buttons.map(\.title) == ["Restore the Copy from \(shown)", "Quit"], "both choices")
  expect(newerHistoryAlert("x", copy: nil).buttons.map(\.title) == ["Quit"], "no copy, no offer")
  let b = restoreCopyAlert(date)
  expect(b.buttons.map(\.title) == ["Restore", "Cancel"], "asked once more")
  expect(
    b.informativeText
      == "Clips copied since \(shown) that didn't sync are lost on this Mac. "
      + "Secrets are not restored.", "what it costs")
}
