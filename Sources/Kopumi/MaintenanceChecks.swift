// T09 self-checks: shredding (raw file bytes), incremental auto-vacuum, tombstone purge rules,
// the maintenance budget, the FTS integrity check and corruption self-repair.
import Foundation
import KopumiCore
import SQLite3

@MainActor
func checkMaintenance() throws {
  let dir = checkTemp + "kopumi-t09-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try checkConversion(dir + "/convert.sqlite")
  try checkShred(dir + "/shred.sqlite")
  try checkTombstonePurge(dir + "/purge.sqlite")
  try checkBudget(dir + "/budget.sqlite")
  try checkCompactShrinks(dir + "/compact.sqlite")
  try checkRepair(dir)
  try checkSizeLimit(dir)
  print("maintenance checks passed")
}

/// True if `needle` is anywhere in the database file or its WAL.
private func onDisk(_ path: String, _ needle: String) -> Bool {
  ["", "-wal"].contains { ext in
    FileManager.default.contents(atPath: path + ext)?.range(of: Data(needle.utf8)) != nil
  }
}

/// A database from before T09 (auto_vacuum=NONE) becomes incremental at open; search still works
/// (the VACUUM may renumber rowids, so the index is rebuilt).
@MainActor
private func checkConversion(_ path: String) throws {
  do {
    let s = try Store(path: path, deviceId: "mac")
    for i in 0..<50 { try s.upsert(textClip("convert me \(i)"), now: Int64(i)) }
    try s.clearHistory(now: 60)
    try s.upsert(textClip("survivor after conversion"), now: 61)
  }
  var raw: OpaquePointer?
  expect(sqlite3_open(path, &raw) == SQLITE_OK, "raw open")
  // Also a crash after a VACUUM but before its reindex: the flag set, the index emptied.
  sqlite3_exec(
    raw,
    """
    PRAGMA auto_vacuum=NONE; VACUUM; INSERT INTO clips_fts(clips_fts) VALUES('delete-all');
    INSERT INTO kv(key, value) VALUES('maintenance.reindexPending', '1');
    """, nil, nil, nil)
  var st: OpaquePointer?
  sqlite3_prepare_v2(raw, "PRAGMA auto_vacuum", -1, &st, nil)
  sqlite3_step(st)
  expect(sqlite3_column_int(st, 0) == 0, "set up as a pre-T09 file")
  sqlite3_finalize(st)
  sqlite3_close_v2(raw)
  let s = try Store(path: path, deviceId: "mac")
  expect(try s.int("PRAGMA auto_vacuum") == 2, "converted to incremental")
  expect(try s.kv(Store.reindexPendingKey) == nil, "reindex done")
  expect(
    try s.search("survivor", limit: 9).map(\.text) == ["survivor after conversion"], "search ok")
  try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
  // No spin when vacuum can't free anything (auto_vacuum off): returns at once.
  try s.run("PRAGMA auto_vacuum=NONE")
  try s.run("VACUUM")
  try s.run("CREATE TABLE junk(x); INSERT INTO junk VALUES(zeroblob(100000)); DROP TABLE junk;")
  try s.incrementalVacuum { false }
}

@MainActor
private func checkShred(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  expect(try s.int("PRAGMA auto_vacuum") == 2, "auto_vacuum=INCREMENTAL after open")
  expect(try s.int("PRAGMA secure_delete") == 1, "secure_delete on")
  // Enough rows that the secret's page isn't simply rewritten in place.
  for i in 0..<200 {
    try s.upsert(textClip("filler clip number \(i) " + String(repeating: "x", count: 200)), now: 1)
  }
  let secret = "sk_live_T09shredme\(UUID().uuidString.prefix(8))"
  try s.upsert(textClip(secret, secret: true), now: 2)
  let plain = "plainT09shred\(UUID().uuidString.prefix(8))"
  try s.upsert(textClip(plain + " ordinary words"), now: 3)
  try s.checkpoint()
  expect(!onDisk(path, secret), "a secret is never written as it is (F12, SealChecks.swift)")
  expect(
    onDisk(path, plain) && onDisk(path, plain.lowercased()),
    "written to disk first (row and index term)")
  try s.prune(maxItems: 1000, now: 2 + Store.sensitiveTTL + 1)  // the secret expires
  try s.clearHistory(now: 4)  // and the plain clip is cleared
  try s.maintain(budgetMs: .max, full: true, now: 5)
  expect(!onDisk(path, secret), "nor left behind when it expires")
  expect(!onDisk(path, plain), "cleared clip shredded from .sqlite and -wal")
  expect(!onDisk(path, plain.lowercased()), "and its search-index term")
  expect(try s.int("PRAGMA freelist_count") == 0, "freed pages returned")
}

