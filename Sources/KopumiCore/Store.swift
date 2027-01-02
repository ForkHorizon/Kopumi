// SQLite clip store: schema and migrations, upsert, search, enrichment, deletion.
import Foundation
import SQLite3
import UniformTypeIdentifiers

public struct DBError: LocalizedError, Sendable {
  let message: String
  /// SQLite's primary result code (SQLITE_CORRUPT, SQLITE_BUSY, …); 0 when not from SQLite.
  public var code: Int32 = 0
  /// F4: the history was refused before anything in it was changed.
  public var refused: Refused?

  public init(message: String, code: Int32 = 0) {
    self.message = message
    self.code = code
  }
  public var errorDescription: String? { message }
  /// The file itself is damaged (repair it), as opposed to busy, full or unreadable just now.
  var isCorrupt: Bool { code == SQLITE_CORRUPT || code == SQLITE_NOTADB }
}

public func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

/// Time-sortable id (UUIDv7) — globally unique, safe for future sync.
public func uuidv7(now: Int64 = nowMs()) -> String {
  var b = (0..<16).map { _ in UInt8.random(in: 0...255) }
  for i in 0..<6 { b[i] = UInt8(truncatingIfNeeded: now >> (40 - 8 * i)) }
  b[6] = (b[6] & 0x0F) | 0x70
  b[8] = (b[8] & 0x3F) | 0x80
  return NSUUID(uuidBytes: b).uuidString.lowercased()
}

/// One SQLite connection. Rule: one instance per isolation domain (never share an instance across
/// threads): the main thread has one for UI reads, the Capturer actor another for writes. WAL and
/// busy_timeout let them work on the same file at once.
public final class Store: @unchecked Sendable {
  public static let secretMinutesKey = "secretMinutes"
  public static var sensitiveTTL: Int64 { minutes(secretMinutesKey, 10) }
  /// A user setting in minutes, as ms.
  static func minutes(_ key: String, _ fallback: Int) -> Int64 {
    Int64(UserDefaults.standard.object(forKey: key) as? Int ?? fallback) * 60_000
  }
  private(set) var db: OpaquePointer?
  /// The database file (repair and checks find it, its WAL and its markers from here).
  public let path: String
  private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  public let deviceId: String
  /// Checks set this on the Capturer's store: any query on the main thread then fails loudly.
  public var forbidMain = false
  /// Every local version stamp comes from here (T10), shared with the other connection to this file.
  public private(set) var hlc = Hlc(0)

