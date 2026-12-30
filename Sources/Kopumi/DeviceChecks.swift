// Self-checks for T39: device keys, invites, removal, direction and key epochs. The vectors run in
// `Kopumi --check`; the relay part in `Kopumi --check-sync <local relay>`.
import AppKit
import CryptoKit
import KopumiCore
import SwiftUI

private struct InviteVector: Decodable {
  struct Epoch: Decodable {
    struct Rec: Decodable { let id, plaintext, sealed: String }
    let ep: Int
    let keyHex, senderPrivHex, pub, wrapped: String
    let record: Rec
  }
  let relay, accountId, accountKeyHex, devId, inviteSecretHex, inviterPrivHex, inviterPubHex: String
  let link, inviteId, deviceTokenHex, tokenHash, devicePrivHex, devicePub, mac, wrapped: String
  let wrappedTwoKeys: String
  let epoch: Epoch
}

/// `invite.json`: one invite from both ends and one key epoch, the same bytes as Android and Node.
@MainActor
func checkInviteVectors() throws {
  let v = try vector("invite.json", InviteVector.self)
  func hex(_ s: String) -> Data { Data(hexString: s)! }
  let inv = Invite(
    relay: URL(string: v.relay)!, account: v.accountId, secret: hex(v.inviteSecretHex),
    inviterPub: hex(v.inviterPubHex))
  precondition(inv.link == v.link && Invite(link: v.link) == inv, "invite link \(inv.link)")
  precondition(inv.id == v.inviteId, "invite id")
  let d = DeviceKeys(token: v.deviceTokenHex, priv: hex(v.devicePrivHex))
  expect(try d.pub.base64EncodedString() == v.devicePub && d.tokenHash == v.tokenHash, "device")
  precondition(DeviceKeys(stored: d.stored) == d, "device keys survive the Keychain")
  let pub = try d.pub
  precondition(inv.mac(pub: pub, tokenHash: d.tokenHash, devId: v.devId) == v.mac, "mac")
  precondition(inv.verifies(v.mac, pub: pub, tokenHash: d.tokenHash, devId: v.devId), "verifies")
  let forged = String(repeating: "0", count: 64)
  precondition(
    !inv.verifies(forged, pub: pub, tokenHash: d.tokenHash, devId: v.devId)
      && !inv.verifies(v.mac, pub: pub, tokenHash: forged, devId: v.devId)
      && !inv.verifies(v.mac, pub: pub, tokenHash: d.tokenHash, devId: "other"), "bad mac")

  // the joiner's end opens what the vectors sealed; the inviter's end seals something it can open
  let joiner = try KeyWrap.key(priv: d.priv, pub: inv.inviterPub, info: KeyWrap.invite)
  let aad = v.accountId + v.devId
  expect(try KeyWrap.open(v.wrapped, joiner, aad: aad) == hex(v.accountKeyHex), "unwrap")
  let two = try KeyWrap.open(v.wrappedTwoKeys, joiner, aad: aad)
  let inviter = try KeyWrap.key(priv: hex(v.inviterPrivHex), pub: pub, info: KeyWrap.invite)
  let again = try KeyWrap.seal(two, inviter, aad: aad)
  expect(try KeyWrap.open(again, joiner, aad: aad) == two, "wrap round trip")
  precondition((try? KeyWrap.open(v.wrapped, joiner, aad: "x")) == nil, "AAD binds the device")

  // epoch 1: opened with the previous key only, then it seals and the old key still reads
  let e = v.epoch
  let key = try KeyWrap.key(
    priv: d.priv, pub: Data(base64Encoded: e.pub)!, info: KeyWrap.epoch, prev: hex(v.accountKeyHex))
  expect(try KeyWrap.open(e.wrapped, key, aad: aad + "\(e.ep)") == hex(e.keyHex), "epoch key")
  let noPrev = try KeyWrap.key(
    priv: d.priv, pub: Data(base64Encoded: e.pub)!, info: KeyWrap.epoch)
  precondition(
    (try? KeyWrap.open(e.wrapped, noPrev, aad: aad + "\(e.ep)")) == nil, "needs the previous key")
  let old = SyncAccount(relay: inv.relay, id: v.accountId, key: hex(v.accountKeyHex))
  let now = SyncAccount(relay: inv.relay, id: v.accountId, keys: two)!
  precondition(now.epoch == 1 && now.keys == two, "both keys")
  precondition(SyncAccount(link: now.link)?.keys == two, "stored with every key")
  let opened = try now.open(e.record.sealed, id: e.record.id)
  precondition(String(decoding: opened, as: UTF8.self) == e.record.plaintext, "epoch record")
  precondition((try? old.open(e.record.sealed, id: e.record.id)) == nil, "not with the old key")
  let before = try old.seal(Data("before".utf8), id: "r")
  expect(try now.open(before, id: "r") == Data("before".utf8), "old records stay readable")

  // links: https only, strict fields; neither kind reads as the other
  let bad = [
    v.link.replacingOccurrences(of: "https", with: "http"),
    v.link.replacingOccurrences(of: v.accountId, with: "1-1"),
    v.link.replacingOccurrences(of: "&i=", with: "&i=AA"), old.link,
  ]
  for l in bad { precondition(Invite(link: l) == nil, "bad invite \(l)") }
  precondition(SyncAccount(link: v.link) == nil, "an invite is not an account")
  precondition(joinQuestion(name: "", platform: nil) == "Add this device?", "nameless")
  let (alert, lost) = removeAlert(
    RelayDevice(devId: "b", name: "Pixel", platform: "Android"), legacyLive: true)
  precondition(
    alert.buttons[0].title == "Cancel" && alert.buttons[0].keyEquivalent == "\r"
      && lost.state == .off, "Cancel is the default")
}

