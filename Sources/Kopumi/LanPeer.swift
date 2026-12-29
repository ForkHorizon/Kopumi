// Pictures and files straight from this account's other devices on the same Wi-Fi (T49): the server
// that hands ours out, and the browser that finds theirs. Only blob bytes; records stay on the relay.
// Protocol: protocol/SYNC.md, "LAN". The client and the race: BlobDownload.swift.
import CryptoKit
import Foundation
import KopumiCore
import Network
import SwiftUI

@MainActor
final class LanPeer: ObservableObject {
  static let maxTransfers = 2
  /// Open connections at most, so strangers can't pile them up.
  static let maxOpen = 8
  /// Of those, from one address. ponytail: a machine with several addresses can still fill all 8 for a
  /// few seconds at a time; pictures then use the relay. Count idle connections if that ever matters.
  static let maxOpenEach = 3
  /// Peers asked for one blob at most: anyone here can announce more under the same name.
  static let maxAsked = 4

  private unowned let sync: Sync
  /// Whether to run (checks set their own).
  var enabled: () -> Bool = { Prefs.lan }
  /// Checks: only this port of 127.0.0.1, no Bonjour (no Local Network prompt, nothing leaves the Mac).
  var loopback = false
  /// Checks: peers without Bonjour.
  var fixedPeers: [NWEndpoint]?

  /// Other devices of this account on this network.
  @Published private(set) var peers = 0
  /// macOS or the user keeps Kopumi off the local network.
  @Published private(set) var denied = false
  private(set) var listener: NWListener?
  private var browser: NWBrowser?
  private var found: [NWEndpoint] = []
  /// Our own service, as mDNS named it: not a peer.
  private var own: Set<String> = []
  private var name: String?
  private var retryAt: Int64 = 0
  private var guardian = LanGuard()
  private var open: [ObjectIdentifier: NWConnection] = [:]
  var transfers = 0  // checks set it
  /// One big file at a time, beside the pictures.
  var sendingFile = false
  var peakOpen = 0  // for the checks
  var opened: Int { open.count }

  init(sync: Sync) { self.sync = sync }

  var running: Bool { listener != nil || browser != nil }

  /// TCP, never over mobile data or an expensive network (a phone's hotspot).
  nonisolated static func parameters() -> NWParameters {
    let p = NWParameters.tcp
    p.prohibitedInterfaceTypes = [.cellular]
    p.prohibitExpensivePaths = true
    return p
  }

  /// Starts, stops or renames to match the settings, the account and the UTC day. Cheap when nothing
  /// changed: the app calls it every 10 s.
  func update(now: Int64 = nowMs()) {
    guard enabled(), let a = sync.account else { return stop() }
    let name = LanWire.name(a.lanKey, now: now)
    // A new day: announced under its new name. Only the listener goes; a transfer that is running
    // and the peers found stay. (nil after a failure: `retryAt` stays.)
    if self.name != nil, name != self.name {
      listener?.cancel()
      listener = nil
    }
    guard now >= retryAt else { return }
    self.name = name
    // "Only receive": nothing leaves this Mac, over the LAN neither.
    if sync.direction() == .receive { stopServer() } else if listener == nil { serve(name) }
    if browser == nil, !loopback { browse() }
  }

  func stop() {
    stopServer()
    browser?.cancel()
    (browser, name, retryAt) = (nil, nil, 0)
    found = []
    if peers != 0 { peers = 0 }
    if denied { denied = false }
  }

  private func stopServer() {
    listener?.cancel()
    listener = nil
    own = []
    for c in open.values { c.cancel() }
    open = [:]
  }

  /// The listener or browser died: start again with the next `update` a minute from now.
  func failed(_ error: NWError) {
    let refused = Self.isDenied(error)
    print("lan: \(error)")
    stop()
    denied = refused
    retryAt = nowMs() + 60_000
  }

  private static func isDenied(_ e: NWError) -> Bool {
    if case .dns(let code) = e { return code == -65570 }  // kDNSServiceErr_PolicyDenied
    return false
  }

  // MARK: finding peers

