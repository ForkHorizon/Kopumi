// App entry: wiring, menu bar item, and the clip history menu.
import AppKit
import KopumiCore
import Network
import UniformTypeIdentifiers

// a cloud CLI that exits before reading its prompt must not kill the app; the write throws instead
signal(SIGPIPE, SIG_IGN)

if let i = CommandLine.arguments.firstIndex(of: "--mcp") {  // T45: no database, no UI
  runMCPProxy(CommandLine.arguments.dropFirst(i + 1).first ?? agentSocketPath)
}
if CommandLine.arguments.contains("--check") {
  Task {
    do {
      try runChecks()
      try checkOTP()  // T23
      try await checkSuggestions()  // T24
      try await checkDoubleCopyMerge()
      try await checkQueueCapture()  // T30 (QueueChecks.swift)
      try await checkChordPaste()  // T31 (ChordChecks.swift)
      try await checkMarkdownOffMain()  // T32 (MarkdownChecks.swift)
      try await checkSourceCapture()  // T33 (SourceChecks.swift)
      checkCopyHoldMachine()  // T34 (CopyChecks.swift)
      checkActionsForKinds()
      try checkQRSearch()
      try await checkCopyActionsFlow()
      try checkUndo()
      try await checkForget()  // T27
      try await checkClearCommitOnQuit()
      try await checkCaptureOffMain()
      try await checkImagePipeline()
      try await checkCaptureQueue()
      try await checkLinkCaptureFlow()
      try await checkEchoWatcher()
      try await checkAccessGate()
      try await checkAccessWatchdog()
      try await checkEnricherOffMain()
      try await checkLaunchTime()
      try await checkTwoConnections()
      try await checkActionCancel()
      try await checkDiffModel()  // T28
      try await checkCloud()
      try await checkBlobFetcher()
      try checkThumbMeta()
      try await checkPrewarm()
      try await checkVectorIndex()
      try await checkUserActionsFlow()  // T44
      try await checkAgentServer()  // T45
      try await checkReadiness()  // T35 (ReadinessChecks.swift)
      exit(0)
    } catch {
      print("check failed:", error)
      exit(1)
    }
  }
  RunLoop.main.run()  // not dispatchMain(): checkPrewarm makes a panel, on the real main thread
}
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
  do {
    try snapshotPanel(to: CommandLine.arguments[i + 1])
    try snapshotLivePanel(to: CommandLine.arguments[i + 1])
    try snapshotLossyImage(to: CommandLine.arguments[i + 1])
    try snapshotCloudImage(to: CommandLine.arguments[i + 1])
    try snapshotSource(to: CommandLine.arguments[i + 1])  // T33
    try snapshotCopyActions(to: CommandLine.arguments[i + 1])  // T34
    try snapshotAgents(to: CommandLine.arguments[i + 1])  // T45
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
if CommandLine.arguments.contains("--check-adb") { runAdbDeviceCheck() }  // T37
if CommandLine.arguments.contains("--bench") {  // T16 latency budgets on a temp store; no UI
  Task {
    do {
      exit(try await runBench() ? 0 : 1)
    } catch {
      print("bench failed:", error)
      exit(1)
    }
  }
  RunLoop.main.run()  // not dispatchMain(): the panel must be made on the real main thread
}
if CommandLine.arguments.contains("--diagnostics") {  // the on-disk DB, read-only; no UI
  do {
    try printDiagnostics()
    exit(0)
  } catch {
    print("diagnostics failed:", error)
    exit(1)
  }
}
if let i = CommandLine.arguments.firstIndex(of: "--check-migrate"),  // T26: a COPY of a database
  i + 1 < CommandLine.arguments.count
{
  do {
    try checkMigrateCopy(path: CommandLine.arguments[i + 1])
    exit(0)
  } catch {
    print("migrate check failed:", error)
    exit(1)
  }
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
/// A damaged database is moved aside and repaired (T09) instead of crashing every launch.
let historyRepaired: Bool
do {
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let path = dir.appendingPathComponent("kopumi.sqlite").path
  (store, historyRepaired) = try Store.openRepairing(path: path, deviceId: deviceId)
  capturer = Capturer(store: try Store(path: path, deviceId: deviceId))
} catch {
  fatalError("Cannot open history database: \(error)")  // not even an empty one (disk, permissions)
}
Capturer.shared = capturer
CloudAI.migrate()  // T29: the old Claude preset → the hardened one
UserActions.shared.start(dir.appendingPathComponent("Actions"))  // T44
Task { await CloudAI.check(CloudAI.command) }  // cloud actions wait for their CLI to be found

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
    addSyncRows()
    addHookRows(AccessGuard.shared?.health.hook ?? .active)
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
    addPhoneRows()  // T41 (SendToPhone.swift)
    addForgetRows()  // T27 (Forget.swift): forget, pause, Clear History
    addPauseRows()
    add(syncOn ? "Clear History on All Devices…" : "Clear History", #selector(clearHistory))
    addNativeToggle()
    menu.addItem(.separator())
    add("Settings…", #selector(openSettings), key: ",")
    menu.addItem(
      withTitle: "Quit Kopumi", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
  }

  /// Only when sync needs the user (T12): what's wrong, then the one thing to do about it.
  private func addSyncRows() {
    guard let hint = Sync.shared?.hint else { return }
    menu.addItem(withTitle: hint.text, action: nil, keyEquivalent: "").isEnabled = false
    switch hint.action {
    case .repair?: add("Re-pair…", #selector(openSettings))
    case .otherRelay?: add("Use Another Relay…", #selector(openSettings))
    case .settings?: add("Open Sync Settings…", #selector(openSettings))
    case nil: break
    }
    menu.addItem(.separator())
  }

  /// Why hold-⌘V is silent and how to fix it: a disabled explanation, then one fix per holder.
  private func addHookRows(_ state: KeyboardHookState) {
    @discardableResult func note(_ title: String) -> NSMenuItem {
      let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
      item.isEnabled = false
      return item
    }
    switch state {
    case .active: return
    case .pausedBySecureInput(let holder):
      let name = holder?.localizedName
      note(SecureInput.explain(name: name)).image = holder?.icon.map(menuIcon)
      note(SecureInput.fix(bundleId: holder?.bundleIdentifier, name: name))
      if let holder, let id = holder.bundleIdentifier, SecureInput.terminals.contains(id) {
        add("Bring \(name ?? "Terminal") to Front", #selector(bringHolderForward(_:)))
          .representedObject = holder
      }
    case .off(let timedOut):
      note(
        timedOut
          ? "⌘V panel is off: macOS kept timing out the keyboard hook."
          : "⌘V panel is off: the keyboard hook isn't running.")
      add("Restart Keyboard Hook", #selector(restartHook))
    }
    menu.addItem(.separator())
  }

  private func menuIcon(_ image: NSImage) -> NSImage {
    NSImage(size: NSSize(width: 16, height: 16), flipped: false) {
      image.draw(in: $0)
      return true
    }
  }

  /// "Use Native ⌘V in <app>": the status menu doesn't activate Kopumi, so the frontmost app is
  /// still the one you were typing in. Built-in VM / passthrough apps are always native: no row.
  private func addNativeToggle() {
    guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
      id != Bundle.main.bundleIdentifier, !KeyTap.isPassthrough(id)
    else { return }
    let item = add("Use Native ⌘V in \(app.localizedName ?? id)", #selector(toggleNative(_:)))
    item.representedObject = id
    item.state = Prefs.nativePasteApps.contains(id) ? .on : .off
  }

  @objc func toggleNative(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    Prefs.nativePasteApps = Prefs.toggled(id, in: Prefs.nativePasteApps)  // the tap follows
  }

  @objc func bringHolderForward(_ sender: NSMenuItem) {
    (sender.representedObject as? NSRunningApplication)?.activate()
  }
  @objc func restartHook() {
    guard AXIsProcessTrusted() else { return showReadiness() }  // a restart can't help without it
    KeyTap.restart()  // the next tick shows the result
  }

  @discardableResult
  func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
    let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
    item.target = self
    return item
  }

  @objc func pasteClip(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String, let clip = try? store.clip(id: id) else {
      return
    }
    let blobs = (try? store.blobs(id: id)) ?? []
    if clip.kind == .image, pictureData(blobs) == nil {  // T14: never an empty paste
      sync.fetcher.enqueue([id], priority: .high)
      Toast.show(text: "Downloading the picture — try again in a moment")
      return
    }
    if clip.template { return pasteTemplate(clip, store, panelController) }  // T47
    try? store.touch(id: id)
    if clip.kind == .otp { try? store.expireSoon(id: id) }  // T23: a pasted code goes within 60 s
    Paster.paste(clip, blobs: blobs)
  }

  /// Hidden at once, committed after 10 s unless undone (T18); confirmed first when it would
  /// reach other devices (T27).
  @objc func clearHistory() {
    guard !syncOn || confirmClearEverywhere() else { return }
    UndoCenter.shared.clearHistory(store: store, capturer: capturer)
  }
  @objc func openSettings() {
    Windows.show(
      "settings", title: "Kopumi Settings", size: NSSize(width: 520, height: 640), SettingsView())
  }
  @objc func showAccessSheet() { showAccessHelp() }
  @objc func checkAccess() { AccessGuard.shared?.refresh(manual: true) }
}

let menuController = MenuController(store: store)
let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
statusItem.button?.image = NSImage(
  systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Kopumi")
statusItem.menu = menuController.menu
let statusItemMs = msSinceProcessStart()
/// Dimmed icon = capture paused (re-checked every 30 s so a 1-hour pause un-dims by itself).
/// One badge for the first failing row of the checklist (T35): Accessibility or the hook, Secure
/// Input (T05), blocked clipboard reads (T04), sync that needs the user (T12).
@MainActor func refreshStatusIcon() {
  let fail = ReadinessModel.shared.refresh().first { $0.state == .fail }
  statusItem.button?.image =
    switch fail?.id {
    case .hook: hookIcon
    case .secureInput: lockIcon
    case .clipboard: Health.blockedIcon
    case .sync: syncIcon
    case nil:
      NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Kopumi")
    }
  if Date() < AgentDot.until { statusItem.button?.image = AgentDot.icon }  // T45
  statusItem.button?.toolTip = fail?.text
  statusItem.button?.appearsDisabled = Prefs.isPaused
}
/// A remote clip just replaced the pasteboard: the icon changes for 0.6 s (T11), then shows the state again.
@MainActor func blinkStatusIcon() {
  statusItem.button?.image = NSImage(
    systemSymbolName: "arrow.down.doc", accessibilityDescription: "Kopumi: clip from another device"
  )
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
    MainActor.assumeIsolated { refreshStatusIcon() }
  }
}
let syncIcon = NSImage(
  systemSymbolName: SyncStatus.badgeSymbol,
  accessibilityDescription: "Kopumi: sync needs attention")
let hookIcon = NSImage(
  systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Kopumi: ⌘V panel is off")
let lockIcon =
  NSImage(systemSymbolName: "lock.doc", accessibilityDescription: "Kopumi: hold-⌘V paused")
  ?? NSImage(systemSymbolName: "lock", accessibilityDescription: "Kopumi: hold-⌘V paused")
/// Explains `.asks`: one in-app window, no deep link (Apple asks apps not to link from the alert).
@MainActor func showAccessHelp() {
  guard let access = AccessGuard.shared else { return }
  access.sheetPending = false
  Windows.show("access", title: "", chromeless: true, AccessHelpView(access: access))
}
menuController.onPauseChange = refreshStatusIcon
ReadinessModel.shared.onChange = refreshStatusIcon
let access = AccessGuard()
AccessGuard.shared = access
let hook = HookMonitor()
HookMonitor.shared = hook
hook.onChange = { old, new in
  refreshStatusIcon()
  // The first time it shows, per holder per day: one quiet line, then only the icon and menu.
  if case .pausedBySecureInput(let holder) = new, old != new,
    SecureInput.hudDue(
      holder: holder?.bundleIdentifier ?? holder?.localizedName ?? "unknown", now: Date())
  {
    Toast.show(text: SecureInput.explain(name: holder?.localizedName))
  }
}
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
Paster.onCleanWrite = { watcher.lastCount = $0 }  // T21: the tap's cleaned link
Paster.onCodePaste = { try? store.expireSoon(id: $0) }  // T23: the tap's code from a message
let sync = Sync(store: store, account: SyncKeychain.mac.load())
Sync.shared = sync
sync.lan = LanPeer(sync: sync)  // T49
sync.onChange = refreshStatusIcon
/// A fresh remote picture picked before it downloaded (T14): applied when BlobFetcher brings it.
var pendingImageApply: PendingImageApply?
/// The last time something was copied or pasted on this Mac (or Kopumi put a remote clip there).
@MainActor func lastLocalUse() -> Int64 {
  max(
    Int64(UserDefaults.standard.integer(forKey: "remoteCopied")), watcher.lastChangeMs,
    Paster.lastUseMs)
}
sync.onApplied = { records, live in
  enricher.kick()
  // T38: a clip sent here on purpose goes first, by its own rule (RemoteApply.swift).
  // A copy made just now counts, and so does a clip picked here that is about to be pasted.
  if records.contains(where: { $0.explicitAt != nil }) { watcher.tick() }
  let lastCopy = max(watcher.lastChangeMs, Paster.lastUseMs)
  switch takeExplicit(records, store: store, localCopyAt: lastCopy) {
  case .apply(let sent)?: return place(sent, since: sent.explicitAt)
  case .show?: Toast.show(text: "From phone: ⌘V-ready in history")
  case nil: break
  }
  // A clip just copied on the phone goes on the pasteboard, so Cmd+V pastes it (not the Mac's older copy).
  // Never over something copied here later (what Kopumi didn't store too: passwords, ignored apps), never
  // from a wake or periodic catch-up (T11: only `live`), and not at all with "Only show in Kopumi".
  // (Not the store's newest row: the record just applied may be this Mac's own clip that the phone
  // copied again, which must win, QA #12.)
  guard Prefs.remoteReplaces,
    let pick = remotePick(
      store.passive(records), me: store.deviceId, after: lastLocalUse(), now: nowMs(), live: live)
  else { return }
  place(pick)
}
/// On the pasteboard now, or when its picture lands (`since`: what its 2 minutes count from).
@MainActor func place(_ pick: SyncRecord, since: Int64? = nil) {
  pendingImageApply = nil  // a newer pick replaces one still downloading
  if applyToPasteboard(pick, store: store) { return blinkStatusIcon() }
  pendingImageApply = PendingImageApply(
    id: pick.id, decidedAt: nowMs(), lastUsedAt: since ?? pick.lastUsedAt)
}
sync.fetcher.onBlob = { id in
  enricher.kick()  // its picture can be read (OCR) now
  panelController.model.blobLanded(id)
  if pendingImageApply?.id == id { watcher.tick() }  // T38: a copy made just now counts
  // A later remote pick already cleared it; a copy or paste here since shows in these two.
  guard let p = pendingImageApply,
    p.ready(landed: id, lastLocal: max(watcher.lastChangeMs, Paster.lastUseMs), now: nowMs())
  else { return }
  pendingImageApply = nil
  guard Prefs.remoteReplaces, let r = try? store.record(id: id), !r.deleted else { return }
  if applyToPasteboard(r, store: store) { blinkStatusIcon() }
}
watcher.onChange = {
  enricher.kick()
  sync.notifyCopy()  // T41: only if the user turned it on
  sync.kick(.fresh, copied: true)  // a new local clip skips the backoff (never a block)
}
watcher.start()
access.start()
startAgentAccess()  // T45 (AgentAccess.swift)
let screenshots = Screenshots(capturer: capturer)
screenshots.onChange = watcher.onChange
screenshots.start()
sync.start()
/// T41: is there an iPhone to send to. One that another device added shows up after the next wake or
/// network change, or when Settings opens.
@MainActor func refreshDevices() { Task { await sync.devices.refresh() } }
refreshDevices()
// The socket rarely survives sleep: reconnect and pull what other devices sent meanwhile.
NSWorkspace.shared.notificationCenter.addObserver(
  forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
) { _ in
  MainActor.assumeIsolated {
    sync.reconnect(wake: true)
    refreshDevices()
  }
}
// A network change (Wi-Fi back, another network): retry now, not after the backoff. The first
// update is the network at launch: sync.start() already covers it.
var lastPath: NWPath?
let pathMonitor = NWPathMonitor()
pathMonitor.pathUpdateHandler = { path in
  DispatchQueue.main.async {
    MainActor.assumeIsolated {
      defer { lastPath = path }
      sync.expensive = path.isExpensive || path.isConstrained  // T14: big pictures wait for Wi-Fi
      if lastPath != nil, path != lastPath, path.status == .satisfied {
        sync.reconnect()
        refreshDevices()
      }
    }
  }
}
pathMonitor.start(queue: .global(qos: .utility))
// ponytail: deletes, pastes and enrichment don't notify; a cheap poll pushes them within 10 s.
// Nothing while blocked (unpaired, account full, relay full); kick() waits out the backoff.
Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
  MainActor.assumeIsolated {
    if sync.hasUnsent { sync.kick() }
    sync.lan?.update()  // a new UTC day, sync key or direction; a listener that failed
  }
}
enricher.kick()  // backfill anything not enriched yet
Maintenance.schedule(capturer)
if historyRepaired { DispatchQueue.main.async { Toast.show(text: "History repaired") } }
Task(priority: .background) {  // the search index is checked later, not at launch
  try? await Task.sleep(for: .seconds(30))
  await capturer.checkIndex()
}
KeyTap.onHold = {
  Task(priority: .utility) { await capturer.prune() }  // no prune timer: prune when it opens
  panelController.show(
    demo: Practice.shared.demoForHold(focused: Windows.isKey(ReadinessModel.window)))
}
KeyTap.onPrewarm = { pid, at in panelController.prewarm(pid: pid, vDownNs: at) }
KeyTap.onCancelPrewarm = {
  panelController.cancelPrewarm()
  Practice.shared.cancelHold()
}
KeyTap.onGesture = Practice.observe  // T35
KeyTap.onStep = { panelController.model.step($0) }
KeyTap.onCommit = { panelController.model.commit(forcePlain: $0) }
KeyTap.onDisarm = { panelController.model.disarm() }
panelController.model.openSettings = {
  panelController.hide()
  menuController.openSettings()
}
KeyTap.onCopy = { app, at, double in watcher.copied(app: app, at: at, double: double) }
KeyTap.onCopyHold = { pid, at in  // T34 (CopyHold.swift)
  Task { await CopyHold.open(pid: pid, pressAt: at, watcher: watcher, panel: panelController) }
}
KeyTap.onUndo = {
  UndoCenter.shared.undo()
  panelController.model.refresh()
}
UndoCenter.shared.commitOnQuitAndSleep()
Toast.avoid = { panelController.visibleFrame }  // a HUD shown from the panel goes beside it
PasteQueue.shared.onBadge = { n in  // T30: items left in the paste queue, next to the icon
  statusItem.button?.title = n.map { " \($0)" } ?? ""
  statusItem.button?.imagePosition = .imageLeading
}

// History works without the tap; the Cmd+V panel, pasting and double Cmd+C need it.
// Without Accessibility access, show the checklist and keep retrying until it's granted (T35).
KeyLayout.track()  // the tap must see this layout's V/C from its first event
KeyTap.trackTapPrefs()
ChordPaste.track()  // T31
ChordPaste.beforeWrite = { watcher.tick() }
let tapStarted = KeyTap.start()
hook.start()
refreshStatusIcon()  // the hook's row, now that it was tried
print(
  "launch: status item at \(statusItemMs) ms, KeyTap.start() returned at \(msSinceProcessStart()) ms"
)
if !tapStarted || !defaults.bool(forKey: Prefs.onboardedKey) { showReadiness() }
if !tapStarted {
  Task {
    while !KeyTap.start() { try? await Task.sleep(for: .milliseconds(500)) }
    refreshStatusIcon()  // the row turns green, the window moves on to the practice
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