/// Throwaway test accounts give their relay slot back.
@MainActor
func deleteAccount(_ s: Sync) async {
  guard let a = s.account else { return }
  _ = try? await URLSession.shared.data(for: s.request(a, "", method: "DELETE"))
}

@MainActor
private func texts(_ s: Sync) throws -> Set<String> {
  Set(try s.store.recent(limit: 100).compactMap(\.text))
}

/// Syncs these until `ok` (a run of their own, from a live hint, may be in flight), at most 5 s.
@MainActor
private func sync(_ devices: [Sync], until what: String, _ ok: () throws -> Bool) async throws {
  for _ in 0..<100 {
    for d in devices { await d.syncNow() }
    if try ok() { return }
    try await Task.sleep(for: .milliseconds(50))
  }
  preconditionFailure("\(what): \(devices.map { "\($0.store.deviceId) \($0.state)" })")
}

/// `new` asks to join `old`'s account and gets a yes. Returns the used invite.
@MainActor
private func pair(_ old: Sync, _ new: Sync) async throws -> Invite {
  await old.devices.invite()
  guard let inv = old.devices.open?.invite else { throw SyncError("no invite") }
  async let joined = new.devices.joinNow(Invite(link: inv.link)!)
  for _ in 0..<1500 where old.devices.asking == nil { try await Task.sleep(for: .milliseconds(20)) }
  precondition(old.devices.asking?.devId == new.store.deviceId, "asks about the new device")
  precondition(new.account?.id != old.account?.id, "nothing is shared before the yes")
  await old.devices.answer(true)
  let problem = await joined
  precondition(problem == nil && new.account?.keys == old.account?.keys, "joined: \(problem ?? "")")
  return inv
}

