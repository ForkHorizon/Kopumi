// End-to-end encrypted sync through the relay: keys, pairing link, push/pull loop, live socket.
// Protocol: protocol/SYNC.md
import AppKit
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// A pulled record; the relay also sends seq/ts/dev, which only it needs.
private struct Envelope: Decodable {
  let id: String
  let data: String
}

private struct PullReply: Decodable {
  let records: [Envelope]
  let seq: Int64
  let more: Bool
}

@MainActor
final class Sync: ObservableObject {
  static var shared: Sync?

  @Published private(set) var account: SyncAccount?
  /// Typed sync health (T12); every change goes through `apply`.
  @Published private(set) var status: SyncStatus
  var state: SyncState { status.state }
  /// Unpaired, account full or relay full: nothing syncs until Sync Now, pairing again, or a restart.
  var blocked: Bool { status.blocked }
  /// The state or a hint changed: the menu-bar icon follows.
  var onChange: () -> Void = {}
  @Published private(set) var socketConnected = false
  private(set) var lastHintAt: Date?
  let store: Store
  /// After a pull: the records that changed something here, and whether the pull was live (T11).
  var onApplied: ([SyncRecord], _ live: Bool) -> Void = { _, _ in }

  private var running = false
  private var again = false
  private var socket: URLSessionWebSocketTask?
  private var lastPong = Date()
  /// When the last WS `{"seq"}` hint came (ms); the next pull is live if it starts within 10 s.
  private var hintAt: Int64 = 0
  private var generation = 0  // bumps on account change so old loops stop
  /// Requests and socket connects sent to the relay (checks count them).
  private(set) var requests = 0
  /// Live runs (T11), applied or not (checks count them).
  private(set) var liveRuns = 0

  enum Kick {
    /// Timer, socket reconnect: respects the block and the backoff.
    case auto
    /// A new local clip, a live hint, wake or network change: skips the backoff, not the block.
    case fresh
    /// "Sync Now": clears the block too.
    case user
  }

  init(store: Store, account: SyncAccount?) {
    self.store = store
    self.account = account
    let saved = (try? store.kv(SyncStatus.kvKey)).flatMap { $0 }.flatMap {
      try? JSONDecoder().decode(SyncStatus.Saved.self, from: Data($0.utf8))
    }
    status = SyncStatus.reduce(SyncStatus(saved: saved), account == nil ? .stop : .start, now: .now)
    status = SyncStatus.reduce(status, .skipped(store.tooLargeCount()), now: .now)
    if account != nil { save() }
  }

  /// Snapshots only: show a given state.
  func force(_ s: SyncStatus) { status = s }

  /// The one way the status changes; saves what `--diagnostics` and a restart read.
  private func apply(_ e: SyncStatus.Event) {
    let old = status
    status = SyncStatus.reduce(status, e, now: .now)
    if status.saved != old.saved || e == .start || e == .stop { save() }
    // a failure too: the hint (and the icon badge) also depends on what waits to go up
    if status.state != old.state || e != .fresh { onChange() }
  }

  private func save() {
    var v = status.saved
    (v.relayHost, v.account) = (account?.relay.host(), account?.id)
    guard let json = try? JSONEncoder().encode(v) else { return }
    try? store.setKV(SyncStatus.kvKey, String(decoding: json, as: UTF8.self))
  }

  // MARK: account

  func use(_ a: SyncAccount?, persist: Bool = true) {
    if persist { SyncKeychain.save(a) }
    account = a
    generation += 1
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil
    socketConnected = false
    apply(a == nil ? .stop : .start)
    start()
  }

  /// "Unpair all devices": wipe the old account on the relay, move this Mac to a fresh one.
  func rotate() async {
    guard let old = account else { return }
    var req = request(old, "", method: "DELETE")
    req.timeoutInterval = 15
    _ = try? await URLSession.shared.data(for: req)
    try? store.markAllDirty()
    use(.create(relay: old.relay))
  }

  // MARK: loop