  /// Append-only (frozen by checkMigrationsFrozen): index i upgrades user_version i → i+1. Never change
  /// text, title, ocr, sensitive or deleted in one: a restored copy's search index is empty then (F4).
  public static let migrations = [
    // v1: enrichment (OCR, title, embeddings) + FTS over text/title/ocr
    """
    ALTER TABLE clips ADD COLUMN ocr TEXT;
    ALTER TABLE clips ADD COLUMN enrichedAt INTEGER;
    DROP TRIGGER IF EXISTS clips_fts_ai; DROP TRIGGER IF EXISTS clips_fts_ad; DROP TRIGGER IF EXISTS clips_fts_au;
    DROP TABLE IF EXISTS clips_fts;
    CREATE VIRTUAL TABLE clips_fts USING fts5(
      text, title, ocr, content='clips', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2');
    CREATE TRIGGER clips_fts_ai AFTER INSERT ON clips BEGIN
      INSERT INTO clips_fts(rowid, text, title, ocr) VALUES (new.rowid, new.text, new.title, new.ocr);
    END;
    CREATE TRIGGER clips_fts_ad AFTER DELETE ON clips BEGIN
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr) VALUES ('delete', old.rowid, old.text, old.title, old.ocr);
    END;
    CREATE TRIGGER clips_fts_au AFTER UPDATE OF text, title, ocr ON clips BEGIN
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr) VALUES ('delete', old.rowid, old.text, old.title, old.ocr);
      INSERT INTO clips_fts(rowid, text, title, ocr) VALUES (new.rowid, new.text, new.title, new.ocr);
    END;
    CREATE TABLE embeddings(clipId TEXT PRIMARY KEY, model TEXT NOT NULL, vec BLOB NOT NULL);
    CREATE INDEX embeddings_model ON embeddings(model);
    """,
    // v2: sync — dirty = changed locally since last push; kv = sync cursor etc.
    """
    ALTER TABLE clips ADD COLUMN dirty INTEGER NOT NULL DEFAULT 1;
    CREATE TABLE kv(key TEXT PRIMARY KEY, value TEXT NOT NULL);
    """,
    // v3: secrets and tombstones stay out of the search index. An FTS 'delete' for a row that was
    // never indexed corrupts the index, so every trigger is guarded both ways. Pairing links (they
    // hold the sync key) saved before they counted as secrets are deleted, on every device.
    """
    DROP TRIGGER IF EXISTS clips_fts_ai; DROP TRIGGER IF EXISTS clips_fts_ad; DROP TRIGGER IF EXISTS clips_fts_au;
    DROP TRIGGER IF EXISTS clips_fts_au_old; DROP TRIGGER IF EXISTS clips_fts_au_new;
    CREATE TRIGGER clips_fts_ai AFTER INSERT ON clips WHEN new.sensitive=0 AND new.deleted=0 BEGIN
      INSERT INTO clips_fts(rowid, text, title, ocr) VALUES (new.rowid, new.text, new.title, new.ocr);
    END;
    CREATE TRIGGER clips_fts_ad AFTER DELETE ON clips WHEN old.sensitive=0 AND old.deleted=0 BEGIN
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr) VALUES ('delete', old.rowid, old.text, old.title, old.ocr);
    END;
    CREATE TRIGGER clips_fts_au_old AFTER UPDATE OF text, title, ocr, sensitive, deleted ON clips
      WHEN old.sensitive=0 AND old.deleted=0 BEGIN
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr) VALUES ('delete', old.rowid, old.text, old.title, old.ocr);
    END;
    CREATE TRIGGER clips_fts_au_new AFTER UPDATE OF text, title, ocr, sensitive, deleted ON clips
      WHEN new.sensitive=0 AND new.deleted=0 BEGIN
      INSERT INTO clips_fts(rowid, text, title, ocr) VALUES (new.rowid, new.text, new.title, new.ocr);
    END;
    UPDATE clips SET deleted=1, text=NULL, title=NULL, meta=NULL, ocr=NULL, contentHash='deleted:' || id,
      updatedAt=CAST(strftime('%s','now') AS INTEGER)*1000, dirty=1
      WHERE deleted=0 AND text LIKE 'kopumi://pair?%';
    DELETE FROM embeddings WHERE clipId IN (SELECT id FROM clips WHERE deleted=1);
    """,
    // v4 (T08): a secret is indexed by its synthetic title only; every trigger uses the same CASE, so
    // a 'delete' gets exactly what was indexed. One ordered update trigger: SQLite fires the newer of
    // two first, so v3's pair dropped a row from the index on every update. init reindexes after.
    """
    DROP TRIGGER IF EXISTS clips_fts_ai; DROP TRIGGER IF EXISTS clips_fts_ad;
    DROP TRIGGER IF EXISTS clips_fts_au; DROP TRIGGER IF EXISTS clips_fts_au_old;
    DROP TRIGGER IF EXISTS clips_fts_au_new;
    CREATE TRIGGER clips_fts_ai AFTER INSERT ON clips WHEN new.deleted=0 BEGIN
      INSERT INTO clips_fts(rowid, text, title, ocr) VALUES (new.rowid,
        CASE WHEN new.sensitive THEN NULL ELSE new.text END, new.title,
        CASE WHEN new.sensitive THEN NULL ELSE new.ocr END);
    END;
    CREATE TRIGGER clips_fts_ad AFTER DELETE ON clips WHEN old.deleted=0 BEGIN
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr) VALUES ('delete', old.rowid,
        CASE WHEN old.sensitive THEN NULL ELSE old.text END, old.title,
        CASE WHEN old.sensitive THEN NULL ELSE old.ocr END);
    END;
    CREATE TRIGGER clips_fts_au AFTER UPDATE OF text, title, ocr, sensitive, deleted ON clips BEGIN
      INSERT INTO clips_fts(clips_fts, rowid, text, title, ocr) SELECT 'delete', old.rowid,
        CASE WHEN old.sensitive THEN NULL ELSE old.text END, old.title,
        CASE WHEN old.sensitive THEN NULL ELSE old.ocr END WHERE old.deleted=0;
      INSERT INTO clips_fts(rowid, text, title, ocr) SELECT new.rowid,
        CASE WHEN new.sensitive THEN NULL ELSE new.text END, new.title,
        CASE WHEN new.sensitive THEN NULL ELSE new.ocr END WHERE new.deleted=0;
    END;
    """,
    // v5 (T09): a tombstone only this device has (a prune past the history limit). Maintenance
    // drops these at once; synced ones only after 90 days.
    """
    ALTER TABLE clips ADD COLUMN localOnly INTEGER NOT NULL DEFAULT 0;
    """,
    // v6 (T10): record fields a newer app added (and its higher `v`), as a JSON object, sent back as
    // they came.
    """
    ALTER TABLE clips ADD COLUMN extra TEXT;
    """,
    // v7 (T10): per-field merge. pinnedAt/titleAt: when pinned/title were last set; titleSrc 'auto'
    // or 'user'; lastUsedBy: the device that last copied or pasted the clip.
    """
    ALTER TABLE clips ADD COLUMN pinnedAt INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE clips ADD COLUMN titleAt INTEGER NOT NULL DEFAULT 0;
    ALTER TABLE clips ADD COLUMN titleSrc TEXT;
    ALTER TABLE clips ADD COLUMN lastUsedBy TEXT;
    UPDATE clips SET pinnedAt=updatedAt WHERE pinned=1;
    UPDATE clips SET titleAt=createdAt, titleSrc='auto' WHERE title IS NOT NULL;
    UPDATE clips SET lastUsedBy=deviceId;
    """,
    // v8 (T13): images by their pixels ("WxH:" + SHA-256 of RGBA8 sRGB): the same picture in
    // another container is a re-copy, never a second clip.
    """
    ALTER TABLE clips ADD COLUMN pixelKey TEXT;
    CREATE INDEX clips_pixel ON clips(pixelKey) WHERE pixelKey IS NOT NULL;
    """,
    // v9 (T24): local-only paste learning (Suggest.swift), never dirty, never synced. A clip that
    // is deleted, tombstoned or becomes a secret takes its rows with it, on every path.
    """
    CREATE TABLE usage(clipId TEXT PRIMARY KEY, pastes INTEGER NOT NULL DEFAULT 0, lastPastedAt INTEGER);
    CREATE TABLE affinity(target TEXT NOT NULL, clipId TEXT NOT NULL, score REAL NOT NULL,
      at INTEGER NOT NULL, pastes INTEGER NOT NULL DEFAULT 0, skips INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY(target, clipId));
    CREATE INDEX affinity_clip ON affinity(clipId);
    CREATE TABLE kindAffinity(target TEXT NOT NULL, kind TEXT NOT NULL, score REAL NOT NULL,
      at INTEGER NOT NULL, PRIMARY KEY(target, kind));
    CREATE TRIGGER usage_gone AFTER UPDATE OF deleted, sensitive ON clips
      WHEN new.deleted=1 OR new.sensitive=1 BEGIN
      DELETE FROM usage WHERE clipId=new.id; DELETE FROM affinity WHERE clipId=new.id;
    END;
    CREATE TRIGGER usage_dropped AFTER DELETE ON clips BEGIN
      DELETE FROM usage WHERE clipId=old.id; DELETE FROM affinity WHERE clipId=old.id;
    END;
    """,
    // v10 (T26): normalized text for substring search (Store.searchTextFor, set in Swift on every
    // write of text/title/ocr). A secret or a tombstone never keeps one, whichever path made it.
    // clips_tri (trigram) is created by ensureTrigram: it needs SQLite ≥ 3.43.
    """
    ALTER TABLE clips ADD COLUMN searchText TEXT;
    INSERT OR REPLACE INTO kv(key, value) VALUES('searchText.backfill', '1');
    CREATE TRIGGER clips_st_gone AFTER UPDATE ON clips
      WHEN (new.sensitive=1 OR new.deleted=1) AND new.searchText IS NOT NULL BEGIN
      UPDATE clips SET searchText=NULL WHERE rowid=new.rowid;
    END;
    """,
    copiedAtMigration,  // v11 (T27, Forget.swift)
    actionUsageMigration,  // v12 (T44, StoreActions.swift)
    agentLogMigration,  // v13 (T45, StoreAgentLog.swift)
    pinNameMigration, templateMigration,  // v14, v15 (T47, PinNames.swift)
    sealedMigration,  // v16 (F12, StoreSeal.swift)
  ]