@MainActor
private func checkTombstonePurge(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  let day: Int64 = 24 * 3600 * 1000
  let now = 200 * day
  let pruned = try s.upsert(textClip("pruned"), now: 1)
  let keep = try s.upsert(textClip("keep"), now: 2)
  try s.prune(maxItems: 1, now: 3)  // "pruned" → local-only tombstone
  expect(
    try s.int("SELECT localOnly FROM clips WHERE id='\(pruned)'") == 1, "prune marks localOnly")
  let old = try s.upsert(textClip("old synced"), now: 4)
  try s.delete(id: old, now: now - 91 * day)
  let recent = try s.upsert(textClip("recent synced"), now: 5)
  try s.delete(id: recent, now: now - 10 * day)
  let dirty = try s.upsert(textClip("old dirty"), now: 6)
  try s.delete(id: dirty, now: now - 91 * day)
  // Pushed: dirty cleared for all but `dirty`.
  try s.markSynced(try s.pendingSync(limit: 99).filter { $0.id != dirty })
  // A remote tombstone for a local-only one: now a synced tombstone (localOnly back to 0).
  let remote = try s.upsert(textClip("remote"), now: 7)
  try s.tombstone(where: "id=?", [remote], now: 8, sync: false)  // as prune does
  expect(try s.int("SELECT localOnly FROM clips WHERE id='\(remote)'") == 1, "local first")
  var r = SyncRecord(id: remote, deviceId: "phone", at: 7, contentHash: "deleted:" + remote)
  (r.updatedAt, r.deleted) = (now - day, true)
  try s.applyRemote(r, now: now)
  expect(
    try s.int("SELECT localOnly FROM clips WHERE id='\(remote)'") == 0, "remote tombstone is synced"
  )

  try s.maintain(budgetMs: .max, now: now)
  let ids = Set(try s.allIds())
  expect(!ids.contains(pruned), "local-only tombstone purged")
  expect(!ids.contains(old), "synced, older than 90 days, not dirty: purged")
  expect(ids.contains(recent), "synced but recent: kept")
  expect(ids.contains(dirty), "dirty (not pushed yet): kept")
  expect(ids.contains(remote), "remote tombstone (1 day old): kept")
  expect(ids.contains(keep), "live clip kept")
  // The launch-time FTS integrity check passes on a healthy index (it throws otherwise).
  try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
}

@MainActor
private func checkBudget(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  var t: Int64 = 0
  let tick = { () -> Int64 in
    t += 100
    return t
  }
  expect(try s.maintain(budgetMs: 0, clock: tick).isEmpty, "no budget: nothing runs")
  t = 0
  expect(
    try s.maintain(budgetMs: 150, clock: tick) == ["purge local"], "stops when the budget runs out")
  expect(try s.maintain(budgetMs: .max, stop: { true }).isEmpty, "stop() (panel open) runs nothing")
  let w: Int64 = 8 * 24 * 3600 * 1000  // over a week after "never"
  let all = try s.maintain(budgetMs: .max, now: w)
  let mark = try s.kv(Store.quickCheckKey)
  expect(all.contains("quick_check") && mark == String(w), "first run checks")
  expect(
    !(try s.maintain(budgetMs: .max, now: w + 1)).contains("quick_check"), "weekly, not every run")
  expect(
    try s.maintain(budgetMs: .max, full: true, now: w + 2).contains("quick_check"),
    "Compact now checks")
}

