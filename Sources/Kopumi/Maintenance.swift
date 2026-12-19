// Database hygiene (T09): incremental auto-vacuum, budgeted idle maintenance (tombstone purge,
// FTS optimize, shredding freed pages, WAL truncate, weekly quick_check), storage stats and
// corruption self-repair.
import AppKit
import SQLite3
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// Monotonic milliseconds (maintenance budgets; never the wall clock).
func uptimeMs() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

extension Store {
  // MARK: - Deletion (here, with the shredding it ends in)

  /// Deletes everything except pinned clips (tombstones keep ids for future sync), then shreds
  /// what it can in 50 ms; idle maintenance finishes the rest.
  /// `upToRowid`/`usedUpTo` (T18): only the rows there were at the clear, minus the ones copied
  /// (or received) again inside its undo window (`Store.hidden` keep, read here at the last moment).
  func clearHistory(now: Int64 = nowMs(), upToRowid: Int64 = .max, usedUpTo: Int64 = .max) throws {
    let keep = Self.hidden.withLock { $0.clear?.keep } ?? []
    let except = keep.isEmpty ? "" : " AND id NOT IN (\(Self.literals(keep)))"
    try tombstone(
      where: "deleted=0 AND pinned=0 AND rowid <= ? AND lastUsedAt <= ?\(except)",
      [upToRowid, usedUpTo], now: now)
    try wipeSuggestions(all: false)  // T24: per-clip rows went with their clips (v9 triggers)
    try shred()
  }

  /// Hard-deletes expired secrets (they never sync) and tombstones clips beyond `maxItems`.
  /// Retention is per device, so these tombstones stay local (a phone keeping 500 clips must not
  /// delete a Mac's 5000).
  /// `maxAgeDays` (T27, Forget.swift): age retention too, local in the same way.
  func prune(maxItems: Int, maxAgeDays: Int = 0, now: Int64 = nowMs()) throws {
    try dropExpiredSecrets(now: now)
    try tombstone(
      where: """
        id IN (SELECT id FROM clips WHERE deleted=0 AND pinned=0 ORDER BY lastUsedAt DESC LIMIT -1 OFFSET ?)
        """, [maxItems], now: now, sync: false)
    try pruneByAge(days: maxAgeDays, now: now)
  }

