// T44: how often each clip action is run, per kind of clip and target app. Local only: no sync
// column, and SyncStore never reads it.
import Foundation
import SQLite3
import Synchronization

/// The usage table in memory: the panel orders its actions with it, without a query per redraw.
public struct ActionUsage: Sendable {
  struct Key: Hashable {
    let action, kind, app: String
  }
  var rows: [Key: (count: Int, at: Int64)] = [:]
  static let halfLifeMs = 14.0 * 86_400_000
  /// Bumped by every wipe, so an in-memory copy knows it is out of date.
  public static let wipes = Atomic<Int>(0)

  public init() {}

  /// The run count, halved for every 14 days since the last run.
  public func score(_ action: String, kind: ClipKind, app: String, now: Int64) -> Double {
    guard let r = rows[Key(action: action, kind: kind.rawValue, app: app)] else { return 0 }
    return Double(r.count) * pow(2, -Double(max(0, now - r.at)) / Self.halfLifeMs)
  }

  public mutating func add(_ action: String, kind: ClipKind, app: String, now: Int64) {
    let key = Key(action: action, kind: kind.rawValue, app: app)
    rows[key] = ((rows[key]?.count ?? 0) + 1, now)
  }
}

extension Store {
  /// v12
  static let actionUsageMigration = """
    CREATE TABLE action_usage(actionId TEXT, kind TEXT, app TEXT, count INTEGER, lastAt INTEGER,
      PRIMARY KEY(actionId, kind, app));
    """

  public func actionUsage() throws -> ActionUsage {
    var out = ActionUsage()
    try run("SELECT actionId, kind, app, count, lastAt FROM action_usage") {
      let key = ActionUsage.Key(
        action: self.text($0, 0) ?? "", kind: self.text($0, 1) ?? "", app: self.text($0, 2) ?? "")
      out.rows[key] = (Int(sqlite3_column_int64($0, 3)), sqlite3_column_int64($0, 4))
    }
    return out
  }

  public func countAction(_ action: String, kind: ClipKind, app: String, now: Int64) throws {
    try run(
      """
      INSERT INTO action_usage(actionId, kind, app, count, lastAt) VALUES(?1, ?2, ?3, 1, ?4)
        ON CONFLICT(actionId, kind, app) DO UPDATE SET count=count+1, lastAt=?4
      """, [action, kind.rawValue, app, now])
  }

  public func wipeActionUsage() throws {
    try run("DELETE FROM action_usage")
    ActionUsage.wipes.add(1, ordering: .relaxed)
  }
}
