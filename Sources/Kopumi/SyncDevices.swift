// T39: this device's registration at the relay, the account's device list, one-shot invites (both
// ends) and key epochs. Protocol: protocol/SYNC.md, "Devices", "Invites", "Key epochs".
import CryptoKit
import Foundation
import KopumiCore

/// What a device asked to join with (`GET /invites/{id}`). Trusted only once `mac` verifies.
struct JoinRequest: Decodable, Equatable {
  let joined: Bool
  let devId, tokenHash, pub, name, platform, mac: String?
}

/// An invite this Mac is showing. Its secrets live only here, in memory.
struct OpenInvite {
  let invite: Invite
  let priv: Data
  let until: Date
}

@MainActor
final class SyncDevices: ObservableObject {
  private unowned let sync: Sync
  @Published private(set) var list: [RelayDevice] = []
  /// The invite on screen, and the device that answered it (waiting for a yes here).
  @Published private(set) var open: OpenInvite?
  @Published private(set) var asking: JoinRequest?
  /// Joining another device's account: waiting for its yes.
  @Published private(set) var joining = false
  @Published var note: String?
  /// It has no device registry (404): the shared token works until it is updated.
  var oldRelay = false
  private var registering: Task<Void, Error>?
  private var watch: Task<Void, Never>?
  private var joinTask: Task<Void, Never>?
  /// How often to ask the relay (checks go faster).
  var poll: Duration = .seconds(2)

  /// kv value: made here, not claimed at the relay yet.
  static let created = "new"
  static let joinTimeout: TimeInterval = 600

  init(sync: Sync) { self.sync = sync }

  /// Another account (or none).
  func reset() {
    (list, oldRelay, open, asking) = ([], false, nil, nil)
    watch?.cancel()
  }

  /// Snapshots only: show a given state.
  func force(_ l: [RelayDevice], open o: OpenInvite? = nil, asking j: JoinRequest? = nil) {
    (list, open, asking) = (l, o, j)
  }

  // MARK: registration

  private func key(_ a: SyncAccount) -> String { "device:" + a.id }
  func mark(_ a: SyncAccount, _ value: String?) { try? sync.store.setKV(key(a), value) }
  func registered(_ a: SyncAccount) -> Bool {
    (try? sync.store.kv(key(a))) == a.device.tokenHash
  }

  /// Before anything else is sent: the relay knows this device's own token (or can't: `oldRelay`).
  /// Changes nothing about clips.
  func ensure(_ a: SyncAccount) async throws {
    while let running = registering { _ = try? await running.value }
    guard !registered(a), !oldRelay else { return }
    let t = Task {
      defer { registering = nil }  // before anyone waiting wakes: they'd spin on a finished task
      try await register(a)
    }
    registering = t
    try await t.value
  }

  private func register(_ a: SyncAccount) async throws {
    // The likelier token first, then the other: the relay may know this device although the clip
    // database doesn't say so (it was replaced, or the reply was lost), or the account was created
    // on a relay that was older then.
    let new = (try? sync.store.kv(key(a))) == Self.created
    let tokens = new ? [a.device.token, a.authToken] : [a.authToken, a.device.token]
    var (code, data) = try await post(a, "/devices", try me(a), token: tokens[0])
    if code == 401 || (code == 410 && !new) {
      let second = try await post(a, "/devices", try me(a), token: tokens[1])
      if second.0 != 401 { (code, data) = second }
    }
    switch code {
    case 200: mark(a, a.device.tokenHash)
    case 404:
      oldRelay = true
      mark(a, nil)
    default: throw SyncError(code: code, body: data)
    }
  }

  /// Takes `a`, a new account, on its relay (`Sync.move`); the current pairing doesn't notice. Throws
  /// unless a relay that knows devices answers.
  func claim(_ a: SyncAccount) async throws {
    let (code, data) = try await post(a, "/devices", try me(a))
    guard code == 200 else { throw SyncError(code: code, body: data) }
    mark(a, a.device.tokenHash)
    do { _ = try await fetch(a) } catch {  // some other server said 200
      mark(a, nil)
      throw error
    }
  }

  private func me(_ a: SyncAccount) throws -> [String: Any] {
    [
      "devId": sync.store.deviceId, "tokenHash": a.device.tokenHash,
      "pub": try a.device.pub.base64EncodedString(),
      "name": Host.current().localizedName ?? "", "platform": "macOS",
    ]
  }

