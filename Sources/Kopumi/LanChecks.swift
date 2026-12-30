// T49 checks: LAN keys and requests against lan.json, what the server lets through, the race with
// the relay on fakes (--check), and a picture over 127.0.0.1 beside a real relay (--check-sync).
import CryptoKit
import Foundation
import KopumiCore
import Network

private struct LanVector: Decodable {
  struct Name: Decodable { let utcDay, name: String }
  struct Request: Decodable {
    let id, path, nonce, mac: String
    let ts: Int64
  }
  let accountKeyHex, lanKeyHex, service: String
  let now: Int64
  let names: [Name]
  let request: Request
}

@MainActor
func checkLan() async throws {
  let v = try vector("lan.json", LanVector.self)
  let bytes = stride(from: 0, to: 64, by: 2).map {
    UInt8(v.accountKeyHex.dropFirst($0).prefix(2), radix: 16)!
  }
  let account = SyncAccount(
    relay: URL(string: "https://relay.example.com")!, id: UUID().uuidString.lowercased(),
    key: Data(bytes))
  let key = account.lanKey
  let hex = key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
  precondition(hex == v.lanKeyHex && LanWire.service == v.service, "lan key")
  let day: Int64 = 86_400_000
  for (i, n) in v.names.enumerated() {
    let at = v.now + Int64(i - 1) * day
    precondition(LanWire.name(key, now: at) == n.name, "name of \(n.utcDay)")
    precondition(LanWire.matches(n.name, key, now: v.now), "\(n.utcDay) is within a day")
  }
  precondition(LanWire.matches(v.names[1].name + " (2)", key, now: v.now), "a second device")
  precondition(!LanWire.matches(v.names[0].name, key, now: v.now + day), "two days ago")
  precondition(!LanWire.matches(v.names[1].name + "x", key, now: v.now), "another name")
  var later = account
  later.later = [randomBytes(32)]
  precondition(!LanWire.matches(v.names[1].name, later.lanKey, now: v.now), "an old key epoch")

  let raw = LanWire.request(
    v.request.id, key: key, device: "dev-b", now: v.request.ts, nonce: v.request.nonce)!
  let head = LanWire.head(raw)!
  let r = LanWire.parse(head)!
  precondition(
    r.id == v.request.id && r.ts == v.request.ts && r.nonce == v.request.nonce
      && r.mac == v.request.mac, "request: \(r)")
  checkLanGuard(r, key: key)
  checkLanParser(String(decoding: head, as: UTF8.self))
  try checkLanServer(account)
  try await checkBlobRace()
  print("lan passed")
}

@MainActor
private func checkLanGuard(_ r: LanWire.Request, key: SymmetricKey) {
  var g = LanGuard()
  precondition(!g.verify(r, key: SymmetricKey(size: .bits256), now: r.ts), "another account's key")
  precondition(!g.verify(r, key: key, now: r.ts + 30_001), "stale")
  precondition(!g.verify(r, key: key, now: r.ts - 30_001), "from the future")
  precondition(g.verify(r, key: key, now: r.ts - 30_000), "refused ones don't burn the nonce")
  precondition(!g.verify(r, key: key, now: r.ts + 30_000), "a replay, as late as it could be")
  for ts in [Int64.min, .max] {
    let odd = LanWire.parse(
      LanWire.head(LanWire.request(r.id, key: key, device: "dev-b", now: ts)!)!)!
    precondition(!g.verify(odd, key: key, now: r.ts), "a hostile time")
  }
  for i in 0..<LanGuard.perMinute { precondition(g.admit("10.0.0.2", now: Int64(i)), "\(i)") }
  precondition(!g.admit("10.0.0.2", now: 59_999), "31 in a minute")
  precondition(g.admit("10.0.0.3", now: 59_999), "another address")
  precondition(g.admit("10.0.0.2", now: 60_000), "a minute after the first")
}

