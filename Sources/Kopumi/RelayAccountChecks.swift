// Self-checks for T46: the usage line (`--check`), and usage and moving through real relays
// (`--check-sync <relay>`; RELAY2=<url> names the second one, else the same relay under its other name).
import AppKit
import KopumiCore

struct UsageVector: Decodable {
  struct Expect: Decodable {
    let used, limit: Int64
    let ttlDays: Int
    let fraction: Double
  }
  let name: String
  let expect: Expect
  let reply: RelayUsage
}

/// `usage.json`: the same replies and numbers as Android; the relay's test checks the shape.
func checkUsageVectors() throws {
  let cases = try vector("usage.json", [UsageVector].self)
  precondition(cases.count >= 5, "usage vectors")
  for c in cases {
    let (u, e) = (c.reply, c.expect)
    precondition(
      u.records.bytes == e.used && u.records.limit == e.limit && u.blobs.ttlDays == e.ttlDays
        && u.fraction == e.fraction, "usage vector \(c.name)")
  }
  let line = cases[0].reply.line.replacingOccurrences(of: ",", with: ".")
  precondition(line == "Using 23.4 MB of 50 MB · pictures kept 7 days", "usage line: \(line)")
  precondition(
    relayAddress(" https://r.example.com/ ")?.absoluteString == "https://r.example.com"
      && relayAddress("http://r.example.com") == nil && relayAddress("r.example.com") == nil
      && relayAddress("") == nil, "relay address")
}

private struct Pulled: Decodable {
  struct Row: Decodable { let data: String }
  let records: [Row]
}

@MainActor
func checkUsageAndMoveRelay(_ relay: URL) async throws {
  let dir = NSTemporaryDirectory() + "kopumi-move-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  func device(_ name: String) throws -> Sync {
    let s = Sync(store: try Store(path: dir + "/\(name).sqlite", deviceId: name), account: nil)
    s.direction = { .both }
    return s
  }
  let (a, b) = (try device("move-a"), try device("move-b"))
  a.use(.create(relay: relay), persist: false)
  try a.store.upsert(clip("one"))
  try a.store.upsert(clip("sk-never-leaves-this-mac", secret: true))
  let gone = try a.store.upsert(clip("deleted before the move"))
  try a.store.delete(id: gone)
  let pic = imageClip(encoded(testImage(40, 30), .png), uti: "public.png", sourceApp: "x")!
  let picId = try a.store.upsert(pic)
  await settle(a)
  try await checkUsageNumbers(a, relay)

  // B is on the same account and sends something A hasn't pulled when the move starts.
  var shared = a.account!
  shared.device = .create()
  b.use(shared, persist: false)
  await settle(b)
  try b.store.upsert(clip("sent by B at the last moment"))
  await settle(b)

  // B's picture and file reach the old relay, and A hasn't downloaded either.
  let bPic = imageClip(encoded(testImage(50, 20), .png), uti: "public.png", sourceApp: "x")!
  let onlyThere = [try b.store.upsert(bPic), try b.store.upsert(fileClip())]
  // Copied long ago, uploaded now: the relay has it, whatever its date says.
  try b.store.run("UPDATE clips SET lastUsedAt=1000 WHERE id=?", [onlyThere[0]])
  let old = a.account!
  try await checkRefusedMoves(a, relay)
  let to = try secondRelay(relay)
  await settle(b)
  a.blobRetryAt[picId] = .max  // the old relay had refused it lately
  try a.store.upsert(clip("copied while a sync runs"))
  async let running: Void = a.syncNow()
  let problem = await a.move(to: to)
  await running
  precondition(problem == nil, "moved: \(problem ?? "")")
  let new = a.account!
  precondition(new.relay == to && new.id != old.id && new.key != old.key, "a new account there")
  precondition(a.devices.open?.invite.account == new.id, "the new pairing code shows")
  await a.devices.closeInvite()
  await settle(a)
  await b.syncNow()
  precondition(b.state == .unpaired, "the old account is gone: \(b.state)")
  let waiting = try a.store.pendingSync(limit: 9)
  precondition(waiting.isEmpty, "all of it went up")

  // Whoever reads the new relay with A's keys gets everything but the secret and the deleted clip.
  let c = try device("move-c")
  c.devices.mark(new, new.device.tokenHash)
  c.use(new, persist: false)
  await settle(c)
  for id in onlyThere + [picId] { try await c.fetcher.fetchNow(id) }
  let got = Set(try c.store.recent(limit: 50).compactMap(\.text))
  precondition(
    got.isSuperset(of: ["one", "sent by B at the last moment", "copied while a sync runs"])
      && !got.contains { $0.contains("never-leaves") || $0.contains("deleted") }, "arrived: \(got)")
  expect(try c.store.blobs(id: picId).first?.data == pic.blobs[0].data, "and the picture")
  c.use(nil, persist: false)
  b.use(nil, persist: false)
  await deleteAccount(a)
  a.use(nil, persist: false)
  try await checkOldAccountKept(relay, to, device)
  try await checkChangesDuringMove(relay, to, device)
}