  func start() {
    guard account != nil else { return }
    kick()
    listen(generation)
  }

  /// Run a sync soon; coalesces bursts. Returns false when nothing will run (blocked, backing off).
  /// `hint`: a live WS `{"seq"}` hint started it; only such a pull may replace the pasteboard (T11).
  /// Wake, launch, the timer and local changes are catch-ups: history only.
  @discardableResult
  func kick(_ kind: Kick = .auto, hint: Bool = false) -> Bool {
    guard account != nil else { return false }
    if hint { hintAt = nowMs() }
    if kind == .user, blocked {
      apply(.user)
      generation += 1  // a fresh socket loop; the old one stopped when the block was set
      listen(generation)
    } else if kind != .auto {
      apply(kind == .user ? .user : .fresh)
    }
    guard !blocked else { return false }
    if let r = status.retryAt, r > .now { return false }
    if running {
      again = true
      if kind == .user { userAgain = true }
      return true
    }
    Task { await syncNow() }
    return true
  }

  /// Sync Now came while a run was in flight: if that run fails, it retries once more.
  private var userAgain = false

  func syncNow() async {
    guard let a = account, !running, !blocked else { return }
    running = true
    defer { running = false }
    repeat {
      again = false
      // Taken (and cleared) as the pull starts: a later catch-up run is never live.
      let hint = hintAt
      hintAt = 0
      let started = nowMs()
      do {
        let applied = try await pull(a)
        // T14: downloads start now, beside the push; a failing push doesn't stop them. One that
        // lands before onApplied just means the picture is already here when it's picked.
        enqueueMissing()
        // Live if a hint came just before the pull, or during it (the hinted record may be in this
        // pull already; the next run then still runs, live, but finds nothing new).
        let live = Self.isLive(hintAt: hint, pullAt: started) || hintAt >= started
        if live { liveRuns += 1 }
        let pushed = try await push(a)
        apply(.success)
        userAgain = false
        // T14: text never waits for pictures. A fresh picture that isn't here yet is remembered by
        // onApplied and goes on the pasteboard when BlobFetcher brings it (main.swift).
        if !applied.isEmpty {
          if live { print("sync: live, pull → applied in \(nowMs() - started) ms") }
          onApplied(applied, live)
        }
        if pushed > 0 || !applied.isEmpty {
          print("sync: pulled \(applied.count), pushed \(pushed)")
        }
      } catch {
        guard account == a else {  // turned off or re-paired meanwhile
          userAgain = false
          return
        }
        let e = error as? SyncError
        let kind = e?.kind ?? (error is URLError ? .network : .local)
        print("sync: failed: \(kind)")
        apply(.failure(kind, code: e?.code))
        // and the listen loop stops: no requests until the user acts
        if blocked { socket?.cancel() }
        if userAgain {  // Sync Now pressed during this run: it still owes one retry
          userAgain = false
          running = false
          kick(.user)
        }
        return
      }
    } while again && account == a
  }

  private func pull(_ a: SyncAccount) async throws -> [SyncRecord] {
    var applied: [SyncRecord] = []
    // the pulled account, not self.account: it may change mid-pull
    let cursorKey = "cursor:" + a.id
    var since = Int64(try store.kv(cursorKey) ?? "0") ?? 0
    while true {
      let reply: PullReply = try await call(
        request(a, "/records?since=\(since)&limit=500", method: "GET"))
      if reply.seq < since {
        // The relay has less than we already saw: it lost data (restore, reset). Start over and
        // send everything again, pictures included.
        print("sync: relay is behind our cursor (\(reply.seq) < \(since)), resyncing")
        since = 0
        apply(.relayReset)
        try store.setKV(cursorKey, "0")
        try store.markAllDirty()
        try store.deleteKV(prefix: blobKey(a, ""))
        continue
      }
      for e in reply.records {
        // A record we can't open or decode is skipped for good (never blocks the cursor); a local
        // database error is not: it throws, the cursor stays, and the next sync tries again.
        guard let plain = try? a.open(e.data, id: e.id),
          let r = try? JSONDecoder().decode(SyncRecord.self, from: plain), r.id == e.id
        else {
          print("sync: skipped \(e.id): unreadable")
          continue
        }
        if let merged = try store.applyRemote(r) { applied.append(merged) }
      }
      since = reply.seq
      try store.setKV(cursorKey, String(since))
      if !reply.more { return applied }
    }
  }

