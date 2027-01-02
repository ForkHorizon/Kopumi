// T27: when clips were copied, forgetting them, and age retention (Forget.swift in the Mac app).
import Foundation
import SQLite3

extension Store {
  /// v11: when the clip was last copied: a capture here (Store.upsert), or a clip new here from
  /// another device (applyRemote). Never a paste: `lastUsedAt` counts pastes (touch), so "forget
  /// the last 5 minutes" can't use it. Local only, never part of a sync record.
  static let copiedAtMigration = """
    ALTER TABLE clips ADD COLUMN copiedAt INTEGER;
    UPDATE clips SET copiedAt=createdAt;
    CREATE INDEX clips_copied ON clips(copiedAt);
    """

  /// Visible, unpinned clips copied at or after `ms` (the menu counts). Pins are always kept.
  public func countSince(_ ms: Int64, now: Int64 = nowMs()) throws -> Int {
    var n = 0
    try run(
      "SELECT count(*) FROM clips WHERE \(Self.visible) AND clips.pinned=0 AND clips.copiedAt >= ?",
      [now, ms]
    ) { n = Int(sqlite3_column_int64($0, 0)) }
    return n
  }

  /// The ids `countSince` counts.
  public func idsSince(_ ms: Int64, now: Int64 = nowMs()) throws -> Set<String> {
    var out: Set<String> = []
    try run(
      "SELECT clips.id FROM clips WHERE \(Self.visible) AND clips.pinned=0 AND clips.copiedAt >= ?",
      [now, ms]
    ) { out.insert(self.text($0, 0)!) }
    return out
  }

  /// The clip copied last: visible and unpinned.
  public func lastCopied(now: Int64 = nowMs()) throws -> Clip? {
    var out: Clip?
    try run(
      """
      SELECT \(Self.cols) FROM clips WHERE \(Self.visible) AND clips.pinned=0
      ORDER BY clips.copiedAt DESC, clips.rowid DESC LIMIT 1
      """, [now]
    ) { out = self.clip($0) }
    return out
  }

  /// A forget's commit: tombstones `ids` with sync (their relay blobs go too, Sync.push), except a
  /// row copied again after `at` (a re-copy racing the commit) or pinned meanwhile.
  public func forget(_ ids: Set<String>, copiedUpTo at: Int64, now: Int64 = nowMs()) throws {
    guard !ids.isEmpty else { return }
    try tombstone(
      where:
        "deleted=0 AND pinned=0 AND coalesce(copiedAt, 0) <= ? AND id IN (\(Self.literals(ids)))",
      [at], now: now)
    dropUpgradeCopies()  // F4
  }

  /// Age retention: unpinned clips not used (copied or pasted) in `days`, pictures after
  /// min(days, 7). By `lastUsedAt` on purpose: a clip you keep pasting stays. Local only, like the
  /// count limit: another device keeps its own history. `days` 0 = forever.
  func pruneByAge(days: Int, now: Int64) throws {
    guard days > 0 else { return }
    let day: Int64 = 86_400_000
    try tombstone(
      where: "deleted=0 AND pinned=0 AND (lastUsedAt < ? OR (kind='image' AND lastUsedAt < ?))",
      [now - Int64(days) * day, now - Int64(min(days, 7)) * day], now: now, sync: false)
  }
}