/// The direction changed, or another device sent something, after the move began.
@MainActor
private func checkChangesDuringMove(_ relay: URL, _ to: URL, _ device: (String) throws -> Sync)
  async throws
{
  for (name, blocked, why) in [
    ("receive", SyncDirection.receive, "not everything has reached"),
    ("send", .send, "sent it something new meanwhile"),
  ] {
    let (a, b) = (try device("during-a-\(name)"), try device("during-b-\(name)"))
    a.use(.create(relay: relay), persist: false)
    try a.store.upsert(clip("from a, \(name)"))
    await settle(a)
    let old = a.account!
    var shared = old
    shared.device = .create()
    b.use(shared, persist: false)
    // Send only from before B's clip, so A's live socket can't fetch it; "both" just for `move`'s own look.
    var looked = false
    a.direction = { [unowned a] in
      if a.account?.relay == to { return blocked == .receive ? .receive : .both }
      if blocked == .receive { return .both }
      defer { looked = looked || a.moving }
      return a.moving && !looked ? .both : .send
    }
    try b.store.upsert(clip("from b, \(name)"))
    await settle(b)
    async let moving = a.move(to: to)
    while !a.moving { try await Task.sleep(for: .milliseconds(5)) }
    let second = await a.move(to: relay)
    await a.rotate()
    let problem = await moving
    precondition(problem?.contains(why) == true, "\(name) meanwhile: \(problem ?? "nil")")
    precondition(second == nil && a.account?.relay == to && !a.moving, "one move, no Unpair All")
    await settle(b)  // the old account is still there
    a.direction = { .both }
    precondition(a.unfinishedMove() == nil, "it ended")
    try a.store.setKV(Sync.moveKey, "old.example.com")
    precondition(a.unfinishedMove()?.contains("old.example.com") == true, "quit halfway: told")
    precondition(a.unfinishedMove() == nil, "once")
    for s in [a, b] {
      await deleteAccount(s)
      s.use(nil, persist: false)
    }
  }
}

private func fileClip() -> NewClip {
  NewClip(
    kind: .files, text: "/tmp/notes.txt", sourceApp: "x", contentHash: "files:notes",
    blobs: [("public.plain-text", Data("file contents".utf8))]
  ).with(meta: ["count": "1", "file": "notes.txt", "bytes": "13"])
}

/// When the old account may hold something that isn't safe elsewhere, it stays and the user hears why.
@MainActor
private func checkOldAccountKept(_ relay: URL, _ to: URL, _ device: (String) throws -> Sync)
  async throws
{
  // The old relay is gone: the clips still move.
  let a = try device("kept-a")
  a.use(.create(relay: URL(string: "http://localhost:1")!), persist: false)
  try a.store.upsert(clip("from a dead relay"))
  let dead = await a.move(to: to)
  precondition(dead?.contains("couldn't sync with it first") == true, "dead relay: \(dead ?? "")")
  let sent = try a.store.pendingSync(limit: 1).isEmpty
  precondition(a.account?.relay == to && healthy(a) && sent, "moved all the same: \(a.state)")
  await deleteAccount(a)
  a.use(nil, persist: false)

  // Only receive would upload nothing: refused. A full account moves, and is deleted.
  let b = try device("kept-b")
  b.use(.create(relay: relay), persist: false)
  try b.store.upsert(clip("small"))
  await settle(b)
  let full = b.account!
  b.direction = { .receive }
  let refused = await b.move(to: to)
  precondition(refused != nil && b.account == full, "only receive: \(refused ?? "")")
  b.direction = { .both }
  _ = try await b.relayLimits(set: RelayLimits(maxBytes: 2_000))
  try b.store.upsert(clip(String(repeating: "too much for it ", count: 200)))
  await b.syncNow()
  precondition(b.state == .accountFull, "full: \(b.state)")
  let c = try device("kept-c")  // removed from the account by B: its move must not say "deleted"
  let moved = await b.move(to: to)
  let up = try b.store.pendingSync(limit: 1).isEmpty
  precondition(moved == nil && healthy(b) && up, "a full account moves: \(moved ?? "")")
  let gone = await b.wipe(full)
  precondition(gone, "deleted before: 410 unpaired")

  await b.devices.closeInvite()
  await b.devices.invite()
  let joining = await joinedByInvite(b, c)
  precondition(joining == nil && c.account?.id == b.account?.id, "C joined: \(joining ?? "")")
  await settle(c)
  let old = c.account!
  await b.devices.remove(
    RelayDevice(devId: c.store.deviceId, name: "C", platform: "macOS"), lost: false)
  let removed = await c.move(to: relay)
  precondition(removed?.contains("was not deleted") == true, "removed: \(removed ?? "")")
  let lied = await c.wipe(old)
  precondition(!lied, "410 removed isn't a deleted account")
  await settle(b)
  for s in [b, c] {
    await deleteAccount(s)
    s.use(nil, persist: false)
  }
}

