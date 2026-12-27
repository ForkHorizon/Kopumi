// End-to-end encrypted sync through the relay: keys, pairing link, push/pull loop, live socket.
// Protocol: protocol/SYNC.md
import AppKit
import CryptoKit
import Foundation
import KopumiCore
import UniformTypeIdentifiers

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
  /// T39: this device's registration, the others, invites and key epochs.
  private(set) lazy var devices = SyncDevices(sync: self)
  /// Only send / only receive (checks set their own).
  var direction: () -> SyncDirection = { Prefs.syncDirection }
  /// After a pull: the records that changed something here, and whether the pull was live (T11).
  var onApplied: ([SyncRecord], _ live: Bool) -> Void = { _, _ in }

  private(set) var running = false
  private var again = false
  private var socket: URLSessionWebSocketTask?
  private var lastPong = Date()
  /// When the last WS `{"seq"}` hint came (ms); the next pull is live if it starts within 10 s.
  private var hintAt: Int64 = 0
  private var generation = 0  // bumps on account change so old loops stop
  /// Requests and socket connects sent to the relay (checks count them).
  private(set) var requests = 0
  /// Live runs (T11), applied or not (checks count them).
  var liveRuns = 0
  /// A new copy asked for the next run: it may push before it pulls (T43).
  private var copied = false
  /// Clips on their way to an iPhone (T41, SendToPhone.swift), and when a copy was last announced.
  var pushed: [String: Pushed] = [:]
  var lastCopyNotice: Int64 = 0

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
  func apply(_ e: SyncStatus.Event) {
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
    if persist { SyncKeychain.mac.save(a) }
    account = a
    devices.reset()
    generation += 1
    socket?.cancel(with: .goingAway, reason: nil)
    socket = nil
    socketConnected = false
    apply(a == nil ? .stop : .start)
    start()
  }

  /// Turn On Sync: a new account, claimed with this device's own token (no shared one, T39).
  func create(relay: URL, persist: Bool = true) {
    let a = SyncAccount.create(relay: relay)
    devices.mark(a, SyncDevices.created)
    use(a, persist: persist)
  }

  /// `a` with the keys that arrived since a run took it.
  private func current(_ a: SyncAccount) -> SyncAccount {
    account?.device == a.device ? account! : a
  }

  /// The same membership with newer keys: nothing restarts.
  func adopted(_ a: SyncAccount) {
    guard account?.device == a.device, a.epoch > account!.epoch else { return }
    if self === Sync.shared { SyncKeychain.mac.save(a) }
    account = a
  }

  /// "Unpair all devices": wipe the old account on the relay, move this Mac to a fresh one.
  func rotate() async {
    guard let old = account else { return }
    var req = request(old, "", method: "DELETE")
    req.timeoutInterval = 15
    _ = try? await URLSession.shared.data(for: req)
    try? store.markAllDirty()
    create(relay: old.relay)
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
  /// `copied`: something was just copied here (T43).
  @discardableResult
  func kick(_ kind: Kick = .auto, hint: Bool = false, copied: Bool = false) -> Bool {
    guard account != nil else { return false }
    if copied { self.copied = true }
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
    var registeredAgain = false
    repeat {
      again = false
      // Taken (and cleared) as the pull starts: a later catch-up run is never live.
      let hint = hintAt
      hintAt = 0
      // With the socket up: a relay that restarted (and may have lost data) dropped it.
      let first = copied && socketConnected && direction() != .receive
      copied = false
      let started = nowMs()
      do {
        try await devices.ensure(a)
        var pushed = first ? try await push(a, after: cursor(a)) : 0
        let applied = try await pull(a)
        // T14: downloads start now, beside the push; a failing push doesn't stop them. One that
        // lands before onApplied just means the picture is already here when it's picked.
        if direction() != .send { enqueueMissing() }
        // Live if a hint came just before the pull, or during it (the hinted record may be in this
        // pull already; the next run then still runs, live, but finds nothing new).
        let live = Self.isLive(hintAt: hint, pullAt: started) || hintAt >= started
        if live { liveRuns += 1 }
        if direction() != .receive { pushed += try await push(a) }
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
        guard account?.device == a.device else {  // turned off or re-paired meanwhile
          userAgain = false
          return
        }
        let e = error as? SyncError
        if e?.code == 401, !registeredAgain, devices.registered(a) {
          // The relay doesn't know this device (it lost data): once more with the shared token.
          registeredAgain = true
          devices.mark(a, nil)
          again = true
          continue
        }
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
    } while again && account?.device == a.device
  }

  private func pull(_ paired: SyncAccount) async throws -> [SyncRecord] {
    var a = current(paired)
    let sendOnly = direction() == .send  // asks how the account is, applies nothing
    var registeredAgain = false
    var applied: [SyncRecord] = []
    // the pulled account, not self.account: it may change mid-pull
    let cursorKey = "cursor:" + a.id
    var since = try cursor(a)
    while true {
      let reply: PullReply = try await call(
        request(a, "/records?since=\(since)&limit=\(sendOnly ? 1 : 500)", method: "GET"))
      if reply.account == false, !registeredAgain, devices.registered(a) {
        registeredAgain = true  // the relay lost everything: take the account again
        devices.mark(a, nil)
        try await devices.ensure(a)
      }
      if (reply.ep ?? 0) > a.epoch { a = try await devices.adoptEpochs(a) }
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
      if sendOnly { return [] }  // the cursor stays: switching back catches up
      for e in reply.records {
        // A record we can't open or decode is skipped for good (never blocks the cursor); a local
        // database error is not: it throws, the cursor stays, and the next sync tries again.
        guard let r = Self.open(e.data, id: e.id, a) else {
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

  func cursor(_ a: SyncAccount) throws -> Int64 {
    Int64(try store.kv("cursor:" + a.id) ?? "0") ?? 0
  }

  /// `after` (T43): this is before the pull, which has read that far: only a copy just made here goes
  /// (`pushesFirst`), and only to a relay that has as much. Refused: the pull and the usual push deal with it.
  private func push(_ paired: SyncAccount, after: Int64? = nil) async throws -> Int {
    if after == 0 { return 0 }
    var a = paired
    var pushed = 0
    while true {
      let pending = try store.pendingSync(limit: 200)
      if pending.isEmpty { return pushed }
      if after != nil, !pushesFirst(pending, me: store.deviceId, now: nowMs()) { return pushed }
      a = current(a)  // the pull may have brought a new key
      let (batch, envelopes, tooBig) = try SyncWire.pack(
        pending, writer: store.deviceId, epoch: a.epoch
      ) {
        try a.seal(SyncWire.padded(try JSONEncoder().encode($0)), id: $0.id)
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
      req.httpBody = try JSONSerialization.data(withJSONObject: [
        "records": envelopes, "after": after ?? 0,
      ])
      let (data, resp) = try await URLSession.shared.data(for: req)
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      if after != nil, code != 200 { return pushed }
      let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      if code == 409, reply?["error"] as? String == "old epoch" {
        a = try await devices.adoptEpochs(a)  // changed since the pull; throws if there is none
        continue
      }
      let bad = reply?["id"] as? String
      if RelayError(code, hasId: bad != nil) == .tooLarge,
        let r = batch.first(where: { $0.id == bad })
      {
        try store.markSynced([r])  // the relay refuses this one: keep it here, push the rest
        apply(.skipped(try store.markTooLarge([r.id])))
        print("sync: relay refused \(r.id); kept on this Mac")
        continue
      }
      guard code == 200 else {
        // 413 "account full" stops sync; a 413 for the body's size doesn't (RelayError)
        throw SyncError(code: code, body: data)
      }
      for e in envelopes {  // T41: the same bytes go on to the iPhone
        guard let id = e["id"] as? String, self.pushed[id] != nil else { continue }
        self.pushed[id] = Pushed(
          seq: (reply?["seq"] as? NSNumber)?.int64Value ?? 0, sealed: e["data"] as? String)
      }
      try store.markSynced(batch)
      pushed += batch.count
    }
  }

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
    guard account?.device == a.device else { throw BlobError.noAccount }  // re-paired meanwhile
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

  /// `token`: this device's own once the relay knows it, else the shared one (T39).
  func request(_ a: SyncAccount, _ path: String, method: String, token: String? = nil)
    -> URLRequest
  {
    requests += 1
    var req = URLRequest(url: URL(string: a.base.absoluteString + path)!)
    req.httpMethod = method
    let bearer = token ?? (devices.registered(a) ? a.device.token : a.authToken)
    req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.timeoutInterval = 30
    return req
  }

  /// Something here should go out, and may.
  var hasUnsent: Bool {
    account != nil && !blocked && direction() != .receive
      && (try? store.pendingSync(limit: 1).isEmpty) == false
  }

  /// The quiet-by-default hint (menu, icon badge, Settings); asks the database only when it matters.
  var hint: SyncStatus.Hint? {
    guard let a = account else { return nil }
    var pending = false
    if case .relayUnreachable = state, direction() != .receive {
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
    guard code == 200 else { throw SyncError(code: code, body: data) }
    return try JSONDecoder().decode(T.self, from: data)
  }

  // MARK: live socket

  /// After sleep or a network change: drop the socket (the listen loop reconnects) and catch up.
  /// `wake`: after sleep the 10-min count starts over, so a post-wake blip stays quiet.
  func reconnect(wake: Bool = false) {
    socket?.cancel()
    devices.oldRelay = false  // it may have been updated
    if wake { apply(.wake) }
    kick(.fresh)
  }

  /// Keeps a WebSocket open; every `{"seq":N}` hint triggers a sync, unless it brings the
  /// record itself (`hinted`). Reconnects with backoff.
  private func listen(_ gen: Int) {
    Task {
      var delay: Double = 2
      while gen == generation, !blocked, let a = account {
        do { try await devices.ensure(a) } catch {  // the sync run reports why
          try? await Task.sleep(for: .seconds(delay))
          delay = min(delay * 2, 300)
          continue
        }
        guard gen == generation, !blocked else { return }
        var req = request(a, "/ws", method: "GET")
        req.timeoutInterval = 60
        var url = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        req.url = url.url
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
            guard case .string(let s) = try await ws.receive() else { continue }
            guard gen == generation else { break }  // this frame is about the account before
            if s.contains("\"join\"") { devices.joinHint() }
            if s.contains("\"seq\"") {
              delay = 2
              (socketConnected, lastHintAt) = (true, .now)
              hinted(s, live: connected)  // the relay is reachable again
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
        if ws.closeCode.rawValue == 4410 { kick(.fresh) }  // this device was removed: say so now
        ws.cancel()
        guard gen == generation, !blocked else { return }
        try? await Task.sleep(for: .seconds(delay))
        delay = min(delay * 2, 300)  // like the sync backoff; wake and network changes skip it
        kick()  // catch up on anything missed while disconnected
      }
    }
  }
}