  /// Search index = live clips; a secret by its title only (same CASE as the triggers). Never
  /// 'rebuild': on an external-content table that re-reads every row's text, secrets included.
  static let reindexSQL = """
    INSERT INTO clips_fts(clips_fts) VALUES('delete-all');
    INSERT INTO clips_fts(rowid, text, title, ocr) SELECT rowid,
      CASE WHEN sensitive THEN NULL ELSE text END, title, CASE WHEN sensitive THEN NULL ELSE ocr END
      FROM clips WHERE deleted=0;
    """

  /// Only a connection, whatever the file's version (StoreUpgradeCopy.swift).
  init(raw path: String, deviceId: String = "", flags: Int32 = SQLITE_OPEN_READWRITE) throws {
    self.deviceId = deviceId
    self.path = path
    guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { throw error() }
    sqlite3_busy_timeout(db, 3000)  // the other connection's write: wait, don't fail
    addSourceMatch()  // T33: `from:`
  }

  /// `readOnly` (`Kopumi --diagnostics`): no setup, no migration, never a write. F4: a file of a newer
  /// version is refused; without `upgrade` an older one too. `migrations`: checks play other versions.
  public convenience init(
    path: String, deviceId: String, readOnly: Bool = false, upgrade: Bool = true,
    migrations: [String] = Store.migrations
  ) throws {
    if readOnly {
      try self.init(raw: path, deviceId: deviceId, flags: SQLITE_OPEN_READONLY)
      try refuseNewer(than: migrations.count)
      return
    }
    try Self.prepareUpgrade(path, to: migrations.count, allowed: upgrade)
    try self.init(raw: path, deviceId: deviceId, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
    // auto_vacuum here takes effect on a new file only (an old one: enableIncrementalVacuum).
    // secure_delete=ON (T08). FAST also passes T09's raw-bytes check; ON is kept as the safer one.
    // ponytail: mmap 64 MB, Mac only; a file truncated under the map can SIGBUS.
    #if os(macOS)
      let mmap = 67_108_864
    #else
      let mmap = 0
    #endif
    try exec(
      """
      PRAGMA auto_vacuum=INCREMENTAL;
      PRAGMA secure_delete=ON;
      PRAGMA journal_mode=WAL;
      PRAGMA synchronous=NORMAL;
      PRAGMA temp_store=MEMORY;
      PRAGMA cache_size=-8000;
      PRAGMA mmap_size=\(mmap);
      CREATE TABLE IF NOT EXISTS clips(
        id TEXT PRIMARY KEY,
        createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL, lastUsedAt INTEGER NOT NULL,
        deviceId TEXT NOT NULL, kind TEXT NOT NULL, sourceApp TEXT,
        text TEXT, title TEXT, meta TEXT,
        contentHash TEXT NOT NULL UNIQUE,
        pinned INTEGER NOT NULL DEFAULT 0, sensitive INTEGER NOT NULL DEFAULT 0,
        expiresAt INTEGER, derivedFrom TEXT,
        deleted INTEGER NOT NULL DEFAULT 0);
      CREATE INDEX IF NOT EXISTS clips_recent ON clips(deleted, lastUsedAt DESC);
      CREATE TABLE IF NOT EXISTS blobs(
        clipId TEXT NOT NULL, uti TEXT NOT NULL, data BLOB NOT NULL,
        PRIMARY KEY(clipId, uti));
      """)
    var version = 0
    try run("PRAGMA user_version") { version = Int(sqlite3_column_int($0, 0)) }
    for (i, sql) in migrations.enumerated() where i >= version {
      try exec("BEGIN; \(sql) PRAGMA user_version = \(i + 1); COMMIT;")
    }
    // No index work on a normal launch (the triggers keep it honest; Capturer.checkIndex verifies
    // it later). Only after a migration, which may have changed what belongs in it.
    // The checkpoint flushes the old index (it may hold secrets indexed before v4) out of the WAL.
    // A conversion VACUUM that crashed before its reindex: the index may point at renumbered rows.
    hlc = try Hlc.shared(path: path) { Int64(try kv("hlc") ?? "") ?? 0 }
    try setUpSubstring()  // T26 (Search.swift): may ask for a reindex
    let reindexPending = try kv(Self.reindexPendingKey) != nil
    if version < migrations.count || reindexPending {
      try reindex()
      try setKV(Self.reindexPendingKey, nil)
      try checkpoint()
    }
    // Not fatal: busy, low disk or an I/O error only postpone it to the next launch.
    do { try enableIncrementalVacuum() } catch { print("auto_vacuum: not now:", error) }
    settleSecrets(upgraded: (1..<16).contains(version))  // F12
  }

  deinit { sqlite3_close_v2(db) }

  /// Search index = live, non-secret clips, from scratch. O(history).
  public func reindex() throws {
    try exec("BEGIN; \(Self.reindexSQL) \(Self.trigramOK ? Self.trigramFillSQL : "") COMMIT;")
  }

  /// Insert, or bump the existing row if the same content was copied before. Returns the clip id.
  /// `id`: tests (shared sync vectors) and merges (T18); a new clip gets a fresh UUIDv7 otherwise.
  @discardableResult
  public func upsert(_ c: NewClip, now: Int64 = nowMs(), id: String? = nil) throws -> String {
    let meta =
      c.meta.isEmpty ? nil : String(data: try JSONEncoder().encode(c.meta), encoding: .utf8)
    var id = id ?? uuidv7(now: now)
    let t = hlc.next(now)
    var c = c
    var exposed = false
    try run("BEGIN IMMEDIATE")  // see applyRemote
    do {
      // Same pixels as a live clip: bump it through the conflict path, keep its bytes (T13).
      if let twin = try pixelTwin(c) { (c.contentHash, c.blobs) = (twin, []) }
      let plainHash = c.contentHash
      let sealed = try sealed(&c)  // F12: a secret's text never reaches the file
      try run(
        """
        INSERT INTO clips(id, createdAt, updatedAt, lastUsedAt, deviceId, kind, sourceApp, text, sealed, meta,
                          contentHash, sensitive, expiresAt, derivedFrom, title, lastUsedBy, pixelKey,
                          copiedAt)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(contentHash) DO UPDATE SET
          -- a re-copy is a use here; it only has to beat the old one (a skewed device's version
          -- mustn't push it hours ahead), the row's version grows past any (see Store.stamped)
          lastUsedAt=max(excluded.updatedAt, clips.lastUsedAt + 1),
          updatedAt=max(excluded.updatedAt, clips.updatedAt + 1),
          lastUsedBy=excluded.lastUsedBy, sourceApp=excluded.sourceApp,
          copiedAt=iif(?, clips.copiedAt, excluded.copiedAt),  -- T27: a re-copy; not an edit (A3)
          -- T23: plain text stored before codes counted becomes a code when copied as one (a pinned
          -- twin stays plain, see notSecretApplied; a secret stays masked)
          kind=CASE WHEN excluded.kind='otp' AND clips.sensitive=0 THEN 'otp' ELSE clips.kind END,
          meta=CASE WHEN excluded.kind='otp' AND clips.sensitive=0 THEN NULL ELSE clips.meta END,
          -- once a secret, always a secret (pendingSync skips it), and a secret keeps a TTL
          sensitive=MAX(clips.sensitive, excluded.sensitive),
          expiresAt=CASE WHEN excluded.sensitive=1 THEN excluded.expiresAt
            WHEN clips.sensitive=1 THEN clips.expiresAt END,
          -- a secret's title is the synthetic label (an AI title may quote the secret)
          title=CASE WHEN excluded.sensitive=1 THEN excluded.title ELSE clips.title END,
          dirty=1
        RETURNING id
        """,
        [
          id, t, t, t, deviceId, c.kind.rawValue, c.sourceApp, c.text, sealed, meta, c.contentHash,
          c.sensitive, c.sensitive ? now + (c.kind == .otp ? Self.otpTTL : Self.sensitiveTTL) : nil,
          c.derivedFrom,
          c.sensitive ? c.title : nil, deviceId, c.pixelKey, c.copiedAt ?? now, c.copiedAt != nil,
        ]
      ) { id = self.text($0, 0)! }
      try refreshSearchText(id: id)  // T26
      if c.sensitive { exposed = try sealSecrets(id: id, hash: plainHash) }  // it was a plain clip
      // Never on a secret row: a re-copy of text marked secret by hand still carries its rich text.
      for b in c.blobs {
        try run(
          """
          INSERT OR REPLACE INTO blobs(clipId, uti, data)
            SELECT ?1, ?2, ?3 WHERE NOT EXISTS (SELECT 1 FROM clips WHERE id=?1 AND sensitive=1)
          """, [id, b.uti, b.data])
      }
      try run("COMMIT")
    } catch {
      try? run("ROLLBACK")
      throw error
    }
    try used(t)
    Self.kept(id)  // T18
    if exposed { shredPlain() }
    return id
  }

  /// Takes the stamp `t` (from `hlc.next`) once a row was written with it, and saves the clock.
  func used(_ t: Int64) throws {
    if hlc.used(t) { try saveClock() }
  }

  /// Runs an edit stamped `t = hlc.next(now)` (bound as ?1); the clock moves only if it changed a row.
  /// An edit's version is `max(?1, updatedAt + 1)`: it always grows, even past a clock hours ahead
  /// elsewhere (the relay only takes a greater one), and the edited field's stamp is that version.
  /// A last use only has to beat the old one, `max(?1, lastUsedAt + 1)`: a skewed device's version
  /// mustn't push it hours ahead (it would block auto-copy of every newer clip).
  func stamped(_ sql: String, _ args: [Any?], now: Int64) throws {
    let t = hlc.next(now)
    try run(sql, [t] + args)
    if sqlite3_changes(db) > 0 { try used(t) }
  }

  public func recent(limit: Int, now: Int64 = nowMs()) throws -> [Clip] {
    try search(SearchQuery(""), limit: limit, now: now)
  }

  public func search(_ query: String, limit: Int) throws -> [Clip] {
    try search(SearchQuery(query), limit: limit)
  }

  /// Tier A: keyword search (word-prefix match over text, title, OCR) + filters, newest first.
  /// `search` (Search.swift) appends substring hits below these.
  public func prefixSearch(
    _ q: SearchQuery, limit: Int, now: Int64, textLimit: Int = .max  // see Clip.cut
  ) throws -> [Clip] {
    var from = "clips"
    var conds = [Self.visible]
    var args: [Any?] = [now]
    let words = q.text.split(whereSeparator: \.isWhitespace)
    if !words.isEmpty {
      from = "clips_fts JOIN clips ON clips.rowid = clips_fts.rowid"
      conds.append("clips_fts MATCH ?")
      args.append(
        words.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }.joined(
          separator: " "))
    }
    let linkInside = q.kind == .url && words.isEmpty  // T22: type:url alone (SubItems.swift)
    if let k = q.kind {
      conds.append(linkInside ? Self.kindOrLink : "clips.kind=?")
      args.append(k.rawValue)
    }
    let filters = try filterSQL(q, now: now)  // T25: -type:, app:, days, pinned (Search.swift)
    conds += filters.conds
    args += filters.args
    var out: [Clip] = []
    try run(
      """
      SELECT \(Self.cols) FROM \(from) WHERE \(conds.joined(separator: " AND "))
      ORDER BY clips.pinned DESC, \(linkInside ? Self.linksFirst : "")clips.lastUsedAt DESC LIMIT ?
      """, args + [limit]
    ) { out.append(self.clip($0).cut(to: textLimit)) }
    return out
  }