  /// Hard-deletes expired secrets (on every capture, so a re-copy starts fresh) and shreds them:
  /// secure_delete zeroes freed pages, the FTS trigger drops the index row, a checkpoint the WAL.
  func dropExpiredSecrets(now: Int64 = nowMs()) throws {
    try run("DELETE FROM clips WHERE sensitive=1 AND expiresAt < ?", [now])
    guard sqlite3_changes(db) > 0 else { return }
    try run("DELETE FROM blobs WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
    try run("DELETE FROM embeddings WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
    try shred()
  }

  /// Deletes one clip here and on other devices. A tombstone stays as it is (a local-only prune
  /// one must never become pending).
  func delete(id: String, now: Int64 = nowMs()) throws {
    try tombstone(where: "id=? AND deleted=0", [id], now: now)
  }

  /// `sync: false` = local-only (localOnly=1, never pushed); `maintain` purges those at once and
  /// synced ones after 90 days.
  /// Stamped like any edit (Store.stamped): `max(next, updatedAt + 1)`.
  func tombstone(where cond: String, _ args: [Any?], now: Int64, sync: Bool = true) throws {
    try stamped(
      """
      UPDATE clips SET deleted=1, text=NULL, title=NULL, meta=NULL, ocr=NULL, pixelKey=NULL,
        contentHash='deleted:' || id, updatedAt=max(?, updatedAt + 1), dirty=?, localOnly=? WHERE \(cond)
      """, [sync, !sync] + args, now: now)
    try run("DELETE FROM blobs WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
    try run("DELETE FROM embeddings WHERE clipId NOT IN (SELECT id FROM clips WHERE deleted=0)")
  }
}

extension Store {
  static let tombstoneKeepMs: Int64 = 90 * 24 * 3600 * 1000
  static let quickCheckKey = "maintenance.quickCheck"
  static let reindexPendingKey = "maintenance.reindexPending"
  var repairMarker: String { path + ".needs-repair" }

  /// One time per database: switch to incremental auto-vacuum (needs a VACUUM, outside any
  /// transaction, with no other connection open: Store's first init at launch). Skipped, and tried
  /// again next launch, when free disk is under 2× the file.
  func enableIncrementalVacuum() throws {
    guard try int("PRAGMA auto_vacuum") != 2 else { return }
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    let free =
      (try? URL(fileURLWithPath: path).deletingLastPathComponent()
        .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage) ?? 0
    guard Int64(free) > Int64(size) * 2 else {
      print("auto_vacuum: skipped, \(free) bytes free for a \(size)-byte database")
      return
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
    print("auto_vacuum: incremental after a \(uptimeMs() - t0) ms VACUUM (\(size) bytes)")
  }

  func int(_ sql: String) throws -> Int64 {
    var n: Int64 = 0
    try run(sql) { n = sqlite3_column_int64($0, 0) }
    return n
  }

  /// Returns freed pages to the filesystem (secure_delete zeroed them already) in ≤ 50 ms steps
  /// until none are left or `done()` says stop.
  func incrementalVacuum(until done: () -> Bool) throws {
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

  /// Right after Clear History or an expired secret: 50 ms of vacuum, then the WAL is emptied.
  func shred() throws {
    let t0 = uptimeMs()
    try incrementalVacuum { uptimeMs() - t0 >= 50 }
    try checkpoint()
  }

  /// Idle maintenance, each step only while the budget lasts (and `stop()` is false). `full`
  /// (Compact now) also runs quick_check now. Returns the steps it ran, for checks and the log.
  @discardableResult
  func maintain(
    budgetMs: Int, full: Bool = false, now: Int64 = nowMs(), clock: () -> Int64 = uptimeMs,
    stop: () -> Bool = { false }
  ) throws -> [String] {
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
  func storage() throws -> (total: Int64, images: Int64, reclaimable: Int64) {
    let page = try int("PRAGMA page_size")
    return (
      try int("PRAGMA page_count") * page,
      try int("SELECT coalesce(sum(length(data)), 0) FROM blobs"),
      try int("PRAGMA freelist_count") * page
    )
  }

  /// Opens the history, repairing it when it can't be opened or the last quick_check failed: the
  /// file (and its WAL) moves aside as `<name>.corrupt-<ts>` (only the newest kept), what's
  /// readable is copied back with VACUUM INTO, else a fresh database starts. Sync cursors are
  /// dropped either way, so everything is pulled again from the relay.
  static func openRepairing(path: String, deviceId: String) throws -> (store: Store, repaired: Bool)
  {
    let fm = FileManager.default
    let marker = path + ".needs-repair"
    if !fm.fileExists(atPath: marker) {
      do { return (try Store(path: path, deviceId: deviceId), false) } catch let e as DBError
        where e.isCorrupt
      {}  // damaged: repair below; anything else (busy, disk, permissions) is rethrown
    }
    print("history database is damaged, repairing")
    let dir = (path as NSString).deletingLastPathComponent
    let name = (path as NSString).lastPathComponent
    for old in (try? fm.contentsOfDirectory(atPath: dir)) ?? []
    where old.hasPrefix(name + ".corrupt-") {
      try? fm.removeItem(atPath: dir + "/" + old)
    }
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
    let store: Store
    if let salvaged = try? Store(path: path, deviceId: deviceId),
      (try? salvaged.int("SELECT count(*) FROM clips")) != nil
    {
      store = salvaged
    } else {
      for ext in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: path + ext) }
      store = try Store(path: path, deviceId: deviceId)
    }
    try store.reindex()
    try store.deleteKV(prefix: "cursor:")
    return (store, true)
  }
}

/// Runs `Store.maintain` about every 6 h when macOS says the Mac is idle enough, never while the
/// ⌘V panel is open (it stops between steps if the panel opens), always on the Capturer.
enum Maintenance {
  /// Set by the panel; read off the main thread.
  static let panelOpen = Atomic<Bool>(false)
  @MainActor private static var activity: NSBackgroundActivityScheduler?

  @MainActor static func schedule(_ capturer: Capturer) {
    let a = NSBackgroundActivityScheduler(identifier: "com.daliys.kopumi.maintenance")
    a.repeats = true
    a.interval = 6 * 3600
    a.tolerance = 3600
    a.qualityOfService = .utility
    nonisolated(unsafe) let sched = a  // shouldDefer is documented thread-safe
    a.schedule { completion in
      guard !sched.shouldDefer, !panelOpen.load(ordering: .relaxed) else {
        completion(.deferred)
        return
      }
      let stop = { @Sendable in sched.shouldDefer || panelOpen.load(ordering: .relaxed) }
      Task {
        await capturer.maintain(budgetMs: 2000, stop: stop)
        completion(stop() ? .deferred : .finished)  // interrupted: retry soon, not in 6 h
      }
    }
    activity = a
  }
}

/// "44 MB · images 31 MB · 10 MB reclaimable" + Compact now (shreds freed pages, shrinks the file).
struct StorageRow: View {
  let capturer: Capturer
  @State private var line = "…"
  @State private var compacting = false

  var body: some View {
    LabeledContent("Storage") {
      HStack {
        Text(line).monospacedDigit().foregroundStyle(.secondary)
        compactButton
      }
    }
    .task { await refresh() }
  }

  private var compactButton: some View {
    Button(compacting ? "Compacting…" : "Compact Now") {
      compacting = true
      Task {
        await capturer.maintain(budgetMs: .max, full: true)
        await refresh()
        compacting = false
      }
    }
    .disabled(compacting)
  }

  private func refresh() async {
    guard let s = await capturer.storage() else { return }
    let fmt = ByteCountFormatter()
    fmt.allowsNonnumericFormatting = false  // "0 KB", not "Zero KB"
    let f = { fmt.string(fromByteCount: $0) }
    line = "\(f(s.total)) · images \(f(s.images)) · \(f(s.reclaimable)) reclaimable"
  }
}
