// Pictures and file contents on their way up (sealed blobs next to the records, protocol/SYNC.md).
// Beside the sync runs, as on the iPhone: a record waits until its picture is on the relay, and
// nothing else waits for it.
import Foundation
import KopumiCore

extension Sync {
  /// "This picture is on the relay for this account", with when it went up (the relay keeps 7 days).
  /// "0": it came over the LAN (T49), so it may or may not be there.
  func blobKey(_ a: SyncAccount, _ id: String) -> String { "blob:\(a.id):\(id)" }
  nonisolated static let blobReupload: Int64 = 6 * 86_400_000
  /// Never again: the relay refused it as too big, or there is nothing here to send.
  nonisolated static let blobSkip = "skip"

  /// Its picture (or single file's contents) goes first: not on the relay, or about to expire there.
  func needsUpload(_ r: SyncRecord, _ a: SyncAccount) -> Bool {
    guard r.kind == "image" || r.kind == "files", !r.deleted else { return false }
    let mark = (try? store.kv(blobKey(a, r.id))) ?? nil
    return mark != Self.blobSkip && nowMs() - (Int64(mark ?? "") ?? 0) > Self.blobReupload
  }

  /// Something here should go out, and may: not a picture on its way, nor one that failed lately.
  var hasUnsent: Bool {
    guard let a = account, !blocked, direction() != .receive else { return false }
    return ((try? store.pendingSync(limit: 200)) ?? []).contains {
      !needsUpload($0, a) || (uploads == nil && isDue($0))
    }
  }

  private func isDue(_ r: SyncRecord) -> Bool { (blobRetryAt[r.id] ?? 0) <= nowMs() }

  /// Uploads what waits, one at a time; each one's record follows it.
  func startUploads() {
    guard uploads == nil else { return }
    uploads = Task {
      while let a = account, let r = nextUpload(a) {
        if await upload(a, r) { await runAgain() }
      }
      uploads = nil  // no `await` since the last look, so nothing slips in between
    }
  }

  private func nextUpload(_ a: SyncAccount) -> SyncRecord? {
    guard !blocked, direction() != .receive else { return nil }
    // ponytail: reads up to 2000 waiting rows per picture; only a first sync has that many.
    let rows = (try? store.pendingSync(limit: 2000)) ?? []
    return nextPicture(rows.filter { isDue($0) && needsUpload($0, a) })
  }

  /// True if the record may go: its picture is up, or never will be. One that failed waits 30 s,
  /// then twice as long each time, up to 1 h; Sync Now, a wake or a network change ends the wait.
  private func upload(_ a: SyncAccount, _ r: SyncRecord) async -> Bool {
    let key = blobKey(a, r.id)
    do {
      // T49: it came over Wi-Fi; its own device has most likely uploaded it already.
      if try store.kv(key) == "0", try await onRelay(r.id, a) {
        try store.setKV(key, String(nowMs()))
        return true
      }
      let blobs = try store.blobs(id: r.id)
      let kind = r.kind
      // Off the main actor: a legacy TIFF or an over-8 MB picture is re-encoded (T13).
      let payload = await Task.detached(priority: .utility) {
        kind == "image" ? imagePayload(blobs) : filePayload(blobs)
      }.value
      guard let payload else {
        // `download` puts its own mark if the bytes come later.
        try store.setKV(key, Self.blobSkip)
        return true
      }
      var req = request(a, "/blobs/\(r.id)", method: "PUT")
      req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
      req.timeoutInterval = 120
      req.httpBody = Data(
        try a.seal(Data((payload.mime + "\n").utf8) + payload.data, id: "blob:" + r.id).utf8)
      let (_, resp) = try await URLSession.shared.data(for: req)
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      guard code == 204 else {
        throw SyncError(Self.relayError(code) + " to a picture", code: code)
      }
      try store.setKV(key, String(nowMs()))
      (blobRetryAt[r.id], blobMisses[r.id]) = (nil, nil)
      // Deleted while it went up: its tombstone had nothing to take off the relay yet.
      if let gone = try store.record(id: r.id), gone.deleted { await deleteBlob(a, gone) }
      return true
    } catch {
      print("sync: picture \(r.id) not uploaded: \(error.localizedDescription)")
      if RelayError((error as? SyncError)?.code, blob: true) == .tooLarge,
        (try? store.setKV(key, Self.blobSkip)) != nil
      {
        return true  // it stays in history here
      }
      guard account?.device == a.device else { return false }  // the next account hasn't failed
      let n = (blobMisses[r.id] ?? 0) + 1
      blobMisses[r.id] = n
      blobRetryAt[r.id] = nowMs() + BlobFetcher.retryDelay(BlobError.notFound, misses: n)
      return false
    }
  }

  /// The failed ones may go now.
  func retryUploads() { (blobRetryAt, blobMisses) = ([:], [:]) }

  /// Takes a deleted clip's picture off the relay. Best effort: the relay drops it after 7 days.
  func deleteBlob(_ a: SyncAccount, _ r: SyncRecord) async {
    guard r.deleted, r.kind == "image" || r.kind == "files" else { return }
    (blobRetryAt[r.id], blobMisses[r.id]) = (nil, nil)
    let key = blobKey(a, r.id)
    guard let mark = (try? store.kv(key)) ?? nil, mark != Self.blobSkip,
      (try? await URLSession.shared.data(for: request(a, "/blobs/\(r.id)", method: "DELETE")))
        != nil
    else { return }
    try? store.setKV(key, nil)
  }
}