  public func clip(id: String) throws -> Clip? { try clips(ids: [id]).first }

  /// Live clips for the given ids, in the given order.
  public func clips(ids: [String], now: Int64 = nowMs()) throws -> [Clip] {
    guard !ids.isEmpty else { return [] }
    var byId: [String: Clip] = [:]
    let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
    try run(
      "SELECT \(Self.cols) FROM clips WHERE \(Self.visible) AND id IN (\(marks))",
      [now as Any?] + ids
    ) {
      let c = self.clip($0)
      byId[c.id] = c
    }
    return ids.compactMap { byId[$0] }
  }

  public func blobs(id: String) throws -> [Blob] {
    var out: [Blob] = []
    try run("SELECT uti, data FROM blobs WHERE clipId=?", [id]) { st in
      out.append((self.text(st, 0)!, self.blob(st, 1)))
    }
    return out
  }

  /// Pins or unpins one clip (pinned stay at the top and are never pruned); syncs.
  public func setPinned(id: String, _ pinned: Bool, now: Int64 = nowMs()) throws {
    try stamped(
      """
      UPDATE clips SET pinned=?2, pinnedAt=max(?1, updatedAt + 1), updatedAt=max(?1, updatedAt + 1),
        dirty=1 WHERE id=?3 AND deleted=0
      """, [pinned ? 1 : 0, id], now: now)
  }

