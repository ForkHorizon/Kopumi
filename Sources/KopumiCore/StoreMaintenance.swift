// Database hygiene (T09): deletion and shredding, incremental auto-vacuum, budgeted maintenance,
// storage stats and corruption self-repair. The Mac schedules it in Maintenance.swift.
import Foundation
import SQLite3
import UniformTypeIdentifiers

/// Monotonic milliseconds (maintenance budgets; never the wall clock).
public func uptimeMs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

extension Store {
  // MARK: - Deletion (here, with the shredding it ends in)

  /// Hard-deletes expired secrets (`dropExpiredSecrets`) and tombstones clips beyond `maxItems`.
  /// Retention is per device, so these tombstones stay local (a phone keeping 500 clips must not
  /// delete a Mac's 5000).
  /// `maxAgeDays` (T27, Forget.swift): age retention too, local in the same way, and for F4's copies.
  public func prune(maxItems: Int, maxAgeDays: Int = 0, now: Int64 = nowMs()) throws {
    try dropExpiredSecrets(now: now)
    try tombstone(
      where: """
        id IN (SELECT id FROM clips WHERE deleted=0 AND pinned=0 ORDER BY lastUsedAt DESC LIMIT -1 OFFSET ?)
        """, [maxItems], now: now, sync: false)
    try pruneByAge(days: maxAgeDays, now: now)
    dropUpgradeCopies(olderThan: maxAgeDays, now: now)
  }

  /// Hard-deletes expired secrets (on every capture, so a re-copy starts fresh) and shreds them:
  /// secure_delete zeroes freed pages, the FTS trigger drops the index row, a checkpoint the WAL.
  /// Not the tombstone of another device's clip that still has to go out (`pendingSync`).
  public func dropExpiredSecrets(now: Int64 = nowMs()) throws {
    try drop(
      where: "sensitive=1 AND expiresAt < ? AND NOT (deleted=1 AND dirty=1 AND deviceId<>?)",
      [now, deviceId])
  }