  /// `token` nil: this device's own.
  private func post(
    _ a: SyncAccount, _ path: String, _ body: [String: Any], token: String? = nil
  ) async throws -> (Int, Data) {
    try await send(a, path, "POST", body, token: token ?? a.device.token)
  }

  private func send(
    _ a: SyncAccount, _ path: String, _ method: String, _ body: [String: Any]? = nil,
    token: String? = nil
  ) async throws -> (Int, Data) {
    var req = sync.request(a, path, method: method, token: token)
    if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
    let (data, resp) = try await URLSession.shared.data(for: req)
    return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
  }

  // MARK: the list

  private struct ListReply: Decodable {
    let ep: Int
    let devices: [RelayDevice]
  }

  private func fetch(_ a: SyncAccount) async throws -> ListReply {
    try await sync.call(sync.request(a, "/devices", method: "GET"))
  }

  func refresh() async {
    guard let a = sync.account, !sync.blocked, (try? await ensure(a)) != nil, !oldRelay,
      let reply = try? await fetch(a), sync.account?.device == a.device
    else { return }
    list = reply.devices.filter { !$0.gone }
    known = nil
    let saved = try? JSONEncoder().encode(
      list.filter { $0.platform == "iOS" }.map { [$0.devId, $0.name] })
    try? sync.store.setKV("phones:" + a.id, saved.map { String(decoding: $0, as: UTF8.self) })
  }

  private var known: (account: String, phones: [RelayDevice])?

  /// The account's iPhones (T41); before the relay was asked, or without a network, the last known.
  var phones: [RelayDevice] {
    guard list.isEmpty else { return list.filter { $0.platform == "iOS" } }
    guard let a = sync.account else { return [] }
    if let known, known.account == a.id { return known.phones }  // the panel asks while it draws
    let json = (try? sync.store.kv("phones:" + a.id)) ?? nil
    let saved = try? JSONDecoder().decode([[String]].self, from: Data((json ?? "[]").utf8))
    let phones = (saved ?? []).filter { $0.count == 2 }
      .map { RelayDevice(devId: $0[0], name: $0[1], platform: "iOS") }
    known = (a.id, phones)
    return phones
  }

  func isMe(_ d: RelayDevice) -> Bool { d.devId == sync.store.deviceId }
  var legacyLive: Bool { list.contains(where: \.legacy) }

  /// `lost`: it may be in someone else's hands, so the others also move to a new key.
  func remove(_ d: RelayDevice, lost: Bool) async {
    guard let a = sync.account else { return }
    note = nil
    do {
      if lost {
        try await rotateKey(removing: d.devId)
      } else {
        let (code, data) = try await send(a, "/devices/\(d.devId)", "DELETE")
        guard code == 204 else { throw SyncError(code: code, body: data) }
      }
    } catch {
      note = "\(d.title) was not removed: \(error.localizedDescription). Try again."
    }
    await refresh()
  }

  /// "Turn Off on This Mac": the others stop seeing it (best effort: it turns off offline too).
  func leave() async {
    guard let a = sync.account else { return }
    let known = registered(a) && ![.unpaired, .removed].contains(sync.state)
    let req = sync.request(a, "/devices/\(sync.store.deviceId)", method: "DELETE")
    sync.use(nil, persist: persist)
    if known { _ = try? await URLSession.shared.data(for: req) }
  }

  private var persist: Bool { sync === Sync.shared }

  // MARK: key epochs

  /// A new account key, sealed to every device that stays; `removing` is gone in the same step.
  func rotateKey(removing gone: String) async throws {
    for _ in 0..<3 {
      guard var a = sync.account else { return }
      let now = try await fetch(a)
      if now.ep > a.epoch { a = try await adoptEpochs(a) }
      let ep = a.epoch + 1
      let next = randomBytes(32)
      let sender = X25519.PrivateKey()
      var keys: [String: String] = [:]
      for d in now.devices where !d.gone && !d.legacy && d.devId != gone {
        guard let pub = Data(base64Encoded: d.pub) else { throw SyncError("bad device key") }
        keys[d.devId] = try KeyWrap.seal(
          next,
          KeyWrap.key(
            priv: sender.rawRepresentation, pub: pub, info: KeyWrap.epoch, prev: a.newestKey),
          aad: a.id + d.devId + String(ep))
      }
      let (code, data) = try await post(
        a, "/epochs",
        [
          "ep": ep, "remove": gone, "keys": keys,
          "pub": sender.publicKey.rawRepresentation.base64EncodedString(),
        ])
      if code == 409 { continue }  // someone joined, left or changed the key just now
      guard code == 200 else { throw SyncError(code: code, body: data) }
      _ = try? await adoptEpochs(a)  // it's done; if this fails, the next sync gets the key
      return
    }
    throw SyncError("the device list keeps changing", kind: .busy)
  }