/// T39 against a real relay, on throwaway accounts.
@MainActor
func checkDevicesRelay(_ relay: URL) async throws {
  let dir = NSTemporaryDirectory() + "kopumi-devices-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  func device(_ id: String, _ account: SyncAccount? = nil) throws -> Sync {
    let s = Sync(store: try Store(path: "\(dir)/\(id).sqlite", deviceId: id), account: account)
    s.devices.poll = .milliseconds(50)
    s.direction = { .both }
    return s
  }
  try await checkMigration(try device("old-1", .create(relay: relay)), try device("old-2"))
  let (a, b, c) = (try device("mac-a"), try device("mac-b"), try device("mac-c"))
  a.create(relay: relay, persist: false)
  try a.store.upsert(clip("from a"))
  await a.syncNow()
  a.devices.mark(a.account!, nil)  // a new clip database: only the Keychain knows the token
  await a.syncNow()
  precondition(healthy(a) && a.devices.registered(a.account!), "its own token still counts")
  try await checkInvites(a, b)
  _ = try await pair(a, c)
  try await checkDirection(a, b)
  try await checkRemoval(a, b, c)
  try await checkEpochs(a, c, try device("mac-d"), try device("mac-e"))
  await deleteAccount(a)
  for s in [a, b, c] { s.use(nil, persist: false) }
  print("devices passed:", relay.absoluteString)
}

/// Paired before T39: registers its own token, sends nothing again; the shared token goes on
/// working for apps that aren't updated, until its row is removed. A relay that lost everything is
/// filled again.
@MainActor
private func checkMigration(_ s: Sync, _ other: Sync) async throws {
  let account = s.account!
  func shared(_ path: String) async throws -> (Int, String) {
    let (data, resp) = try await URLSession.shared.data(
      for: s.request(account, path, method: "GET", token: account.authToken))
    return ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
  }
  s.devices.oldRelay = true  // the relay before its update
  try s.store.upsert(clip("synced before the update"))
  await s.syncNow()
  await s.syncNow()  // sees its own push: the cursor is at the end
  precondition(healthy(s) && !s.devices.registered(account), "the shared token works as before")
  let cursor = try s.store.kv("cursor:" + account.id)
  s.devices.oldRelay = false
  await s.syncNow()
  precondition(healthy(s) && s.devices.registered(account), "registered its own token")
  expect(try s.store.pendingCount() == 0, "nothing is sent again")
  expect(try s.store.kv("cursor:" + account.id) == cursor, "the cursor stays")
  expect(try await shared("/records?since=0&limit=1").0 == 200, "old apps go on")
  await s.devices.refresh()
  precondition(s.devices.list.contains { s.devices.isMe($0) } && s.devices.legacyLive, "listed")
  await s.devices.remove(s.devices.list.first(where: \.legacy)!, lost: false)
  let (code, body) = try await shared("/records?since=0&limit=1")
  precondition(code == 410 && body.contains("removed"), "the shared token is cut off: \(body)")
  await s.syncNow()
  precondition(healthy(s) && !s.devices.legacyLive, "this one isn't")
  s.devices.mark(account, nil)  // as if the reply to its registration had been lost
  await s.syncNow()
  precondition(healthy(s) && s.devices.registered(account), "nor after a lost reply")
  await deleteAccount(s)

  // a relay that lost its data: this device takes the account again and sends everything
  let lost = SyncAccount.create(relay: account.relay)
  other.devices.mark(lost, lost.device.tokenHash)
  try other.store.setKV("cursor:" + lost.id, "7")
  try other.store.upsert(clip("only here now"))
  other.use(lost, persist: false)
  for _ in 0..<600 where !healthy(other) { try await Task.sleep(for: .milliseconds(50)) }
  expect(try other.store.pendingCount() == 0, "sent again after the relay lost it")
  precondition(other.status.relayResetAt != nil && other.devices.registered(lost), "claimed again")
  await deleteAccount(other)
  other.use(nil, persist: false)
}