private func checkLanParser(_ good: String) {
  func parses(_ s: String) -> Bool { LanWire.parse(Data(s.utf8)) != nil }
  precondition(parses(good), "ours")
  for (from, to) in [
    ("GET ", "POST "), ("HTTP/1.1", "HTTP/1.0"), ("/v1/lan/blob/", "/v1/lan/clip/"),
    ("/blob/0", "/blob/../0"), ("/blob/0", "/blob/%2e"), ("X-Kopumi-Ts: ", "X-Kopumi-Ts: x"),
    ("X-Kopumi-Nonce: 00", "X-Kopumi-Nonce: "), ("X-Kopumi-Mac:", "X-Other:"),
    ("Host: kopumi", "Host"), ("Host:", "X-Kopumi-Ts: 1\r\nHost:"),
  ] {
    let bad = good.replacingOccurrences(of: from, with: to)
    precondition(bad != good && !parses(bad), "malformed: \(from) → \(to)")
  }
  precondition(!parses("") && !parses("\r\n") && !parses("GET"), "empty")
  let pad = "\r\nX-Pad: " + String(repeating: "a", count: LanWire.maxHead)
  precondition(!parses(good + pad), "over 8 KB")
  precondition(LanWire.head(Data("GET /".utf8)) == nil, "not all there yet")
  let ok = LanWire.parseReply(LanWire.head(LanWire.reply(200, body: Data("abc".utf8)))!)
  precondition(ok?.status == 200 && ok?.length == 3, "reply")
  for bad in [
    "HTTP/1.1 200 OK", "HTTP/1.1 200 OK\r\nContent-Length: -1",
    "HTTP/1.1 200 OK\r\nContent-Length: 99999999999", "nonsense",
  ] {
    precondition(LanWire.parseReply(Data(bad.utf8)) == nil, "reply: \(bad)")
  }
}

/// Who gets what, without a socket: `judge` on a store with a picture, a secret one and a text.
@MainActor
private func checkLanServer(_ account: SyncAccount) throws {
  let store = try Store(path: ":memory:", deviceId: "dev-a")
  func picture(_ n: UInt8, secret: Bool = false) throws -> String {
    var c = NewClip(
      kind: .image, text: nil, contentHash: "image:\(n)", blobs: [("public.png", Data([n]))])
    c.sensitive = secret
    return try store.upsert(c)
  }
  let id = try picture(1)
  let secret = try picture(2, secret: true)
  let gone = try picture(3)
  try store.delete(id: gone)
  let text = try store.upsert(clip("words"))
  let sync = Sync(store: store, account: account)
  let lan = LanPeer(sync: sync)
  var on = true
  lan.enabled = { on }
  let now = nowMs()
  var from = 0
  func ask(_ id: String, key: SymmetricKey? = nil) -> Int {
    from += 1  // a new address each time: the limit is checked below
    let raw = LanWire.request(id, key: key ?? account.lanKey, device: "dev-b", now: now)!
    return lan.judge(LanWire.head(raw)!, from: "10.0.0.\(from)", now: now).0
  }
  precondition(ask(id) == 200, "a picture")
  precondition(ask(secret) == 404, "a secret: as if it weren't there")
  precondition(ask(gone) == 404 && ask(text) == 404 && ask(uuidv7()) == 404, "nothing to serve")
  precondition(ask(id, key: SymmetricKey(size: .bits256)) == 401, "a stranger")
  precondition(ask(secret, key: SymmetricKey(size: .bits256)) == 401, "who learns nothing")
  lan.transfers = LanPeer.maxTransfers
  precondition(ask(id) == 429 && ask(secret) == 404, "two at a time")
  lan.transfers = 0
  let once = LanWire.head(
    LanWire.request(id, key: account.lanKey, device: "dev-b", now: now)!)!
  precondition(lan.judge(once, from: "a", now: now).0 == 200, "once")
  precondition(lan.judge(once, from: "b", now: now).0 == 401, "a replay")
  precondition(lan.judge(Data("GET / HTTP/1.1".utf8), from: "c", now: now).0 == 400, "not ours")
  for _ in 0..<30 { _ = lan.judge(Data(), from: "flood", now: now) }
  let flood = LanWire.head(
    LanWire.request(id, key: account.lanKey, device: "dev-b", now: now)!)!
  precondition(lan.judge(flood, from: "flood", now: now).0 == 429, "31st in a minute")
  // A failed listener waits a minute, whatever else calls `update`.
  lan.loopback = true
  lan.update(now: now)
  precondition(lan.running, "serving")
  lan.failed(.posix(.ENETDOWN))
  lan.update(now: nowMs())
  precondition(!lan.running, "not at once")
  lan.update(now: nowMs() + 61_000)
  precondition(lan.running, "a minute later")
  lan.stop()
  sync.direction = { .receive }
  precondition(ask(id) == 404, "only receive: nothing leaves")
  sync.direction = { .both }
  on = false
  precondition(ask(id) == 401, "switched off")
}