@MainActor
private func checkCompactShrinks(_ path: String) throws {
  let s = try Store(path: path, deviceId: "mac")
  for i in 0..<20 {
    var c = textClip("image \(i)")
    c.blobs = [("public.png", Data(repeating: UInt8(i), count: 100_000))]
    try s.upsert(c, now: Int64(i))
  }
  try s.checkpoint()
  let before = try s.storage()
  expect(before.images >= 2_000_000, "images counted: \(before.images)")
  try s.run("DELETE FROM blobs")  // like a clear without the built-in shred
  expect(try s.storage().reclaimable > 1_000_000, "freed pages show as reclaimable")
  try s.maintain(budgetMs: .max, full: true)
  let after = try s.storage()
  let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? -1
  expect(
    after.total < before.total / 2 && size < 1_000_000,
    "file shrinks: \(before.total) → \(after.total), \(size)")
  expect(after.reclaimable == 0, "nothing left to reclaim")
}

@MainActor
private func checkRepair(_ dir: String) throws {
  let fm = FileManager.default
  let path = dir + "/repair.sqlite"
  func corrupts() -> [String] {
    ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter {
      $0.hasPrefix("repair.sqlite.corrupt-") && !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm")
    }
  }
  // A failed quick_check leaves a marker; the next open salvages the rows and re-pulls sync.
  do {
    let s = try Store(path: path, deviceId: "mac")
    try s.upsert(textClip("survives"), now: 1)
    try s.setKV("cursor:acct", "42")
    fm.createFile(atPath: s.repairMarker, contents: nil)
  }
  let (salvaged, r1) = try Store.openRepairing(path: path, deviceId: "mac")
  expect(r1, "marker → repaired")
  expect(try salvaged.recent(limit: 9).map(\.text) == ["survives"], "readable rows salvaged")
  expect(try salvaged.search("survives", limit: 9).count == 1, "FTS rebuilt")
  expect(try salvaged.kv("cursor:acct") == nil, "sync cursor dropped: full re-pull")
  expect(!fm.fileExists(atPath: path + ".needs-repair"), "marker cleared")
  expect(corrupts().count == 1, "moved aside: \(corrupts())")

  // Garbage over the header: no crash, a usable empty database, one .corrupt-* kept.
  try salvaged.checkpoint()
  let h = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
  try h.write(contentsOf: Data(repeating: 0xAB, count: 4096))
  try h.close()
  for ext in ["-wal", "-shm"] { try? fm.removeItem(atPath: path + ext) }
  expect((try? Store(path: path, deviceId: "mac")) == nil, "garbage header fails a plain open")
  Thread.sleep(forTimeInterval: 1.1)  // a new timestamp
  let (fresh, r2) = try Store.openRepairing(path: path, deviceId: "mac")
  expect(r2, "garbage → repaired")
  expect(try fresh.recent(limit: 9).isEmpty, "fresh database")
  try fresh.upsert(textClip("works again"), now: 2)
  expect(try fresh.search("works", limit: 9).count == 1, "usable")
  expect(corrupts().count == 1, "at most one .corrupt-* kept: \(corrupts())")
  let (_, r3) = try Store.openRepairing(path: path, deviceId: "mac")
  expect(!r3, "healthy open isn't a repair")
  // Not damage (here: the file can't be opened at all): rethrown, nothing moved aside.
  let missing = dir + "/no-such-dir/x.sqlite"
  expect(
    (try? Store.openRepairing(path: missing, deviceId: "mac")) == nil, "can't-open is rethrown")
  expect(!fm.fileExists(atPath: dir + "/no-such-dir"), "and not repaired")
}

extension Store {
  func allIds() throws -> [String] {
    var out: [String] = []
    try run("SELECT id FROM clips") { out.append(self.text($0, 0)!) }
    return out
  }
}

/// T09: a delete that B purged after 90 days stays deleted when B pulls everything again.
@MainActor
func checkPurgedStaysDeleted(_ a: Sync, _ b: Sync, _ account: SyncAccount) async throws {
  let gone = try a.store.upsert(textClip("deleted, then purged on B"))
  await a.syncNow()
  await b.syncNow()
  try a.store.delete(id: gone)
  await a.syncNow()
  await b.syncNow()
  try b.store.maintain(budgetMs: .max, now: nowMs() + 91 * 24 * 3600 * 1000)
  let purged = try !b.store.allIds().contains(gone)
  precondition(purged, "B purged the old tombstone")
  try b.store.setKV("cursor:" + account.id, "0")
  await b.syncNow()
  let stillGone = try !b.store.recent(limit: 50).map(\.id).contains(gone)
  let healthy = if case .healthy = b.state { true } else { false }
  precondition(stillGone && healthy, "stays deleted after a full re-pull")
}