/// An invite works once, only for whoever holds the link, and brings no tombstones of trimmed clips.
@MainActor
private func checkInvites(_ a: Sync, _ b: Sync) async throws {
  let trimmed = try b.store.upsert(clip("trimmed on b"), now: nowMs() - 1000)
  try b.store.prune(maxItems: 0)
  try b.store.upsert(clip("live on b"))
  let used = try await pair(a, b)
  try await sync([b, a], until: "both have both") {
    try texts(a) == ["from a", "live on b"] && texts(b) == texts(a)
  }
  expect(try a.store.record(id: trimmed) == nil, "a trimmed clip's tombstone stays on b")
  precondition(a.devices.list.count == 2 && !a.devices.legacyLive, "a new account has no old row")
  let late = await a.devices.joinNow(used)
  precondition(late?.contains("already used") == true, "works once: \(late ?? "nil")")

  // the relay (or anyone who only knows the invite's id) can't make a's user see a device
  await a.devices.invite()
  let inv = a.devices.open!.invite
  let fake = DeviceKeys.create()
  var req = a.request(a.account!, "/invites/\(inv.id)/join", method: "POST", token: "")
  req.httpBody = try JSONSerialization.data(withJSONObject: [
    "devId": "evil", "tokenHash": fake.tokenHash, "pub": try fake.pub.base64EncodedString(),
    "name": "Your Pixel", "platform": "Android", "mac": String(repeating: "ab", count: 32),
  ])
  _ = try await URLSession.shared.data(for: req)
  for _ in 0..<1500 where a.devices.open != nil { try await Task.sleep(for: .milliseconds(20)) }
  precondition(
    a.devices.asking == nil && a.devices.open == nil && a.devices.note != nil, "forged join")
  // declined
  await a.devices.invite()
  let no = a.devices.open!.invite
  let c = Sync(store: try Store(path: ":memory:", deviceId: "declined"), account: nil)
  c.devices.poll = .milliseconds(50)
  async let answer = c.devices.joinNow(no)
  for _ in 0..<1500 where a.devices.asking == nil { try await Task.sleep(for: .milliseconds(20)) }
  await a.devices.answer(false)
  let told = await answer
  precondition(told?.contains("didn't add") == true && c.account == nil, "declined: \(told ?? "")")
  try await checkLostReply(a)
}

/// The relay added the device, but its answer never came: the next click finds it done.
@MainActor
private func checkLostReply(_ a: Sync) async throws {
  await a.devices.invite()
  let inv = a.devices.open!.invite
  let d = Sync(store: try Store(path: ":memory:", deviceId: "lost-reply"), account: nil)
  d.devices.poll = .milliseconds(50)
  async let joined = d.devices.joinNow(inv)
  for _ in 0..<1500 where a.devices.asking == nil { try await Task.sleep(for: .milliseconds(20)) }
  let wrap = try KeyWrap.key(
    priv: a.devices.open!.priv, pub: Data(base64Encoded: a.devices.asking!.pub!)!,
    info: KeyWrap.invite)
  var req = a.request(a.account!, "/invites/\(inv.id)/accept", method: "POST")
  req.httpBody = try JSONSerialization.data(withJSONObject: [
    "wrapped": try KeyWrap.seal(a.account!.keys, wrap, aad: a.account!.id + "lost-reply"), "ep": 0,
  ])
  _ = try await URLSession.shared.data(for: req)
  await a.devices.answer(true)
  precondition(a.devices.note == nil && a.devices.open == nil, "added: \(a.devices.note ?? "")")
  let problem = await joined
  precondition(problem == nil && d.account?.keys == a.account?.keys, "joined: \(problem ?? "")")
  await d.devices.leave()
}

/// Only send applies nothing, only receive pushes nothing; back to both, each catches up.
@MainActor
private func checkDirection(_ a: Sync, _ b: Sync) async throws {
  b.direction = { .send }
  try a.store.upsert(clip("while b only sends"))
  try await sync([a], until: "a pushed") { try a.store.pendingCount() == 0 }
  try b.store.upsert(clip("b sends"))
  try await sync([b, a], until: "b sends") { try texts(a).contains("b sends") }
  expect(try !texts(b).contains("while b only sends") && healthy(b), "only send applies nothing")
  b.direction = { .receive }
  try b.store.upsert(clip("b keeps"))
  try await sync([b, a], until: "caught up") { try texts(b).contains("while b only sends") }
  expect(try !texts(a).contains("b keeps") && b.store.pendingCount() == 1, "only receive")
  expect(!b.hasUnsent, "what can't go out doesn't keep the relay busy")
  b.direction = { .both }
  try await sync([b, a], until: "then it goes") { try texts(a).contains("b keeps") }
}

