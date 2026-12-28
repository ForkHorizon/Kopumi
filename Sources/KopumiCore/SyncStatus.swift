// Sync health (T12): what a relay reply means, a typed state with one pure reducer, the hints the user
// sees (only when sync needs them), and the redacted diagnostics report. Same rules on Android
// (SyncStatus.kt).
import Foundation
import SQLite3

/// What a failed relay call means. `Sync.relayError` only turns a code into text.
public enum RelayError: Error, Equatable, Sendable {
  case unpaired  // 401, 410
  case removed  // 410 "removed": another device took this one off the account (T39)
  case accountFull  // 413 on a records POST: the account's record budget
  case relayFull  // 403: no free account slots on this relay
  case tooLarge  // one record (400 + id) or picture (413): skipped, never the whole device
  case busy  // 429
  case server(Int)  // 5xx, other codes, a 413 "body too large"
  case network  // no reply
  case local  // not the relay: this Mac's database, a reply we couldn't read

  /// `blob` = a picture PUT; `hasId` = a 400 naming one record; `body` = the reply text.
  public init(_ code: Int?, blob: Bool = false, hasId: Bool = false, body: String? = nil) {
    switch code {
    case nil, 0: self = .network
    case 410 where body?.contains("\"removed\"") == true: self = .removed
    case 401, 410: self = .unpaired
    case 403: self = .relayFull
    case 413 where blob: self = .tooLarge
    // a POST bigger than the relay takes (pack keeps batches under it): not the account
    case 413 where body?.contains("body too large") == true: self = .server(413)
    case 413: self = .accountFull
    case 400 where hasId: self = .tooLarge
    case 429: self = .busy
    case let c?: self = .server(c)
    }
  }

  public var text: String {
    switch self {
    case .unpaired: "this device was unpaired"
    case .removed: "this device was removed from sync"
    case .accountFull: "the sync account on the relay is full"
    case .relayFull: "the relay has no free accounts"
    case .tooLarge: "too large for the relay"
    case .busy: "the relay is busy"
    case .server(let c): "relay replied \(c)"
    case .network: "no connection to the relay"
    case .local: "local error"
    }
  }
}

public enum SyncState: Equatable, Sendable {
  case off, syncing
  case healthy(lastSuccess: Date)
  case retrying(next: Date, cause: RelayError)
  case unpaired, removed, accountFull, relayFull
  /// A transient failure that has lasted more than 10 min.
  case relayUnreachable(since: Date)
}

/// The state plus what the loop and the diagnostics need around it.
public struct SyncStatus: Equatable, Sendable {
  public var state = SyncState.off
  /// Automatic kicks (timer, socket) wait until then.
  public var retryAt: Date?
  public var attempt = 0
  /// First failure of the current transient run (the 10-min hysteresis counts from here).
  public var failingSince: Date?
  public var lastSuccess: Date?
  public var lastErrorCode: Int?
  public var lastErrorAt: Date?
  /// Clips that stay on this device: too large for the relay (counted, never reset).
  public var skippedTooLarge = 0
  /// When the relay last turned out to have lost data (everything was sent again).
  public var relayResetAt: Date?

  static let quietFor: TimeInterval = 600
  /// The menu-bar icon while a hint shows.
  public static let badgeSymbol = "exclamationmark.arrow.triangle.2.circlepath"

  public enum Event: Equatable, Sendable {
    case start, stop, success
    case failure(RelayError, code: Int?)
    /// Wake, a network change, a new local clip, a live hint: retry now (never clears a block).
    case fresh
    /// Wake from sleep: like `fresh`, and the 10-min count starts over (a post-wake blip is quiet).
    case wake
    /// "Sync Now": clears a block too.
    case user
    /// How many clips are kept here as too large now.
    case skipped(Int)
    case relayReset
  }

  public var blocked: Bool { [.unpaired, .removed, .accountFull, .relayFull].contains(state) }

