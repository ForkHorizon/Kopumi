// Settings window, first-launch Accessibility screen, and the small window helper they share.
import AppKit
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
      window.setFrame(f, display: false)
    }
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }

  static func close(_ id: String) { open[id]?.close() }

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

func appDisplayName(_ bundle: String?) -> String? {
  guard let bundle, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
  else { return nil }
  return appDisplayName(url: url)
}

func appDisplayName(url: URL) -> String {
  FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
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

  func test(_ command: String) {
    testing = true
    testResult = nil
    Task {
      let start = ContinuousClock.now
      do {
        let reply = try await CloudAI.run("Reply with only the word OK.", command: command)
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
  @StateObject private var model = SettingsModel()

  private var apps: [String] { lines(ignoredApps) }

  var body: some View {
    Form {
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
        if let hook = HookMonitor.shared { HookRow(hook: hook) }
        ForEach(lines(passthroughApps), id: \.self) { id in
          LabeledContent(appDisplayName(id) ?? id) {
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
      Section("Privacy") {
        Picker("Delete secrets after", selection: $secretMinutes) {
          ForEach([1, 5, 10, 30, 60], id: \.self) { Text("\($0) min") }
        }
        Picker("Delete one-time codes after", selection: $otpMinutes) {
          ForEach([3, 5, 10], id: \.self) { Text("\($0) min") }
        }
        ForEach(apps, id: \.self) { id in
          LabeledContent(appDisplayName(id) ?? id) {
            Button("Remove") { removeApp(id, from: &ignoredApps) }
          }
        }
        LabeledContent("Never record copies from") {
          Button("Add App…") { addApp(to: &ignoredApps) }
        }
        note("Password managers are always ignored.")
        Toggle("Hide Kopumi from screen sharing", isOn: $hideFromShare)
        note(
          "Keeps the panel and notices out of screen shares and recordings. Some screen recorders "
            + "(ScreenCaptureKit) may still capture it; secrets stay masked regardless.")
        note(
          "⌘U in the panel marks a clip as a secret or not. Marking deletes it on your other "
            + "devices, but can't recall a copy they already pulled.")
        Toggle("Remove tracking from links when pasting", isOn: $cleanLinks)
        note("⌥↩ in the panel pastes the original. History always keeps the link as copied.")
        Toggle("Suggest clips you often paste into this app", isOn: $suggestions)
          .onChange(of: suggestions) { _, on in  // T24: off forgets everything learned
            if !on, let capturer = Capturer.shared { Task { await capturer.wipeSuggestions() } }
          }
        note("Learned on this Mac only, never synced. Secrets are never learned.")
        Toggle("Remove hidden characters when pasting into terminals", isOn: $terminalClean)
        Toggle("Flag risky commands from the web", isOn: $terminalRiskBadge)
        note(
          "Pasting from Kopumi into a terminal drops control, zero-width and direction-override "
            + "characters. A risky command copied from a browser or chat gets an amber badge; ⌥↩ "
            + "pastes it commented out. Nothing is ever blocked.")
        if let access = AccessGuard.shared { AccessRow(access: access) }
        if let capturer = Capturer.shared { StorageRow(capturer: capturer) }
      }
      cloudSection
      if let sync = Sync.shared { SyncSection(sync: sync) }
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
        LabeledContent(appDisplayName(id) ?? id) {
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
        if !model.detected.isEmpty {  // T29: one click picks the hardened preset and tests it
          HStack {
            note("Detected: \(model.detected.joined(separator: ", ")). Use one?")
            ForEach(CloudAI.presets.filter { model.detected.contains($0.name) }, id: \.name) { p in
              Button(p.name) {
                cloudCommand = p.command
                model.test(p.command)
              }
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

/// Settings ▸ General: whether hold-⌘V and double-⌘C can see keys, and a way to restart the hook.
struct HookRow: View {
  @ObservedObject var hook: HookMonitor

  var body: some View {
    LabeledContent("Keyboard hook") {
      Text(hook.state.label).foregroundStyle(.secondary)
      Button("Restart") { KeyTap.restart() }  // the next tick shows the result
    }
    if case .pausedBySecureInput(let h) = hook.state {
      Text(SecureInput.fix(bundleId: h?.bundleIdentifier, name: h?.localizedName))
        .font(.caption).foregroundStyle(.secondary)
    }
  }
}

/// Shown while Kopumi lacks Accessibility access; closes itself once access is granted.
struct OnboardingView: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("Kopumi").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.muted)
      Text("One permission, then you're set.").font(.system(size: 22, weight: .semibold))
      Text(
        "Kopumi needs Accessibility access to notice when you hold ⌘V and to paste a clip "
          + "for you. It looks only at ⌘V and ⌘C. Nothing you type is recorded."
      )
      .lineSpacing(3)
      VStack(alignment: .leading, spacing: 8) {
        step(1, "Click Open Settings")
        step(2, "Switch on Kopumi")
        step(3, "Come back. This window closes by itself")
      }
      Button(action: requestAccess) {
        Text("Open Settings").fontWeight(.semibold).foregroundStyle(Theme.surface)
          .padding(.horizontal, 16).padding(.vertical, 8)
          .background(Theme.ink, in: .rect(cornerRadius: 2))
      }
      .buttonStyle(.plain)
    }
    .font(.system(size: 13))
    .foregroundStyle(Theme.ink)
    .padding(.horizontal, 32).padding(.top, 36).padding(.bottom, 28)
    .frame(width: 460, alignment: .leading)
    .background(Theme.surface)
  }

  private func step(_ n: Int, _ text: String) -> some View {
    HStack(spacing: 12) {
      Text("\(n)").monospacedDigit().foregroundStyle(Theme.muted)
      Text(text)
    }
  }

  private func requestAccess() {
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    if let url = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(url)
    }
  }
}