  /// A paste or copy from history here: this Mac used it last.
  public func touch(id: String, now: Int64 = nowMs()) throws {
    try stamped(
      """
      UPDATE clips SET lastUsedAt=max(?1, lastUsedAt + 1), lastUsedBy=?2,
        updatedAt=max(?1, updatedAt + 1), dirty=1 WHERE id=?3 AND deleted=0
      """, [deviceId, id], now: now)
  }

  // MARK: - Enrichment

  /// Newest clip that hasn't been through the enricher yet.
  public func nextToEnrich() throws -> (clip: Clip, blobs: [Blob])? {
    var c: Clip?
    try run(
      // An image from another device waits for its picture (QA #25): saveBlob clears enrichedAt.
      """
      SELECT \(Self.cols) FROM clips WHERE deleted=0 AND enrichedAt IS NULL\(Self.notHidden)
        AND NOT (kind='image' AND id NOT IN (SELECT clipId FROM blobs)) ORDER BY lastUsedAt DESC LIMIT 1
      """
    ) {
      c = self.clip($0)
    }
    guard let c else { return nil }
    return (c, c.kind == .image ? try blobs(id: c.id) : [])
  }

  public func saveEnrichment(
    id: String, title: String?, ocr: String?, embedding: (model: String, vector: [Float])?,
    now: Int64 = nowMs()
  ) throws {
    // An auto title is stamped with createdAt (T10): it never overrides a user's title or a newer one
    // from another device, and a new one still goes out (updatedAt grows, dirty).
    let fresh = """
      (?2 IS NOT NULL AND sensitive=0 AND coalesce(titleSrc, 'auto')='auto' AND titleAt<=createdAt AND title IS NOT ?2)
      """
    try stamped(
      """
      UPDATE clips SET ocr=CASE WHEN sensitive=0 THEN ?3 END, enrichedAt=?4,
        updatedAt=CASE WHEN \(fresh) THEN max(?1, updatedAt + 1) ELSE updatedAt END,
        dirty=CASE WHEN \(fresh) THEN 1 ELSE dirty END,
        titleAt=CASE WHEN \(fresh) THEN createdAt ELSE titleAt END,
        titleSrc=CASE WHEN \(fresh) THEN 'auto' ELSE titleSrc END,
        title=CASE WHEN \(fresh) THEN ?2 ELSE title END
      WHERE id=?5 AND deleted=0
      """, [title, ocr, now, id], now: now)
    try refreshSearchText(id: id)  // T26
    if let e = embedding {
      try run(
        """
        INSERT OR REPLACE INTO embeddings(clipId, model, vec)
        SELECT ?, ?, ? WHERE EXISTS (SELECT 1 FROM clips WHERE id=? AND deleted=0 AND sensitive=0)
        """, [id, e.model, e.vector.data, id])
    }
  }

