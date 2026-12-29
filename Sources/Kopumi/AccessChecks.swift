// T04 self-checks: pasteboard access states, the silent-failure watchdog, ghosts, the read gate.
import AppKit
import KopumiCore

@MainActor
func checkAccessStateMap() {
  let raw = NSPasteboard.general.accessBehavior
  print("pasteboard accessBehavior: \(raw.rawValue) → \(AccessState.map(raw))")  // never fails
  precondition(AccessState.map(.alwaysAllow) == .ok, "alwaysAllow → ok")
  precondition(AccessState.map(.default) == .ok, "default → ok (watchdog covers it)")
  precondition(AccessState.map(.ask) == .asks, "ask → asks")
  precondition(AccessState.map(.alwaysDeny) == .denied, "alwaysDeny → denied")
  precondition(AccessState.map(.init(rawValue: 99)!) == .asks, "unknown → asks")
  precondition(Health(access: .ok).menuNote == nil, "no note while ok")
  for s in [AccessState.asks, .denied, .deniedSuspected] {
    precondition(Health(access: s).menuNote == Health.pausedNote, "note while \(s)")
  }
}

func checkCaptureWatchdog() {
  var w = CaptureWatchdog()
  precondition(!w.record(.failed) && !w.record(.failed) && w.record(.failed), "3 fails trip")
  w = CaptureWatchdog()
  _ = w.record(.failed)
  _ = w.record(.failed)
  precondition(!w.record(.stored) && !w.record(.failed), "a stored copy resets")
  w = CaptureWatchdog()
  let skips: [SkipReason] = [.concealed, .ignoredApp, .paused, .ownWrite, .whitespace, .dropped]
  for s in skips {
    _ = w.record(.failed)
    _ = w.record(.failed)
    precondition(!w.record(.skipped(s)), "\(s) never counts")
    precondition(!w.record(.failed), "\(s) resets the count")
    w = CaptureWatchdog()
    for _ in 0..<10 { precondition(!w.record(.skipped(s)), "\(s) alone never trips") }
  }
}

func checkGhostExpiry() {
  let now = Date()
  let old = GhostClip(label: "old", at: now.addingTimeInterval(-86_401))
  let fresh = GhostClip(label: "fresh", at: now.addingTimeInterval(-86_000))
  precondition(GhostClip.pruned([old, fresh], now: now) == [fresh], "expire after 24 h")
  let many = (0..<60).map { GhostClip(label: "\($0)", at: now.addingTimeInterval(Double($0))) }
  let kept = GhostClip.pruned(many, now: now)
  precondition(kept.count == 50 && kept.first?.label == "10" && kept.last?.label == "59", "cap 50")
}

/// What `Watcher.read` reports for each kind of copy (the watchdog's input).
@MainActor
func checkReadOutcomes() {
  let pb = NSPasteboard(name: .init("kopumi-check-outcomes-\(UUID())"))
  defer { pb.releaseGlobally() }
  func outcome(_ app: String? = nil) -> String {
    switch Watcher.read(pb, sourceApp: app) {
    case .snap: "snap"
    case .skipped(let r): "\(r)"
    case .failed: "failed"
    }
  }
  pb.clearContents()
  pb.setString("  \n", forType: .string)
  precondition(outcome() == "whitespace", "whitespace")
  precondition(outcome("com.apple.Passwords") == "ignoredApp", "ignored app")
  pb.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
  precondition(outcome() == "concealed", "concealed")
  pb.clearContents()
  pb.setString("hi", forType: .string)
  precondition(outcome() == "snap", "text")
  pb.clearContents()
  pb.setData(Data("x".utf8), forType: .init("com.example.private"))
  precondition(outcome() == "unsupported", "exotic types never count as failures")
  pb.declareTypes([.string, .png], owner: nil)  // promised, never provided: what a block looks like
  precondition(outcome() == "failed", "types there, every read empty")
}

/// A Watcher on a private pasteboard, with a scripted access setting and a counting reader.
@MainActor
final class GateRig {
  /// Read by the guard from its non-isolated closure; checks run one at a time on main.
  nonisolated(unsafe) static var setting = NSPasteboard.AccessBehavior.default
  var behavior: NSPasteboard.AccessBehavior {
    get { Self.setting }
    set { Self.setting = newValue }
  }
  var reads = 0
  let pb = NSPasteboard(name: .init("kopumi-check-gate-\(UUID())"))
  let access: AccessGuard
  let w: Watcher

