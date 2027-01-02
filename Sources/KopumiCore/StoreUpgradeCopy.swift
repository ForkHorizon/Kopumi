// F4: a history of a newer version is refused, and an older one is copied before it is upgraded. The
// copy, `<database>.before-upgrade`, holds no secret and can be put back (`restoreUpgradeCopy`); the
// newer file then stays next to it as `<database>.newer-<seconds>`. Both go after 7 days, or when the
// user deletes a clip: what was deleted must not live on in them.
import Foundation
import SQLite3
import Synchronization

/// Why a history wasn't opened. Nothing in it was changed.
public enum Refused: Sendable {
  /// A newer Kopumi changed it.
  case newer
  /// Only the app may upgrade it, not an extension.
  case needsApp
  /// It couldn't be copied first.
  case noCopy
}

extension DBError {
  fileprivate init(_ refused: Refused, _ message: String) {
    self.init(message: message)
    self.refused = refused
  }
}

extension Store {
  static let copySuffix = ".before-upgrade"
  private static let newerSuffix = ".newer-"
  /// What a crash may leave. The first holds secrets for a moment.
  private static let partSuffixes = [
    copySuffix + "-full", copySuffix + "-clean", restoringSuffix,
  ]
  private static let restoringSuffix = ".restoring"

  /// The last upgrade ran without a copy: the history is damaged and couldn't be copied whole.
  public static let upgradedUncopied = Mutex(false)

  /// Checks set this: free disk in bytes.
  @TaskLocal public static var freeDisk: Int64?

