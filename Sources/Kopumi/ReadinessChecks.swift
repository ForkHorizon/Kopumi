// T35 self-checks (`--check`): the checklist rows, stale Accessibility grants, the practice's demo
// clips (never stored) and the hold tip. Also the Readiness window's snapshots.
import AppKit
import KopumiCore
import SwiftUI

@MainActor
func checkReadiness() async throws {
  checkStaleGrant()
  checkControlAccess()
  checkReadinessRows()
  checkReadinessMemory()
  checkHoldGestures()
  checkHoldNudge()
  checkDemoKeys()
  try await checkPracticeDemo()
  checkPracticeForgets()
  printReadiness()
}

private func checkStaleGrant() {
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  func stale(_ last: String?, _ trusted: Bool, asked: TimeInterval? = nil) -> Bool {
    staleGrant(
      lastTrusted: last, current: "2|/A", trustedNow: trusted,
      askedAt: asked.map { now.addingTimeInterval(-$0) }, now: now)
  }
  precondition(!stale(nil, false), "first launch isn't stale")
  precondition(stale("1|/A", false), "an update keeps the old grant")
  precondition(stale("2|/B", false), "the same build moved to another path")
  precondition(!stale("2|/A", false), "same build, access was simply switched off")
  precondition(!stale(nil, false, asked: 20) && stale(nil, false, asked: 21), "asked 20 s ago")
  precondition(!stale("1|/A", true, asked: 60), "trusted is never stale")
}

/// The renamed permission: page and steps per macOS version, and "Choose Apps" (27.3) told apart
/// from full access.
@MainActor
private func checkControlAccess() {
  let pages: [(Int, Int, ControlPage)] = [
    (26, 0, .accessibility), (26, 9, .accessibility), (27, 0, .deviceControl),
    (27, 2, .deviceControl), (27, 3, .protectionOverride), (27, 4, .protectionOverride),
    (28, 0, .protectionOverride),
  ]
  for (major, minor, page) in pages {
    let v = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 1)
    precondition(ControlPage.on(v) == page, "macOS \(major).\(minor)")
    let row = readinessRows(ReadinessInput(control: .none, page: page))[0]
    precondition(row.state == .fail && row.text.contains("▸ \(page.title)"), "names the page")
    precondition(
      row.text.contains("Switch on") == (page != .protectionOverride)
        && row.text.contains("Click +") == (page == .protectionOverride), "no switch from 27.3")
  }

  precondition(ControlAccess.derive(trusted: false, allApps: nil) == .none, "26: off")
  precondition(ControlAccess.derive(trusted: true, allApps: nil) == .full, "26: on")
  precondition(ControlAccess.derive(trusted: false, allApps: false) == .none, "27.3: not added")
  precondition(ControlAccess.derive(trusted: true, allApps: false) == .someApps, "Choose Apps")
  precondition(ControlAccess.derive(trusted: true, allApps: true) == .full, "27.3: override")
  // macOS has the all-apps question exactly from 27.3: a renamed constant must not pass as "full"
  precondition(
    (ControlAccess.allAppsOption != nil) == (ControlPage.current == .protectionOverride),
    "the all-apps question")

  // The tap may even run: the row still says why ⌘V fails, and a restart isn't offered.
  for running in [true, false] {
    let i = ReadinessInput(control: .someApps, page: .protectionOverride, tapRunning: running)
    let some = readinessRows(i)[0]
    precondition(some.state == .fail && some.actions == [.openAccessibility], "some apps")
    precondition(
      some.text.contains("apps you chose") && some.text.contains("not Choose Apps"), "what to do")
  }
}