  init(_ store: Store, _ capturer: Capturer, start: NSPasteboard.AccessBehavior) {
    Self.setting = start
    access = AccessGuard(read: { GateRig.setting })
    w = Watcher(store: store, capturer: capturer, access: access)
    w.pasteboard = pb
    // Weak: the task `copied` starts keeps the Watcher polling for a moment after the rig is gone.
    w.read = { [weak self] in
      guard let self else { return .skipped(.paused) }
      reads += 1
      return Watcher.read($0, sourceApp: $1)
    }
    access.onChange = { [weak self] _, new in if new == .ok { self?.w.captureCurrent() } }
  }
}

/// Asks/denied/suspected: tick reads nothing but `changeCount`; ghosts carry no content; three
/// failed reads trip the watchdog; Check Again resumes and captures the current clip once.
@MainActor
func checkAccessGate() async throws {
  try await withTempStores { store, capturer in
    let rig = GateRig(store, capturer, start: .ask)
    defer { rig.pb.releaseGlobally() }
    let (pb, access, w) = (rig.pb, rig.access, rig.w)
    precondition(access.state == .asks && access.sheetPending, "asks at launch: explainer due")
    w.captureCurrent()  // launch while asks: no read
    let secret = "https://example.com/private-token-123"
    pb.clearContents()
    pb.setString(secret, forType: .string)
    w.tick()
    await access.ghostTask?.value
    precondition(rig.reads == 0, "no rig.reads while asks")
    precondition(access.ghosts.count == 1, "one ghost")
    let label = access.ghosts[0].label
    precondition(!label.contains("example") && !label.contains("token"), "ghost has no content")
    // Allowed again: one capture of the current clip, ghosts gone, no duplicate on a second try.
    rig.behavior = .alwaysAllow
    access.refresh()
    await w.settled()
    precondition(access.state == .ok && access.ghosts.isEmpty, "back to ok")
    let recovered = try store.recent(limit: 5).map(\.text)
    precondition(rig.reads == 1 && recovered == [secret], "recovered")
    w.captureCurrent()
    await w.settled()
    let count = try store.liveCount()
    precondition(count == 1, "recovery capture is once")
    // Copied from an ignored app while blocked: recovery leaves it unread.
    rig.behavior = .ask
    access.refresh()
    pb.clearContents()
    pb.setString("hunter2-from-ignored", forType: .string)
    w.copied(app: "com.apple.Passwords", at: ProcessInfo.processInfo.systemUptime, double: false)
    w.tick()
    let readsBefore = rig.reads
    rig.behavior = .alwaysAllow
    access.refresh()
    await w.settled()
    let afterIgnored = try store.liveCount()
    precondition(rig.reads == readsBefore && afterIgnored == 1, "ignored app: no recovery read")
    // Switched to Ask while ok: the next copy notices it before reading.
    rig.behavior = .ask
    pb.clearContents()
    pb.setString("asks now", forType: .string)
    w.tick()
    precondition(access.state == .asks && rig.reads == readsBefore, "Ask noticed at the copy")
    rig.behavior = .alwaysAllow
    access.refresh()
    await w.settled()
    let latestAllowed = try store.recent(limit: 1).first?.text
    precondition(latestAllowed == "asks now", "recovered with the source app")
  }
  print("access gate passed")
}

/// Silent failure: two fails, a skip (resets), then three fails in a row → suspected; then denied.
@MainActor
func checkAccessWatchdog() async throws {
  try await withTempStores { store, capturer in
    let rig = GateRig(store, capturer, start: .default)
    defer { rig.pb.releaseGlobally() }
    let (pb, access, w) = (rig.pb, rig.access, rig.w)
    w.captureCurrent()
    @MainActor func fail() {
      pb.declareTypes([.string], owner: nil)
      w.tick()
    }
    fail()
    fail()
    pb.clearContents()
    pb.setString(" ", forType: .string)
    w.tick()
    fail()
    fail()
    precondition(access.state == .ok, "a skip in between resets")
    fail()
    precondition(access.state == .deniedSuspected, "three fails in a row trip it")
    let before = rig.reads
    pb.clearContents()
    pb.setString("after", forType: .string)
    w.tick()
    await access.ghostTask?.value
    precondition(
      rig.reads == before && access.ghosts.count == 1, "suspected: no rig.reads, a ghost")
    access.refresh()  // .default again: still suspected, only Check Again or alwaysAllow clear it
    precondition(access.state == .deniedSuspected, "default doesn't clear suspected")
    access.refresh(manual: true)
    await w.settled()
    precondition(access.state == .ok && rig.reads == before + 1, "Check Again resumes")
    let latest = try store.recent(limit: 1).first?.text
    precondition(latest == "after", "and captures the clip once")
    // Denied: same gate.
    rig.behavior = .alwaysDeny
    access.refresh()
    pb.clearContents()
    pb.setString("denied", forType: .string)
    w.tick()
    precondition(access.state == .denied && rig.reads == before + 1, "no rig.reads while denied")
  }
  print("access watchdog passed")
}
