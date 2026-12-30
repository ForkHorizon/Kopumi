// T31 Settings: the ⌥⇧⌘V toggle and the Smart paste recorder, with a check of the last app's menus.
import AppKit
import ApplicationServices
import SwiftUI

struct ChordSection: View {
  @AppStorage(Prefs.chordPlainKey) private var plain = false
  @AppStorage(Prefs.chordSmartKey) private var smart = 0
  @AppStorage(Prefs.chordSmartLabelKey) private var label = ""
  @AppStorage(Prefs.chordFixKey) private var fix = 0

  var body: some View {
    Section("Paste shortcuts") {
      Toggle("⌥⇧⌘V pastes plain text in every app", isOn: $plain)
      ChordRow(title: "Smart paste", chord: $smart, label: $label, taken: fix)
      Text(
        "Smart paste removes link trackers and outer spaces, turns formatted text into Markdown in "
          + "code editors, and minifies JSON in a terminal. Try ⌃⌥⌘V. Both paste the clipboard as "
          + "it is now, then put it back: nothing is saved."
      )
      .font(.caption).foregroundStyle(.secondary)
    }
  }
}

/// A shortcut to record: smart paste, or fix in place (T48). `taken`: the other one's.
struct ChordRow: View {
  let title: String
  @Binding var chord: Int
  @Binding var label: String
  let taken: Int
  @State private var monitor: Any?
  @State private var message: String?

  var body: some View {
    LabeledContent(title) {
      Button(monitor != nil ? "Press a shortcut…" : chord == 0 ? "Record Shortcut" : label) {
        if monitor != nil { stop() } else { record() }
      }
      if chord != 0 {
        Button("Clear") { (chord, label, message) = (0, "", nil) }
      }
    }
    .onDisappear(perform: stop)
    if let message { Text(message).font(.caption).foregroundStyle(.orange) }
  }

  /// The next key-down in this window is the chord; esc cancels.
  private func record() {
    message = nil
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
      MainActor.assumeIsolated {
        let mods = ChordRecorder.flags(e.modifierFlags)
        if e.keyCode == 53, mods.isEmpty { return stop() }
        let key = (e.characters(byApplyingModifiers: []) ?? "").uppercased()  // "2", not "@"
        let packed = Int(mods.rawValue) | Int(e.keyCode)
        if packed == taken {
          message = "Kopumi already uses that shortcut"
        } else if let why = ChordRecorder.refusal(
          keyCode: Int64(e.keyCode), mods: mods, key: key,
          layout: (KeyTap.vKeyCode, KeyTap.cKeyCode, KeyTap.zKeyCode.load(ordering: .relaxed)))
        {
          message = why
        } else {
          (chord, label) = (packed, ChordRecorder.label(mods, key: key))
          checkMenus(key: key, mods: mods)
          stop()
        }
      }
      return nil
    }
  }

  private func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
  }

  /// Warns when the app used last (not Kopumi) has a menu item on the same chord.
  private func checkMenus(key: String, mods: CGEventFlags) {
    guard let app = ChordRecorder.lastApp else { return }
    let (pid, name, shown, packed) = (
      app.processIdentifier, app.localizedName ?? "That app", label, chord
    )
    Task.detached(priority: .userInitiated) {
      guard
        let item = ChordRecorder.menuItem(
          pid: pid, char: key, axMods: ChordRecorder.axModifiers(mods))
      else { return }
      await MainActor.run {
        guard chord == packed else { return }  // cleared or recorded again meanwhile
        message = "\(name) uses \(shown) for “\(item)”: there, Kopumi takes it first."
      }
    }
  }
}

enum ChordRecorder {
  static let mask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
  /// NSEvent and CGEvent use the same bits for ⌘ ⌥ ⌃ ⇧.
  static func flags(_ m: NSEvent.ModifierFlags) -> CGEventFlags {
    CGEventFlags(rawValue: UInt64(m.intersection(mask).rawValue)).intersection(Chord.mask)
  }