  /// A sealed record bigger than this stays on this device: the relay refuses it (its MAX_DATA).
  nonisolated static let maxSealedRecord = 400_000
  /// One POST stays well under the relay's 10 MB body limit.
  nonisolated static let maxBatchBytes = 8_000_000

  private func push(_ a: SyncAccount) async throws -> Int {
    var pushed = 0
    while true {
      let pending = try store.pendingSync(limit: 200)
      if pending.isEmpty { return pushed }
      let (batch, envelopes, tooBig) = try Self.pack(pending, writer: store.deviceId) {
        try a.seal(try JSONEncoder().encode($0), id: $0.id)
      }
      if !tooBig.isEmpty {
        // ponytail: a huge clip (a log, a dump) stays here instead of blocking every later sync.
        try store.markSynced(tooBig)
        apply(.skipped(try store.markTooLarge(tooBig.map(\.id))))
        print("sync: kept \(tooBig.count) clip(s) on this Mac: too big to sync")
      }
      if batch.isEmpty { continue }
      await uploadBlobs(a, batch)  // pictures first, so they're there when the records arrive
      var req = request(a, "/records", method: "POST")
      req.httpBody = try JSONSerialization.data(withJSONObject: ["records": envelopes])
      let (data, resp) = try await URLSession.shared.data(for: req)
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      let bad = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["id"] as? String
      if RelayError(code, hasId: bad != nil) == .tooLarge,
        let r = batch.first(where: { $0.id == bad })
      {
        try store.markSynced([r])  // the relay refuses this one: keep it here, push the rest
        apply(.skipped(try store.markTooLarge([r.id])))
        print("sync: relay refused \(bad); kept on this Mac")
        continue
      }
      guard code == 200 else {
        // 413 "account full" stops sync; a 413 for the body's size doesn't (RelayError)
        throw SyncError(
          Self.relayError(code), code: code,
          kind: RelayError(code, body: String(decoding: data, as: UTF8.self)))
      }
      try store.markSynced(batch)
      pushed += batch.count
    }
  }

  /// Splits pending records into one POST's worth: sealed envelopes up to maxBatchBytes, and the
  /// records too big to ever sync.
  nonisolated static func pack(
    _ pending: [SyncRecord], writer: String, seal: (SyncRecord) throws -> String
  ) rethrows -> (batch: [SyncRecord], envelopes: [[String: Any]], tooBig: [SyncRecord]) {
    var batch: [SyncRecord] = []
    var envelopes: [[String: Any]] = []
    var tooBig: [SyncRecord] = []
    var bytes = 0
    for r in pending {
      let data = try seal(r)
      if data.utf8.count > maxSealedRecord {
        tooBig.append(r)
        continue
      }
      if bytes + data.utf8.count > maxBatchBytes, !batch.isEmpty { break }
      bytes += data.utf8.count
      batch.append(r)
      // `dev` is the writer (this device), the relay's tie-break; the creator is inside the record.
      envelopes.append(["id": r.id, "ts": r.updatedAt, "dev": writer, "data": data])
    }
    return (batch, envelopes, tooBig)
  }

  /// Text for a relay code (the typed meaning is `RelayError`).
  nonisolated static func relayError(_ code: Int) -> String { RelayError(code).text }

  // MARK: images (sealed blobs next to the records, see protocol/SYNC.md)