  // MARK: - SQLite plumbing

  static let cols =
    "clips.id, clips.kind, clips.text, clips.title, clips.sourceApp, clips.sensitive, clips.lastUsedAt, clips.pinned, clips.lastUsedBy, "
    + "coalesce(instr(clips.meta, '\"lossy\":\"1\"'), 0) > 0, "
    // T14: only a picture not here yet pays for its thumbnail; json_valid so odd meta never fails a search.
    + "CASE WHEN clips.kind='image' AND NOT EXISTS (SELECT 1 FROM blobs WHERE blobs.clipId=clips.id) "
    + "THEN json_object('t', CASE WHEN json_valid(clips.meta) THEN json_extract(clips.meta, '$.thumb') END, "
    + "'b', CASE WHEN json_valid(clips.meta) THEN CAST(json_extract(clips.meta, '$.bytes') AS TEXT) END) END"
    // T19: 11, 12 last (indexes above unchanged); types ride with the row: no main-thread read
    + ", clips.deviceId, (SELECT group_concat(uti, ' ') FROM blobs WHERE blobs.clipId=clips.id)"
    // T23: 13, 14
    + ", clips.expiresAt, coalesce(instr(clips.meta, '\"pasted\":\"1\"'), 0) > 0"
    // T33: 15, T34: 16, T42: 17
    + ", CASE WHEN json_valid(clips.meta) THEN json_remove(clips.meta, '$.thumb') END, " + ocrBits
    + ", clips.copiedAt, clips.name, clips.template, clips.sealed"  // T47: 18, 19, F12: 20