@MainActor
private func checkReadinessRows() {
  func row(_ i: ReadinessInput, _ id: ReadinessRow.ID) -> ReadinessRow? {
    readinessRows(i).first { $0.id == id }
  }
  let healthy = readinessRows(ReadinessInput())
  precondition(healthy.map(\.id) == [.hook, .clipboard], "unpaired, no Secure Input: two rows")
  precondition(healthy.allSatisfy { $0.state == .ok && $0.actions.count == 1 }, "all green")

  // Relaunch and Reveal only for a stale grant, Relaunch only from a bundle
  let denied = row(ReadinessInput(control: .none), .hook)!
  precondition(denied.state == .fail && denied.actions == [.openAccessibility], "no access")
  let stale = row(ReadinessInput(control: .none, stale: true), .hook)!
  precondition(stale.text.contains("remove it with −"), "how to clear a stale grant")
  precondition(stale.actions == [.openAccessibility, .revealInFinder, .relaunch], "stale, bundled")
  let bare = row(ReadinessInput(control: .none, stale: true, bundled: false), .hook)!
  precondition(!bare.actions.contains(.relaunch), "swift run can't relaunch")

  for i in [ReadinessInput(tapRunning: false), ReadinessInput(gaveUp: true)] {
    precondition(row(i, .hook)?.state == .fail, "the hook is off")
    precondition(row(i, .hook)?.actions == [.restartHook], "restart it")
  }
  let paused = ReadinessInput(hook: .pausedBySecureInput(holder: nil))
  precondition(row(paused, .hook)?.state == .ok && row(paused, .secureInput)?.state == .fail, "T05")
  for s in [AccessState.asks, .denied, .deniedSuspected] {
    precondition(row(ReadinessInput(access: s), .clipboard)?.state == .fail, "T04 \(s)")
  }

  // T12: a hint (sync needs the user) fails; a quiet retry only warns, so no badge
  func syncRow(_ state: SyncState) -> ReadinessRow? {
    var s = SyncStatus()
    s.state = state
    let hint = s.hint(host: "relay", pending: true, device: "Mac")
    return row(ReadinessInput(sync: (s, "relay", hint)), .sync)
  }
  func sync(_ state: SyncState) -> ReadinessRow.State? { syncRow(state)?.state }
  precondition(sync(.healthy(lastSuccess: .now)) == .ok && sync(.syncing) == .ok, "sync ok")
  precondition(sync(.retrying(next: .now, cause: .network)) == .warn, "offline for a moment")
  for s in [SyncState.unpaired, .accountFull, .relayFull] {  // trying again can't fix these
    precondition(sync(s) == .fail && syncRow(s)?.actions == [.syncSettings], "\(s)")
  }
  let lost = syncRow(.relayUnreachable(since: .now))
  precondition(lost?.state == .fail && lost?.actions == [.syncNow], "unreachable, clips waiting")
}

/// What a refresh remembers: the trusted build, the practice offered once, access coming back.
@MainActor
private func checkReadinessMemory() {
  let name = "kopumi-check-readiness-\(UUID())"
  let d = UserDefaults(suiteName: name)!
  defer { d.removePersistentDomain(forName: name) }
  let m = ReadinessModel()
  var changes = 0
  m.onChange = { changes += 1 }
  for c in [ControlAccess.none, .someApps] {
    _ = m.apply(ReadinessInput(control: c, page: .protectionOverride), windowOpen: true, d)
  }
  precondition(d.string(forKey: Prefs.lastTrustedBuildKey) == nil && !m.hookReady, "not trusted")
  precondition(!d.bool(forKey: Prefs.onboardedKey), "the practice wasn't shown yet")
  _ = m.apply(ReadinessInput(), windowOpen: false, d)
  precondition(d.string(forKey: Prefs.lastTrustedBuildKey) == currentBuild, "trusted build saved")
  precondition(m.hookReady && !d.bool(forKey: Prefs.onboardedKey), "granted, window closed")
  _ = m.apply(ReadinessInput(), windowOpen: true, d)
  precondition(d.bool(forKey: Prefs.onboardedKey), "offered")
  precondition(changes == 3, "the badge follows changes only: \(changes)")

  precondition(!m.regained(trusted: true), "trusted at launch: nothing to restart")
  precondition(!m.regained(trusted: false) && !m.regained(trusted: false), "revoked")
  precondition(m.regained(trusted: true) && !m.regained(trusted: true), "back: restart once")
  var restarts = 0
  m.restartHook = { restarts += 1 }
  for trusted in [true, false, true, true] { m.refresh(trusted: trusted, d) }
  precondition(restarts == 1, "a refresh does it: \(restarts)")
}