  /// "This picture is on the relay for this account", with when it went up (the relay keeps 7 days).
  private func blobKey(_ a: SyncAccount, _ id: String) -> String { "blob:\(a.id):\(id)" }
  /// Uploads that failed lately, so one bad picture isn't retried on every sync: id → retry after.
  /// (Downloads: BlobFetcher.retryAt.)
  private var blobRetryAt: [String: Int64] = [:]
  nonisolated static let blobReupload: Int64 = 6 * 86_400_000
  nonisolated static let blobRetry: Int64 = 10 * 60_000
  nonisolated static let blobSkip = "skip"

  /// Puts the picture (or single file's contents) of each image/files clip in `batch` on the relay
  /// if it isn't there (or is about to expire), and removes those of deleted clips. Never throws:
  /// a picture that fails waits a while, and text sync goes on.
  private func uploadBlobs(_ a: SyncAccount, _ batch: [SyncRecord]) async {
    for r in batch where r.kind == "image" || r.kind == "files" {
      let key = blobKey(a, r.id)
      let now = nowMs()
      if (blobRetryAt[r.id] ?? 0) > now { continue }
      do {
        let mark = try store.kv(key)
        if mark == Self.blobSkip { continue }  // the relay refused it as too big: never again
        let upAt = Int64(mark ?? "") ?? 0
        if r.deleted {
          guard upAt > 0 else { continue }
          var req = request(a, "/blobs/\(r.id)", method: "DELETE")
          req.httpBody = nil
          _ = try await URLSession.shared.data(for: req)
          try store.setKV(key, nil)
          continue
        }
        guard now - upAt > Self.blobReupload else { continue }
        let blobs = try store.blobs(id: r.id)
        let kind = r.kind
        // Off the main actor: a legacy TIFF or an over-8 MB picture is re-encoded (T13).
        let payload = await Task.detached(priority: .utility) {
          kind == "image" ? imagePayload(blobs) : filePayload(blobs)
        }.value
        guard let img = payload else {
          continue
        }
        var req = request(a, "/blobs/\(r.id)", method: "PUT")
        req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120
        req.httpBody = Data(
          try a.seal(Data((img.mime + "\n").utf8) + img.data, id: "blob:" + r.id).utf8)
        let (_, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 204 else {
          throw SyncError(Self.relayError(code) + " to a picture", code: code)
        }
        try store.setKV(key, String(now))
        blobRetryAt[r.id] = nil
      } catch {
        print("sync: picture \(r.id) not uploaded: \(error.localizedDescription)")
        if RelayError((error as? SyncError)?.code, blob: true) == .tooLarge {
          try? store.setKV(key, Self.blobSkip)  // it stays in history here
        } else {
          blobRetryAt[r.id] = now + Self.blobRetry
        }
      }
    }
  }

  /// Downloads (T14): 3 at a time, outside `running`, so a slow picture never holds up text.
  lazy var fetcher = BlobFetcher { [weak self] id, progress in
    guard let self else { throw BlobError.noAccount }
    try await self.download(id, progress: progress)
  }
  /// The network is metered or Low Data Mode (NWPathMonitor, main.swift): big pictures wait.
  var expensive = false

  /// Queues the pictures other devices sent that aren't here (last 7 days), by the eager policy.
  func enqueueMissing() {
    let now = nowMs()
    let missing = (try? store.missingBlobs(since: now - 7 * 86_400_000, limit: 20)) ?? []
    for m in missing {
      let fresh = now - m.lastUsedAt <= Freshness.freshMs
      guard BlobPolicy.eager(bytes: m.bytes, expensive: expensive, fresh: fresh) else { continue }
      fetcher.enqueue([m.id], priority: fresh ? .fresh : .normal)
    }
  }

  /// One download for BlobFetcher: GET, open, save. The network and the decrypt run off main.
  func download(_ id: String, progress: @escaping @MainActor (Int64, Int64) -> Void) async throws {
    guard let a = account else { throw BlobError.noAccount }
    var req = request(a, "/blobs/\(id)", method: "GET")
    req.timeoutInterval = 120
    let (data, code) = try await Self.get(req, progress: progress)
    if code == 404 { throw BlobError.notFound }
    guard code == 200 else { throw SyncError(Self.relayError(code), code: code) }
    let (uti, bytes) = try await Task.detached(priority: .utility) {
      let plain = try a.open(String(decoding: data, as: UTF8.self), id: "blob:" + id)
      guard let nl = plain.firstIndex(of: 0x0A) else { throw SyncError("bad picture") }
      let mime = String(decoding: plain[..<nl], as: UTF8.self)
      return (
        UTType(mimeType: mime)?.identifier ?? UTType.png.identifier,
        Data(plain[plain.index(after: nl)...])
      )
    }.value
    guard account == a else { throw BlobError.noAccount }  // re-paired meanwhile
    guard try store.saveBlob(id: id, uti: uti, data: bytes) else { throw BlobError.deleted }
    try store.setKV(blobKey(a, id), String(nowMs()))  // it's on the relay: no need to upload it
  }

  /// A GET that reports bytes received (every 100 ms) while it runs.
  private static func get(
    _ req: URLRequest, progress: @escaping @MainActor (Int64, Int64) -> Void
  ) async throws -> (Data, Int) {
    let watch = TaskWatch()
    let poll = Task { @MainActor in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(100))
        if let t = watch.task { progress(t.countOfBytesReceived, t.countOfBytesExpectedToReceive) }
      }
    }
    defer { poll.cancel() }
    let (data, resp) = try await URLSession.shared.data(for: req, delegate: watch)
    return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
  }

  func request(_ a: SyncAccount, _ path: String, method: String) -> URLRequest {
    requests += 1
    var req = URLRequest(url: URL(string: a.base.absoluteString + path)!)
    req.httpMethod = method
    req.setValue("Bearer \(a.authToken)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.timeoutInterval = 30
    return req
  }

  /// The quiet-by-default hint (menu, icon badge, Settings); asks the database only when it matters.
  var hint: SyncStatus.Hint? {
    guard let a = account else { return nil }
    var pending = false
    if case .relayUnreachable = state {
      pending = (try? store.pendingSync(limit: 1).isEmpty) == false
    }
    return status.hint(
      host: a.relay.host() ?? a.relay.absoluteString, pending: pending, device: "Mac")
  }

  /// "Copy Diagnostics": live state plus counts; never a key, token, link or clip text.
  func diagnostics() -> String {
    var d = SyncDiagnostics(status: status)
    d.socketConnected = socketConnected
    d.lastHintAt = lastHintAt
    d.blobRetries = blobRetryAt.count + fetcher.retryAt.count
    store.fillDiagnostics(&d, account: account?.id)
    d.relayHost = account?.relay.host()
    return diagnosticsReport(d)
  }

  /// A pull is live when a WS hint came less than 10 s before it started.
  nonisolated static func isLive(hintAt: Int64, pullAt: Int64) -> Bool {
    hintAt > 0 && pullAt - hintAt >= 0 && pullAt - hintAt < Freshness.liveMs
  }

  func call<T: Decodable>(_ req: URLRequest) async throws -> T {
    let (data, resp) = try await URLSession.shared.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw SyncError(Self.relayError(code), code: code) }
    return try JSONDecoder().decode(T.self, from: data)
  }

  // MARK: live socket

  /// After sleep or a network change: drop the socket (the listen loop reconnects) and catch up.
  /// `wake`: after sleep the 10-min count starts over, so a post-wake blip stays quiet.
  func reconnect(wake: Bool = false) {
    socket?.cancel()
    if wake { apply(.wake) }
    kick(.fresh)
  }

  /// Keeps a WebSocket open; every `{"seq":N}` hint triggers a sync. Reconnects with backoff.
  private func listen(_ gen: Int) {
    Task {
      var delay: Double = 2
      while gen == generation, !blocked, let a = account {
        var url = URLComponents(url: a.base.appending(path: "ws"), resolvingAgainstBaseURL: false)!
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        var req = URLRequest(url: url.url!)
        req.setValue("Bearer \(a.authToken)", forHTTPHeaderField: "Authorization")
        requests += 1
        let ws = URLSession.shared.webSocketTask(with: req)
        socket = ws
        ws.resume()
        // A socket can die silently (sleep, Wi-Fi change) and receive() then waits forever:
        // ping every 30 s and drop it when pongs stop, so the loop below reconnects.
        lastPong = .now
        let pinger = Task {
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            if Task.isCancelled { return }
            if Date.now.timeIntervalSince(lastPong) > 75 {
              ws.cancel()
              return
            }
            ws.sendPing { error in
              if error == nil { Task { @MainActor in self.lastPong = .now } }
            }
          }
        }
        defer { pinger.cancel() }
        // The relay sends `{"seq"}` once on connect: that one is a catch-up (wake, launch,
        // reconnect), not a live copy (T11). Only later hints make a pull live.
        var connected = false
        do {
          while gen == generation {
            if case .string(let s) = try await ws.receive(), s.contains("\"seq\"") {
              delay = 2
              (socketConnected, lastHintAt) = (true, .now)
              kick(.fresh, hint: connected)  // the relay is reachable again
              connected = true
            }
          }
        } catch  where gen == generation {
          socketConnected = false  // dropped: reconnect below (the sync state doesn't change)
        } catch {
          ws.cancel()
          if gen == generation { socketConnected = false }
          return  // sync was turned off or moved to another account
        }
        ws.cancel()
        guard gen == generation, !blocked else { return }
        try? await Task.sleep(for: .seconds(delay))
        delay = min(delay * 2, 300)  // like the sync backoff; wake and network changes skip it
        kick()  // catch up on anything missed while disconnected
      }
    }
  }
}