  private struct EpochReply: Decodable {
    struct Key: Decodable {
      let ep: Int
      let pub, wrapped: String
    }
    let keys: [Key]
  }

  /// Gets the keys newer than `a`'s, in order. None (or a bad one): this device can't read the
  /// account any more, which only pairing again fixes.
  func adoptEpochs(_ a: SyncAccount) async throws -> SyncAccount {
    let reply: EpochReply = try await sync.call(
      sync.request(a, "/epochs?since=\(a.epoch)", method: "GET"))
    var b = a
    for k in reply.keys where k.ep > b.epoch {
      guard k.ep == b.epoch + 1, let pub = Data(base64Encoded: k.pub),
        let plain = try? KeyWrap.open(
          k.wrapped,
          KeyWrap.key(priv: a.device.priv, pub: pub, info: KeyWrap.epoch, prev: b.newestKey),
          aad: a.id + sync.store.deviceId + String(k.ep)), plain.count == 32
      else { break }
      b.later.append(plain)
    }
    guard b.epoch > a.epoch else { throw SyncError("no key for this device", kind: .unpaired) }
    sync.adopted(b)
    print("sync: key epoch \(b.epoch)")
    return b
  }

  // MARK: inviting

  private struct TTL: Decodable { let ttl: Double }

  /// "Add Device": opens an invite and waits for a device to answer it.
  func invite() async {
    guard let a = sync.account else { return }
    note = nil
    do {
      try await ensure(a)
      guard !oldRelay else {
        note = "Your relay needs an update before you can add devices."
        return
      }
      let priv = X25519.PrivateKey()
      let inv = Invite(
        relay: a.relay, account: a.id, secret: randomBytes(16),
        inviterPub: priv.publicKey.rawRepresentation)
      let (code, data) = try await post(a, "/invites", ["id": inv.id])
      guard code == 200 else { throw SyncError(code: code, body: data) }
      let ttl = try JSONDecoder().decode(TTL.self, from: data).ttl
      open = OpenInvite(
        invite: inv, priv: priv.rawRepresentation, until: .now + min(ttl / 1000, 600))
      watch?.cancel()
      watch = Task {
        while !Task.isCancelled, open?.invite == inv {
          if asking == nil { await check() }
          if Date.now >= (open?.until ?? .distantFuture) { expire() }
          try? await Task.sleep(for: poll)
        }
      }
    } catch {
      note = "Couldn't make an invite: \(error.localizedDescription)."
    }
  }

  private func expire() {
    guard open != nil else { return }
    (open, asking) = (nil, nil)
    note = "The invite expired. Click Add Device to make a new one."
  }

  /// WS `{"join"}`: look now instead of at the next poll.
  func joinHint() { if open != nil, asking == nil { Task { await check() } } }

  /// Did a device answer? Only one that proves it has the link is shown.
  func check() async {
    guard let a = sync.account, let o = open else { return }
    guard let (code, data) = try? await send(a, "/invites/\(o.invite.id)", "GET"),
      open?.invite == o.invite, asking == nil
    else { return }
    if code == 404 { return expire() }
    guard code == 200, let j = try? JSONDecoder().decode(JoinRequest.self, from: data), j.joined
    else { return }
    guard let mac = j.mac, let hash = j.tokenHash, let dev = j.devId,
      let pub = Data(base64Encoded: j.pub ?? ""),
      o.invite.verifies(mac, pub: pub, tokenHash: hash, devId: dev), dev != sync.store.deviceId
    else {
      await closeInvite()
      note = "Something other than your device answered the invite, so it was cancelled. Try again."
      return
    }
    asking = j
  }

