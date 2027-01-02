// F12: a secret's row has its text in `sealed` and a keyed `contentHash`; its `text` is NULL, so no
// statement that reads `text` can leak it. How rows get there, are found and are read back.
import Foundation
import SQLite3
import Synchronization

extension Store {
  /// v16: a secret's text and unkeyed hash, sealed (SecretBox). A file that held plain ones is written
  /// anew once (`settleSecrets`). `via:<hash>` outlived its clip, and a secret may have that hash.
  static let sealedMigration = """
    ALTER TABLE clips ADD COLUMN sealed BLOB;
    INSERT OR REPLACE INTO kv(key, value)
      SELECT 'secrets.rebuild', '1' WHERE EXISTS (SELECT 1 FROM clips)
        OR EXISTS (SELECT 1 FROM kv WHERE key LIKE 'via:%');
    DELETE FROM kv WHERE key LIKE 'via:%';
    """
  static let rebuildKey = "secrets.rebuild"

  /// The process's one key, for every connection; the app sets it before it opens the store. Nil (the
  /// Keychain is locked or denied): secrets aren't stored, and those here are listed without their text.
  public static let secrets = Mutex<SecretBox?>(nil)
  static var box: SecretBox? { secrets.withLock { $0 } }
  static func needBox() throws -> SecretBox {
    guard let box else { throw NoSecretKey() }
    return box
  }

  /// What a row with this content may have as `contentHash`: always two, for `contentHash IN (?,?)`.
  public static func storedHashes(_ hash: String) -> [String] {
    [hash, box?.keyedHash(hash) ?? hash]
  }

  /// A row's text and unkeyed hash, from the columns they are in. A secret that can't be opened has no
  /// text, and its stored hash.
  func content(_ st: OpaquePointer, text t: Int32, hash h: Int32, sealed s: Int32) -> (
    text: String?, hash: String
  ) {
    if sqlite3_column_type(st, s) != SQLITE_NULL, let c = Self.box?.open(blob(st, s)) { return c }
    return (text(st, t), text(st, h) ?? "")
  }

  /// A picture or a file is its bytes, not its text: one that counts as a secret (a file's name may look
  /// like a password) keeps them and its `meta`, or it couldn't be opened. Only its text is sealed.
  static let isText = "kind NOT IN ('image','files')"

  /// What a secret text keeps of its `meta`: how it came and that it was pasted. The rest is made from
  /// it (`host`, `iso`) or says where it came from.
  static let secretMetaKeys = ["via", "pasted"]
  static let secretMeta = """
    CASE WHEN json_valid(meta) THEN nullif(json_patch('{}', json_object(\(secretMetaKeys
      .map { "'\($0)', json_extract(meta, '$.\($0)')" }.joined(separator: ", ")))), '{}') END
    """

  // MARK: - Writing

  /// Makes `c` what its row will hold, and returns `sealed`: a secret's text goes in there, and the
  /// hash becomes the one this content already has here (a secret marked by hand is copied as plain
  /// text). Throws without a key. Called inside `upsert`'s transaction.
  func sealed(_ c: inout NewClip) throws -> Data? {
    let plain = c.contentHash
    var known: String?
    try run(
      "SELECT contentHash FROM clips WHERE contentHash IN (?,?) ORDER BY sensitive DESC LIMIT 1",
      Self.storedHashes(plain)
    ) { known = self.text($0, 0) }
    c.contentHash = known ?? plain
    guard c.sensitive, let text = c.text else { return nil }
    let box = try Self.needBox()
    (c.contentHash, c.text) = (known ?? box.keyedHash(plain), nil)
    return try box.seal(text, hash: plain)
  }

  /// A remote record's three columns as they are stored. Without a key a secret's text isn't.
  func sealed(_ r: SyncRecord, secret: Bool) throws -> (text: String?, hash: String, sealed: Data?)
  {
    guard secret, let text = r.text else { return (r.text, r.contentHash, nil) }
    guard let box = Self.box else { return (nil, "secret:" + r.id, nil) }
    return (nil, box.keyedHash(r.contentHash), try box.seal(text, hash: r.contentHash))
  }