  /// Every transition. Pure: `now` and `jitter` (-1...1) come from the caller.
  public static func reduce(
    _ s: SyncStatus, _ e: Event, now: Date, jitter: Double = .random(in: -1...1)
  ) -> SyncStatus {
    var s = s
    switch e {
    case .start:
      (s.state, s.retryAt, s.attempt, s.failingSince) = (.syncing, nil, 0, nil)
    case .stop:
      (s.state, s.retryAt, s.attempt, s.failingSince) = (.off, nil, 0, nil)
    case .success:
      (s.state, s.lastSuccess) = (.healthy(lastSuccess: now), now)
      (s.retryAt, s.attempt, s.failingSince) = (nil, 0, nil)
    case .failure(let err, let code):
      (s.lastErrorCode, s.lastErrorAt) = (code, now)
      switch err {
      case .unpaired: s.state = .unpaired
      case .removed: s.state = .removed
      case .accountFull: s.state = .accountFull
      case .relayFull: s.state = .relayFull
      default:
        let since = s.failingSince ?? now
        let next = now + nextDelay(attempt: s.attempt, jitter: jitter)
        (s.failingSince, s.retryAt, s.attempt) = (since, next, s.attempt + 1)
        // a local error isn't the relay: it stays a quiet retry
        s.state =
          now.timeIntervalSince(since) > quietFor && err != .local
          ? .relayUnreachable(since: since) : .retrying(next: next, cause: err)
        return s
      }
      (s.retryAt, s.failingSince) = (nil, nil)
    case .fresh:
      (s.retryAt, s.attempt) = (nil, 0)
    case .wake:
      (s.retryAt, s.attempt, s.failingSince) = (nil, 0, nil)
      if case .relayUnreachable = s.state { s.state = .syncing }
    case .user:
      if s.blocked { s.state = .syncing }
      (s.retryAt, s.attempt) = (nil, 0)
    case .skipped(let n):
      s.skippedTooLarge = n
    case .relayReset:
      s.relayResetAt = now
    }
    return s
  }

  /// 2 s doubling to 5 min, ±30%; `jitter` in -1...1.
  public static func nextDelay(attempt: Int, jitter: Double) -> TimeInterval {
    let base = min(2 * pow(2, Double(min(attempt, 20))), 300)
    return base * (1 + 0.3 * max(-1, min(1, jitter)))
  }

  /// One line for Settings.
  public func text(host: String) -> String {
    switch state {
    case .off: "Off"
    case .syncing: "Connecting…"
    case .healthy(let t): "Synced \(clock(t))"
    case .retrying(let next, let cause): "Offline (\(cause.text)), retrying at \(clock(next))"
    case .unpaired: "Unpaired"
    case .removed: "Removed from sync"
    case .accountFull: "Relay account full"
    case .relayFull: "Relay full"
    case .relayUnreachable(let since): "Can't reach \(host) since \(clock(since))"
    }
  }

  public enum Action: Equatable, Sendable { case repair, otherRelay, settings }
  public struct Hint: Equatable, Sendable {
    public let text: String
    public let action: Action?
  }

  /// Quiet by default: a hint only when sync is stopped, or has failed for over 10 min while
  /// something waits to go up (`pending`). `device`: "Mac" / "phone".
  public func hint(host: String, pending: Bool, device: String) -> Hint? {
    switch state {
    case .unpaired:
      Hint(text: "Sync stopped: this \(device) was unpaired.", action: .repair)
    case .removed:
      Hint(
        text:
          "This \(device) was removed from sync. Clips already here stay. To sync again, add it "
          + "from one of your other devices.", action: .repair)
    case .accountFull:
      Hint(
        text:
          "Your synced history on the relay is full. Clear History, or Unpair All to start fresh.",
        action: .settings)
    case .relayFull:
      Hint(text: "This relay has no free accounts; use another relay.", action: .otherRelay)
    case .relayUnreachable(let since) where pending:
      Hint(text: "Can't reach \(host) since \(clock(since)). Retrying.", action: nil)
    default: nil
    }
  }