  /// `cols` 16: bit 0 = a code in the picture, bit 1 = text in it.
  static let ocrBits =
    "CASE WHEN clips.ocr IS NULL THEN 0 ELSE (instr(clips.ocr, char(30)) > 0) "
    + "+ 2 * (instr(clips.ocr, char(30)) <> 1) END"

  public func clip(_ st: OpaquePointer) -> Clip {
    let cloud = cloudMeta(st)
    return Clip(
      id: text(st, 0)!, kind: ClipKind(rawValue: text(st, 1)!) ?? .text,
      text: content(st, text: 2, hash: 0, sealed: 20).text,
      title: text(st, 3), sourceApp: text(st, 4), sensitive: sqlite3_column_int(st, 5) != 0,
      lastUsedAt: sqlite3_column_int64(st, 6), pinned: sqlite3_column_int(st, 7) != 0,
      lastUsedElsewhere: text(st, 8).map { $0 != deviceId } ?? false, lastUsedBy: text(st, 8),
      lossy: sqlite3_column_int(st, 9) != 0, cloud: sqlite3_column_type(st, 10) != SQLITE_NULL,
      thumb: cloud?.t, bytes: cloud?.b.flatMap { Int($0) }, deviceId: text(st, 11),
      blobTypes: Set((text(st, 12) ?? "").split(separator: " ").map(String.init)),
      expiresAt: sqlite3_column_type(st, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(st, 13),
      pasted: sqlite3_column_int(st, 14) != 0, meta: meta(st, 15),
      hasQR: sqlite3_column_int(st, 16) & 1 != 0, hasText: sqlite3_column_int(st, 16) & 2 != 0,
      copiedAt: sqlite3_column_type(st, 17) == SQLITE_NULL ? nil : sqlite3_column_int64(st, 17),
      name: text(st, 18), template: sqlite3_column_int(st, 19) != 0)
  }

  public func text(_ st: OpaquePointer, _ i: Int32) -> String? {
    sqlite3_column_text(st, i).map { _ in String(decoding: blob(st, i), as: UTF8.self) }
  }

  public func blob(_ st: OpaquePointer, _ i: Int32) -> Data {
    let n = Int(sqlite3_column_bytes(st, i))
    return sqlite3_column_blob(st, i).map { Data(bytes: $0, count: n) } ?? Data()
  }

  private func error() -> DBError {
    DBError(message: String(cString: sqlite3_errmsg(db)), code: sqlite3_errcode(db) & 0xFF)
  }

  public func exec(_ sql: String) throws {
    defer { Self.bumpVersion() }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      let e = error()
      sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
      throw e
    }
  }