/// The observation hook on real `HoldMachine` runs.
private func checkHoldGestures() {
  func run(_ events: [HoldMachine.Event], visible: Bool = false) -> [HoldGesture] {
    var m = HoldMachine()
    m.panelVisible = visible
    return events.compactMap { HoldGesture(m.handle($0).effect) }
  }
  let down = HoldMachine.Event.vDown(trigger: true, isRepeat: false)
  precondition(run([down, .vUp]) == [.began, .tapped], "tap")
  precondition(run([down, .cmdReleased(option: false)]) == [.began, .tapped], "⌘ up first")
  precondition(run([down, .otherKeyDown]) == [.began, .tapped], "a key right behind it")
  precondition(run([down, .timerFired, .vUp]) == [.began, .held], "hold")
  precondition(run([down, .vUp], visible: true).isEmpty, "⌘V in the open panel only steps")
}

@MainActor
private func checkHoldNudge() {
  let name = "kopumi-check-nudge-\(UUID())"
  let d = UserDefaults(suiteName: name)!
  defer { d.removePersistentDomain(forName: name) }
  let shown = (1...60).filter { _ in
    _ = HoldNudge.record(.began, d)  // a press isn't counted, only what it became
    return HoldNudge.record(.tapped, d)
  }
  precondition(shown == [20], "once, at the 20th tap: \(shown)")
  precondition(!HoldNudge.record(.held, d) && !HoldNudge.record(.tapped, d), "never again")

  d.removePersistentDomain(forName: name)
  precondition(!HoldNudge.record(.held, d), "a hold")
  precondition(!(1...60).contains { _ in HoldNudge.record(.tapped, d) }, "found it: no tip")
  precondition(d.integer(forKey: HoldNudge.tapsKey) == 0, "settled: nothing is counted any more")
}

@MainActor
private func checkDemoKeys() {
  func ok(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ chars: String = "") -> Bool {
    PanelModel.demoAllows(code: code, flags: flags, chars: chars)
  }
  precondition(ok(19, .command, "2") && ok(8, [], "c") && ok(8, .shift, "C"), "⌘2, typing")
  precondition(
    ok(19, [.command, .option], "2") && !ok(35, [.command, .option], "p"), "native mode")
  precondition(ok(36) && ok(53) && ok(51) && ok(125) && ok(126), "↩ esc ⌫ ↑↓")
  precondition(!ok(51, .command) && !ok(35, .command, "p") && !ok(32, .command, "u"), "⌘⌫ ⌘P ⌘U")
  precondition(ok(53, .command) && ok(53, [.command, .option]), "esc, ⌘ still down")
  precondition(ok(125, .command) && ok(126, .command), "↑↓, ⌘ still down")
  precondition(ok(19, [.command, .shift], "2"), "⇧⌘2 (AZERTY)")
  precondition(!ok(19, [.command, .control], "2"), "⌃⌘2")
  precondition(!ok(48) && !ok(125, .shift) && !ok(125, .option), "⇥ ⇧↓ ⌥↓")
  precondition(!ok(36, .command), "⌘↩")
  precondition(!ok(18, .option, "1") && !ok(35, .control, "p") && !ok(46, .option, "m"), "⌥ ⌃")
}

