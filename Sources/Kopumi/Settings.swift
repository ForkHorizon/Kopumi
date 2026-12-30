// Settings window, and the small window helper Kopumi's windows share.
import AppKit
import KopumiCore
import ServiceManagement
import SwiftUI

@MainActor
enum Windows {
  private static var open: [String: NSWindow] = [:]

  /// `size` makes the window resizable and opens it at that content size, shrunk to fit the
  /// screen (the view scrolls); without it the window fits the view exactly.
  static func show(
    _ id: String, title: String, chromeless: Bool = false, size: NSSize? = nil, _ view: some View
  ) {
    let window =
      open[id]
      ?? {
        let host = NSHostingController(rootView: view)
        if size != nil { host.sizingOptions = [] }  // the window owns its size; the view scrolls
        let w = NSWindow(contentViewController: host)
        w.title = title
        w.styleMask =
          chromeless
          ? [.titled, .closable, .fullSizeContentView]
          : size == nil ? [.titled, .closable] : [.titled, .closable, .resizable]
        w.titlebarAppearsTransparent = chromeless
        w.isReleasedWhenClosed = false
        if let size, let screen = NSScreen.main?.visibleFrame {
          w.contentMinSize = NSSize(width: 480, height: 300)
          w.setContentSize(
            NSSize(
              width: min(size.width, screen.width), height: min(size.height, screen.height - 60)))
        }
        w.collectionBehavior = [.moveToActiveSpace]  // come to the Space you're on, don't jump away
        if id == ReadinessModel.window { Practice.shared.reset(whenClosed: w) }
        open[id] = w
        return w
      }()
    // Closed windows reopen centered on the display that has the mouse.
    let mouse = NSEvent.mouseLocation
    if !window.isVisible,
      let vf = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame
    {
      var f = window.frame
      f.size.height = min(f.height, vf.height)
      f.origin = NSPoint(x: vf.midX - f.width / 2, y: vf.midY - f.height / 2)
      // T35: up high, so the practice panel opens below the field, not over the steps
      if id == ReadinessModel.window { f.origin.y = vf.maxY - f.height - 24 }
      window.setFrame(f, display: false)
    }
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
    ReadinessModel.shared.poll()  // T35: live rows while a window shows them
  }

  static func close(_ id: String) { open[id]?.close() }
  static func isVisible(_ id: String) -> Bool { open[id]?.isVisible == true }
  static func isWindow(_ id: String, _ w: Any?) -> Bool {
    (w as? NSWindow).map { $0 === open[id] } == true
  }
  static func isKey(_ id: String) -> Bool {
    NSApp?.isActive == true && open[id]?.isKeyWindow == true
  }