@MainActor
private func joinedByInvite(_ old: Sync, _ new: Sync) async -> String? {
  (old.devices.poll, new.devices.poll) = (.milliseconds(50), .milliseconds(50))
  let invite = old.devices.open!.invite
  async let joined = new.devices.joinNow(invite)
  for _ in 0..<200 where old.devices.asking == nil {
    await old.devices.check()
    try? await Task.sleep(for: .milliseconds(20))
  }
  await old.devices.answer(true)
  return await joined
}

/// `use` starts a run of its own: waits for it, then one more.
@MainActor
private func settle(_ s: Sync) async {
  while s.running { try? await Task.sleep(for: .milliseconds(20)) }
  await s.syncNow()
  while s.running { try? await Task.sleep(for: .milliseconds(20)) }
  precondition(healthy(s), "\(s.store.deviceId): \(s.state)")
}

@MainActor
private func checkUsageNumbers(_ a: Sync, _ relay: URL) async throws {
  for _ in 0..<250 where a.usage == nil { try await Task.sleep(for: .milliseconds(20)) }
  precondition(a.usage != nil, "a sync asks for the usage")
  let before = a.requests
  precondition(a.refreshUsage() == nil && a.requests == before, "at most every 10 min")
  await a.refreshUsage(now: true)?.value
  let all: Pulled = try await a.call(a.request(a.account!, "/records?since=0", method: "GET"))
  let bytes = all.records.reduce(0) { $0 + Int64($1.data.utf8.count) }
  let u = a.usage!
  precondition(u.records.bytes == bytes && bytes > 0, "usage \(u) is not \(bytes)")
  let limits = try await a.relayLimits()
  precondition(u.records.limit == limits.maxBytes && u.blobs.bytes > 0, "limit, pictures: \(u)")

  // A relay without /usage (404): no bar, and nothing about sync changes.
  let d = Sync(store: a.store, account: .create(relay: relay.appending(path: "old")))
  d.usage = u
  await d.refreshUsage(now: true)?.value
  precondition(d.usage == nil && d.state == .syncing, "old relay: \(d.state)")
  d.use(.create(relay: URL(string: "http://localhost:1")!), persist: false)
  d.usage = u
  await d.refreshUsage(now: true)?.value
  precondition(d.usage == u, "no connection: the last numbers stay")
  d.use(nil, persist: false)
}

/// The same relay, something that isn't a relay, nothing there: the pairing stays and still works.
@MainActor
private func checkRefusedMoves(_ a: Sync, _ relay: URL) async throws {
  let account = a.account
  for to in [relay, relay.appending(path: "old"), URL(string: "http://localhost:1")!] {
    let problem = await a.move(to: to)
    precondition(problem != nil && a.account == account, "refused: \(to)")
  }
  await settle(a)
}

private func secondRelay(_ first: URL) throws -> URL {
  if let r = ProcessInfo.processInfo.environment["RELAY2"], let url = URL(string: r) { return url }
  var c = URLComponents(url: first, resolvingAgainstBaseURL: false)!
  c.host = c.host == "localhost" ? "127.0.0.1" : "localhost"
  return c.url!
}