/// The race on fakes that end when told to, so no timing is assumed (a head start of an hour = "the
/// relay may only start because LAN failed").
@MainActor
private func checkBlobRace() async throws {
  typealias Fetch = @Sendable () async throws -> String
  let never: Fetch = {
    try await Task.sleep(for: .seconds(3600))
    return "never"
  }
  func fails(_ e: Error) -> Fetch { { throw e } }
  let hour = Duration.seconds(3600)

  let fast = try await BlobRace.run(lan: { "lan" }, headStart: hour, relay: never)
  precondition(fast == ("lan", .lan), "LAN is fast: \(fast)")
  let slow = try await BlobRace.run(lan: never, headStart: .zero, relay: { "relay" })
  precondition(slow == ("relay", .relay), "LAN is slow: the relay wins, LAN is cancelled")
  let failed = try await BlobRace.run(
    lan: fails(SyncError("gone")), headStart: hour, relay: { "relay" })
  precondition(failed == ("relay", .relay), "LAN fails: the relay starts at once")
  let alone = try await BlobRace.run(lan: nil, headStart: hour, relay: { "relay" })
  precondition(alone == ("relay", .relay), "no peer: the relay starts at once")
  // The relay doesn't have it yet, LAN is still sending: LAN's one counts.
  let late = try await BlobRace.run(
    lan: {
      try await Task.sleep(for: .milliseconds(100))
      return "lan"
    }, headStart: .zero, relay: fails(BlobError.notFound))
  precondition(late == ("lan", .lan), "a relay 404 doesn't end it")
  do {
    _ = try await BlobRace.run(
      lan: fails(SyncError("gone")), headStart: .zero, relay: fails(BlobError.notFound))
    preconditionFailure("both failed")
  } catch { precondition(error as? BlobError == .notFound, "the relay's reason: \(error)") }
  do {
    _ = try await BlobRace.run(
      lan: never, headStart: .zero, grace: .zero, relay: fails(BlobError.notFound))
    preconditionFailure("a peer that never ends")
  } catch { precondition(error as? BlobError == .notFound, "given up: \(error)") }
  let cancelled = Task { try await BlobRace.run(lan: never, headStart: .zero, relay: never) }
  cancelled.cancel()
  if case .success = await cancelled.result { preconditionFailure("cancelled") }
}

