// T11 checks: freshness/echo shared vectors, the echo ring on private pasteboards (never `.general`),
// and the Watcher end to end. Part of --check (split out of SyncChecks.swift).
import AppKit
import KopumiCore

private struct FreshnessVectors: Decodable {
  struct Pick: Decodable {
    let name, me: String
    let after, now: Int64
    let live: Bool
    let records: [SyncRecord]
    let expect: String?
  }
  struct Echo: Decodable {
    struct Step: Decodable {
      let op: String
      let key, id: String?
      let at, now: Int64?
      let expect: Bool?
    }
    let name: String
    let steps: [Step]
  }
  let constants: [String: Int64]
  let pick: [Pick]
  let echo: [Echo]
}

/// protocol/vectors/freshness.json (T11): the same constants, picks and echo ring as Kotlin.
func checkFreshnessVectors() throws {
  let v = try vector("freshness.json", FreshnessVectors.self)
  let mine: [String: Int64] = [
    "freshMs": Freshness.freshMs, "futureMs": Freshness.futureMs, "liveMs": Freshness.liveMs,
    "echoMs": Freshness.echoMs, "echoRing": Int64(Freshness.echoRing),
  ]
  precondition(v.constants == mine, "freshness constants drifted: \(v.constants) vs \(mine)")
  for c in v.pick {
    let got = remotePick(c.records, me: c.me, after: c.after, now: c.now, live: c.live)?.id
    precondition(got == c.expect, "freshness vector \(c.name): picked \(got ?? "nil")")
  }
  for c in v.echo {
    var ring = EchoRing()
    for s in c.steps {
      if s.op == "write" {
        ring.add(hash: s.key, id: s.id, at: s.at!)
      } else {
        precondition(
          ring.isEcho(hash: s.key, id: s.id, now: s.now!) == s.expect, "echo vector \(c.name)")
      }
    }
  }
  precondition(v.pick.count >= 16 && v.echo.count >= 7, "freshness vectors missing")
}

/// T11 on a private pasteboard (never `.general`): a remote apply is tagged; Kopumi's own write
/// coming back through a rewriter (same content, new changeCount) isn't captured; a real copy is.
@MainActor
func checkEchoRing() {
  let pb = NSPasteboard(name: .init("kopumi-check-echo-\(UUID())"))
  defer {
    pb.releaseGlobally()
    (Paster.recentWrites, Paster.lastWrite) = (EchoRing(), -1)  // leaks into later checks otherwise
  }
  let now = nowMs()
  // A remote apply, as main.swift's onApplied writes it.
  let item = NSPasteboardItem()
  item.setString("from the phone", forType: .string)
  item.setString(Paster.bundleId, forType: Paster.sourceType)
  item.setString("rec-1", forType: Paster.remoteType)
  pb.clearContents()
  pb.writeObjects([item])
  Paster.remember(pb, id: "rec-1", now: now)
  let types = pb.types ?? []
  precondition(
    types.contains(Paster.sourceType) && types.contains(Paster.remoteType)
      && !types.contains(Watcher.universalClipboardType), "remote apply tags")
  precondition(pb.string(forType: Paster.sourceType) == "com.daliys.kopumi", "source")
  precondition(Paster.lastWrite == pb.changeCount, "changeCount fast path")
  // Marker kept by a rewriter: skipped before any read.
  pb.clearContents()
  pb.setString("normalized by another app", forType: .string)
  pb.setString("rec-1", forType: Paster.remoteType)
  if case .skipped(.ownWrite) = Watcher.read(pb, sourceApp: "com.other") {
  } else {
    preconditionFailure("our marker: own write")
  }
  // Same text rewritten without our types: skipped by its hash.
  pb.clearContents()
  pb.setString("from the phone", forType: .string)
  precondition(Watcher.capture(pb, sourceApp: "com.other") == nil, "rewritten echo skipped")
  // A real copy of other text is captured; so is the same text once 10 s have passed.
  pb.clearContents()
  pb.setString("typed on the mac", forType: .string)
  precondition(Watcher.capture(pb, sourceApp: "com.other") != nil, "a real copy is kept")
  Paster.recentWrites = EchoRing()
  Paster.recentWrites.add(
    hash: Watcher.hash("text", Data("from the phone".utf8)), id: "rec-1", at: now - 10_000)
  pb.clearContents()
  pb.setString("from the phone", forType: .string)
  precondition(Watcher.capture(pb, sourceApp: "com.other") != nil, "after 10 s it's a copy")
  // Universal Clipboard: captured and labelled.
  pb.clearContents()
  pb.setString("from an iPhone", forType: .string)
  pb.setData(Data(), forType: Watcher.universalClipboardType)
  precondition(
    Watcher.capture(pb, sourceApp: nil)?.meta["via"] == "universal-clipboard", "UC labelled")
}