/// The whole practice against a real store: the four steps tick, and nothing reaches the store,
/// sync, the index or the clipboard, whatever is called on a demo clip.
@MainActor
private func checkPracticeDemo() async throws {
  let path = checkTemp + "kopumi-practice-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let store = try Store(path: path, deviceId: "practice")
  let real = try store.upsert(textClip("color theory notes"))
  // The hardest case: a stored clip that shares a demo clip's id and is suggested for this app.
  try store.run("UPDATE clips SET id='demo-2' WHERE id=?", [real])
  for i: Int64 in 1...3 {
    try store.recordPaste(id: "demo-2", target: "com.apple.Terminal", now: nowMs() - i * 1000)
  }
  let pb = NSPasteboard(name: .init("kopumi-check-\(UUID())"))
  let (saved, practice) = (Paster.pasteboard, Practice.shared)
  Paster.pasteboard = pb
  practice.reset()
  defer {
    Paster.pasteboard = saved
    pb.releaseGlobally()
    practice.reset()
  }
  func state() throws -> [Int64] {
    [
      try store.int("SELECT count(*) FROM clips"), Int64(try store.pendingCount()),
      try store.int("SELECT count(*) FROM embeddings"), Int64(pb.changeCount),
      try store.int("SELECT total_changes()"),  // any row this connection wrote, in any table
    ]
  }
  let before = try state()
  let model = PanelModel(store: store, embedder: Embedder())
  model.undoCenter = UndoCenter()
  model.postPaste = false  // a broken guard must fail here, never post a real ⌘V
  model.trust.snapshotTarget = "com.apple.Terminal"

  // elsewhere the user's own ⌘V ticks nothing and opens their history
  practice.gesture(.tapped, focused: false)
  precondition(practice.demoForHold(focused: false) == nil && practice.done.isEmpty, "elsewhere")

  practice.gesture(.began, focused: true)
  precondition(practice.holding, "the ring fills")
  practice.gesture(.tapped, focused: true)
  precondition(!practice.holding && practice.done == [.tap] && practice.next == .hold, "1: tap")
  model.demo = practice.demoForHold(focused: true)
  // a prewarmed list (the user's history) must not show either
  let history = try store.search(SearchQuery(""), limit: 50)
  model.reset(
    prewarmed: Prewarmed(
      pid: 1, caret: nil, clips: history, unread: [], thumbs: [:], storeVersion: 0, at: 0))
  precondition(model.clips.map(\.text) == Practice.texts, "2: only demo clips")
  model.reset()  // a cold open reads the suggestions itself
  precondition(model.clips.map(\.text) == Practice.texts, "2: no suggestions")

  // everything that works on a stored clip does nothing here
  for i in model.clips.indices {
    model.selection = i
    precondition(model.actions.isEmpty && model.chips.isEmpty, "no actions, no chips")
    model.deleteSelected()
    model.togglePin()
    model.toggleSecret()
    model.togglePick(model.clips[i].id)
    model.runAction(0)
    precondition(!model.copySub(0) && !model.pasteSub(0) && model.picked.isEmpty, "no parts")
  }
  practice.text = "whatever step 1 pasted"
  try checkDemoPanelKeys(store)
  model.paste(1, quick: true)
  precondition(practice.done.contains(.pick), "3: clip 2")
  precondition(practice.text == Practice.clips[1].text, "it lands in the field")
  model.query = "color"
  try await Task.sleep(for: .milliseconds(600))  // past the meaning search's debounce
  precondition(
    model.clips.map(\.text) == [Practice.texts[2]] && model.relatedStart == nil, "4: search")
  precondition(practice.next == nil, "all four ticked")
  (model.filter.facets, model.query) = (try store.facets(), "type:t")
  precondition(model.ghost.isEmpty, "no filters over demo clips")
  let after = try state()
  precondition(after == before, "the practice wrote something: \(before) → \(after)")

  model.demo = nil  // as PanelController.hide() does
  model.reset()
  precondition(model.clips.map(\.text) == ["color theory notes"], "history is back")
}

/// What step 1 pasted doesn't outlive the window.
@MainActor
private func checkPracticeForgets() {
  let (practice, window) = (Practice.shared, NSWindow())  // never on screen
  practice.reset(whenClosed: window)
  practice.gesture(.tapped, focused: true)
  practice.text = "a password from step 1"
  NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
  precondition(practice.text.isEmpty && practice.done.isEmpty, "closing forgets the field")
}

