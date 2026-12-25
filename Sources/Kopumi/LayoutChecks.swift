// Self-checks for T06: layout-aware ⌘V/⌘C/⌘X keycodes and passthrough apps.
import AppKit
import Carbon.HIToolbox
import KopumiCore

/// ⌘V/⌘C keycodes per layout (T06): the key that types v/c with ⌘ held, else the ASCII layout,
/// else 9/8. The fallback is passed explicitly, so the user's own layout doesn't matter.
@MainActor
func checkKeyLayout() {
  func layout(_ id: String) -> TISInputSource? {
    let list = TISCreateInputSourceList(
      [kTISPropertyInputSourceID as String: "com.apple.keylayout." + id] as CFDictionary, true)
    return (list?.takeRetainedValue() as? [TISInputSource])?.first
  }
  let us = layout("US")
  for (id, v, c) in [
    ("US", 9, 8), ("Dvorak", 47, 34), ("DVORAK-QWERTYCMD", 9, 8), ("Russian", 9, 8),
    ("German", 9, 8), ("French", 9, 8), ("Colemak", 9, 8),
  ] as [(String, CGKeyCode, CGKeyCode)] {
    guard let l = layout(id), us != nil else {
      print("checkKeyLayout: \(id) not installed, skipped")
      continue
    }
    let r = KeyLayout.resolve(current: l, asciiFallback: us)
    expect(r == (v, c), "KeyLayout: \(id) gives V=\(r.v) C=\(r.c), want \(v)/\(c)")
  }
  // No layout data at all: the constants, never a guess.
  expect(KeyLayout.resolve(current: nil, asciiFallback: nil) == (9, 8), "KeyLayout: fallback 9/8")
  // Current layout gives nothing (no uchr): the ASCII-capable layout decides, not the constants.
  if let dv = layout("Dvorak") {
    expect(KeyLayout.resolve(current: nil, asciiFallback: dv) == (47, 34), "KeyLayout: ASCII step")
  }
  // A character no layout types: the caller's constant.
  expect(KeyLayout.code(for: "ф", current: us, asciiFallback: us, or: 77) == 77, "KeyLayout: no ф")
  for (v, c, x) in [(9, 8, 7), (47, 34, 11), (127, 0, 127), (0, 127, 0)]
    as [(CGKeyCode, CGKeyCode, CGKeyCode)]
  {
    expect(KeyLayout.unpack(KeyLayout.pack(v: v, c: c, x: x)) == (v, c, x), "KeyLayout: pack \(v)")
  }
  // Panel ⌘P / ⌘, follow the layout too (Dvorak: P = 15, "," = 13; QWERTY ⌘ keeps 35/43).
  if let dv = layout("Dvorak"), let dq = layout("DVORAK-QWERTYCMD") {
    expect(KeyLayout.code(for: "p", current: dv, asciiFallback: us, or: 35) == 15, "Dvorak ⌘P")
    expect(KeyLayout.code(for: ",", current: dv, asciiFallback: us, or: 43) == 13, "Dvorak ⌘,")
    expect(KeyLayout.code(for: "p", current: dq, asciiFallback: us, or: 0) == 35, "QWERTY⌘ ⌘P")
    expect(KeyLayout.code(for: "x", current: dv, asciiFallback: us, or: 7) == 11, "Dvorak ⌘X")
  }
  // The tap detects, and the paste posts, whatever was published: Dvorak codes here.
  let savedCodes = KeyTap.codes.load(ordering: .relaxed)
  defer { KeyTap.codes.store(savedCodes, ordering: .relaxed) }
  KeyTap.codes.store(KeyLayout.pack(v: 47, c: 34, x: 11), ordering: .relaxed)
  func cmd(_ key: CGKeyCode) -> CGEvent {
    let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)!
    e.flags = .maskCommand
    return e
  }
  expect(KeyTap.isPlainCmd(KeyTap.cKeyCode, cmd(34)), "tap: Dvorak ⌘C seen")
  expect(!KeyTap.isPlainCmd(KeyTap.cKeyCode, cmd(8)), "tap: key 8 is ⌘J on Dvorak")
  expect(KeyTap.isPlainCmd(KeyTap.xKeyCode, cmd(11)), "tap: Dvorak ⌘X seen")
  let posted = KeyTap.pasteEvents().map { $0.getIntegerValueField(.keyboardEventKeycode) }
  expect(posted == [47, 47], "paste posts the resolved V, not 9: \(posted)")
  // publish() stores what resolve() gives for the layout in use right now.
  KeyLayout.publish()
  let live = KeyLayout.resolve(
    current: TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
    asciiFallback: TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue())
  expect((KeyTap.vKeyCode, KeyTap.cKeyCode) == live, "publish stores resolve()")
}

/// Passthrough apps (T06): a history paste there only fills the clipboard; the list merges the
/// built-ins with the user's pref.
@MainActor
func checkPassthrough() {
  // Passthrough: no synthetic ⌘V into a VM, with or without a target (menu-bar paste uses frontmost).
  let vm: (String?) -> Bool = { $0 == "com.utmapp.UTM" }
  expect(!Paster.shouldPostPaste(target: "com.utmapp.UTM", passthrough: vm), "passthrough: no ⌘V")
  expect(Paster.shouldPostPaste(target: "com.apple.TextEdit", passthrough: vm), "normal app: ⌘V")
  expect(Paster.shouldPostPaste(target: nil, passthrough: vm), "no app known: ⌘V")
  // The real list: built-ins plus the user's pref, applied on the main thread at once.
  let saved = UserDefaults.standard.string(forKey: Prefs.passthroughAppsKey)
  defer {
    UserDefaults.standard.set(saved, forKey: Prefs.passthroughAppsKey)
    KeyTap.refreshTapPrefs()
  }
  UserDefaults.standard.removeObject(forKey: Prefs.passthroughAppsKey)
  KeyTap.refreshTapPrefs()
  expect(KeyTap.isPassthrough("com.citrix.receiver.icaviewer.mac"), "passthrough: built-in")
  expect(!KeyTap.isPassthrough("com.example.kopumi-check"), "passthrough: not yet")
  // (the didChange observer calls refreshTapPrefs; a nested run loop here can't drain main)
  UserDefaults.standard.set(
    "com.example.kopumi-check\ncom.example.two", forKey: Prefs.passthroughAppsKey)
  KeyTap.refreshTapPrefs()
  expect(KeyTap.isPassthrough("com.example.kopumi-check"), "passthrough: user pref merged")
  expect(KeyTap.isPassthrough("com.example.two"), "passthrough: one id per line")
  expect(KeyTap.isPassthrough("com.utmapp.UTM"), "passthrough: built-ins kept")
  expect(!KeyTap.isPassthrough(nil), "passthrough: nil")
}
