// T12 self-checks: the sync status reducer, hints, the diagnostics report's redaction (part of
// --check), and the unpaired device against a real relay (part of --check-sync).
import AppKit
import Foundation
import KopumiCore

/// T12 (and T00 H8): every relay code → state, the backoff with jitter, the 10-min hysteresis, what
/// clears a block, the saved parts, and a diagnostics report with nothing secret in it.
@MainActor
func checkSyncStatusReducer() throws {
  // codes → meaning
  precondition(RelayError(401) == .unpaired && RelayError(410) == .unpaired, "unpaired")
  precondition(RelayError(403) == .relayFull, "relay full")
  precondition(RelayError(413) == .accountFull, "account full")
  precondition(RelayError(413, body: #"{"error":"account full"}"#) == .accountFull, "full body")
  precondition(RelayError(413, body: #"{"error":"body too large"}"#) == .server(413), "body size")
  precondition(RelayError(413, blob: true) == .tooLarge, "picture too big: skip it")
  precondition(RelayError(400, hasId: true) == .tooLarge, "one bad record: skip it")
  precondition(RelayError(429) == .busy && RelayError(nil) == .network, "busy, network")
  for code in [400, 500, 503] { precondition(RelayError(code) == .server(code), "server \(code)") }
  precondition(Sync.relayError(410).contains("unpaired"), "text formatter")

  try checkSyncStatusStates()
}

private typealias S = SyncStatus
private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func run(_ events: [S.Event], from: S = S(), at: Date = t0, jitter: Double = 0) -> S {
  events.reduce(from) { S.reduce($0, $1, now: at, jitter: jitter) }
}

/// Every failure → state; terminal ones block, transient ones back off (2 s → 5 min, ±30 %).
@MainActor
private func checkSyncStatusStates() throws {
  let started = run([.start])
  precondition(started.state == .syncing && !started.blocked, "start")
  let terminal: [(Int, SyncState)] = [
    (401, .unpaired), (410, .unpaired), (413, .accountFull), (403, .relayFull),
  ]
  for (code, want) in terminal {
    let s = run([.start, .failure(RelayError(code), code: code)])
    precondition(s.state == want && s.blocked && s.retryAt == nil, "\(code) → \(want)")
    precondition(s.lastErrorCode == code && s.lastErrorAt == t0, "last error \(code)")
    // a wake, a network change or a new clip never clears it; Sync Now and pairing again do
    precondition(run([.fresh], from: s).blocked, "fresh keeps the block \(code)")
    precondition(run([.user], from: s).state == .syncing, "Sync Now clears \(code)")
    precondition(run([.start], from: s).state == .syncing, "re-pair clears \(code)")
    precondition(SyncStatus(saved: s.saved).state == .off, "a restart doesn't keep \(code)")
  }
  for code in [429, 500, 0] {
    let s = run([.start, .failure(RelayError(code), code: code)])
    precondition(
      !s.blocked && s.state == .retrying(next: t0 + 2, cause: RelayError(code)), "\(code) retries")
  }

  // backoff: 2 s doubling to 5 min, ±30 %
  let plain = (0..<10).map { S.nextDelay(attempt: $0, jitter: 0) }
  precondition(plain == [2, 4, 8, 16, 32, 64, 128, 256, 300, 300], "backoff \(plain)")
  precondition(S.nextDelay(attempt: 10_000, jitter: 0) == 300, "no overflow")
  for a in 0..<12 {
    let base = min(2 * pow(2, Double(a)), 300)
    let (lo, hi) = (S.nextDelay(attempt: a, jitter: -1), S.nextDelay(attempt: a, jitter: 1))
    precondition(abs(lo - base * 0.7) < 1e-9 && abs(hi - base * 1.3) < 1e-9, "jitter bounds \(a)")
    let r = S.nextDelay(attempt: a, jitter: .random(in: -1...1))
    precondition(r >= base * 0.7 - 1e-9 && r <= base * 1.3 + 1e-9, "jitter in bounds")
  }
  // the reducer uses it: delays grow and stay ≤ 5 min (+30 %) with random jitter
  var s = run([.start])
  var gaps: [TimeInterval] = []
  var now = t0
  for _ in 0..<15 {
    s = S.reduce(s, .failure(.network, code: nil), now: now)
    gaps.append(s.retryAt!.timeIntervalSince(now))
    now = s.retryAt!
  }
  precondition(gaps.allSatisfy { $0 >= 1.4 && $0 <= 390 } && gaps.last! >= 210, "gaps \(gaps)")
  let reset = S.reduce(s, .fresh, now: now)
  precondition(reset.retryAt == nil && reset.attempt == 0, "fresh resets the backoff")
  precondition(reset.failingSince == s.failingSince, "but not how long it has failed")

  try checkSyncStatusHints()
}

/// Hysteresis, hints, counters, what a restart keeps, the badge symbol, and redaction.
@MainActor
private func checkSyncStatusHints() throws {
  // hysteresis: quiet for a 30 s blip and for 10 min; a hint after that only if something waits
  let host = "relay.example"
  let blip = run([.start, .failure(.network, code: nil)])
  precondition(blip.hint(host: host, pending: true, device: "Mac") == nil, "a blip is quiet")
  let nine = S.reduce(blip, .failure(.network, code: nil), now: t0 + 540)
  precondition(nine.hint(host: host, pending: true, device: "Mac") == nil, "9 min: still quiet")
  let long = S.reduce(nine, .failure(.busy, code: 429), now: t0 + 660)
  precondition(long.state == .relayUnreachable(since: t0), "11 min: unreachable \(long.state)")
  precondition(
    long.hint(host: host, pending: false, device: "Mac") == nil, "nothing pending: quiet")
  let shown = long.hint(host: host, pending: true, device: "Mac")
  precondition(shown?.text.hasPrefix("Can't reach relay.example since") == true, "hint \(shown!)")
  precondition(shown?.action == nil, "no action for unreachable")
  // a wake starts the count over: the first failure after it is quiet again
  let woke = S.reduce(long, .wake, now: t0 + 9_000)
  precondition(woke.state == .syncing && woke.failingSince == nil && woke.retryAt == nil, "wake")
  let blipAfterWake = S.reduce(woke, .failure(.network, code: nil), now: t0 + 9_001)
  precondition(
    blipAfterWake.hint(host: host, pending: true, device: "Mac") == nil, "post-wake blip")
  // a local error is never "can't reach the relay"
  let localLong = S.reduce(nine, .failure(.local, code: nil), now: t0 + 660)
  precondition(localLong.state == .retrying(next: localLong.retryAt!, cause: .local), "local error")
  let back = S.reduce(long, .success, now: t0 + 700)
  precondition(back.state == .healthy(lastSuccess: t0 + 700) && back.failingSince == nil, "cleared")
  precondition(back.hint(host: host, pending: true, device: "Mac") == nil, "quiet again")
  precondition(back.text(host: host).hasPrefix("Synced"), "status text")
  let unpaired = run([.start, .failure(.unpaired, code: 410)])
  precondition(
    unpaired.hint(host: host, pending: false, device: "Mac")?.action == .repair, "re-pair")
  // T39: another device removed this one: its own words, stopped the same way
  let reply = #"{"error":"removed"}"#
  precondition(
    RelayError(410, body: reply) == .removed
      && RelayError(410, body: #"{"error":"unpaired"}"#) == .unpaired
      && RelayError(500, body: reply) == .server(500), "410 removed")
  let removed = run([.start, .failure(.removed, code: 410)])
  precondition(
    removed.blocked && removed.hint(host: host, pending: false, device: "Mac")?.action == .repair
      && removed.hint(host: host, pending: false, device: "Mac")!.text.contains("removed from sync"),
    "removed hint")
  let full = run([.start, .failure(.accountFull, code: 413)])
  let fullText = full.hint(host: host, pending: false, device: "Mac")?.text ?? ""
  precondition(
    fullText.contains("Clear History") && !fullText.contains("image"), "account full hint")
  precondition(
    run([.start, .failure(.relayFull, code: 403)]).hint(host: host, pending: false, device: "Mac")?
      .action == .otherRelay, "relay full: another relay")

  // counters, and what survives a restart
  let counted = run([.start, .skipped(2), .skipped(3), .relayReset, .success])
  precondition(
    counted.tooLargeNote(device: "Mac") == "3 clips are too large to sync and stay on this Mac.",
    "too large note")
  let restored = SyncStatus(saved: counted.saved)
  precondition(
    restored.skippedTooLarge == 3 && restored.lastSuccess == t0 && restored.relayResetAt == t0
      && restored.state == .off, "saved parts")

  precondition(
    NSImage(systemSymbolName: S.badgeSymbol, accessibilityDescription: nil) != nil, "badge")
  try checkDiagnosticsRedacted()
}

/// The report from a real Sync and Store holds no key, token, link, full account id or clip text.
@MainActor
private func checkDiagnosticsRedacted() throws {
  let account = SyncAccount.create(relay: URL(string: "https://relay.example.com")!)
  let store = try Store(path: ":memory:", deviceId: "mac")
  let planted = "planted clip text 7f3a"
  try store.upsert(clip(planted))
  try store.upsert(clip("sk-proj-secret-never-in-report", secret: true))
  try store.setKV("cursor:" + account.id, "42")
  let sync = Sync(store: store, account: account)
  let report = sync.diagnostics()
  for secret in [
    planted, "sk-proj", account.authToken, account.link, account.id, base64url(account.key),
    account.key.map { String(format: "%02x", $0) }.joined(), account.device.token,
    account.device.tokenHash, account.device.priv.base64EncodedString(),
  ] {
    precondition(!report.contains(secret), "diagnostics leak: \(secret.prefix(12))…")
  }
  precondition(
    report.contains("relay.example.com") && report.contains(String(account.id.prefix(4)) + "…")
      && report.contains("cursor: 42") && report.contains("pending: 1"), "report fields\n\(report)")
  // the read-only CLI path (`--diagnostics`) reads what the app saved, and can't write
  let path = NSTemporaryDirectory() + "kopumi-diag-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  do {
    let file = try Store(path: path, deviceId: "mac")
    try file.upsert(clip(planted))
    try file.setKV("cursor:" + account.id, "42")
    _ = Sync(store: file, account: account)  // saves host and account
  }
  let ro = try Store(path: path, deviceId: "mac", readOnly: true)
  var d = SyncDiagnostics(status: SyncStatus(), live: false)
  ro.fillDiagnostics(&d, account: nil)
  let disk = diagnosticsReport(d)
  precondition(
    disk.contains("relay.example.com") && disk.contains("cursor: 42") && disk.contains("clips: 1")
      && !disk.contains(account.id) && !disk.contains(planted), "saved report\n\(disk)")
  precondition((try? ro.setKV("x", "y")) == nil, "read-only")
  // turning sync off forgets the relay in what the CLI prints
  sync.use(nil, persist: false)
  var off = SyncDiagnostics(status: SyncStatus(), live: false)
  store.fillDiagnostics(&off, account: nil)
  precondition(diagnosticsReport(off).contains("relay: none"), "off: no relay")
}

/// T12 against a real relay: the account was deleted (410) under B. B ends Unpaired with a Re-pair
/// hint, then sends nothing more (kicks, socket, reconnects) until Sync Now, which retries once.
@MainActor
func checkUnpairedRelay(_ b: Sync, _ account: SyncAccount) async throws {
  try b.store.upsert(clip("after unpair"))
  b.use(account, persist: false)  // with its live socket: that must stop as well
  try await Task.sleep(for: .seconds(1))
  await b.syncNow()
  precondition(b.state == .unpaired && b.blocked, "B unpaired: \(b.state)")
  precondition(b.hint?.action == .repair && b.status.lastErrorCode == 410, "B: re-pair hint")
  let sent = b.requests
  for _ in 0..<5 {
    precondition(!b.kick() && !b.kick(.fresh), "kick does nothing while blocked")
    b.reconnect()
    await b.syncNow()
  }
  try await Task.sleep(for: .seconds(3))
  precondition(b.requests == sent, "no request while blocked: \(b.requests - sent)")
  precondition(b.kick(.user) && !b.blocked, "Sync Now clears the block")
  for _ in 0..<600 where b.state != .unpaired { try await Task.sleep(for: .milliseconds(50)) }
  precondition(b.state == .unpaired && b.requests > sent, "retried once, blocked again")
  let afterRetry = b.requests
  try await Task.sleep(for: .seconds(3))
  precondition(b.requests == afterRetry, "and quiet again: \(b.requests - afterRetry)")
  // a restart (a new Sync on the same store) retries once too
  let restarted = Sync(store: b.store, account: account)
  precondition(restarted.state == .syncing && restarted.kick(), "a restart retries")
  for _ in 0..<600 where restarted.state != .unpaired {
    try await Task.sleep(for: .milliseconds(50))
  }
  precondition(restarted.state == .unpaired, "and blocks again: \(restarted.state)")
}
