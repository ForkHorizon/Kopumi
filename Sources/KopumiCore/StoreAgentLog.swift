// T45: what AI agents read through Kopumi's MCP server (Settings › Agent access), kept 7 days.
// Local only: no sync column, and SyncStore never reads it.
import Foundation
import SQLite3

public struct AgentLogRow: Sendable, Identifiable {
  public let id: Int64
  public let at: Int64
  public let client: String
  public let tool: String
  /// The arguments, shortened and without secrets.
  public let args: String
  /// Clips returned (or saved); nil: refused, waiting for the user, paused or a bad call.
  public let count: Int?
}

extension Store {
  /// v13
  static let agentLogMigration = """
    CREATE TABLE agent_log(id INTEGER PRIMARY KEY, at INTEGER NOT NULL, client TEXT NOT NULL,
      tool TEXT NOT NULL, args_summary TEXT NOT NULL, count INTEGER);
    """
  public static let agentLogKeepMs: Int64 = 7 * 86_400_000

  /// Adds a row and drops the ones older than 7 days.
  public func logAgent(
    client: String, tool: String, args: String, count: Int?, now: Int64 = nowMs()
  ) throws {
    try run(
      "INSERT INTO agent_log(at, client, tool, args_summary, count) VALUES(?,?,?,?,?)",
      [now, client, tool, args, count])
    try pruneAgentLog(now: now)
  }

  public func pruneAgentLog(now: Int64 = nowMs()) throws {
    try run("DELETE FROM agent_log WHERE at < ?", [now - Self.agentLogKeepMs])
  }

  /// Newest first.
  public func agentLog(limit: Int) throws -> [AgentLogRow] {
    var out: [AgentLogRow] = []
    try run(
      "SELECT id, at, client, tool, args_summary, count FROM agent_log ORDER BY id DESC LIMIT ?",
      [limit]
    ) { st in
      out.append(
        AgentLogRow(
          id: sqlite3_column_int64(st, 0), at: sqlite3_column_int64(st, 1),
          client: self.text(st, 2) ?? "", tool: self.text(st, 3) ?? "",
          args: self.text(st, 4) ?? "",
          count: sqlite3_column_type(st, 5) == SQLITE_NULL ? nil : Int(sqlite3_column_int(st, 5))))
    }
    return out
  }

  /// The clip with this content, also one inside an undo window (`clip(id:)` doesn't find that).
  public func liveId(contentHash: String) throws -> String? {
    var id: String?
    try run(
      "SELECT id FROM clips WHERE contentHash IN (?,?) AND deleted=0 ORDER BY sensitive DESC LIMIT 1",
      Self.storedHashes(contentHash)
    ) { id = self.text($0, 0) }
    return id
  }

  /// A title given on purpose: the enricher's never replaces it. Not on a secret (its title is a
  /// synthetic label).
  public func setTitle(id: String, _ title: String, now: Int64 = nowMs()) throws {
    try stamped(
      """
      UPDATE clips SET title=?2, titleSrc='user', titleAt=max(?1, updatedAt + 1),
        updatedAt=max(?1, updatedAt + 1), dirty=1 WHERE id=?3 AND deleted=0 AND sensitive=0
      """, [title, id], now: now)
    try refreshSearchText(id: id)
  }
}