/// The history size limit: each "when over" choice removes the right clips, never pinned ones,
/// and only locally; archive writes the text and the picture out first.
@MainActor
private func checkSizeLimit(_ dir: String) throws {
  let png = Data(repeating: 7, count: 6000)
  func fresh(_ mode: OnFull) throws -> (Store, image: String, oldText: String, URL) {
    let s = try Store(path: dir + "/size-\(mode.rawValue).sqlite", deviceId: "mac")
    let old = try s.upsert(textClip("oldest text " + String(repeating: "x", count: 900)), now: 1)
    let img = try s.upsert(
      NewClip(
        kind: .image, text: nil, contentHash: "image:big",
        blobs: [("public.png", png)]), now: 2)
    for i in 3..<8 {
      try s.upsert(textClip("text \(i) " + String(repeating: "y", count: 900)), now: Int64(i))
    }
    try s.markSynced(try s.pendingSync(limit: 100))
    return (s, img, old, URL(fileURLWithPath: dir + "/archive-\(mode.rawValue)"))
  }
  for mode in OnFull.allCases {
    let (s, img, old, out) = try fresh(mode)
    let total = try s.historyBytes()
    expect(try s.enforceSize(maxBytes: 0, onFull: mode, archiveDir: out) == 0, "0 = no limit")
    expect(try s.enforceSize(maxBytes: total, onFull: mode, archiveDir: out) == 0, "fits: no-op")
    // remove: the oldest is pinned, so the next one (the picture) goes; media: the picture goes
    // before the older text; archive: the oldest text goes.
    if mode == .remove { try s.setPinned(id: old, true, now: 10) }
    try s.markSynced(try s.pendingSync(limit: 100))
    expect(
      try s.enforceSize(maxBytes: total - 1, onFull: mode, archiveDir: out) == 1, "\(mode): one")
    let ids = try s.recent(limit: 50).map(\.id)
    let gone = mode == .archive ? old : img
    expect(!ids.contains(gone) && ids.count == 6, "\(mode): the right clip went")
    expect(try s.pendingSync(limit: 100).isEmpty, "\(mode): the removal stays local")
    expect(try s.historyBytes() <= total - 1, "\(mode): fits now")
    if mode == .archive {
      let files = try FileManager.default.contentsOfDirectory(atPath: out.path)
      let jsonl = files.first { $0.hasSuffix(".jsonl") }.map { out.appending(path: $0) }
      let text = jsonl.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
      expect(text.contains(old) && text.contains("oldest text"), "archive has the text")
    }
  }
  // Archive writes pictures and files out too (and never secrets).
  let s = try Store(path: dir + "/size-pics.sqlite", deviceId: "mac")
  let img = try s.upsert(
    NewClip(kind: .image, text: nil, contentHash: "image:pic", blobs: [("public.png", png)]), now: 1
  )
  let secret = try s.upsert(textClip("hunter2 secret", secret: true), now: 2)
  let out = URL(fileURLWithPath: dir + "/archive-pics")
  try s.archive([img, secret], to: out)
  let pic = FileManager.default.contents(atPath: out.appending(path: img + ".png").path)
  let all = try FileManager.default.contentsOfDirectory(atPath: out.path)
    .compactMap { try? String(contentsOf: out.appending(path: $0), encoding: .utf8) }.joined()
  expect(pic == png && !all.contains("hunter2"), "picture archived, secret not")
}

/// Purged tombstones stay deleted; the account's relay limits round-trip.
func checkRelayHousekeeping(_ a: Sync, _ b: Sync, _ account: SyncAccount) async throws {
  try await checkPurgedStaysDeleted(a, b, account)
  try await checkRelayLimits(a)
}

/// The relay keeps the account's chosen budget and mode, capped at its own (T: storage limits).
func checkRelayLimits(_ a: Sync) async throws {
  let set = try await a.relayLimits(
    set: RelayLimits(maxBytes: 1 << 20, onFull: "dropOldest"))
  let back = try await a.relayLimits()
  precondition(
    set == back && back.maxBytes == 1 << 20 && back.onFull == "dropOldest" && back.used > 0,
    "relay limits round trip: \(back)")
  let reset = try await a.relayLimits(set: RelayLimits())
  precondition(reset.maxBytes == reset.cap && reset.onFull == "reject", "relay limits reset")
}