/// T11 end to end through the Watcher: a remote clip Kopumi applied, rewritten by another process,
/// is not captured, not restamped and not pushed; a Universal Clipboard copy of it only gets a label.
@MainActor
func checkEchoWatcher() async throws {
  try await withTempStores { store, capturer in
    let pb = NSPasteboard(name: .init("kopumi-check-echo-w-\(UUID())"))
    defer {
      pb.releaseGlobally()
      (Paster.recentWrites, Paster.lastWrite) = (EchoRing(), -1)
    }
    let w = Watcher(store: store, capturer: capturer)
    w.pasteboard = pb
    var changes = 0
    w.onChange = { changes += 1 }
    let used = nowMs() - 1_000
    var r = SyncRecord(
      id: "01936c2e-0000-7000-8000-00000000e001", deviceId: "phone", at: used, text: "phone text",
      contentHash: Watcher.hash("text", Data("phone text".utf8)))
    r.lastUsedBy = "phone"
    _ = try store.applyRemote(r)
    try store.markSynced(try store.pendingSync(limit: 100))
    let item = NSPasteboardItem()
    item.setString("phone text", forType: .string)
    item.setString(r.id, forType: Paster.remoteType)
    pb.clearContents()
    pb.writeObjects([item])
    Paster.remember(pb, id: r.id)
    w.tick()  // our own write: the changeCount fast path
    pb.clearContents()  // a clipboard manager rewrites it: new changeCount, our types gone
    pb.setString("phone text", forType: .string)
    w.tick()
    await w.settled()
    let row = try store.clip(id: r.id)
    var pending = try store.pendingSync(limit: 10)
    precondition(
      row?.lastUsedAt == used && pending.isEmpty && changes == 0,
      "echo: not captured, not bumped, not pushed")
    // Universal Clipboard bringing the same content back within 2 min: label only, no push.
    Paster.recentWrites = EchoRing()
    pb.clearContents()
    pb.setString("phone text", forType: .string)
    pb.setData(Data(), forType: Watcher.universalClipboardType)
    w.tick()
    await w.settled()
    let label = try store.kv("via:" + r.contentHash)
    let again = try store.clip(id: r.id)
    pending = try store.pendingSync(limit: 10)
    precondition(
      again?.lastUsedAt == used && pending.isEmpty
        && label == "universal-clipboard" && changes == 0,
      "UC copy of a fresh clip: label only")
    // A real copy right after is stored and pushed.
    pb.clearContents()
    pb.setString("typed here", forType: .string)
    w.tick()
    await w.settled()
    pending = try store.pendingSync(limit: 10)
    precondition(changes == 1 && pending.count == 1, "real copy kept")
  }
}

/// T11 picks: only a live pull (WS hint) under 2 min, never past the skew cap; the panel badge.
func checkFreshPick() {
  func rec(_ id: String, _ dev: String, _ used: Int64, kind: String = "text") -> SyncRecord {
    var r = SyncRecord(id: id, deviceId: dev, at: used, text: "t", contentHash: id)
    (r.kind, r.lastUsedBy) = (kind, dev)
    return r
  }
  let now: Int64 = 1_000_000_000
  let b = rec("b", "phone", now - 1_000)
  precondition(
    remotePick([b], me: "mac", after: 0, now: now, live: false) == nil, "wake/periodic catch-up")
  for (age, ok) in [
    (Int64(120_000), true), (120_001, false), (-600_000, true), (-600_001, false),
    (5 * 60_000, false),
  ] {
    precondition(
      shouldApply(rec("x", "phone", now - age), me: "mac", after: 0, now: now, live: true) == ok,
      "age \(age)")
  }
  precondition(
    !shouldApply(rec("f", "phone", now, kind: "files"), me: "mac", after: 0, now: now, live: true),
    "files never")
  precondition(Sync.isLive(hintAt: now - 9_999, pullAt: now), "hint 10 s ago: live")
  precondition(!Sync.isLive(hintAt: now - 10_000, pullAt: now), "hint too long ago")
  precondition(!Sync.isLive(hintAt: 0, pullAt: now), "no hint")
  // The panel badge: last used elsewhere in the last 10 min.
  var c = Clip(
    id: "c", kind: .image, text: nil, sensitive: false, lastUsedAt: now - 12_000)
  c.sourceApp = "Screenshot"
  precondition(remoteBadge(c, now: now) == nil, "used here: no badge")
  c.lastUsedElsewhere = true
  precondition(
    remoteBadge(c, now: now) == "New from another device · Screenshot · 12 s", "badge")
  precondition(remoteBadge(c, now: now + 10 * 60_000) == nil, "badge gone after 10 min")
}

/// T11 through a real relay: a catch-up (also the relay's on-connect {"seq"}) isn't live; a hint is.
@MainActor
func checkLiveRelay(_ a: Sync, _ b: Sync) async throws {
  var runs: [(ids: [String], live: Bool)] = []
  b.onApplied = { rs, live in runs.append((rs.map(\.id), live)) }
  let caught = try a.store.upsert(textClip("caught up later"))
  await a.syncNow()
  await b.syncNow()
  precondition(runs.count == 1 && runs[0].ids == [caught] && !runs[0].live, "catch-up isn't live")
  let missed = try a.store.upsert(textClip("copied while B was asleep"))
  await a.syncNow()
  b.start()  // the socket: the relay's on-connect {"seq"} is a catch-up, not live (wake, launch)
  for _ in 0..<300 where !runs.contains(where: { $0.ids == [missed] }) {
    try await Task.sleep(for: .milliseconds(100))
  }
  try await Task.sleep(for: .seconds(2))  // a live run would come now
  precondition(
    runs.contains { $0.ids == [missed] } && !runs.contains { $0.live } && b.liveRuns == 0,
    "a reconnect catch-up isn't live: \(runs)")
  runs = []
  let hinted = try a.store.upsert(textClip("copied just now"))
  await a.syncNow()
  for _ in 0..<300 where !runs.contains(where: { $0.ids.contains(hinted) }) {
    try await Task.sleep(for: .milliseconds(100))
  }
  precondition(
    runs.contains { $0.ids == [hinted] && $0.live }, "a WS hint makes the pull live: \(runs)")
  b.use(nil, persist: false)  // stop B's socket
}
