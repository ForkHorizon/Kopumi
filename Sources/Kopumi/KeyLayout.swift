// Which physical key types "v" / "c" with ⌘ held on the user's keyboard layout (Dvorak: not 9/8).
import AppKit
import Carbon.HIToolbox
import KopumiCore

enum KeyLayout {
  /// kVK_ANSI_V / kVK_ANSI_C: the answer when no layout knows better.
  static let fallback: (v: CGKeyCode, c: CGKeyCode) = (9, 8)

  /// The first keycode whose ⌘-held output is `ch`. Asking with ⌘ held is what makes
  /// "Dvorak – QWERTY ⌘" (and Russian, Greek…) resolve to the QWERTY key on its own.
  /// Nil for layouts without `uchr` data or without that character.
  static func keyCode(for ch: Character, in layout: TISInputSource) -> CGKeyCode? {
    guard let raw = TISGetInputSourceProperty(layout, kTISPropertyUnicodeKeyLayoutData),
      let bytes = CFDataGetBytePtr(Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue())
    else { return nil }
    let want = Array(String(ch).utf16)
    let cmd = UInt32((cmdKey >> 8) & 0xFF)
    return bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { kl in
      var out = [UniChar](repeating: 0, count: 4)
      for code in 0..<128 {
        var dead: UInt32 = 0
        var len = 0
        let status = UCKeyTranslate(
          kl, UInt16(code), UInt16(kUCKeyActionDown), cmd, UInt32(LMGetKbdType()),
          OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, out.count, &len, &out)
        if status == noErr, out[..<len].elementsEqual(want) { return CGKeyCode(code) }
      }
      return nil
    }
  }

  /// The macOS rule for ⌘ shortcuts: the current layout, then the ASCII-capable one, then `fallback`.
  static func code(
    for ch: Character, current: TISInputSource?, asciiFallback: TISInputSource?,
    or fallback: CGKeyCode
  ) -> CGKeyCode {
    current.flatMap { keyCode(for: ch, in: $0) } ?? asciiFallback.flatMap {
      keyCode(for: ch, in: $0)
    }
      ?? fallback
  }

  static func resolve(current: TISInputSource?, asciiFallback: TISInputSource?) -> (
    v: CGKeyCode, c: CGKeyCode
  ) {
    (
      code(for: "v", current: current, asciiFallback: asciiFallback, or: fallback.v),
      code(for: "c", current: current, asciiFallback: asciiFallback, or: fallback.c)
    )
  }

  /// The codes in one word (8 bits each, keycodes are < 128), so the tap thread reads a consistent
  /// set with one atomic load.
  static func pack(v: CGKeyCode, c: CGKeyCode, x: CGKeyCode = 7) -> UInt32 {
    UInt32(v) | UInt32(c) << 8 | UInt32(x) << 16
  }
  static func unpack(_ word: UInt32) -> (v: CGKeyCode, c: CGKeyCode, x: CGKeyCode) {
    (CGKeyCode(word & 0xFF), CGKeyCode(word >> 8 & 0xFF), CGKeyCode(word >> 16 & 0xFF))
  }

  /// Panel ⌘P / ⌘, / ⌘U keys, refreshed with the tap's codes (not looked up on every keystroke).
  @MainActor static var pKey: CGKeyCode = 35
  @MainActor static var commaKey: CGKeyCode = 43
  @MainActor static var uKey: CGKeyCode = 32
  @MainActor static var zKey: CGKeyCode = 6
  @MainActor static var kKey: CGKeyCode = 40
  @MainActor static var tKey: CGKeyCode = 17
  @MainActor static var mKey: CGKeyCode = 46
  @MainActor static var oKey: CGKeyCode = 31
  @MainActor static var sKey: CGKeyCode = 1
  @MainActor static var rKey: CGKeyCode = 15
  @MainActor static var iKey: CGKeyCode = 34
  @MainActor static var eKey: CGKeyCode = 14
  @MainActor static var dKey: CGKeyCode = 2

  /// Main thread (TIS): resolve every key for the layout in use and publish it.
  @MainActor static func publish() {
    let cur = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
    let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
    let r = resolve(current: cur, asciiFallback: ascii)
    let x = code(for: "x", current: cur, asciiFallback: ascii, or: 7)
    KeyTap.codes.store(pack(v: r.v, c: r.c, x: x), ordering: .relaxed)
    pKey = code(for: "p", current: cur, asciiFallback: ascii, or: 35)
    commaKey = code(for: ",", current: cur, asciiFallback: ascii, or: 43)
    uKey = code(for: "u", current: cur, asciiFallback: ascii, or: 32)
    zKey = code(for: "z", current: cur, asciiFallback: ascii, or: 6)
    kKey = code(for: "k", current: cur, asciiFallback: ascii, or: 40)
    tKey = code(for: "t", current: cur, asciiFallback: ascii, or: 17)
    mKey = code(for: "m", current: cur, asciiFallback: ascii, or: 46)
    oKey = code(for: "o", current: cur, asciiFallback: ascii, or: 31)
    sKey = code(for: "s", current: cur, asciiFallback: ascii, or: 1)
    rKey = code(for: "r", current: cur, asciiFallback: ascii, or: 15)
    iKey = code(for: "i", current: cur, asciiFallback: ascii, or: 34)
    eKey = code(for: "e", current: cur, asciiFallback: ascii, or: 14)
    dKey = code(for: "d", current: cur, asciiFallback: ascii, or: 2)
    KeyTap.zKeyCode.store(zKey, ordering: .relaxed)
  }

  /// Main thread, before `KeyTap.start()`: publish now and again on every input-source switch.
  /// `.deliverImmediately`: Kopumi is a menu-bar app, almost never active, and AppKit would hold
  /// the notification until it is. App activation republishes too, as a safety net.
  @MainActor static func track() {
    publish()
    DistributedNotificationCenter.default().addObserver(
      observer, selector: #selector(Observer.changed),
      name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil,
      suspensionBehavior: .deliverImmediately)
    NSWorkspace.shared.notificationCenter.addObserver(
      observer, selector: #selector(Observer.changed),
      name: NSWorkspace.didActivateApplicationNotification, object: nil)
  }

  @MainActor private static let observer = Observer()
  private final class Observer: NSObject {
    @objc func changed() {
      if Thread.isMainThread {
        MainActor.assumeIsolated { publish() }
      } else {
        DispatchQueue.main.async { MainActor.assumeIsolated { publish() } }
      }
    }
  }
}