  /// Info only: clips that never leave this device.
  public func tooLargeNote(device: String) -> String? {
    skippedTooLarge == 0
      ? nil
      : "\(skippedTooLarge) clip\(skippedTooLarge == 1 ? " is" : "s are") too large to sync and "
        + "stay\(skippedTooLarge == 1 ? "s" : "") on this \(device)."
  }

  // MARK: persisted (kv), so a restart and `Kopumi --diagnostics` see them

  public static let kvKey = "syncStatus"

  public struct Saved: Codable, Equatable, Sendable {
    var lastSuccessAt, lastErrorAt, relayResetAt: Int64?
    var lastErrorCode: Int?
    var skippedTooLarge = 0
    /// Not secret, but only the host and 4 chars of the id are ever printed.
    public var relayHost, account: String?
  }

  public var saved: Saved {
    Saved(
      lastSuccessAt: lastSuccess.map(ms), lastErrorAt: lastErrorAt.map(ms),
      relayResetAt: relayResetAt.map(ms), lastErrorCode: lastErrorCode,
      skippedTooLarge: skippedTooLarge)
  }

  /// Starts from what a previous run saved; the state itself never survives a restart.
  public init(saved v: Saved? = nil) {
    guard let v else { return }
    lastSuccess = v.lastSuccessAt.map(date)
    lastErrorAt = v.lastErrorAt.map(date)
    relayResetAt = v.relayResetAt.map(date)
    lastErrorCode = v.lastErrorCode
    skippedTooLarge = v.skippedTooLarge
  }
}

private func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }
private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
private func clock(_ d: Date) -> String { d.formatted(date: .omitted, time: .shortened) }

// MARK: diagnostics

/// Everything "Copy Diagnostics" prints. Deliberately no account, key, token, link or clip field.
public struct SyncDiagnostics: Sendable {
  var app =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
  var platform = "macOS"
  var os = ProcessInfo.processInfo.operatingSystemVersionString
  var status: SyncStatus
  /// false: read from disk (`--diagnostics`, the app may not run): no live state.
  var live = true
  var pending = 0
  var cursor: Int64?
  public var socketConnected = false
  public var lastHintAt: Date?
  public var relayHost: String?
  var accountPrefix: String?
  var clips = 0
  var blobs = 0
  public var blobRetries = 0
  var clockSkewMs: Int64?
  /// T49: devices of the account on this Wi-Fi (nil: LAN transfers are off), and the last picture's way.
  public var lanPeers: Int?
  public var lastTransfer: String?

  public init(status: SyncStatus, live: Bool = true) {
    self.status = status
    self.live = live
  }
}

/// The redacted report. Pure, so a check scans it for secrets.
public func diagnosticsReport(_ d: SyncDiagnostics) -> String {
  func t(_ x: Date?) -> String { x.map { $0.formatted(.iso8601) } ?? "never" }
  let s = d.status
  var state: String
  if !d.live {
    state = "unknown (read from disk; the app's live state isn't saved)"
  } else {
    switch s.state {
    case .off: state = "off"
    case .syncing: state = "syncing"
    case .healthy: state = "healthy"
    case .retrying(_, let cause): state = "retrying (cause: \(cause))"
    case .unpaired: state = "unpaired (blocked)"
    case .removed: state = "removed (blocked)"
    case .accountFull: state = "accountFull (blocked)"
    case .relayFull: state = "relayFull (blocked)"
    case .relayUnreachable(let since): state = "relayUnreachable since \(t(since))"
    }
  }
  var lines = [
    "Kopumi diagnostics",
    "app: \(d.app) · \(d.platform) \(d.os)",
    "state: \(state)",
    "last success: \(t(s.lastSuccess))",
    "last error: \(s.lastErrorCode.map { "\($0)" } ?? (s.lastErrorAt == nil ? "none" : "no reply")) at \(t(s.lastErrorAt))",
  ]
  if d.live {
    lines.append("next retry: \(s.retryAt.map { t($0) } ?? "none") (attempt \(s.attempt))")
  }
  lines += [
    "pending: \(d.pending) · too large (kept here): \(s.skippedTooLarge)",
    "relay reset seen: \(t(s.relayResetAt))",
    "cursor: \(d.cursor.map { "\($0)" } ?? "none")",
    d.live
      ? "socket: \(d.socketConnected ? "connected" : "not connected") · last hint: \(t(d.lastHintAt))"
      : "socket: unknown",
    "relay: \(d.relayHost ?? "none") · account: \(d.accountPrefix.map { $0 + "…" } ?? "none")",
    "clips: \(d.clips) · pictures/files: \(d.blobs) · picture retries: \(d.blobRetries)",
    "clock: \(d.clockSkewMs.map { "another device was \($0 / 60_000) min ahead" } ?? "no skew seen")",
  ]
  if d.live {
    let peers = d.lanPeers.map { "\($0) peer(s)" } ?? "off"
    lines.append("same Wi-Fi: \(peers) · last picture: \(d.lastTransfer ?? "none")")
  }
  return lines.joined(separator: "\n") + "\n"
}

