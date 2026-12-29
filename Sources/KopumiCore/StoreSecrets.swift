// ⌘U on a clip: "Mark as secret" / "Not a secret" (split out of Store.swift).
import Foundation

extension Store {
  public static func notSecretKey(_ contentHash: String) -> String { "notSecret:" + contentHash }

  /// ⌘U "Not a secret" holds for this content: a new copy isn't flagged (its rich text stays dropped).
  /// T23: so does a pinned clip with the same text as a new code (a pin is never deleted by a TTL).
  public func notSecretApplied(_ c: NewClip) -> NewClip {
    guard c.sensitive,
      (try? kv(Self.notSecretKey(c.contentHash))) != nil || (c.kind == .otp && pinnedTwin(c))
    else { return c }
    var c = c
    c.sensitive = false
    c.title = nil
    if c.kind == .otp { c.kind = .text }  // a code kept with ⌘K (T23) stays a normal clip
    return c
  }

  private func pinnedTwin(_ c: NewClip) -> Bool {
    var found = false
    try? run(
      "SELECT 1 FROM clips WHERE contentHash=? AND pinned=1 AND deleted=0", [c.contentHash]
    ) { _ in found = true }
    return found
  }

  /// ⌘U, one transaction; returns the clip's id afterwards (nil: nothing to change). "Not a secret":
  /// indexed, may sync, its hash allowlisted. "Mark as secret" (text): a local-only copy under a new
  /// id with a TTL and synthetic title; the old id becomes a synced tombstone so other devices drop it.
  // ponytail: always re-keys (whether a row was pushed isn't known); a stray tombstone is harmless.
  @discardableResult
  public func setSecret(id: String, _ secret: Bool, now: Int64 = nowMs()) throws -> String? {
    try run("BEGIN IMMEDIATE")
    do {
      var row: (hash: String, text: String?, app: String?)?
      try run(
        """
        SELECT contentHash, text, sourceApp FROM clips
          WHERE id=? AND deleted=0 AND sensitive=? AND kind NOT IN ('image','files')
        """, [id, !secret]
      ) { row = (self.text($0, 0)!, self.text($0, 1), self.text($0, 2)) }
      guard let row, let text = row.text else {
        try run("COMMIT")
        return nil
      }
      var out = id
      if secret {
        out = uuidv7(now: now)
        let title = secretTitle(
          kind: secretKind(text, sourceApp: row.app), app: row.app.flatMap(AppNames.name))
        // Copy (pin, derivedFrom, meta but its source kept), then tombstone the old id: drops blobs, frees the hash.
        try run(
          """
          INSERT INTO clips(id, createdAt, updatedAt, lastUsedAt, deviceId, kind, sourceApp, text,
                            title, meta, contentHash, pinned, sensitive, expiresAt, derivedFrom, dirty,
                            pinnedAt, lastUsedBy, copiedAt)
          SELECT ?, createdAt, ?, lastUsedAt, ?, kind, sourceApp, text, ?,
                 \(Self.metaWithoutSource), 'rekey:' || ?,
                 pinned, 1, ?, derivedFrom, 1, pinnedAt, lastUsedBy, copiedAt FROM clips WHERE id=?
          """, [out, hlc.next(now), deviceId, title, out, now + Self.sensitiveTTL, id])
        try tombstone(where: "id=?", [id], now: now)
        try run("UPDATE clips SET contentHash=? WHERE id=?", [row.hash, out])
        try run("DELETE FROM kv WHERE key=?", [Self.notSecretKey(row.hash)])
      } else {
        try stamped(
          """
          UPDATE clips SET sensitive=0, expiresAt=NULL, title=NULL, titleAt=0, titleSrc=NULL,
            kind=CASE WHEN kind='otp' THEN 'text' ELSE kind END, enrichedAt=NULL, updatedAt=max(?1, updatedAt + 1), dirty=1 WHERE id=?2
          """, [id], now: now)
        try refreshSearchText(id: id)  // T26: searchable again
        try run(
          "INSERT OR REPLACE INTO kv(key, value) VALUES(?,?)", [Self.notSecretKey(row.hash), "1"])
      }
      try run("COMMIT")
      return out
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }
}