  /// The database's size with its WAL, and the free disk next to it.
  static func room(for path: String) -> (size: Int64, free: Int64) {
    let size = ["", "-wal"].reduce(Int64(0)) {
      $0 + ((try? FileManager.default.attributesOfItem(atPath: path + $1)[.size] as? Int64) ?? 0)
    }
    if let freeDisk { return (size, freeDisk) }
    // The first counts what macOS would clear for us, but is 0 on some disks.
    let v = try? URL(fileURLWithPath: path).deletingLastPathComponent().resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
    ])
    return (
      size,
      max(v?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v?.volumeAvailableCapacity ?? 0))
    )
  }

  // MARK: - At open

  /// Reads an existing file without changing it: closing a writable connection could move the WAL into
  /// the database. Only one that a crash left half-written outside WAL mode needs that.
  static func look(_ path: String) throws -> Store {
    do {
      let s = try Store(raw: path, flags: SQLITE_OPEN_READONLY)
      _ = try s.int("PRAGMA user_version")
      return s
    } catch let e as DBError where [SQLITE_READONLY, SQLITE_CANTOPEN].contains(e.code) {
      return try Store(raw: path)
    }
  }

  func refuseNewer(than version: Int) throws {
    let here = try int("PRAGMA user_version")
    guard here > version else { return }
    throw DBError(
      .newer,
      "This history was changed by a newer Kopumi (format \(here), this version reads up to "
        + "\(version)). Install the newer version again.")
  }

  /// Before a writing open: refuses what this build must not touch, and copies what it will upgrade.
  static func prepareUpgrade(_ path: String, to version: Int, allowed: Bool) throws {
    let fm = FileManager.default
    guard path != ":memory:" else { return }
    // A restore that a crash ended before its last step.
    if !fm.fileExists(atPath: path), fm.fileExists(atPath: path + restoringSuffix) {
      try move(path + restoringSuffix, to: path)
    }
    guard fm.fileExists(atPath: path) else { return }
    let file = try look(path)
    try file.refuseNewer(than: version)
    let old = try file.int("PRAGMA user_version") < version && file.hasTable("clips")
    guard allowed || !old else {
      throw DBError(.needsApp, "Open the Kopumi app once to finish the update.")
    }
    removeParts(of: path)
    dropCopies(of: path, olderThan: 0, now: nowMs())
    if old { try file.copyForUpgrade() }
  }

  private func hasTable(_ name: String) throws -> Bool {
    var found = false
    try run("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [name]) { _ in
      found = true
    }
    return found
  }

  // MARK: - Making the copy

  /// In two steps, so that the file that stays never held a secret: everything, then that without the
  /// secrets, written anew. It takes the old copy's place only once it is complete. A damaged history
  /// is upgraded without one: the upgrade may not touch that page, and a repair would lose all the rest.
  private func copyForUpgrade() throws {
    let (full, clean) = (path + Self.copySuffix + "-full", path + Self.copySuffix + "-clean")
    Self.upgradedUncopied.withLock { $0 = false }
    defer { Self.removeParts(of: path) }
    do {
      guard try int("SELECT EXISTS(SELECT 1 FROM clips WHERE deleted=0)") == 1 else { return }
      let (size, free) = Self.room(for: path)
      guard free > size * 2 else {
        let need = ByteCountFormatter.string(fromByteCount: size * 2, countStyle: .file)
        throw DBError(message: "It needs \(need) of free disk space.")
      }
      try vacuum(into: full)
      do {
        let copy = try Store(raw: full)
        try copy.removeSecrets()
        try copy.vacuum(into: clean)
      }
      try Self.flush(clean)
      try Self.move(clean, to: path + Self.copySuffix)
    } catch {
      if isDamaged(error) {
        print("upgrade copy: none, the history is damaged:", error)
        Self.upgradedUncopied.withLock { $0 = true }
        return
      }
      throw DBError(
        .noCopy,
        "Kopumi couldn't copy your history before updating it, so it wasn't updated. "
          + error.localizedDescription)
    }
  }

  /// Whether this file is why copying it failed. The error alone doesn't tell: SQLite says "disk is full"
  /// for a page number that is far too high.
  private func isDamaged(_ error: Error) -> Bool {
    if (error as? DBError)?.isCorrupt == true { return true }
    var state = ""
    do { try run("PRAGMA quick_check(1)") { state = self.text($0, 0) ?? "" } } catch {
      guard let e = error as? DBError else { return false }
      return e.isCorrupt || e.code & 0xFF == SQLITE_IOERR  // a part of the disk that can't be read
    }
    return state != "ok"
  }

  private func vacuum(into file: String) throws {
    try run("VACUUM INTO ?", [file])
  }

  /// Every trace of a secret, in the temporary file. Without the triggers: they would take rows out of a
  /// search index that no longer matches (a VACUUM renumbers rows). That index is emptied; the next open
  /// fills it.
  private func removeSecrets() throws {
    // Thrown away whatever happens: no journal, which would hold secrets too.
    try exec("PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF; PRAGMA secure_delete=ON")
    var triggers: [(name: String, sql: String)] = []
    try run("SELECT name, sql FROM sqlite_master WHERE type='trigger'") {
      triggers.append((self.text($0, 0)!, self.text($0, 1)!))
    }
    for t in triggers { try run("DROP TRIGGER \"\(t.name)\"") }
    // Pairing links hold the sync key; before v3 they weren't secrets.
    let secret = "sensitive=1 OR coalesce(text, '') LIKE 'kopumi://pair?%'"
    if try hasTable("kv") {
      try exec(
        """
        DELETE FROM kv WHERE EXISTS
          (SELECT 1 FROM clips WHERE (\(secret)) AND instr(kv.key, clips.id) > 0);
        """)
    }
    try exec("DELETE FROM clips WHERE \(secret)")
    let live = "(SELECT id FROM clips WHERE deleted=0)"
    var tables: [String] = []
    try run(
      """
      SELECT m.name FROM sqlite_master m JOIN pragma_table_info(m.name) c
        WHERE m.type='table' AND c.name='clipId'
      """
    ) { tables.append(self.text($0, 0)!) }
    for t in tables { try exec("DELETE FROM \(t) WHERE clipId NOT IN \(live)") }
    for t in ["clips_fts", "clips_tri"] where try hasTable(t) {
      try exec("INSERT INTO \(t)(\(t)) VALUES('delete-all')")
    }
    if try hasTable("kv") {
      // The hash of a text that is no longer a plain clip here may be a secret's by now.
      try exec(
        """
        DELETE FROM kv WHERE key LIKE '\(Self.prunedKey)%';
        DELETE FROM kv WHERE key LIKE 'via:%' AND substr(key, 5) NOT IN \(live);
        DELETE FROM kv WHERE key LIKE 'notSecret:%' AND NOT EXISTS
          (SELECT 1 FROM clips WHERE deleted=0 AND contentHash=substr(kv.key, 11));
        INSERT OR REPLACE INTO kv(key, value) VALUES('\(Self.reindexPendingKey)', '1');
        """)
    }
    for t in triggers { try exec(t.sql) }
  }

  /// On disk before the upgrade starts.
  private static func flush(_ file: String) throws {
    let fd = open(file, O_RDONLY)
    guard fd >= 0 else { throw systemError() }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw systemError() }
  }

  /// In one step, over a file that is there.
  private static func move(_ from: String, to: String) throws {
    guard rename(from, to) == 0 else { throw systemError() }
  }

  private static func systemError() -> DBError {
    DBError(message: String(cString: strerror(errno)))
  }

  // MARK: - Removing it

  /// After a deletion the user asked for.
  public func dropUpgradeCopies() {
    let files = Self.copies(of: path)
    guard !files.isEmpty else { return }
    for f in files { Self.remove(f) }
    try? deleteKV(prefix: Self.prunedKey)
  }

  /// Those older than 7 days, or than `days` if that is less (0: clips are kept forever).
  public func dropUpgradeCopies(olderThan days: Int, now: Int64 = nowMs()) {
    Self.dropCopies(of: path, olderThan: days, now: now)
    if Self.copies(of: path).isEmpty { try? deleteKV(prefix: Self.prunedKey) }
  }

  /// If one holds this content (or can't be read), or `known`. Not for every deletion that arrives: after
  /// a restore everything is pulled again, deletions from long ago too.
  func dropUpgradeCopies(holding id: String, hash: String, or known: Bool = false) {
    let pruned = (try? kv(Self.prunedKey + id)) != nil
    if known || pruned || Self.holds(openCopies(), id, hash) { dropUpgradeCopies() }
  }

  /// + the id of a pruned clip whose content a copy holds.
  private static let prunedKey = "upgradeCopy.pruned:"

  /// Before clips are pruned: a copy may hold their content under another id, that of a twin that gave
  /// way. Their own hash goes now, so this is the last chance to tell for when a deletion of them arrives.
  func noteCopied(where cond: String, _ args: [Any?]) throws {
    guard !Self.copies(of: path).isEmpty else { return }
    var rows: [(id: String, hash: String)] = []
    try run(
      "SELECT id, contentHash FROM clips WHERE deleted=0 AND sensitive=0 AND (\(cond))", args
    ) { rows.append((self.text($0, 0)!, self.text($0, 1)!)) }
    guard !rows.isEmpty else { return }
    let files = openCopies()
    for r in rows where Self.holds(files, r.id, r.hash) { try setKV(Self.prunedKey + r.id, "1") }
  }

  /// The databases among the copies; nil for one that can't be opened.
  private func openCopies() -> [Store?] {
    Self.copies(of: path).filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
      .map { try? Store(raw: $0, flags: SQLITE_OPEN_READONLY) }
  }

  private static func holds(_ files: [Store?], _ id: String, _ hash: String) -> Bool {
    files.contains { file in
      guard let file else { return true }
      var found = false
      do {
        try file.run(
          "SELECT 1 FROM clips WHERE deleted=0 AND (id=? OR contentHash IN (?,?))",
          [id] + storedHashes(hash)
        ) { _ in found = true }
      } catch { return true }
      return found
    }
  }

  private static func dropCopies(of path: String, olderThan days: Int, now: Int64) {
    let keep = Int64(days > 0 ? min(days, 7) : 7) * 86_400_000
    for f in copies(of: path) {
      // A newer file was last written long before it was moved aside: its name says when that was.
      let moved = f.range(of: newerSuffix, options: .backwards).flatMap {
        Int64(f[$0.upperBound...].prefix(while: \.isNumber))
      }
      guard let made = moved.map({ $0 * 1000 }) ?? modified(f) else { continue }
      if now - made > keep { remove(f) }
    }
  }

  /// Every file of the copy and of the newer ones, whole paths.
  private static func copies(of path: String) -> [String] {
    let url = URL(fileURLWithPath: path)
    let (dir, name) = (url.deletingLastPathComponent(), url.lastPathComponent)
    return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
      .filter { $0.hasPrefix(name + copySuffix) || $0.hasPrefix(name + newerSuffix) }
      .map { dir.appending(path: $0).path }
  }

  private static func removeParts(of path: String) {
    for p in partSuffixes {
      for ext in ["", "-journal", "-wal", "-shm"] { remove(path + p + ext) }
    }
  }

  private static func remove(_ file: String) {
    guard FileManager.default.fileExists(atPath: file) else { return }
    do { try FileManager.default.removeItem(atPath: file) } catch { print("upgrade copy:", error) }
  }

  private static func modified(_ file: String) -> Int64? {
    let date = try? FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date
    return date.map { Int64($0.timeIntervalSince1970 * 1000) }
  }

  // MARK: - Going back

  /// When the copy next to this history was made, if there is one that this build can open.
  public static func upgradeCopyDate(path: String) -> Date? {
    let copy = path + copySuffix
    guard let ms = modified(copy), let s = try? Store(raw: copy, flags: SQLITE_OPEN_READONLY),
      let version = try? s.int("PRAGMA user_version"), version <= migrations.count,
      (try? s.int("SELECT count(*) FROM clips")) != nil
    else { return nil }
    return Date(timeIntervalSince1970: Double(ms) / 1000)
  }

  /// Puts the copy in the history's place, with no connection open; the newer file is kept next to it.
  /// The sync cursors go, so that what was copied since comes back from the relay.
  public static func restoreUpgradeCopy(path: String, now: Int64 = nowMs()) throws {
    guard upgradeCopyDate(path: path) != nil else {
      throw DBError(message: "There is no copy that this version of Kopumi can open.")
    }
    let ready = path + restoringSuffix
    removeParts(of: path)
    do {
      try FileManager.default.copyItem(atPath: path + copySuffix, toPath: ready)
      let s = try Store(raw: ready)
      var state = ""
      try s.run("PRAGMA quick_check(1)") { state = s.text($0, 0) ?? "" }
      guard state == "ok" else { throw DBError(message: "The copy is damaged: \(state)") }
      if try s.hasTable("kv") { try s.deleteKV(prefix: "cursor:") }
    } catch {
      removeParts(of: path)
      throw error
    }
    // Its last writes go into it, so that nothing is lost if this ends between two moves.
    try? Store(raw: path).checkpoint()
    let aside = path + newerSuffix + String(now / 1000)
    for ext in ["-wal", "-shm", ""] where FileManager.default.fileExists(atPath: path + ext) {
      try move(path + ext, to: aside + ext)
    }
    remove(path + ".needs-repair")  // said that of the newer file
    try move(ready, to: path)
  }
}