  /// The keyboard goes back to `id` once the panel over it has closed, unless the user moved on to
  /// another window or app.
  static func takeKeyBack(_ id: String) {
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        guard NSApp.isActive, NSApp.keyWindow == nil, isVisible(id) else { return }
        open[id]?.makeKey()
      }
    }
  }

  /// Light / dark for all of Kopumi's windows; "system" (nil) follows macOS.
  static func applyAppearance() {
    let name: NSAppearance.Name? =
      switch UserDefaults.standard.string(forKey: Prefs.appearanceKey) {
      case "light": .aqua
      case "dark": .darkAqua
      default: nil
      }
    NSApp.appearance = name.flatMap(NSAppearance.init(named:))
  }

  /// Accessory apps have no menu bar, but text fields need an Edit menu for ⌘C / ⌘V / ⌘A / ⌘Z.
  static func installEditMenu() {
    let edit = NSMenu(title: "Edit")
    let items: [(String, Selector, String)] = [
      ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"),
      ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
      ("Paste", #selector(NSText.paste(_:)), "v"),
      ("Select All", #selector(NSText.selectAll(_:)), "a"),
      ("Close Window", #selector(NSWindow.performClose(_:)), "w"),
    ]
    for (title, action, key) in items {
      edit.addItem(withTitle: title, action: action, keyEquivalent: key)
    }
    let root = NSMenuItem()
    root.submenu = edit
    let main = NSMenu()
    main.addItem(root)
    NSApp.mainMenu = main
  }
}

/// Settings state that isn't a stored preference. ObservableObject, not @State: SwiftUI's @State is
/// a macro on this SDK and the Command Line Tools don't ship its plugin.
@MainActor
final class SettingsModel: ObservableObject {
  @Published var openAtLogin = SMAppService.mainApp.status == .enabled
  @Published var loginNote: String?
  @Published var testing = false
  @Published var testResult: String?
  @Published var detected: [String] = []  // T29: preset CLIs found on this Mac

  func setLogin(_ on: Bool) {
    do {
      if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
      loginNote = nil
    } catch {
      loginNote = error.localizedDescription
    }
    if SMAppService.mainApp.status == .requiresApproval {
      loginNote = "Approve Kopumi in System Settings → General → Login Items."
      SMAppService.openSystemSettingsLoginItems()
    }
    openAtLogin = SMAppService.mainApp.status == .enabled
  }

  /// The presets whose CLI is on this Mac.
  var offered: [(name: String, command: String)] {
    CloudAI.presets.filter { detected.contains($0.name) }
  }

  /// T29: one click on a detected CLI picks its hardened preset and tests that very command.
  func pick(_ name: String, into command: inout String) {
    guard let p = offered.first(where: { $0.name == name }) else { return }
    command = p.command
    test(p.command)
  }

  /// Checks swap it: no CLI is started.
  var run: (String) async throws -> String = {
    try await CloudAI.run("Reply with only the word OK.", command: $0)
  }

  func test(_ command: String) {
    testing = true
    testResult = nil
    Task {
      let start = ContinuousClock.now
      do {
        let reply = try await run(command)
        let seconds = (ContinuousClock.now - start).components.seconds
        if let exe = CloudAI.executable(command) { CloudAI.found[exe] = true }  // it answered
        testResult = "Replied “\(reply.prefix(60))” in \(seconds) s."
      } catch {
        testResult = error.localizedDescription
      }
      testing = false
    }
  }
}

struct SettingsView: View {
  @AppStorage(Prefs.maxItemsKey) private var maxItems = 500
  @AppStorage(Prefs.maxAgeDaysKey) private var maxAgeDays = 0
  @AppStorage(Prefs.appearanceKey) private var appearance = "system"
  @AppStorage(Prefs.holdDelayKey) private var holdDelay = 300
  @AppStorage(Prefs.secretMinutesKey) private var secretMinutes = 10
  @AppStorage(Prefs.otpMinutesKey) private var otpMinutes = 5
  @AppStorage(Store.otpDetectKey) private var otpDetect = true
  @AppStorage(Prefs.hideFromShareKey) private var hideFromShare = true
  @AppStorage(Prefs.terminalCleanKey) private var terminalClean = true
  @AppStorage(Prefs.terminalRiskBadgeKey) private var terminalRiskBadge = true
  @AppStorage(Prefs.cleanLinksKey) private var cleanLinks = true
  @AppStorage(Prefs.suggestionsKey) private var suggestions = true
  @AppStorage(Prefs.ignoredAppsKey) private var ignoredApps = ""
  @AppStorage(Prefs.passthroughAppsKey) private var passthroughApps = ""
  @AppStorage(Prefs.screenshotsKey) private var screenshots = true
  @AppStorage(Prefs.holdAutoKey) private var holdAuto = false
  @AppStorage(Prefs.copyHoldDelayKey) private var copyHoldDelay = 400  // T34
  @AppStorage(Prefs.nativeModeKey) private var nativeMode = false
  @AppStorage(Prefs.nativePasteAppsKey) private var nativeApps = ""
  @AppStorage(Prefs.tapLatencyKey) private var tapLatency = ""
  @AppStorage(Prefs.tapDurationsKey) private var tapDurations = ""
  @AppStorage(CloudAI.commandKey) private var cloudCommand = ""
  @AppStorage(Prefs.queueChordKey) private var queueChord = "shiftCmdC"  // T30
  @AppStorage(Prefs.queueIdleKey) private var queueIdle = 60
  @AppStorage(Prefs.queueTabKey) private var queueTab = false
  @AppStorage(Prefs.chordFixKey) private var chordFix = 0  // T48
  @AppStorage(Prefs.chordFixLabelKey) private var fixLabel = ""
  @AppStorage(Prefs.chordSmartKey) private var chordSmart = 0
  @AppStorage(Prefs.fixSkipAppsKey) private var fixSkipApps = ""
  @StateObject private var model = SettingsModel()
  @StateObject private var names = TrustCues()  // app names, looked up off the main thread

  private var apps: [String] { lines(ignoredApps) }

  var body: some View {
    ScrollViewReader { proxy in
      form.onReceive(ReadinessModel.shared.showSync) { proxy.scrollTo("sync", anchor: .top) }
    }
  }

  private var form: some View {
    Form {
      StatusSection(readiness: .shared)  // T35 (Onboarding.swift)
      Section("General") {
        Picker("Appearance", selection: $appearance) {
          Text("System").tag("system")
          Text("Light").tag("light")
          Text("Dark").tag("dark")
        }
        .onChange(of: appearance) { Windows.applyAppearance() }
        Toggle("Open at login", isOn: Binding(get: { model.openAtLogin }, set: model.setLogin))
        Toggle("Save screenshots (⌘⇧3, ⌘⇧4)", isOn: $screenshots)
        if let loginNote = model.loginNote { note(loginNote) }
        Picker("Keep history", selection: $maxItems) {
          ForEach([100, 500, 1000, 5000], id: \.self) { Text("\($0) clips") }
        }
        Picker("Keep clips for", selection: $maxAgeDays) {  // T27: by last use; pins stay
          Text("1 day").tag(1)
          Text("1 week").tag(7)
          Text("1 month").tag(30)
          Text("Forever").tag(0)
        }
        .onChange(of: maxAgeDays) { Task { await Capturer.shared?.prune() } }
        HistoryLimitRows()
        holdRows
        Picker("Paste queue shortcut", selection: $queueChord) {  // T30
          Text("⇧⌘C").tag("shiftCmdC")
          Text("⌃⌥⌘C").tag("ctrlOptCmdC")
          Text("Off").tag("off")
        }
        Picker("End an idle queue after", selection: $queueIdle) {
          ForEach([30, 60, 180], id: \.self) { Text("\($0) s") }
        }
        Toggle("Press Tab after each queued paste", isOn: $queueTab)
        note(
          "The shortcut starts a queue: copy a few things, then each ⌘V pastes the next one. "
            + "The app still gets the shortcut (⇧⌘C is Chrome's inspect tool).")
        ForEach(lines(passthroughApps), id: \.self) { id in
          LabeledContent(names.name(id) ?? id) {
            Button("Remove") { removeApp(id, from: &passthroughApps) }
          }
        }
        LabeledContent("Only copy when pasting into") {
          Button("Add App…") { addApp(to: &passthroughApps) }
        }
        note(
          "For VMs and remote desktops: ⌘V there stays the app's own (no Kopumi panel), and pasting "
            + "from the menu-bar history only fills the clipboard.")
      }
      nativeSection
      ChordSection()  // T31
      fixSection
      Section("Privacy") {
        Picker("Delete secrets after", selection: $secretMinutes) {
          ForEach([1, 5, 10, 30, 60], id: \.self) { Text("\($0) min") }
        }
        Toggle("Recognise one-time codes", isOn: $otpDetect)
        Picker("Delete one-time codes after", selection: $otpMinutes) {
          ForEach([3, 5, 10], id: \.self) { Text("\($0) min") }
        }
        .disabled(!otpDetect)
        ForEach(apps, id: \.self) { id in
          LabeledContent(names.name(id) ?? id) {
            Button("Remove") { removeApp(id, from: &ignoredApps) }
          }
        }
        LabeledContent("Never record copies from") {
          Button("Add App…") { addApp(to: &ignoredApps) }
        }
        note("Password managers are always ignored.")
        Toggle("Hide Kopumi from screenshots and screen sharing", isOn: $hideFromShare)
        note(
          "Keeps the panel and notices out of screenshots, screen shares and recordings. Turn it off "
            + "to take a screenshot of Kopumi. Some screen recorders (ScreenCaptureKit) may still "
            + "capture it; secrets stay masked regardless.")
        note(
          "⌘U in the panel marks a clip as a secret or not. Marking deletes it on your other "
            + "devices, but can't recall a copy they already pulled.")
        Toggle("Remove tracking from links when pasting", isOn: $cleanLinks)
        note("⌥↩ in the panel pastes the original. History always keeps the link as copied.")
        Toggle("Suggest clips you often paste into this app", isOn: $suggestions)
          .onChange(of: suggestions) { _, on in  // T24: off forgets everything learned
            if !on, let capturer = Capturer.shared { Task { await capturer.wipeSuggestions() } }
          }
        note(
          "Also puts the actions you use most first. Learned on this Mac only, never synced. "
            + "Secrets are never learned.")
        Toggle("Remove hidden characters when pasting into terminals", isOn: $terminalClean)
        Toggle("Flag risky commands from the web", isOn: $terminalRiskBadge)
        note(
          "Pasting from Kopumi into a terminal drops control, zero-width and direction-override "
            + "characters. A risky command copied from a browser or chat gets an amber badge; ⌥↩ "
            + "pastes it commented out. Nothing is ever blocked.")
        if let capturer = Capturer.shared { StorageRow(capturer: capturer) }
      }
      AgentSection(access: .shared)  // T45 (AgentSettings.swift)
      cloudSection
      ActionsSection(actions: .shared)  // T44 (ActionSettings.swift)
      if let sync = Sync.shared { SyncSection(sync: sync).id("sync") }
      AndroidSection()  // T37 (AndroidSettings.swift)
    }
    .formStyle(.grouped)
    .frame(minWidth: 480, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity)
  }

  @ViewBuilder private var holdRows: some View {
    let taps = ints(tapDurations)
    let manual = max(Prefs.minHoldMs, holdDelay)
    let delay = TapStats.holdDelay(manual: manual, auto: holdAuto, taps: taps)
    LabeledContent(nativeMode ? "Hold ⌥⌘V to open" : "Hold ⌘V to open") {
      Slider(
        value: Binding(get: { Double(delay) }, set: { holdDelay = Int($0) }),
        in: Double(Prefs.minHoldMs)...800, step: 50
      )
      .disabled(holdAuto)
      Text("\(delay) ms").monospacedDigit().frame(width: 56, alignment: .trailing)
    }
    Toggle("Auto (learn from my taps)", isOn: $holdAuto)
    if holdAuto, TapStats.autoHoldDelay(samples: taps) == nil {
      note("Learning: \(taps.count) of 30 taps. Until then the slider value is used.")
    }
    if let line = TapStats.latencyLine(ints(tapLatency)) { note(line + ", measured on this Mac.") }
    LabeledContent("Hold ⌘C for actions") {  // T34
      Slider(
        value: Binding(get: { Double(copyHoldDelay) }, set: { copyHoldDelay = Int($0) }),
        in: 250...1000, step: 50)
      Text("\(copyHoldDelay) ms").monospacedDigit().frame(width: 56, alignment: .trailing)
    }
    note("⌘C itself always copies at once; keep holding it for actions on what you just copied.")
  }

  private var nativeSection: some View {
    Section("Native ⌘V") {
      Toggle("Native ⌘V mode", isOn: $nativeMode)
      note(
        "⌘V is never touched: it pastes and repeats exactly like macOS. Hold ⌥⌘V to open "
          + "Kopumi; a quick ⌥⌘V still does the app's own ⌥⌘V (in Finder: Move Item Here).")
      ForEach(lines(nativeApps), id: \.self) { id in
        LabeledContent(names.name(id) ?? id) {
          Button("Remove") { removeApp(id, from: &nativeApps) }
        }
      }
      LabeledContent("Pure native ⌘V in") {
        Button("Add App…") { addApp(to: &nativeApps) }
      }
      note(
        "Games, terminals, apps that read ⌘V themselves: there ⌘V is never intercepted and holding "
          + "it repeats natively. Also from the menu bar: Use Native ⌘V in …")
    }
  }

  /// T48. Off until a shortcut is recorded; "Fix in place" after a held ⌘C needs none.
  private var fixSection: some View {
    Section("Fix in place") {
      ChordRow(
        title: "Fix the selected text", chord: $chordFix, label: $fixLabel, taken: chordSmart)
      ForEach(lines(fixSkipApps), id: \.self) { id in
        LabeledContent(names.name(id) ?? id) {
          Button("Remove") { removeApp(id, from: &fixSkipApps) }
        }
      }
      LabeledContent("Not in") {
        Button("Add App…") { addApp(to: &fixSkipApps) }
      }
      note(
        "Try ⌃⌥F. Fixes spelling, grammar and punctuation on this Mac, over the selection; bigger "
          + "changes are shown first. The clipboard stays as it was. Also in the actions of a held "
          + "⌘C. Never in code apps, and never code, links or secrets.")
    }
  }

  private func ints(_ csv: String) -> [Int] { csv.split(separator: ",").compactMap { Int($0) } }

  private var cloudSection: some View {
    Section("Cloud AI") {
      TextField(
        "Command", text: $cloudCommand, prompt: Text("Off: no cloud actions"), axis: .vertical
      )
      .labelsHidden()
      .font(.system(.body, design: .monospaced))
      .task { model.detected = await CloudAI.detectInstalled() }
      // A new command's program is looked up again before cloud actions show (T29), once typing
      // pauses.
      .task(id: cloudCommand) {
        try? await Task.sleep(for: .milliseconds(500))
        if !Task.isCancelled { await CloudAI.check(cloudCommand) }
      }
      HStack {
        Menu("Presets") {
          ForEach(CloudAI.presets, id: \.name) { p in Button(p.name) { cloudCommand = p.command } }
          Divider()
          Button("Off") { cloudCommand = "" }
        }
        .fixedSize()
        Button(model.testing ? "Testing…" : "Test") { model.test(cloudCommand) }
          .disabled(model.testing || cloudCommand.trimmingCharacters(in: .whitespaces).isEmpty)
        Spacer()
      }
      if let testResult = model.testResult { note(testResult) }
      if cloudCommand.trimmingCharacters(in: .whitespaces).isEmpty {
        note("Cloud AI is off until you choose a CLI.")
        if !model.detected.isEmpty {
          HStack {
            note("Detected: \(model.detected.joined(separator: ", ")). Use one?")
            ForEach(model.offered, id: \.name) { p in
              Button(p.name) { model.pick(p.name, into: &cloudCommand) }
            }
          }
        }
      } else if CloudAI.isCustom(cloudCommand) {
        note("Custom command: Kopumi can't limit what it does")
      }
      note("Runs in your login shell. Kopumi sends the prompt on stdin and uses what it prints.")
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }

  private func lines(_ list: String) -> [String] { list.split(separator: "\n").map(String.init) }

  /// `list`: a newline-separated bundle-id pref (ignored apps, passthrough apps).
  private func addApp(to list: inout String) {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.application]
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    guard panel.runModal() == .OK, let url = panel.url,
      let id = Bundle(url: url)?.bundleIdentifier, !lines(list).contains(id)
    else { return }
    list = (lines(list) + [id]).joined(separator: "\n")
  }

  private func removeApp(_ id: String, from list: inout String) {
    list = lines(list).filter { $0 != id }.joined(separator: "\n")
  }

}
