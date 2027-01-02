// Storage limits: how big the history on this Mac may get and what happens past it (remove the
// oldest, drop pictures and files first, or archive the oldest to files first), and how much the
// sync account may keep on the relay and what the relay does when it's full.
import Foundation
import KopumiCore
import SQLite3
import SwiftUI
import UniformTypeIdentifiers

enum OnFull: String, CaseIterable {
  case remove, media, archive

  var label: String {
    switch self {
    case .remove: "Remove oldest clips"
    case .media: "Remove pictures and files first"
    case .archive: "Archive oldest to files, then remove"
    }
  }
}

extension Prefs {
  static let maxMBKey = "historyMaxMB"  // 0 = no size limit
  static let onFullKey = "historyOnFull"
  static var maxBytes: Int64 { Int64(UserDefaults.standard.integer(forKey: maxMBKey)) << 20 }
  static var onFull: OnFull {
    OnFull(rawValue: UserDefaults.standard.string(forKey: onFullKey) ?? "") ?? .remove
  }
  static var archiveDir: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appending(path: "Kopumi/Archive")
  }
}

extension Store {
  /// A clip's size: its text fields, blobs and embedding.
  // ponytail: length() counts characters, not bytes; close enough for a user-picked budget.
  static let clipBytes = """
    length(coalesce(text,''))+length(coalesce(sealed,''))+length(coalesce(title,''))+length(coalesce(meta,''))
    +length(coalesce(ocr,''))
    +coalesce((SELECT sum(length(data)) FROM blobs WHERE clipId=clips.id),0)
    +coalesce((SELECT length(vec) FROM embeddings WHERE clipId=clips.id),0)
    """

  /// What the history holds (live clips), in bytes.
  func historyBytes() throws -> Int64 {
    try int("SELECT coalesce(sum(\(Self.clipBytes)),0) FROM clips WHERE deleted=0")
  }

  /// Past `maxBytes` (0 = no limit), the oldest unpinned clips go until it fits: `media` takes
  /// pictures and files before any text; `archive` writes them to `archiveDir` first. Like
  /// `prune`, per device: the tombstones stay local. Returns how many clips went.
  @discardableResult
  func enforceSize(maxBytes: Int64, onFull: OnFull, archiveDir: URL, now: Int64 = nowMs()) throws
    -> Int
  {
    guard maxBytes > 0 else { return 0 }
    var over = try historyBytes() - maxBytes
    guard over > 0 else { return 0 }
    let order = onFull == .media ? "kind IN ('image','files') DESC, lastUsedAt" : "lastUsedAt"
    var ids: [String] = []
    try run(
      "SELECT id, \(Self.clipBytes) FROM clips WHERE deleted=0 AND pinned=0 ORDER BY \(order)"
    ) { st in
      guard over > 0 else { return }
      ids.append(self.text(st, 0) ?? "")
      over -= sqlite3_column_int64(st, 1)
    }
    for chunk in stride(from: 0, to: ids.count, by: 500).map({ ids[$0..<min($0 + 500, ids.count)] })
    {
      if onFull == .archive { try archive(Array(chunk), to: archiveDir) }
      let marks = chunk.map { _ in "?" }.joined(separator: ",")
      try tombstone(where: "id IN (\(marks))", Array(chunk), now: now, sync: false)
    }
    return ids.count
  }

  /// Appends the clips to `dir/kopumi-archive-<yyyy-MM>.jsonl` (one JSON object a line) and saves
  /// each picture or file next to it as `<id>.<ext>`. Secrets are never archived.
  func archive(_ ids: [String], to dir: URL) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let marks = ids.map { _ in "?" }.joined(separator: ",")
    var lines = Data()
    try run(
      """
      SELECT id, kind, createdAt, lastUsedAt, sourceApp, text, title, ocr FROM clips
      WHERE sensitive=0 AND id IN (\(marks))
      """, ids
    ) { st in
      var o: [String: Any] = [
        "id": self.text(st, 0) ?? "", "kind": self.text(st, 1) ?? "",
        "createdAt": sqlite3_column_int64(st, 2), "lastUsedAt": sqlite3_column_int64(st, 3),
      ]
      for (i, k) in [(4, "sourceApp"), (5, "text"), (6, "title"), (7, "ocr")] {
        if let v = self.text(st, Int32(i)) { o[k] = v }
      }
      lines += (try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys)) ?? Data()
      lines += Data("\n".utf8)
    }
    try run(
      """
      SELECT b.clipId, b.uti, b.data FROM blobs b JOIN clips c ON c.id=b.clipId
      WHERE c.sensitive=0 AND c.kind IN ('image','files') AND b.clipId IN (\(marks))
      """, ids
    ) { st in
      let ext = UTType(self.text(st, 1) ?? "")?.preferredFilenameExtension ?? "bin"
      let n = Int(sqlite3_column_bytes(st, 2))
      guard let p = sqlite3_column_blob(st, 2) else { return }
      try? Data(bytes: p, count: n).write(
        to: dir.appending(path: "\(self.text(st, 0) ?? "").\(ext)"))
    }
    let month = Date().formatted(.iso8601.year().month())
    let file = dir.appending(path: "kopumi-archive-\(month).jsonl")
    if !FileManager.default.fileExists(atPath: file.path) {
      FileManager.default.createFile(atPath: file.path, contents: nil)
    }
    let h = try FileHandle(forWritingTo: file)
    defer { try? h.close() }
    try h.seekToEnd()
    try h.write(contentsOf: lines)
  }
}