  private func browse() {
    let b = NWBrowser(
      for: .bonjour(type: LanWire.service, domain: nil), using: Self.parameters())
    b.stateUpdateHandler = { [weak self, weak b] state in
      MainActor.assumeIsolated {
        guard let self, let b, b === self.browser else { return }
        switch state {
        case .failed(let e): self.failed(e)
        case .waiting(let e): self.denied = Self.isDenied(e)
        case .ready: self.denied = false
        default: break
        }
      }
    }
    b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
      MainActor.assumeIsolated {
        guard let self, let b, b === self.browser else { return }
        self.found = results.map(\.endpoint)
        self.count()
      }
    }
    browser = b
    b.start(queue: .main)
  }

  private func count() {
    let n = endpoints().count
    if n != peers { peers = n }
  }

  /// The devices of this account to ask.
  private func endpoints() -> [NWEndpoint] {
    if let fixedPeers { return fixedPeers }
    guard let key = sync.account?.lanKey else { return [] }
    let now = nowMs()
    return found.filter {
      guard case .service(let name, _, _, _) = $0 else { return false }
      return !own.contains(name) && LanWire.matches(name, key, now: now)
    }
  }

  /// A fetch that asks each peer in turn, or nil when there is nobody to ask. Only a blob that opens
  /// counts: anyone on this network can claim to be a peer.
  func source(_ id: String, _ a: SyncAccount) -> (@Sendable () async throws -> OpenedBlob)? {
    let peers = enabled() ? Array(endpoints().prefix(Self.maxAsked)) : []
    guard !peers.isEmpty else { return nil }
    let device = sync.store.deviceId
    return {
      var last: Error = BlobError.notFound
      for peer in peers {
        do {
          // signed for each peer: a nonce is good once
          guard let req = LanWire.request(id, key: a.lanKey, device: device, now: nowMs()) else {
            throw SyncError("bad id")
          }
          return try OpenedBlob(try await LanClient.get(peer, req), id: id, account: a)
        } catch { last = error }
        try Task.checkCancellation()
      }
      throw last
    }
  }

  // MARK: serving ours

  private func serve(_ name: String) {
    let p = Self.parameters()
    if loopback { p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
    guard let l = try? NWListener(using: p) else {
      retryAt = nowMs() + 60_000
      return
    }
    if !loopback { l.service = NWListener.Service(name: name, type: LanWire.service) }
    l.serviceRegistrationUpdateHandler = { [weak self, weak l] change in
      MainActor.assumeIsolated {
        guard let self, let l, l === self.listener else { return }
        // Two devices of the account: mDNS calls the second "<name> (2)".
        switch change {
        case .add(.service(let name, _, _, _)): self.own.insert(name)
        case .remove(.service(let name, _, _, _)): self.own.remove(name)
        default: break
        }
        self.count()
      }
    }
    l.stateUpdateHandler = { [weak self, weak l] state in
      MainActor.assumeIsolated {
        guard let self, let l, l === self.listener else { return }
        if case .failed(let e) = state { self.failed(e) }
      }
    }
    l.newConnectionHandler = { [weak self, weak l] c in
      MainActor.assumeIsolated {
        guard let self, let l, l === self.listener, self.open.count < Self.maxOpen else {
          return c.cancel()
        }
        self.accept(c)
      }
    }
    listener = l
    l.start(queue: .main)
  }

  private func accept(_ c: NWConnection) {
    let from = Self.address(c.endpoint)
    guard open.values.count(where: { Self.address($0.endpoint) == from }) < Self.maxOpenEach else {
      return c.cancel()
    }
    open[ObjectIdentifier(c)] = c
    peakOpen = max(peakOpen, open.count)
    c.start(queue: .main)
    Task {
      let deadline = Task {
        try await Task.sleep(for: .seconds(5))
        c.cancel()  // no whole request yet
      }
      let request = try? await Self.readHead(c)
      deadline.cancel()
      if let request { await answer(c, request) }
      c.cancel()
      open[ObjectIdentifier(c)] = nil
    }
  }

  private static func readHead(_ c: NWConnection) async throws -> Data {
    var data = Data()
    while true {
      let (chunk, ended) = try await c.receiveSome()
      data += chunk
      if let head = LanWire.head(data) { return head }
      if data.count > LanWire.maxHead || ended { return data }  // not ours: 400
    }
  }

  private func answer(_ c: NWConnection, _ head: Data) async {
    let (status, request) = judge(head, from: Self.address(c.endpoint), now: nowMs())
    if let request, request.file, let a = sync.account {
      sendingFile = true
      defer { sendingFile = false }
      if let file = await LanFile.find(request.id, in: sync.store) {
        return await LanFile.send(file, on: c, account: a) { self.servable(request.id) }
      }
    }
    let id = request.flatMap { $0.file ? nil : $0.id }
    let limit = Task {
      try await Task.sleep(for: .seconds(120))
      c.cancel()  // a reader that stalls keeps no transfer slot
    }
    defer { limit.cancel() }
    var body = Data()
    var final = request?.file == true ? 404 : status
    if let id, let a = sync.account {
      transfers += 1
      if let sealed = await Self.sealed(id, store: sync.store, account: a) {
        body = sealed
      } else {
        final = 404
      }
    }
    defer { if id != nil { transfers -= 1 } }
    let reply = LanWire.reply(final, body: body)
    guard (try? await c.sendAll(reply)) != nil else { return }
    // Who got no blob is not waited for long.
    let refused = Task {
      if final == 200 { return }
      try await Task.sleep(for: .seconds(1))
      c.cancel()
    }
    defer { refused.cancel() }
    await c.finish()
  }

  /// The status for a request and, for a 200, what it asks. Pure but for the guard's own counters.
  func judge(_ head: Data, from address: String, now: Int64) -> (Int, LanWire.Request?) {
    guard guardian.admit(address, now: now) else { return (429, nil) }
    guard let r = LanWire.parse(head) else { return (400, nil) }
    guard enabled(), let key = sync.account?.lanKey, guardian.verify(r, key: key, now: now) else {
      return (401, nil)
    }
    guard sync.direction() != .receive, servable(r.id) else { return (404, nil) }
    let free = r.file ? !sendingFile : transfers < Self.maxTransfers
    return free ? (200, r) : (429, nil)
  }

  /// Never a secret, a deleted or an expired clip (`clip(id:)` leaves those out).
  private func servable(_ id: String) -> Bool {
    guard let c = try? sync.store.clip(id: id), !c.sensitive else { return false }
    return c.kind == .image || c.kind == .files
  }

  /// The blob as `Sync.upload` would send it; read here, encoded and sealed off the main actor.
  static func sealed(_ id: String, store: Store, account: SyncAccount) async -> Data? {
    guard let clip = try? store.clip(id: id), let blobs = try? store.blobs(id: id), !blobs.isEmpty
    else { return nil }
    let kind = clip.kind
    return await Task.detached(priority: .utility) {
      guard let p = kind == .image ? imagePayload(blobs) : filePayload(blobs) else { return nil }
      return try? Data(
        account.seal(Data((p.mime + "\n").utf8) + p.data, id: "blob:" + id).utf8)
    }.value
  }

  private static func address(_ e: NWEndpoint) -> String {
    if case .hostPort(let host, _) = e { return "\(host)" }
    return "\(e)"
  }
}

