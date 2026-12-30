// One picture or file download (T14), and the race between the relay and this Wi-Fi (T49).
import Foundation
import KopumiCore
import Network
import UniformTypeIdentifiers

/// How a picture came, for the diagnostics, Settings and the row's tooltip.
enum BlobSource: String, Sendable {
  case lan = "via Wi-Fi"
  case relay = "via relay"
}

/// A downloaded picture or file, opened.
struct OpenedBlob: Equatable, Sendable {
  let uti: String
  let data: Data

  /// Throws unless `sealed` really is blob `id` of this account.
  init(_ sealed: String, id: String, account: SyncAccount) throws {
    let plain = try account.open(sealed, id: "blob:" + id)
    guard let nl = plain.firstIndex(of: 0x0A) else { throw SyncError("bad picture") }
    let mime = String(decoding: plain[..<nl], as: UTF8.self)
    uti = UTType(mimeType: mime)?.identifier ?? UTType.png.identifier
    data = Data(plain[plain.index(after: nl)...])
  }
}

/// LAN gets a short head start, then both run and the first success wins. The relay is never made to
/// wait for a LAN that failed, and its failure is the one reported (a 404 means "not uploaded yet").
/// Once the relay failed LAN has `grace` left: a peer that only drips can't hold a download slot.
enum BlobRace {
  private enum Event<T: Sendable>: Sendable {
    case headStartOver
    case graceOver
    case done(BlobSource, Result<T, Error>)
  }

  static func run<T: Sendable>(
    lan: (@Sendable () async throws -> T)?, headStart: Duration = .milliseconds(150),
    grace: Duration = .seconds(30), relay: @escaping @Sendable () async throws -> T
  ) async throws -> (T, BlobSource) {
    guard let lan else { return (try await relay(), .relay) }
    return try await withThrowingTaskGroup(of: Event<T>.self) { group in
      defer { group.cancelAll() }
      func start(_ source: BlobSource, _ fetch: @escaping @Sendable () async throws -> T) {
        group.addTask {
          do { return .done(source, .success(try await fetch())) } catch {
            return .done(source, .failure(error))
          }
        }
      }
      start(.lan, lan)
      group.addTask {
        try? await Task.sleep(for: headStart)
        return .headStartOver
      }
      var relayStarted = false
      var lanFailed = false
      var relayError: Error?
      while let event = try await group.next() {
        try Task.checkCancellation()
        switch event {
        case .done(let source, .success(let value)): return (value, source)
        case .done(.lan, .failure): lanFailed = true
        case .done(.relay, .failure(let e)):
          relayError = e
          group.addTask {
            try? await Task.sleep(for: grace)
            return .graceOver
          }
        case .graceOver: lanFailed = true
        case .headStartOver: break
        }
        if !relayStarted {
          relayStarted = true
          start(.relay, relay)
        } else if lanFailed, let relayError {
          throw relayError
        }
      }
      throw relayError ?? CancellationError()
    }
  }
}

/// One blob from one peer on this network, as the relay would have sent it.
enum LanClient {
  static let idle = Duration.seconds(5)

  static func get(_ peer: NWEndpoint, _ request: Data) async throws -> String {
    let c = NWConnection(to: peer, using: LanPeer.parameters())
    return try await withTaskCancellationHandler {
      defer { c.cancel() }
      c.start(queue: .global(qos: .utility))
      // The relay's limit too: a peer that only drips can't hold a download slot for ever.
      let limit = Task {
        try await Task.sleep(for: .seconds(120))
        c.cancel()
      }
      defer { limit.cancel() }
      try await timed(c) { try await c.sendAll(request) }
      var data = Data()
      var reply: (status: Int, length: Int)?
      while true {
        let (chunk, ended) = try await timed(c) { try await c.receiveSome() }
        data += chunk
        if reply == nil, let head = LanWire.head(data) {
          reply = LanWire.parseReply(head)
          guard let r = reply, r.status == 200 else {
            throw SyncError("peer answered \(reply?.status ?? 0)")
          }
          data = Data(data.dropFirst(head.count + 4))
        }
        if let reply, data.count >= reply.length {
          return String(decoding: data.prefix(reply.length), as: UTF8.self)
        }
        guard !ended, reply != nil || data.count <= LanWire.maxHead else {
          throw SyncError("peer cut the reply short")
        }
      }
    } onCancel: {
      c.cancel()
    }
  }

  /// Cancels the connection when a step takes over 5 s: its pending callback then fails.
  private static func timed<T: Sendable>(
    _ c: NWConnection, _ step: () async throws -> T
  ) async throws -> T {
    let timer = Task {
      try await Task.sleep(for: idle)
      c.cancel()
    }
    defer { timer.cancel() }
    return try await step()
  }
}

extension NWConnection {
  func sendAll(_ data: Data) async throws {
    try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
      send(
        content: data,
        completion: .contentProcessed { e in
          if let e { k.resume(throwing: e) } else { k.resume() }
        })
    }
  }

  /// All is sent. The other side closes when it has it: cancelling sooner could cut the end off.
  func finish() async {
    send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
    _ = try? await receiveSome()
  }

  /// The next bytes, and whether the other side is done sending.
  func receiveSome() async throws -> (Data, Bool) {
    try await withCheckedThrowingContinuation { k in
      receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, ended, error in
        if let error {
          k.resume(throwing: error)
        } else {
          k.resume(returning: (data ?? Data(), ended))
        }
      }
    }
  }
}

extension Sync {
  /// One download for BlobFetcher: get, open, save. The network and the decrypt run off main.
  func download(_ id: String, progress: @escaping @MainActor (Int64, Int64) -> Void) async throws {
    guard let a = account else { throw BlobError.noAccount }
    let (blob, source) = try await BlobRace.run(lan: lan?.source(id, a)) { @MainActor in
      try await self.relayBlob(id, a, progress: progress)
    }
    guard account?.device == a.device else { throw BlobError.noAccount }  // re-paired meanwhile
    guard try store.saveBlob(id: id, uti: blob.uti, data: blob.data) else {
      throw BlobError.deleted
    }
    // From the relay: no need to upload it. From a peer: it may not be there.
    try store.setKV(blobKey(a, id), source == .relay ? String(nowMs()) : "0")
    blobSources[id] = source
    lastTransfer = source
    print("sync: picture \(source.rawValue)")
  }

  /// Whether the relay has this blob.
  func onRelay(_ id: String, _ a: SyncAccount) async throws -> Bool {
    let (_, r) = try await URLSession.shared.data(
      for: request(a, "/blobs/\(id)", method: "HEAD"))
    return (r as? HTTPURLResponse)?.statusCode == 200
  }

  private func relayBlob(
    _ id: String, _ a: SyncAccount, progress: @escaping @MainActor (Int64, Int64) -> Void
  ) async throws -> OpenedBlob {
    var req = request(a, "/blobs/\(id)", method: "GET")
    req.timeoutInterval = 120
    let (data, code) = try await Self.get(req, progress: progress)
    if code == 404 { throw BlobError.notFound }
    guard code == 200 else { throw SyncError(Self.relayError(code), code: code) }
    return try await Task.detached(priority: .utility) {
      try OpenedBlob(String(decoding: data, as: UTF8.self), id: id, account: a)
    }.value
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
}

/// The tooltip of a row that came from another device; its picture's way too, if it came in this run.
@MainActor func elsewhereNote(_ clip: Clip) -> String {
  "From \(deviceLabel(clip.deviceId))"
    + (Sync.shared?.blobSources[clip.id].map { ", picture \($0.rawValue)" } ?? "")
}