/// Hands the data task to `Sync.get`'s progress poll.
private final class TaskWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var _task: URLSessionTask?
  var task: URLSessionTask? { lock.withLock { _task } }
  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    lock.withLock { _task = task }
  }
}

/// QR code for the pairing link, crisp at `size` points.
func qrImage(_ text: String, size: CGFloat) -> CGImage? {
  let f = CIFilter.qrCodeGenerator()
  f.message = Data(text.utf8)
  f.correctionLevel = "M"
  guard let img = f.outputImage else { return nil }
  let scale = (size * 2 / img.extent.width).rounded(.down)
  return CIContext().createCGImage(
    img.transformed(by: .init(scaleX: scale, y: scale)),
    from: img.extent.applying(.init(scaleX: scale, y: scale)))
}

/// A copied file's contents as stored (Watcher keeps only files up to 8 MB), with its MIME type.
func filePayload(_ blobs: [Blob]) -> (mime: String, data: Data)? {
  guard let b = blobs.first(where: { $0.uti != NSPasteboard.PasteboardType.fileURL.rawValue }),
    b.data.count <= Watcher.maxFileSyncBytes
  else { return nil }
  return (UTType(b.uti)?.preferredMIMEType ?? "application/octet-stream", b.data)
}

/// The picture to send for an image clip: the stored bytes as they are (capture already made them
/// PNG/HEIC/…, T13). Legacy TIFF rows go as PNG, and anything over 8 MB as HEIC, halved until it
/// fits. Re-encodes: call it off the main actor. Nil if it isn't a picture.
nonisolated func imagePayload(_ blobs: [Blob]) -> (mime: String, data: Data)? {
  guard let b = blobs.first(where: { UTType($0.uti)?.conforms(to: .image) == true }),
    let type = UTType(b.uti)
  else { return nil }
  let limit = 8_000_000
  if !type.conforms(to: .tiff), b.data.count <= limit {
    return (type.preferredMIMEType ?? "image/png", b.data)
  }
  guard let n = ImagePipeline.normalize(b.data, maxBytes: limit, withKey: false) else { return nil }
  return (n.type.preferredMIMEType ?? "image/png", n.data)
}
