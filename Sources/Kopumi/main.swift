// App entry: wiring, menu bar item, and the clip history menu.
import AppKit
import UniformTypeIdentifiers

// a cloud CLI that exits before reading its prompt must not kill the app; the write throws instead
signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.contains("--check") {
  Task {
    do {
      try runChecks()
      try await checkDoubleCopyMerge()
      try await checkCaptureOffMain()
      try await checkCaptureQueue()
      try await checkAccessGate()
      try await checkAccessWatchdog()
      try await checkEnricherOffMain()
      try await checkLaunchTime()
      try await checkTwoConnections()
      try await checkActionCancel()
      try await checkCloud()
      exit(0)
    } catch {
      print("check failed:", error)
      exit(1)
    }
  }
  dispatchMain()
}
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
  do {
    try snapshotPanel(to: CommandLine.arguments[i + 1])
    try snapshotLivePanel(to: CommandLine.arguments[i + 1])
    exit(0)
  } catch {
    print("snapshot failed:", error)
    exit(1)
  }
}
if let i = CommandLine.arguments.firstIndex(of: "--icon"), i + 1 < CommandLine.arguments.count {
  do {
    try renderIcon(to: CommandLine.arguments[i + 1])
    exit(0)
  } catch {
    print("icon failed:", error)
    exit(1)
  }
}
if let i = CommandLine.arguments.firstIndex(of: "--check-sync"),
  i + 1 < CommandLine.arguments.count,
  let relay = URL(string: CommandLine.arguments[i + 1])
{
  Task {
    do {
      try await checkSyncRelay(relay)
      exit(0)
    } catch {
      print("sync check failed:", error)
      exit(1)
    }
  }
  dispatchMain()
}
if let i = CommandLine.arguments.firstIndex(of: "--check-sync-pair"),
  i + 1 < CommandLine.arguments.count, let relay = URL(string: CommandLine.arguments[i + 1])
{
  Task {
    do {
      try await checkSyncPair(relay)
      exit(0)
    } catch {
      print("pair check failed:", error)
      exit(1)
    }
  }
  dispatchMain()
}
if CommandLine.arguments.contains("--check-ai") {  // real on-device models; no UI
  Task {
    await runAIChecks()
    exit(0)
  }
  dispatchMain()
}

let defaults = UserDefaults.standard
let deviceId =
  defaults.string(forKey: "deviceId")
  ?? {
    let id = uuidv7()
    defaults.set(id, forKey: "deviceId")
    return id
  }()
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  .appendingPathComponent("Kopumi")
/// Two connections to one file: `store` for the main thread (UI reads, sync), the Capturer's for
/// capture and enrichment writes, off the main thread.
let store: Store
let capturer: Capturer
do {
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let path = dir.appendingPathComponent("kopumi.sqlite").path
  store = try Store(path: path, deviceId: deviceId)
  capturer = Capturer(store: try Store(path: path, deviceId: deviceId))
} catch {
  fatalError("Cannot open history database: \(error)")
}

@MainActor
final class MenuController: NSObject, NSMenuDelegate {
  let menu = NSMenu()
  let store: Store
  var onPauseChange: () -> Void = {}