  /// Hard-deletes clips here, without a tombstone, and shreds them.
  func drop(where cond: String, _ args: [Any?]) throws {
    try run("DELETE FROM clips WHERE \(cond)", args)
    guard sqlite3_changes(db) > 0 else { return }
    try run("DELETE FROM blobs WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
    try run("DELETE FROM embeddings WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
    try shred()
  }

  /// Deletes one clip here and on other devices. A tombstone stays as it is (a local-only prune
  /// one must never become pending).
  public func delete(id: String, now: Int64 = nowMs()) throws {
    try tombstone(where: "id=? AND deleted=0", [id], now: now)
    dropUpgradeCopies()  // F4
  }

  /// `sync: false` = local-only (localOnly=1, never pushed); `maintain` purges those at once and
  /// synced ones after 90 days.
  /// Stamped like any edit (Store.stamped): `max(next, updatedAt + 1)`.
  public func tombstone(where cond: String, _ args: [Any?], now: Int64, sync: Bool = true) throws {
    if !sync { try noteCopied(where: cond, args) }  // F4
    try stamped(
      """
      UPDATE clips SET deleted=1, text=NULL, sealed=NULL, title=NULL, meta=NULL, ocr=NULL,
        pixelKey=NULL, contentHash='deleted:' || id, updatedAt=max(?, updatedAt + 1), dirty=?, localOnly=? WHERE \(cond)
      """, [sync, !sync] + args, now: now)
    try run("DELETE FROM blobs WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
    try run("DELETE FROM embeddings WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
  }
}

extension Store {
  static let tombstoneKeepMs: Int64 = 90 * 24 * 3600 * 1000
  public static let quickCheckKey = "maintenance.quickCheck"
  public static let reindexPendingKey = "maintenance.reindexPending"
  public var repairMarker: String { path + ".needs-repair" }

  /// One time per database: switch to incremental auto-vacuum (needs a VACUUM, outside any
  /// transaction, with no other connection open: Store's first init at launch). Skipped, and tried
  /// again next launch, when free disk is under 2× the file.
  func enableIncrementalVacuum() throws {
    guard try int("PRAGMA auto_vacuum") != 2 else { return }
    _ = try rebuild("auto_vacuum")
  }

  /// Writes the whole file anew with a VACUUM. Also the only way to be sure that a changed row's old
  /// text is gone (F12): secure_delete zeroes what is freed, but when SQLite moves rows between pages
  /// it may leave copies in a page's unused part. False if there isn't enough free disk.
  func rebuild(_ why: String) throws -> Bool {
    let (size, free) = Self.room(for: path)
    guard free > size * 2 else {
      print("\(why): skipped, \(free) bytes free for a \(size)-byte database")
      return false
    }
    let t0 = uptimeMs()
    // VACUUM may renumber rowids and the FTS index is keyed by them: reindex after, even after a crash.
    try setKV(Self.reindexPendingKey, "1")
    try run("PRAGMA auto_vacuum=INCREMENTAL")
    try run("PRAGMA temp_store=FILE")  // VACUUM's temporary copy: on disk, not in RAM
    defer { try? run("PRAGMA temp_store=MEMORY") }
    try run("VACUUM")
    try reindex()
    try setKV(Self.reindexPendingKey, nil)
    try checkpoint()
    print("\(why): a \(uptimeMs() - t0) ms VACUUM (\(size) bytes)")
    return true
  }

  /// Live clips a prune could remove (pinned ones never are).
  public func liveCount() throws -> Int {
    Int(try int("SELECT count(*) FROM clips WHERE deleted=0 AND pinned=0"))
  }

  /// Rows the last statement changed.
  func changes() -> Int { Int(sqlite3_changes(db)) }

  public func int(_ sql: String) throws -> Int64 {
    var n: Int64 = 0
    try run(sql) { n = sqlite3_column_int64($0, 0) }
    return n
  }

  /// Returns freed pages to the filesystem (secure_delete zeroed them already) in ≤ 50 ms steps
  /// until none are left or `done()` says stop.
  public func incrementalVacuum(until done: () -> Bool) throws {
    guard try int("PRAGMA auto_vacuum") == 2 else { return }  // else it frees nothing: no spin
    var pages: Int64 = 64
    var left = try int("PRAGMA freelist_count")
    while left > 0, !done() {
      let t0 = uptimeMs()
      try run("PRAGMA incremental_vacuum(\(pages))")
      let now = try int("PRAGMA freelist_count")
      if now >= left { return }  // no progress
      left = now
      let took = uptimeMs() - t0
      pages = took < 20 ? pages * 2 : took > 50 ? max(8, pages / 2) : pages
    }
  }

  /// Moves the WAL into the database and empties it: deleted text no longer lingers there.
  public func checkpoint() throws {
    var busy = false
    try run("PRAGMA wal_checkpoint(TRUNCATE)") { busy = sqlite3_column_int($0, 0) != 0 }
    // A reader on the other connection: the WAL keeps old pages until the next checkpoint.
    if busy { print("checkpoint: busy, WAL not emptied yet") }
  }

  /// Right after Clear History or an expired secret: 50 ms of vacuum, then the WAL is emptied.
  public func shred() throws {
    let t0 = uptimeMs()
    try incrementalVacuum { uptimeMs() - t0 >= 50 }
    try checkpoint()
  }

  /// Idle maintenance, each step only while the budget lasts (and `stop()` is false). `full`
  /// (Compact now) also runs quick_check now. Returns the steps it ran, for checks and the log.
  @discardableResult
  public func maintain(
    budgetMs: Int, full: Bool = false, now: Int64 = nowMs(), clock: () -> Int64 = uptimeMs,
    stop: () -> Bool = { false }
  ) throws -> [String] {
    dropUpgradeCopies(olderThan: 0, now: now)  // F4
    let t0 = clock()
    func over() -> Bool { clock() - t0 >= Int64(budgetMs) || stop() }
    var done: [String] = []
    func step(_ name: String, _ body: () throws -> Void) throws {
      guard !over() else { return }
      try body()
      done.append(name)
    }
    // Purged in chunks so the budget can stop it. A local-only tombstone (prune) never left this
    // device; a synced one is kept 90 days so slower devices still see the delete.
    let purges: [(String, String, [Any?])] = [
      ("purge local", "deleted=1 AND localOnly=1 AND dirty=0", [Any?]()),
      ("purge synced", "deleted=1 AND dirty=0 AND updatedAt < ?", [now - Self.tombstoneKeepMs]),
    ]
    for (name, cond, args) in purges {
      try step(name) {
        repeat {
          try run(
            "DELETE FROM clips WHERE rowid IN (SELECT rowid FROM clips WHERE \(cond) LIMIT 500)",
            args)
        } while try int("SELECT changes()") == 500 && !over()
      }
    }
    try step("pictures") { try backfillPictures(over: over) }
    try step("fts optimize") { try run("INSERT INTO clips_fts(clips_fts) VALUES('optimize')") }
    // T26: a contentless_delete delete only marks the row; optimize drops its trigrams from the file.
    if Self.trigramOK {
      try step("trigram optimize") {
        try run("INSERT INTO clips_tri(clips_tri) VALUES('optimize')")
      }
    }
    try step("optimize") { try run("PRAGMA optimize") }
    try step("vacuum") { try incrementalVacuum(until: over) }
    try step("checkpoint") { try checkpoint() }
    let last = Int64(try kv(Self.quickCheckKey) ?? "0") ?? 0
    if full || now - last > 7 * 24 * 3600 * 1000 {
      try step("quick_check") {
        var result = "ok"
        do { try run("PRAGMA quick_check(1)") { result = self.text($0, 0) ?? "" } } catch {
          // Busy or interrupted says nothing about the file; only damage does.
          guard (error as? DBError)?.isCorrupt == true else { throw error }
          result = "\(error)"
        }
        if result == "ok" {
          try setKV(Self.quickCheckKey, String(now))
        } else {
          print("maintenance: quick_check says \(result); repairing at next launch")
          FileManager.default.createFile(atPath: repairMarker, contents: nil)
        }
      }
    }
    return done
  }

  /// T13 backfill: up to 20 pictures stored as TIFF before T13 become lossless PNG (the vacuum
  /// after it gives the space back), with their pixel key. Never lossy: a picture whose PNG wouldn't
  /// fit stays TIFF. The row's contentHash is kept: content fields never change once synced.
  /// ponytail: `meta.file` of such a row may still say .tiff (shown only, never pasted by name).
  func backfillPictures(over: () -> Bool) throws {
    var rows: [(id: String, data: Data)] = []
    try run(
      """
      SELECT b.clipId, b.data FROM blobs b JOIN clips c ON c.id = b.clipId
      WHERE b.uti = 'public.tiff' AND c.deleted = 0 AND c.pixelKey IS NULL LIMIT 20
      """
    ) {
      let n = Int(sqlite3_column_bytes($0, 1))
      rows.append((self.text($0, 0)!, Data(bytes: sqlite3_column_blob($0, 1), count: n)))
    }
    for r in rows where !over() {
      let n = ImagePipeline.normalize(r.data)
      if let n, !n.lossy, n.type == .png {
        try run("BEGIN IMMEDIATE")
        do {
          try run("DELETE FROM blobs WHERE clipId=? AND uti='public.tiff'", [r.id])
          try run(
            "INSERT OR REPLACE INTO blobs(clipId, uti, data) VALUES(?,?,?)",
            [r.id, UTType.png.identifier, n.data])
          try run("UPDATE clips SET pixelKey=? WHERE id=?", [n.pixelKey, r.id])
          try run("COMMIT")
        } catch {
          try? run("ROLLBACK")
          throw error
        }
      } else {  // not converted: never picked again ("?" never matches a capture's key)
        try run("UPDATE clips SET pixelKey=? WHERE id=?", [n?.pixelKey ?? "?", r.id])
      }
    }
  }

  /// Settings' storage line: file size, pictures, and free pages a compact would give back.
  public func storage() throws -> (total: Int64, images: Int64, reclaimable: Int64) {
    let page = try int("PRAGMA page_size")
    return (
      try int("PRAGMA page_count") * page,
      try int("SELECT coalesce(sum(length(data)), 0) FROM blobs"),
      try int("PRAGMA freelist_count") * page
    )
  }

  /// The files a repair moved aside.
  static func removeDamagedCopies(of path: String) {
    let (dir, name) = (
      (path as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent
    )
    for old in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    where old.hasPrefix(name + ".corrupt-") {
      try? FileManager.default.removeItem(atPath: dir + "/" + old)
    }
  }

  /// Opens the history, repairing it when it can't be opened or the last quick_check failed: the
  /// file (and its WAL) moves aside as `<name>.corrupt-<ts>` (only the newest kept), what's
  /// readable is copied back with VACUUM INTO, else a fresh database starts. Sync cursors are
  /// dropped either way, so everything is pulled again from the relay.
  public static func openRepairing(path: String, deviceId: String) throws -> (
    store: Store, repaired: Bool
  ) {
    let fm = FileManager.default
    let marker = path + ".needs-repair"
    if fm.fileExists(atPath: marker) {  // F4: not one of a newer version, if that can be read
      if let file = try? look(path) { try file.refuseNewer(than: migrations.count) }
    } else {
      do { return (try Store(path: path, deviceId: deviceId), false) } catch let e as DBError
        where e.isCorrupt
      {}  // damaged: repair below; anything else (busy, disk, permissions) is rethrown
    }
    print("history database is damaged, repairing")
    removeDamagedCopies(of: path)
    let aside = path + ".corrupt-\(Int(Date().timeIntervalSince1970))"
    for ext in ["", "-wal", "-shm"] where fm.fileExists(atPath: path + ext) {
      try fm.moveItem(atPath: path + ext, toPath: aside + ext)
    }
    try? fm.removeItem(atPath: marker)
    var old: OpaquePointer?
    if sqlite3_open_v2(aside, &old, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
      let escaped = path.replacingOccurrences(of: "'", with: "''")
      if sqlite3_exec(old, "VACUUM INTO '\(escaped)'", nil, nil, nil) != SQLITE_OK {
        print("repair: nothing salvaged:", String(cString: sqlite3_errmsg(old)))
      }
    }
    sqlite3_close_v2(old)
    // Before the open: that may refuse for now (F4, no room for the copy), and the next one is no repair.
    try? Store(raw: path).deleteKV(prefix: "cursor:")
    var salvaged: Store?
    do {
      let s = try Store(path: path, deviceId: deviceId)
      _ = try s.int("SELECT count(*) FROM clips")
      salvaged = s
    } catch let e as DBError where e.refused != nil { throw e } catch {
      for ext in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: path + ext) }
    }
    let store = try salvaged ?? Store(path: path, deviceId: deviceId)
    try store.reindex()
    return (store, true)
  }
}