/// Removing b stops it at once (its live socket tells it); a and c go on, sending nothing again.
@MainActor
private func checkRemoval(_ a: Sync, _ b: Sync, _ c: Sync) async throws {
  for _ in 0..<600 where !b.socketConnected { try await Task.sleep(for: .milliseconds(50)) }
  precondition(b.socketConnected, "b is live")
  try await sync([a, b, c], until: "all quiet") { try texts(c) == texts(a) }
  await a.devices.refresh()
  let row = a.devices.list.first { $0.devId == b.store.deviceId }!
  let have = try texts(b)
  await a.devices.remove(row, lost: false)
  for _ in 0..<600 where !b.blocked { try await Task.sleep(for: .milliseconds(50)) }
  precondition(b.state == .removed && b.status.lastErrorCode == 410, "b was told: \(b.state)")
  precondition(b.hint?.text.contains("removed from sync") == true, "b says so")
  expect(try texts(b) == have, "b keeps its clips")
  try b.store.upsert(clip("b after removal"))
  await b.syncNow()
  expect(try a.store.pendingCount() == 0 && c.store.pendingCount() == 0, "nothing sent again")
  try a.store.upsert(clip("after b left"))
  try await sync([a, c], until: "the others go on") { try texts(c).contains("after b left") }
  expect(try healthy(a) && !texts(b).contains("after b left"), "c only")
  expect(try !texts(a).contains("b after removal"), "nothing from b")
}

/// "Lost or stolen": d is removed and the key changes. The others read old and new clips (c was
/// offline and learns the key from its next pull); d's keys open nothing new; e joins later.
@MainActor
private func checkEpochs(_ a: Sync, _ c: Sync, _ d: Sync, _ e: Sync) async throws {
  _ = try await pair(a, d)
  await d.syncNow()
  let stolen = d.account!
  d.use(nil, persist: false)
  let offline = c.account!
  c.use(nil, persist: false)
  await a.devices.refresh()
  await a.devices.remove(a.devices.list.first { $0.devId == "mac-d" }!, lost: true)
  precondition(a.account?.epoch == 1 && a.devices.note == nil, "new key: \(a.devices.note ?? "")")
  let id = try a.store.upsert(clip("after the key change"))
  try await sync([a], until: "sent") { try a.store.pendingCount() == 0 }

  struct Reply: Decodable {
    struct Rec: Decodable {
      let id, data: String
      let ep: Int
    }
    let records: [Rec]
  }
  let now = a.account!
  let all: Reply = try await a.call(a.request(now, "/records?since=0&limit=500", method: "GET"))
  let new = all.records.first { $0.id == id }!
  precondition(new.ep == 1 && all.records.contains { $0.ep == 0 }, "envelopes name their epoch")
  precondition((try? stolen.open(new.data, id: id)) == nil, "d can't open a new clip")
  expect(try !now.open(new.data, id: id).isEmpty, "a can")

  try c.store.upsert(clip("c while offline"))
  c.use(offline, persist: false)
  try await sync([c, a], until: "c reads the new key's clips and writes with it") {
    try texts(c).contains("after the key change") && texts(a).contains("c while offline")
  }
  precondition(c.account?.keys == now.keys, "c got the key")
  _ = try await pair(c, e)
  try await sync([e], until: "e reads both epochs") {
    try texts(e).isSuperset(of: ["from a", "after the key change"])
  }
  for s in [d, e] { s.use(nil, persist: false) }
}