  /// Leaves nothing readable of every secret (or only `id`, whose unkeyed hash is `hash`): a plain clip
  /// that became one, a row of an older version. Its text is sealed, if there is a key; its rich text,
  /// embedding and meta go. Call in a transaction. True if there was any: then `shredPlain`.
  func sealSecrets(id: String? = nil, hash: String? = nil) throws -> Bool {
    if let id, let hash { dropUpgradeCopies(holding: id, hash: hash) }  // F4: plain in there
    var found = try hash.map(forgetHash) ?? false
    let secrets = "FROM clips WHERE sensitive=1 AND deleted=0 AND (?1 IS NULL OR id=?1)"
    try run("DELETE FROM embeddings WHERE clipId IN (SELECT id \(secrets))", [id])
    try run("DELETE FROM blobs WHERE clipId IN (SELECT id \(secrets) AND \(Self.isText))", [id])
    found = changes() > 0 || found
    try run(
      """
      UPDATE clips SET meta=\(Self.secretMeta)
        WHERE id IN (SELECT id \(secrets) AND \(Self.isText)) AND meta IS NOT \(Self.secretMeta)
      """, [id])
    found = changes() > 0 || found
    guard let box = Self.box else { return found }
    var rows: [(id: String, text: String, hash: String)] = []
    try run(
      """
      SELECT id, text, contentHash FROM clips WHERE sensitive=1 AND deleted=0 AND text IS NOT NULL
        AND (?1 IS NULL OR id=?1)
      """, [id]
    ) { rows.append((self.text($0, 0)!, self.text($0, 1)!, self.text($0, 2)!)) }
    for r in rows {
      let keyed = box.keyedHash(r.hash)
      try freeHash(keyed, for: r.id, sync: false)
      try run(
        "UPDATE clips SET sealed=?, text=NULL, contentHash=? WHERE id=?",
        [try box.seal(r.text, hash: r.hash), keyed, r.id])
      _ = try forgetHash(r.hash)
    }
    return found || !rows.isEmpty
  }

  /// ⌘U's "Not a secret" is kept by the unkeyed hash: not once the content is a secret again. True if
  /// it was there.
  func forgetHash(_ hash: String) throws -> Bool {
    try run("DELETE FROM kv WHERE key=?", [Self.notSecretKey(hash)])
    return changes() > 0
  }

  /// The same content twice, sealed and plain (an older version, or a copy made without the key): the
  /// other row gives way, or the unique `contentHash` would refuse this one.
  func freeHash(_ hash: String, for id: String, sync: Bool) throws {
    var other: String?
    try run("SELECT id FROM clips WHERE contentHash=? AND id<>?", [hash, id]) {
      other = self.text($0, 0)
    }
    if let other { try tombstone(where: "id=?", [other], now: nowMs(), sync: sync) }
  }

  /// After a plain clip became a secret: its words leave the search index (a delete there only marks
  /// them) and its old pages the WAL. Not fatal.
  // ponytail: a copy of the row may stay in the unused part of a page (see `rebuild`); only a VACUUM
  // would take it out, too slow for every ⌘U. The text was on disk in the clear before anyway.
  func shredPlain() {
    do {
      try run("INSERT INTO clips_fts(clips_fts) VALUES('optimize')")
      if Self.trigramOK { try run("INSERT INTO clips_tri(clips_tri) VALUES('optimize')") }
      // contentHash's own index: SQLite leaves copies of moved entries in a page's unused part, which
      // secure_delete doesn't zero. Made anew, its old pages are freed, and those are zeroed.
      try run("REINDEX sqlite_autoindex_clips_2")
      try run("REINDEX kv")  // the same for a hash in there (`forgetHash`)
      try checkpoint()
    } catch { print("shred:", error) }
  }

  // MARK: - At open

  /// Seals what an older version left in the clear, and drops secrets sealed with a key that is gone:
  /// nothing can read them again. Without a key it does neither. Not fatal: the next open tries again.
  /// `upgraded`: the file had an older schema.
  func settleSecrets(upgraded: Bool) {
    do {
      // May hold plain secrets, and what was readable in them was copied back.
      let rebuilding = try kv(Self.rebuildKey) != nil
      if upgraded || rebuilding { Self.removeDamagedCopies(of: path) }
      guard let box = Self.box else { return }
      var plain = false
      var lost: Set<String> = []
      try run("SELECT id, text IS NOT NULL, sealed FROM clips WHERE sensitive=1 AND deleted=0") {
        if sqlite3_column_int($0, 1) != 0 {
          plain = true
        } else if sqlite3_column_type($0, 2) != SQLITE_NULL, box.open(self.blob($0, 2)) == nil {
          lost.insert(self.text($0, 0)!)
        }
      }
      if plain || rebuilding {
        try run("BEGIN IMMEDIATE")
        do {
          _ = try sealSecrets()
          try run("COMMIT")
        } catch {
          try? run("ROLLBACK")
          throw error
        }
        if !rebuilding { shredPlain() }
      }
      if rebuilding, try rebuild("secrets") { try setKV(Self.rebuildKey, nil) }
      if !lost.isEmpty { try drop(where: "id IN (\(Self.literals(lost)))", []) }
    } catch { print("secrets: not now:", error) }
  }
}