  /// Why a chord can't be recorded, or nil. Two modifiers with ⌘ or ⌃ (a lone ⌘ key is
  /// every app's menu), and never one of the V chords Kopumi or ⌥⇧⌘V already use.
  /// Also never the paste queue's C chords (T30) or the global undo ⌥⌘Z (T18), and only keys that type a letter, digit or
  /// symbol (an arrow or F-key has no name a menu would show).
  static func refusal(
    keyCode: Int64, mods: CGEventFlags, key: String, layout: (v: CGKeyCode, c: CGKeyCode, z: UInt16)
  ) -> String? {
    let vKey = layout.v
    let count = [CGEventFlags.maskCommand, .maskAlternate, .maskControl, .maskShift]
      .filter(mods.contains).count
    guard count >= 2, !mods.isDisjoint(with: [.maskCommand, .maskControl]) else {
      return "Use two or more modifiers, with ⌘ or ⌃"
    }
    if keyCode == Int64(vKey), mods.contains(.maskCommand), !mods.contains(.maskControl) {
      return "Kopumi already uses that chord: try ⌃⌥⌘V"
    }
    let queue: [CGEventFlags] = [
      [.maskCommand, .maskShift], [.maskCommand, .maskControl, .maskAlternate],
    ]
    if keyCode == Int64(layout.c), queue.contains(mods) { return "That's the paste queue shortcut" }
    if keyCode == Int64(layout.z), mods == [.maskCommand, .maskAlternate] {
      return "That's Kopumi's undo shortcut"
    }
    guard key.unicodeScalars.count == 1, let u = key.unicodeScalars.first,
      !(0xF700...0xF8FF).contains(u.value), !u.properties.isWhitespace,
      u.properties.generalCategory != .control
    else { return "Use a letter, digit or symbol key" }
    return nil
  }

  /// "⌃⌥⌘V", in the menus' order.
  static func label(_ m: CGEventFlags, key: String) -> String {
    [
      (CGEventFlags.maskControl, "⌃"), (.maskAlternate, "⌥"), (.maskShift, "⇧"),
      (.maskCommand, "⌘"),
    ]
    .filter { m.contains($0.0) }.map(\.1).joined() + key
  }

  /// AX menu modifiers: 0 = ⌘ alone; +1 ⇧, +2 ⌥, +4 ⌃, +8 no ⌘.
  static func axModifiers(_ m: CGEventFlags) -> Int {
    (m.contains(.maskShift) ? 1 : 0) + (m.contains(.maskAlternate) ? 2 : 0)
      + (m.contains(.maskControl) ? 4 : 0) + (m.contains(.maskCommand) ? 0 : 8)
  }

  /// The last app in front other than Kopumi (Settings is in front while recording).
  @MainActor static var lastApp: NSRunningApplication?
  @MainActor static func trackLastApp() {
    let now = NSWorkspace.shared.frontmostApplication
    if now?.processIdentifier != getpid() { lastApp = now }
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { n in
      let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
      MainActor.assumeIsolated {
        if let app, app.processIdentifier != getpid() { lastApp = app }
      }
    }
  }

  /// The title of a menu item in app `pid` on this chord. Off main: each AX call waits ≤ 0.1 s, and
  /// at most 4000 elements are read.
  static func menuItem(pid: pid_t, char: String, axMods: Int) -> String? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.1)
    var budget = 4000
    guard let bar: AXUIElement = value(app, kAXMenuBarAttribute) else { return nil }
    func walk(_ el: AXUIElement, depth: Int) -> String? {
      let kids: [AXUIElement] = value(el, kAXChildrenAttribute) ?? []
      for k in kids {
        budget -= 1
        guard budget > 0 else { return nil }
        AXUIElementSetMessagingTimeout(k, 0.1)
        if let c: String = value(k, kAXMenuItemCmdCharAttribute), c.uppercased() == char,
          (value(k, kAXMenuItemCmdModifiersAttribute) as Int?) ?? 0 == axMods
        {
          return value(k, kAXTitleAttribute) ?? c
        }
        if depth < 5, let hit = walk(k, depth: depth + 1) { return hit }
      }
      return nil
    }
    return walk(bar, depth: 0)
  }

  private static func value<T>(_ el: AXUIElement, _ attr: String) -> T? {
    var out: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &out) == .success else { return nil }
    return out as? T
  }
}