/// Cross-device check: pushes "from mac", prints an invite, says yes to the device that answers it
/// (≤ 3 min) and waits for its "from android"; an iPhone gets what is typed here (PhoneChecks.swift). `Kopumi --check-sync-pair <relay URL>`
@MainActor
func checkSyncPair(_ relay: URL) async throws {
  let path = NSTemporaryDirectory() + "kopumi-pair-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let mac = Sync(store: try Store(path: path, deviceId: "dev-mac"), account: nil)
  mac.create(relay: relay, persist: false)
  var c = clip("from mac")  // T33: pin it on the phone; its source must survive the round trip
  c.meta = SourceContext(url: "https://github.com/a/b/pull/1", title: "PR").meta
  let id = try mac.store.upsert(c)
  await mac.syncNow()
  await mac.devices.invite()
  print("LINK", mac.devices.open?.invite.link ?? "none: \(mac.devices.note ?? "")")
  let lan = try await lanCheckServer(mac)  // T49: the phone's `lan` argument
  defer { lan.stop() }
  var big: URL?  // T49 phase 2: too big for the relay
  defer { if let big { try? FileManager.default.removeItem(at: big) } }
  fflush(stdout)
  for _ in 0..<180 {
    try await Task.sleep(for: .seconds(1))
    if let ask = mac.devices.asking {
      print("yes to:", joinQuestion(name: ask.name, platform: ask.platform))
      if ask.platform == "Android" { try await shareOffRelay(mac, width: 1302) }
      await mac.devices.answer(true)
      if ask.platform == "iOS" { return try await sendTypedLines(mac) }  // T41
    }
    await mac.syncNow()
    let texts = try mac.store.recent(limit: 9).compactMap(\.text)
    if big == nil, texts.contains("ready for a big file") { big = try await shareBigFile(mac) }
    if texts.contains("from android") {
      let first = try mac.store.record(id: id)
      expect(first?.meta?.contains("srcTitle") == true, "the source stays: \(first?.meta ?? "nil")")
      print("pair sync passed:", texts, "pinned:", first?.pinned == true)
      await deleteAccount(mac)
      return
    }
  }
  await deleteAccount(mac)
  throw SyncError("no clip from the other device")
}

/// Settings → Sync: the device list, an open invite, a device asking to join, and "removed"
/// (forced states, no network).
@MainActor
func snapshotDevices(_ sync: Sync, _ section: some View, to dir: String) throws {
  let before = sync.status
  defer {
    sync.force(before)
    sync.devices.force([])
  }
  func row(_ id: String, _ name: String, _ platform: String, _ ago: Int64) -> RelayDevice {
    RelayDevice(
      devId: id, name: name, platform: platform, lastSeen: nowMs() - ago * 1000,
      legacy: id == "legacy")
  }
  let list = [
    row(sync.store.deviceId, "Studio Mac", "macOS", 3), row("p", "Pixel 8", "Android", 7200),
    row("i", "iPhone", "iOS", 600),
    row("legacy", "", "", 90_000),
  ]
  sync.force(SyncStatus.reduce(SyncStatus(), .success, now: .now))
  let invite = Invite(
    relay: sync.account!.relay, account: sync.account!.id, secret: Data(count: 16),
    inviterPub: Data(count: 32))
  let open = OpenInvite(invite: invite, priv: Data(count: 32), until: .now + 587)
  sync.devices.force(list, open: open)
  try render(section, "\(dir)/settings-sync-invite-light.png", .aqua)
  let ask = JoinRequest(
    joined: true, devId: "n", tokenHash: "", pub: "", name: "Work Mac", platform: "macOS", mac: "")
  sync.devices.force(list, open: open, asking: ask)
  try render(section, "\(dir)/settings-sync-asking-dark.png", .darkAqua)
  sync.force(SyncStatus.reduce(SyncStatus(), .failure(.removed, code: 410), now: .now))
  try render(section, "\(dir)/settings-sync-removed-dark.png", .darkAqua)
}