/// The panel itself (never on screen) swallows what doesn't belong in the practice, and demo text
/// copied out of the field isn't captured.
@MainActor
private func checkDemoPanelKeys(_ store: Store) throws {
  let panel = PanelController(store: store, embedder: Embedder())
  var opened = false
  panel.model.openSettings = { opened = true }
  panel.model.demo = Practice.clips
  panel.model.reset()
  precondition(panel.handleKey(KeyLayout.commaKey, .command, ",") && !opened, "⌘, is swallowed")
  precondition(!panel.handleKey(8, [], "c"), "typing reaches the search field")

  func build(_ text: String, _ app: String) -> NewClip? {
    Watcher.build(
      PasteSnapshot(changeCount: 1, sourceApp: app, payload: .text(text, rich: [])))
  }
  precondition(build(Practice.texts[1], "com.apple.Notes") == nil, "a demo clip, copied")
  precondition(build("straight from your", Paster.bundleId) == nil, "a piece of it")
  precondition(build("straight from your", "com.apple.Notes") != nil, "the user's own words")
}

/// The raw states, as this process sees them (it has no keyboard hook and doesn't open sync).
@MainActor
private func printReadiness() {
  let i = ReadinessModel.input()
  let holder = SecureInput.holderPID().flatMap(NSRunningApplication.init)?.localizedName
  print(
    """
    readiness (this process):
      hook: access=\(i.control) page=\(i.page.title) tapRunning=\(i.tapRunning) gaveUp=\(i.gaveUp) stale=\(i.stale)
      secureInput: \(SecureInput.isOn() ? "on, holder=\(holder ?? "unknown")" : "off")
      clipboard: \(i.access.label)
      sync: \(i.sync.map { $0.status.text(host: $0.host) } ?? "not opened here, see --diagnostics")
    """)
}

/// The Readiness window: first launch, a stale grant, and the practice at the start and the end.
/// Leaves healthy rows behind for the Settings snapshots.
@MainActor
func snapshotReadiness(_ dir: String) throws {
  let (model, practice) = (ReadinessModel.shared, Practice.shared)
  model.force(readinessRows(ReadinessInput(control: .none)))
  try render(OnboardingView(), "\(dir)/onboarding-light.png", .aqua)
  model.force(readinessRows(ReadinessInput(control: .someApps, page: .protectionOverride)))
  try render(OnboardingView(), "\(dir)/onboarding-some-apps-light.png", .aqua)
  var sync = SyncStatus()
  sync.state = .retrying(next: .now, cause: .network)
  let broken = ReadinessInput(
    control: .none, stale: true, access: .denied,
    hook: .pausedBySecureInput(holder: .current), sync: (sync, "relay.example.com", nil))
  model.force(readinessRows(broken))
  try render(OnboardingView(), "\(dir)/onboarding-stale-dark.png", .darkAqua)
  let status = Form { StatusSection(readiness: model) }.formStyle(.grouped).frame(width: 520)
    .fixedSize(horizontal: false, vertical: true)
  try render(status, "\(dir)/settings-status-broken-light.png", .aqua)

  model.force(readinessRows(ReadinessInput()))
  practice.reset()
  practice.gesture(.tapped, focused: true)
  practice.gesture(.began, focused: true)
  try render(OnboardingView(), "\(dir)/practice-hold-light.png", .aqua)
  let blocked = ReadinessInput(hook: .pausedBySecureInput(holder: .current))
  model.force(readinessRows(blocked))  // the practice says why nothing ticks
  try render(OnboardingView(), "\(dir)/practice-blocked-light.png", .aqua)
  model.force(readinessRows(ReadinessInput()))
  try snapshotSyncScroll(dir)
  _ = practice.demoForHold(focused: true)
  practice.picked(Practice.clips[1])
  practice.searched("color")
  practice.cancelHold()
  try render(OnboardingView(), "\(dir)/practice-done-dark.png", .darkAqua)
  practice.reset()
}

/// "Sync Settings…" scrolls the Settings form, at its real window size, to Sync.
@MainActor
private func snapshotSyncScroll(_ dir: String) throws {
  try withTempStore { store in
    Sync.shared = Sync(store: store, account: nil)
    defer { Sync.shared = nil }
    Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { _ in
      MainActor.assumeIsolated { ReadinessModel.shared.showSync.send() }
    }
    try render(
      SettingsView().frame(width: 520, height: 640), "\(dir)/settings-scrolled-sync-light.png",
      .aqua)
  }
}