/// Settings › Sync: the switch, and what it does. The first time these rows are on screen LAN
/// transfers turn on, so macOS asks for the local network right beside the reason.
struct LanRows: View {
  @ObservedObject var sync: Sync
  @AppStorage(Prefs.lanKey) private var on = false
  @State private var seen = false

  var body: some View {
    Toggle("Fast transfers on the same Wi-Fi", isOn: $on)
      .onChange(of: on) { sync.lan?.update() }
    Text(
      "Pictures and files come straight from your other devices when they are on this Wi-Fi, still "
        + "encrypted; everything else uses the relay. Files over 8 MB (up to 2 GB) only go this way: "
        + "on your Android phone, tap the file to get it. macOS asks once to allow the local network."
    ).font(.caption).foregroundStyle(.secondary)
      // Really in view (a Form appears whole, scrolled away or not), and for a second.
      .onScrollVisibilityChange(threshold: 0.9) { seen = $0 }
      .task(id: seen) {
        guard seen, sync.lan != nil else { return }
        guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }  // gone again
        if UserDefaults.standard.object(forKey: Prefs.lanKey) == nil { on = true }
      }
    if on, let lan = sync.lan { LanStatusRows(lan: lan) }
    if let last = sync.lastTransfer { LabeledContent("Last picture", value: last.rawValue) }
  }
}

private struct LanStatusRows: View {
  @ObservedObject var lan: LanPeer

  var body: some View {
    LabeledContent("Same Wi-Fi peers", value: "\(lan.peers)")
    if lan.denied {
      Text(
        "macOS keeps Kopumi off the local network, so pictures use the relay. To change it: System "
          + "Settings › Privacy & Security › Local Network."
      ).font(.caption).foregroundStyle(.secondary)
    }
  }
}
