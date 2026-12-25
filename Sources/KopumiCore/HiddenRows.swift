// T18: rows inside an undo window are hidden before they are tombstoned (Undo.swift in the Mac app).
import Foundation
import Synchronization

// MARK: - Hidden rows (process-wide: every Store connection honours them)

public struct HiddenRows: Sendable {
  /// Deleted, not committed: out of search, menus, enrichment and sync.
  public var ids: Set<String> = []
  /// Clear History not committed: unpinned live rows with rowid ≤ `upTo` are hidden, except the
  /// ones copied again since (`keep`).
  public var clear: (upTo: Int64, keep: Set<String>)?
  /// Visible but not pushed yet (a double ⌘C merge that may still be undone).
  public var held: Set<String> = []

  public init(
    ids: Set<String> = [], clear: (upTo: Int64, keep: Set<String>)? = nil,
    held: Set<String> = []
  ) {
    self.ids = ids
    self.clear = clear
    self.held = held
  }
}

extension Store {
  public static let hidden = Mutex(HiddenRows())

  /// Live and not an expired secret: expiry holds at read time, before `prune` deletes the row.
  /// Rows inside an undo window (T18) are hidden too.
  static var visible: String {
    "clips.deleted=0 AND NOT (clips.sensitive=1 AND clips.expiresAt IS NOT NULL AND clips.expiresAt < ?)"
      + notHidden
  }

  /// A row just written by a local copy: un-hidden if a delete was pending, and kept out of a
  /// pending clear (a re-copy is wanted after all; a new row may reuse a cleared rowid).
  static func kept(_ id: String) {
    guard hidden.withLock({ $0.ids.contains(id) || $0.clear != nil }) else { return }
    updateHidden {
      $0.ids.remove(id)
      $0.clear?.keep.insert(id)
    }
  }

  /// The newest visible unpinned clip other than `id` (what a double ⌘C appends to, T18).
  public func previousClip(before id: String, now: Int64 = nowMs()) throws -> Clip? {
    var out: Clip?
    try run(
      """
      SELECT \(Self.cols) FROM clips WHERE \(Self.visible) AND clips.id<>? AND clips.pinned=0
      ORDER BY clips.lastUsedAt DESC LIMIT 1
      """, [now, id]
    ) { out = self.clip($0) }
    return out
  }

  public static func updateHidden(_ change: (inout HiddenRows) -> Void) {
    hidden.withLock { change(&$0) }
    bumpVersion()  // open lists and the vector index re-read
  }

  public static func literals(_ ids: Set<String>) -> String {
    ids.map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",")
  }

  /// " AND …" that drops hidden rows; "" when nothing is hidden. Tombstones are never hidden.
  /// ponytail: ids inlined as literals (one pending delete at a time; a Forget Recent can hide a day's worth, ~1000s).
  public static var notHidden: String {
    let h = hidden.withLock { $0 }
    var parts: [String] = []
    if !h.ids.isEmpty { parts.append("clips.id IN (\(literals(h.ids)))") }
    if let c = h.clear {
      let keep = c.keep.isEmpty ? "" : " AND clips.id NOT IN (\(literals(c.keep)))"
      parts.append("(clips.pinned=0 AND clips.rowid <= \(c.upTo)\(keep))")
    }
    return parts.isEmpty
      ? "" : " AND NOT (clips.deleted=0 AND (\(parts.joined(separator: " OR "))))"
  }

  /// `notHidden` plus held rows: what `pendingSync` must not push yet.
  static var notPending: String {
    let held = hidden.withLock { $0.held }
    return notHidden + (held.isEmpty ? "" : " AND clips.id NOT IN (\(literals(held)))")
  }
}

extension Store {
  /// Bumped after every write on any connection in this process (T16): a prewarmed panel list read
  /// before the bump is stale.
  public static let version = Atomic<Int>(0)
  public static func bumpVersion() { version.add(1, ordering: .releasing) }
}
