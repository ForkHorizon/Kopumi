// Files too big for the relay (T49 phase 2): the phone hears of them by a record with `meta.lanOnly`
// and asks for the bytes on this Wi-Fi. They are read where the file is, a frame at a time, and never
// stored by Kopumi. Protocol: protocol/SYNC.md, "Big files".
import Foundation
import KopumiCore
import Network
import UniformTypeIdentifiers

extension PasteSnapshot.FileInfo {
  /// A stat, no read; nil when it fails.
  init?(_ url: URL) {
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
    ]
    guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
    self.init(
      isRegular: v.isRegularFile == true, size: v.fileSize ?? .max,
      mtime: v.contentModificationDate?.timeIntervalSince1970 ?? 0)
  }
}

struct LanFile: Sendable {
  static let maxBytes = 2_000_000_000
  static let frame = 1 << 20
  /// The blob a big file's clip has instead of its contents: its URL. Blobs of this type never sync,
  /// so no other device can name a file for this Mac to send.
  static let mark = UTType.fileURL.identifier

  let id: String
  let path: String
  let bytes: Int
  let hash: String

  static func fits(_ f: PasteSnapshot.FileInfo) -> Bool {
    f.isRegular && f.size > SyncWire.maxFileBytes && f.size <= maxBytes
  }

  /// The file behind clip `id`, if it was copied on this Mac and hasn't changed since.
  @MainActor static func find(_ id: String, in store: Store) async -> LanFile? {
    guard let r = try? store.record(id: id), !r.deleted, r.kind == "files",
      let url = (try? store.blobs(id: id))?.first(where: { $0.uti == mark })
        .flatMap({ URL(string: String(decoding: $0.data, as: UTF8.self)) }), url.isFileURL
    else { return nil }
    return await look(url, id: id, hash: r.contentHash)
  }

  /// Off the main actor: a sleeping disk or a lost network drive can take its time to answer.
  @concurrent private static func look(_ url: URL, id: String, hash: String) async -> LanFile? {
    guard let info = PasteSnapshot.FileInfo(url), fits(info) else { return nil }
    let f = LanFile(id: id, path: url.path, bytes: info.size, hash: hash)
    return f.unchanged ? f : nil
  }

  /// Still the file that was copied: the clip's hash covers its path, size and time (Watcher.build).
  private var unchanged: Bool {
    // a new URL: one remembers what it was asked before
    guard let now = PasteSnapshot.FileInfo(URL(fileURLWithPath: path)) else { return false }
    return Watcher.hash("files", Data((path + now.stamp).utf8)) == hash
  }

  /// Sends it in sealed frames, read one at a time. Whatever goes wrong ends the connection before the
  /// last frame, so the other side never takes a part or a mix for the file. `allowed` is asked again
  /// on the way: the clip may be deleted or made a secret.
  // ponytail: a cut transfer starts over. A first frame in the request if that ever hurts.
  @concurrent static func send(
    _ f: LanFile, on c: NWConnection, account: SyncAccount,
    while allowed: @MainActor @Sendable () -> Bool
  ) async {
    guard let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: f.path)) else {
      return c.cancel()
    }
    defer { try? file.close() }
    let frames = (f.bytes + frame - 1) / frame
    do {
      try await timed(c) {
        try await c.sendAll(
          LanWire.head(
            200, type: "application/octet-stream",
            length: f.bytes + frames * SyncWire.sealOverhead))
      }
      for i in 0..<frames {
        let live = i % 8 == 7 ? await allowed() : true
        let want = min(frame, f.bytes - i * frame)
        guard live, let data = try file.read(upToCount: want), data.count == want,
          i < frames - 1 || f.unchanged
        else { throw SyncError("the file changed or its clip is gone") }
        let sealed = try account.sealFrame(data, id: f.id, bytes: f.bytes, index: i)
        try await timed(c) { try await c.sendAll(sealed) }
      }
      try await timed(c) { await c.finish() }
    } catch {
      print("lan: file \(f.id) not sent: \(error.localizedDescription)")
      c.cancel()
    }
  }

  /// A reader that takes nothing for 30 s keeps no slot.
  private static func timed(
    _ c: NWConnection, _ step: @Sendable () async throws -> Void
  ) async throws {
    let timer = Task {
      try await Task.sleep(for: .seconds(30))
      c.cancel()
    }
    defer { timer.cancel() }
    try await step()
  }
}