  init(store: Store) {
    self.store = store
    super.init()
    menu.delegate = self
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    if KeyTap.gaveUp.load(ordering: .relaxed) {
      let note = menu.addItem(
        withTitle:
          "⌘V panel is off: macOS kept timing out the keyboard hook. Quit and reopen Kopumi.",
        action: nil, keyEquivalent: "")
      note.isEnabled = false
      menu.addItem(.separator())
    }
    if let note = AccessGuard.shared?.health.menuNote {
      add(note, #selector(showAccessSheet))
      add("Check Again", #selector(checkAccess))
      menu.addItem(.separator())
    }
    Task(priority: .utility) { await capturer.prune() }  // hard-deletes expired secrets soon
    let clips = (try? store.recent(limit: 10)) ?? []
    if clips.isEmpty {
      menu.addItem(withTitle: "Nothing copied yet", action: nil, keyEquivalent: "").isEnabled =
        false
    }
    for (i, c) in clips.enumerated() {
      let item = add(c.label, #selector(pasteClip(_:)), key: i < 9 ? "\(i + 1)" : "")
      item.representedObject = c.id
      item.image = NSImage(
        systemSymbolName: c.sensitive ? "lock" : c.kind.symbol,
        accessibilityDescription: c.kind.rawValue)
      if !c.sensitive, let t = c.text { item.toolTip = String(t.prefix(500)) }
    }
    menu.addItem(.separator())
    if let until = Prefs.pausedUntil, Prefs.isPaused {
      let note =
        until == .distantFuture
        ? "" : " (paused until \(until.formatted(date: .omitted, time: .shortened)))"
      add("Resume Capture" + note, #selector(resume))
    } else {
      add("Pause for 1 Hour", #selector(pauseHour))
      add("Pause Until Resumed", #selector(pauseIndefinitely))
    }
    add("Clear History", #selector(clearHistory))
    menu.addItem(.separator())
    add("Settings…", #selector(openSettings), key: ",")
    menu.addItem(
      withTitle: "Quit Kopumi", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
  }

  @discardableResult
  private func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
    let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
    item.target = self
    return item
  }

  @objc func pasteClip(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String, let clip = try? store.clip(id: id) else {
      return
    }
    let blobs = (try? store.blobs(id: id)) ?? []
    try? store.touch(id: id)
    Paster.paste(clip, blobs: blobs)
  }

  @objc func clearHistory() { try? store.clearHistory() }
  @objc func openSettings() {
    Windows.show(
      "settings", title: "Kopumi Settings", size: NSSize(width: 520, height: 640), SettingsView())
  }
  @objc func showAccessSheet() { showAccessHelp() }
  @objc func checkAccess() { AccessGuard.shared?.refresh(manual: true) }
  @objc func pauseHour() { setPause(Date().addingTimeInterval(3600)) }
  @objc func pauseIndefinitely() { setPause(.distantFuture) }
  @objc func resume() { setPause(nil) }

  private func setPause(_ until: Date?) {
    Prefs.pausedUntil = until
    onPauseChange()
  }
}

let menuController = MenuController(store: store)
let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
statusItem.button?.image = NSImage(
  systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Kopumi")
statusItem.menu = menuController.menu
/// Milliseconds since the process started (kernel start time), for the launch log line.
func msSinceProcessStart() -> Int {
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.stride
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
  let t = info.kp_proc.p_starttime
  return Int(Date().timeIntervalSince1970 * 1000) - (t.tv_sec * 1000 + Int(t.tv_usec) / 1000)
}
let statusItemMs = msSinceProcessStart()
/// Dimmed icon = capture paused (re-checked every 30 s so a 1-hour pause un-dims by itself);
/// slashed = macOS doesn't let Kopumi read copies. Both can show at once.
@MainActor func refreshStatusIcon() {
  statusItem.button?.image =
    AccessGuard.shared?.health.menuNote != nil
    ? Health.blockedIcon
    : NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Kopumi")
  statusItem.button?.appearsDisabled = Prefs.isPaused
}
/// Explains `.asks`: one in-app window, no deep link (Apple asks apps not to link from the alert).
@MainActor func showAccessHelp() {
  guard let access = AccessGuard.shared else { return }
  access.sheetPending = false
  Windows.show("access", title: "", chromeless: true, AccessHelpView(access: access))
}
menuController.onPauseChange = refreshStatusIcon
let access = AccessGuard()
AccessGuard.shared = access
refreshStatusIcon()
Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
  MainActor.assumeIsolated { refreshStatusIcon() }
}
Windows.installEditMenu()
Windows.applyAppearance()

let embedder = Embedder()
let enricher = Enricher(capturer: capturer, embedder: embedder)
let panelController = PanelController(store: store, embedder: embedder)
let watcher = Watcher(store: store, capturer: capturer, access: access)
panelController.model.access = access
access.onChange = { old, new in
  refreshStatusIcon()
  if new == .ok {
    watcher.captureCurrent()  // the copy made just before access came back
    Windows.close("access")
  }
  if new == .asks, NSApp.isActive { showAccessHelp() }  // else at the next activation
}
// Asks: the explainer shows when the user comes to Kopumi, never over another app mid-typing.
NotificationCenter.default.addObserver(
  forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
) { _ in MainActor.assumeIsolated { if access.sheetPending { showAccessHelp() } } }
watcher.onPending = { panelController.model.pendingChanged($0) }
let sync = Sync(store: store, account: SyncKeychain.load())
Sync.shared = sync
sync.onApplied = { records in
  enricher.kick()
  // A clip just copied on the phone goes on the pasteboard, so Cmd+V pastes it (not the Mac's older copy).
  // Never over something copied here later, even what Kopumi didn't store (passwords, ignored apps).
  let after = max(
    Int64(UserDefaults.standard.integer(forKey: "remoteCopied")), watcher.lastChangeMs,
    Paster.lastUseMs)
  // (Not the store's newest row: the record just applied may be this Mac's own clip that the phone
  // copied again, which must win, QA #12.)
  guard let pick = remotePick(records, after: after, now: nowMs()) else { return }
  let item = NSPasteboardItem()
  if let text = pick.text {
    item.setString(text, forType: .string)
  } else {
    let pics = ((try? store.blobs(id: pick.id)) ?? []).filter {
      UTType($0.uti)?.conforms(to: .image) == true
    }
    guard !pics.isEmpty else { return }  // picture not downloaded (yet)
    for b in pics { item.setData(b.data, forType: .init(b.uti)) }
    addTIFF(item, pics)
  }
  UserDefaults.standard.set(Int(pick.lastUsedAt), forKey: "remoteCopied")
  let pb = NSPasteboard.general
  pb.clearContents()
  pb.writeObjects([item])
  Paster.lastWrite = pb.changeCount  // already in history: the Watcher must not capture it again
}
watcher.onChange = {
  enricher.kick()
  sync.kick(.fresh)  // a new local clip skips the backoff (never a block)
}
watcher.start()
access.start()
let screenshots = Screenshots(capturer: capturer)
screenshots.onChange = watcher.onChange
screenshots.start()
sync.start()
// The socket rarely survives sleep: reconnect and pull what other devices sent meanwhile.
NSWorkspace.shared.notificationCenter.addObserver(
  forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
) { _ in MainActor.assumeIsolated { sync.reconnect() } }
// ponytail: deletes, pastes and enrichment don't notify; a cheap poll pushes them within 10 s.
// kick() itself waits out a block (unpaired, account full) and the backoff after a failure.
Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
  MainActor.assumeIsolated {
    if sync.account != nil, (try? store.pendingSync(limit: 1).isEmpty) == false { sync.kick() }
  }
}
enricher.kick()  // backfill anything not enriched yet
Task(priority: .background) {  // the search index is checked later, not at launch
  try? await Task.sleep(for: .seconds(30))
  await capturer.checkIndex()
}
KeyTap.onHold = {
  Task(priority: .utility) { await capturer.prune() }  // no prune timer: prune when it opens
  panelController.show()
}
panelController.model.openSettings = {
  panelController.hide()
  menuController.openSettings()
}
KeyTap.onCopy = { app, at, double in watcher.copied(app: app, at: at, double: double) }

// History works without the tap; the Cmd+V panel, pasting and double Cmd+C need it.
// Without Accessibility access, explain why and keep retrying until it's granted.
let tapStarted = KeyTap.start()
print(
  "launch: status item at \(statusItemMs) ms, KeyTap.start() returned at \(msSinceProcessStart()) ms"
)
if !tapStarted {
  Windows.show("onboarding", title: "", chromeless: true, OnboardingView())
  Task {
    while !KeyTap.start() { try? await Task.sleep(for: .seconds(1.5)) }
    Windows.close("onboarding")
  }
}

/// Opening Kopumi again (Finder, Spotlight) shows Settings, for when the menu-bar icon is hidden.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    menuController.openSettings()
    return false
  }
}
let appDelegate = AppDelegate()
NSApplication.shared.delegate = appDelegate
NSApplication.shared.setActivationPolicy(.accessory)  // no Dock icon
NSApplication.shared.run()