/// A picture from A to B over 127.0.0.1 that the relay no longer has, then one from the relay when
/// the peer is gone. Real sockets; no Bonjour, so no Local Network prompt.
@MainActor
func checkLanTransfer(_ a: Sync, _ b: Sync) async throws {
  func share(_ width: Int) async throws -> (id: String, data: Data) {
    let pic = imageClip(
      encoded(testImage(width, 800, noise: true), .png), uti: "public.png", sourceApp: "x")!
    let id = try a.store.upsert(pic)
    await a.runToEnd()
    let real = b.fetcher.fetch  // B hears of the picture but doesn't get it yet
    b.fetcher.fetch = { _, _ in throw BlobError.notFound }
    await b.syncNow()
    try await settleBlobs(b)
    b.fetcher.fetch = real
    return (id, pic.blobs[0].data)
  }
  let server = try await lanCheckServer(a)
  defer { server.stop() }
  let peer = NWEndpoint.hostPort(host: "127.0.0.1", port: server.listener!.port!)
  let lan = LanPeer(sync: b)
  (lan.enabled, lan.loopback, lan.fixedPeers) = ({ true }, true, [peer])
  b.lan = lan
  defer { b.lan = nil }

  let first = try await share(1300)
  let account = a.account!
  try await dropFromRelay(first.id, a)
  try await b.fetcher.fetchNow(first.id)
  expect(try b.store.blobs(id: first.id).first?.data == first.data, "same bytes over LAN")
  precondition(b.lastTransfer == .lan && b.blobSources[first.id] == .lan, "via Wi-Fi")
  precondition(b.diagnostics().contains("last picture: via Wi-Fi"), "in the report")
  let mark = try b.store.kv(b.blobKey(account, first.id))
  precondition(mark == "0", "not noted as uploaded: \(mark ?? "nil")")

  try await checkLanReupload(b, first.id)

  // On the wire: a stranger, and a picture that isn't there.
  let stranger = LanWire.request(
    first.id, key: SymmetricKey(size: .bits256), device: "dev-b", now: nowMs())!
  let unknown = LanWire.request(uuidv7(), key: account.lanKey, device: "dev-b", now: nowMs())!
  for (request, status) in [(stranger, "401"), (unknown, "404")] {
    do {
      _ = try await LanClient.get(peer, request)
      preconditionFailure("served a \(status)")
    } catch let e as SyncError { precondition("\(e)".contains(status), "\(status): \(e)") }
  }
  for _ in 0..<500 where server.transfers > 0 { try await Task.sleep(for: .milliseconds(10)) }
  precondition(server.transfers == 0, "slots are given back")

  try await checkLanStrangers(server, peer)

  // A peer that answers with something nobody in the account sealed: the relay's one counts.
  let impostor = try await lanImpostor()
  defer { impostor.cancel() }
  let real = lan.fixedPeers
  lan.fixedPeers = [.hostPort(host: "127.0.0.1", port: impostor.port!)]
  let faked = try await share(1303)
  try await b.fetcher.fetchNow(faked.id)
  expect(try b.store.blobs(id: faked.id).first?.data == faked.data, "the real bytes")
  precondition(b.lastTransfer == .relay, "never the impostor's")
  lan.fixedPeers = real

  let request = LanWire.request(first.id, key: account.lanKey, device: "dev-b", now: nowMs())!
  try await checkLanMidnight(server, peer, request)

  // The peer left: it still arrives.
  server.enabled = { false }
  server.update()
  precondition(!server.running, "switched off: no listener")
  let second = try await share(1301)
  try await b.fetcher.fetchNow(second.id)
  expect(try b.store.blobs(id: second.id).first?.data == second.data, "same bytes")
  precondition(b.lastTransfer == .relay, "via relay")
  print("lan transfer passed")
}

/// A new day gives the server a new name; a connection that is open gets its picture all the same.
@MainActor
private func checkLanMidnight(_ server: LanPeer, _ peer: NWEndpoint, _ request: Data) async throws {
  let old = server.listener
  let c = NWConnection(to: peer, using: LanPeer.parameters())
  defer { c.cancel() }
  c.start(queue: .main)
  for _ in 0..<500 where server.opened == 0 { try await Task.sleep(for: .milliseconds(10)) }
  server.update(now: nowMs() + 86_400_000)
  try await c.sendAll(request)
  let answer = try await c.receiveSome().0
  precondition(answer.starts(with: Data("HTTP/1.1 200".utf8)), "not cut off by the new name")
  precondition(server.listener !== old && server.listener != nil, "a new day, a new name")
}