  public func run(_ sql: String, _ args: [Any?] = [], row: ((OpaquePointer) -> Void)? = nil) throws
  {
    precondition(!(forbidMain && Thread.isMainThread), "DB call on the main thread: \(sql)")
    var st: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let st else { throw error() }
    defer { sqlite3_finalize(st) }
    for (i, arg) in args.enumerated() {
      let idx = Int32(i + 1)
      switch arg {
      case nil: sqlite3_bind_null(st, idx)
      case let v as String: sqlite3_bind_text(st, idx, v, Int32(v.utf8.count), transient)
      case let v as Bool: sqlite3_bind_int(st, idx, v ? 1 : 0)
      case let v as Int64: sqlite3_bind_int64(st, idx, v)
      case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
      case let v as Double: sqlite3_bind_double(st, idx, v)
      case let v as Data:
        v.withUnsafeBytes {
          _ = sqlite3_bind_blob(st, idx, $0.baseAddress, Int32($0.count), transient)
        }
      default: preconditionFailure("unsupported bind type \(type(of: arg))")
      }
    }
    while true {
      switch sqlite3_step(st) {
      case SQLITE_ROW: row?(st)
      case SQLITE_DONE:  // COMMIT is read-only to SQLite, but it makes the writes visible
        if sqlite3_stmt_readonly(st) == 0 || sql.hasPrefix("COMMIT") { Self.bumpVersion() }
        return
      default: throw error()
      }
    }
  }
}