// MARK: - Relay

struct RelayLimits: Codable, Equatable {
  var used: Int64 = 0
  var maxBytes: Int64 = 0  // 0 on PUT: the relay's own ceiling
  var onFull = "reject"  // or "dropOldest"
  var cap: Int64 = 0
}

extension Sync {
  /// The account's budget on the relay; with `set`, changes it first (the last device wins).
  func relayLimits(set new: RelayLimits? = nil) async throws -> RelayLimits {
    guard let a = account else { throw SyncError("Sync is off") }
    try await devices.ensure(a)
    var req = request(a, "/limits", method: new == nil ? "GET" : "PUT")
    if let new { req.httpBody = try JSONEncoder().encode(new) }
    do { return try await call(req) } catch let e as SyncError where e.code == 404 && new == nil {
      return try await relayLimits(set: RelayLimits())  // no account there yet: claims it
    }
  }
}

// MARK: - Settings rows

private let mbOptions = [0, 100, 250, 500, 1000, 2000]

func megabytes(_ n: Int64) -> String {
  let f = ByteCountFormatter()
  f.allowsNonnumericFormatting = false
  return f.string(fromByteCount: n)
}

/// Settings → General: history size limit and what happens past it.
struct HistoryLimitRows: View {
  @AppStorage(Prefs.maxMBKey) private var maxMB = 0
  @AppStorage(Prefs.onFullKey) private var onFull = OnFull.remove.rawValue

  var body: some View {
    Picker("History size limit", selection: $maxMB) {
      ForEach(mbOptions, id: \.self) { Text($0 == 0 ? "No limit" : megabytes(Int64($0) << 20)) }
    }
    .onChange(of: maxMB) { prune() }
    if maxMB > 0 {
      Picker("When over the limit", selection: $onFull) {
        ForEach(OnFull.allCases, id: \.rawValue) { Text($0.label) }
      }
      if onFull == OnFull.archive.rawValue {
        LabeledContent("Archive folder") {
          Button("Show in Finder") {
            try? FileManager.default.createDirectory(
              at: Prefs.archiveDir, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([Prefs.archiveDir])
          }
        }
      }
    }
  }

  private func prune() {
    guard let c = Capturer.shared else { return }
    Task { await c.prune() }
  }
}

/// Settings → Sync: how much the relay keeps for these devices, and what it does when full.
struct RelayLimitRows: View {
  @ObservedObject var sync: Sync
  @State private var limits: RelayLimits?
  @State private var error: String?

  var body: some View {
    Group {
      if let l = limits {
        if sync.usage == nil {  // a relay without /usage: no bar, still the number
          LabeledContent("On the relay", value: "\(megabytes(l.used)) of \(megabytes(l.maxBytes))")
        }
        Picker("Keep on the relay", selection: bind(\.maxBytes)) {
          ForEach(mbOptions.filter { $0 > 0 && Int64($0) << 20 < l.cap }, id: \.self) {
            Text(megabytes(Int64($0) << 20)).tag(Int64($0) << 20)
          }
          Text("Relay maximum (\(megabytes(l.cap)))").tag(l.cap)
        }
        Picker("When the relay is full", selection: bind(\.onFull)) {
          Text("Stop syncing").tag("reject")
          Text("Remove oldest from the relay").tag("dropOldest")
        }
      }
      if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
    }
    .task(id: sync.account?.id) { await load(nil) }
  }

  private func bind<T>(_ k: WritableKeyPath<RelayLimits, T>) -> Binding<T> {
    Binding(
      get: { limits![keyPath: k] },
      set: { v in
        var l = limits!
        l[keyPath: k] = v
        limits = l
        Task { await load(l) }
      })
  }

  private func load(_ new: RelayLimits?) async {
    do {
      limits = try await sync.relayLimits(set: new)
      error = nil
      sync.refreshUsage(now: true)
      if new != nil, sync.state == .accountFull { sync.kick(.user) }
    } catch { self.error = "Relay limits: \(error.localizedDescription)" }
  }
}