/// A picture that came over Wi-Fi: its next push uploads it only when the relay has no copy.
@MainActor
private func checkLanReupload(_ b: Sync, _ id: String) async throws {
  let account = b.account!
  // B changes it: only now does B look whether the relay has it, and uploads it, since it doesn't.
  let before = try await b.onRelay(id, account)
  try b.store.setPinned(id: id, true)
  await b.runToEnd()
  let after = try await b.onRelay(id, account)
  precondition(!before && after, "uploaded when missing: \(before) \(after)")
  // The relay has it: noted, without another upload.
  try b.store.setKV(b.blobKey(account, id), "0")
  func stored() async throws -> Data {  // sealed anew by each upload, so another one would show
    try await URLSession.shared.data(for: b.request(account, "/blobs/\(id)", method: "GET")).0
  }
  let sealed = try await stored()
  try b.store.setPinned(id: id, false)
  await b.runToEnd()
  let noted = try b.store.kv(b.blobKey(account, id))
  let now = try await stored()
  precondition(noted != "0" && now == sealed, "not uploaded twice: \(noted ?? "nil")")
}

/// Answers every request with a 200 and bytes no account sealed.
@MainActor
private func lanImpostor() async throws -> NWListener {
  let p = LanPeer.parameters()
  p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
  let l = try NWListener(using: p)
  l.newConnectionHandler = { c in
    c.start(queue: .main)
    c.send(
      content: LanWire.reply(200, body: Data("bm90IHNlYWxlZA==".utf8)), completion: .idempotent)
  }
  l.start(queue: .main)
  for _ in 0..<500 where (l.port?.rawValue ?? 0) == 0 {
    try await Task.sleep(for: .milliseconds(10))
  }
  return l
}

/// Idle connections from one address leave room for others, and a refused one is let go.
@MainActor
private func checkLanStrangers(_ server: LanPeer, _ peer: NWEndpoint) async throws {
  server.peakOpen = 0  // the peak: a busy Mac may stall past the moment to look
  let idle = (0..<6).map { _ in NWConnection(to: peer, using: LanPeer.parameters()) }
  for c in idle { c.start(queue: .main) }
  for _ in 0..<3000 where server.peakOpen < LanPeer.maxOpenEach {
    try await Task.sleep(for: .milliseconds(10))
  }
  try await Task.sleep(for: .milliseconds(200))
  precondition(server.peakOpen == LanPeer.maxOpenEach, "3 of 8 at most: \(server.peakOpen)")
  for _ in 0..<3000 where server.opened > 0 { try await Task.sleep(for: .milliseconds(10)) }
  precondition(server.opened == 0, "let go after 5 s without a request")
  for c in idle { c.cancel() }
  let bad = NWConnection(to: peer, using: LanPeer.parameters())
  bad.start(queue: .main)
  try await bad.sendAll(Data("GET / HTTP/1.1\r\n\r\n".utf8))  // and never closes
  for _ in 0..<500 where server.opened == 0 { try await Task.sleep(for: .milliseconds(10)) }
  for _ in 0..<3000 where server.opened > 0 { try await Task.sleep(for: .milliseconds(10)) }
  precondition(server.opened == 0, "a refused one that stays open is closed")
  bad.cancel()
}

/// `s` serving on a free port of 127.0.0.1 (which the Android emulator reaches as 10.0.2.2).
@MainActor
func lanCheckServer(_ s: Sync) async throws -> LanPeer {
  let server = LanPeer(sync: s)
  (server.enabled, server.loopback) = ({ true }, true)
  server.update()
  for _ in 0..<500 where (server.listener?.port?.rawValue ?? 0) == 0 {
    try await Task.sleep(for: .milliseconds(10))
  }
  print("LAN", server.listener?.port?.rawValue ?? 0)
  return server
}

/// A picture whose record is on the relay and whose bytes only `s` has.
@MainActor
func shareOffRelay(_ s: Sync, width: Int) async throws {
  let pic = imageClip(
    encoded(testImage(width, 800, noise: true), .png), uti: "public.png", sourceApp: "x")!
  let id = try s.store.upsert(pic)
  await s.runToEnd()
  try await dropFromRelay(id, s)
}

@MainActor
private func dropFromRelay(_ id: String, _ s: Sync) async throws {
  let req = s.request(s.account!, "/blobs/\(id)", method: "DELETE")
  _ = try await URLSession.shared.data(for: req)
}