  /// "Add “Pixel 8” (Android)?"
  func answer(_ yes: Bool) async {
    guard var a = sync.account, let o = open, let j = asking else { return }
    guard yes else { return await closeInvite() }
    guard let dev = j.devId, let pub = Data(base64Encoded: j.pub ?? "") else { return }
    do {
      let wrap = try KeyWrap.key(priv: o.priv, pub: pub, info: KeyWrap.invite)
      var added = false
      for _ in 0..<3 where !added {
        let (code, data) = try await post(
          a, "/invites/\(o.invite.id)/accept",
          ["wrapped": try KeyWrap.seal(a.keys, wrap, aad: a.id + dev), "ep": a.epoch])
        added = code == 200
        // an earlier try may have arrived although its reply didn't
        if code == 404 {
          added = try await fetch(a).devices.contains {
            !$0.gone && $0.devId == dev && $0.pub == j.pub
          }
          guard added else { return expire() }
        }
        guard added || (code == 409 && String(decoding: data, as: UTF8.self).contains("old epoch"))
        else { throw SyncError(code: code, body: data) }
        if !added { a = try await adoptEpochs(a) }  // the key just changed on another device
      }
      guard added else { throw SyncError("the relay is busy") }
      (open, asking) = (nil, nil)
      await refresh()
    } catch {
      note = "Couldn't add the device: \(error.localizedDescription). Try again."
    }
  }

  /// Hidden, declined or done: the link stops working.
  func closeInvite() async {
    guard let o = open else { return }
    (open, asking) = (nil, nil)
    watch?.cancel()
    if let a = sync.account { _ = try? await send(a, "/invites/\(o.invite.id)", "DELETE") }
  }

  // MARK: joining

  func join(_ inv: Invite) {
    joinTask?.cancel()
    (joining, note) = (true, nil)
    joinTask = Task {
      let problem = await joinNow(inv)
      guard !Task.isCancelled else { return }
      (joining, note) = (false, problem)
    }
  }

  func cancelJoin() {
    joinTask?.cancel()
    joining = false
  }

  /// Asks to join and waits for the other device's yes. Returns what went wrong, or nil.
  /// The current pairing (if any) stays until the key is here.
  func joinNow(_ inv: Invite) async -> String? {
    // The key comes with the yes; until then the account only holds this device's own keys.
    let a = SyncAccount(relay: inv.relay, id: inv.account, key: Data(count: 32))
    let path = "/invites/\(inv.id)"
    let used =
      "This invite expired or was already used. Click Add Device on the other device again."
    let deadline = Date.now + Self.joinTimeout
    var (asked, sure, lost) = (false, false, false)
    do {
      var body = try me(a)
      body["mac"] = inv.mac(
        pub: try a.device.pub, tokenHash: a.device.tokenHash, devId: sync.store.deviceId)
      while Date.now < deadline, !Task.isCancelled {
        // the same keys on every try, so a lost reply doesn't use the invite up
        let sent =
          asked
          ? try? await send(a, path + "/key", "GET", token: a.device.token)
          : try? await post(a, path + "/join", body)
        switch (asked, sent?.0) {
        case (false, 200): (asked, sure) = (true, true)
        // a try without a reply may have arrived, and been accepted since
        case (false, 404) where lost: (asked, lost) = (true, false)
        case (false, 404), (false, 409): return used
        case (false, nil): lost = true
        case (false, 400): return "The relay refused this Mac's request to join."
        case (true, 200): return try joined(a, inv, sent!.1)
        case (true, 404), (true, 410): return sure ? "The other device didn't add this Mac." : used
        default: break  // 202: waiting; no network, busy: again
        }
        try? await Task.sleep(for: poll)
      }
      return Task.isCancelled ? nil : "The other device didn't answer. Make a new invite there."
    } catch {
      return "Couldn't join: \(error.localizedDescription)."
    }
  }

  private struct KeyReply: Decodable { let wrapped: String }

  private func joined(_ a: SyncAccount, _ inv: Invite, _ data: Data) throws -> String? {
    let wrapped = try JSONDecoder().decode(KeyReply.self, from: data).wrapped
    let keys = try KeyWrap.open(
      wrapped, KeyWrap.key(priv: a.device.priv, pub: inv.inviterPub, info: KeyWrap.invite),
      aad: a.id + sync.store.deviceId)
    guard var b = SyncAccount(relay: a.relay, id: a.id, keys: keys) else {
      return "The other device sent a key this Mac can't read."
    }
    guard !Task.isCancelled else { return nil }
    b.device = a.device
    mark(b, b.device.tokenHash)
    try sync.store.markAllDirty()  // live clips only, never tombstones
    sync.use(b, persist: persist)
    return nil
  }
}

extension Prefs {
  static let syncDirectionKey = "syncDirection"
  static var syncDirection: SyncDirection {
    SyncDirection(rawValue: UserDefaults.standard.string(forKey: syncDirectionKey) ?? "") ?? .both
  }
}

extension SyncKeychain {
  /// Never change the service: an existing pairing is stored under it.
  static let mac = SyncKeychain(service: "com.daliys.kopumi.sync")
}