extension Store {
  /// Clips waiting to go up (the same rows as `pendingSync`).
  public func pendingCount() throws -> Int {
    var n = 0
    try run(
      "SELECT count(*) FROM clips WHERE dirty=1 AND (sensitive=0 OR (deleted=1 AND deviceId<>?))",
      [deviceId]
    ) { n = Int(sqlite3_column_int64($0, 0)) }
    return n
  }

  /// Remembers clips kept here as too large; returns how many live ones there are (a clip skipped
  /// again after a re-push or a paste counts once, a deleted one not at all).
  public func markTooLarge(_ ids: [String]) throws -> Int {
    for id in ids { try setKV("toolarge:" + id, "1") }
    // marks of clips deleted or pruned since go
    try run(
      "DELETE FROM kv WHERE key LIKE 'toolarge:%' AND substr(key, 10) NOT IN "
        + "(SELECT id FROM clips WHERE deleted=0)")
    return tooLargeCount()
  }

  public func tooLargeCount() -> Int {
    var n = 0
    try? run(
      "SELECT count(*) FROM kv JOIN clips ON clips.id = substr(kv.key, 10) "
        + "WHERE kv.key LIKE 'toolarge:%' AND clips.deleted=0"
    ) { n = Int(sqlite3_column_int64($0, 0)) }
    return n
  }

  /// T11 labels Universal Clipboard captures (`meta.via`): one in the last 24 h means it is on too.
  public func sawUniversalClipboard(now: Int64 = nowMs()) -> Bool {
    var seen = false
    try? run(
      "SELECT 1 FROM clips WHERE createdAt>? AND meta LIKE '%\"via\":\"universal-clipboard\"%' LIMIT 1",
      [now - 86_400_000]
    ) { _ in seen = true }
    return seen
  }

  /// The counts and saved parts of the report. `account`: the paired id (nil: the saved one).
  public func fillDiagnostics(_ d: inout SyncDiagnostics, account: String?) {
    func count(_ sql: String) -> Int {
      var n = 0
      try? run(sql) { n = Int(sqlite3_column_int64($0, 0)) }
      return n
    }
    let saved = (try? kv(SyncStatus.kvKey)).flatMap { $0 }.flatMap {
      try? JSONDecoder().decode(SyncStatus.Saved.self, from: Data($0.utf8))
    }
    let id = account ?? saved?.account
    d.relayHost = saved?.relayHost
    d.accountPrefix = id.map { String($0.prefix(4)) }
    d.cursor = id.flatMap { (try? kv("cursor:" + $0)).flatMap { $0 }.flatMap { Int64($0) } }
    d.pending = (try? pendingCount()) ?? 0
    d.clips = count("SELECT count(*) FROM clips WHERE deleted=0")
    d.blobs = count("SELECT count(*) FROM blobs")
    d.clockSkewMs = (try? kv(Store.clockSkewKey)).flatMap { $0 }.flatMap { Int64($0) }
    if !d.live { d.status = SyncStatus(saved: saved) }
  }
}
