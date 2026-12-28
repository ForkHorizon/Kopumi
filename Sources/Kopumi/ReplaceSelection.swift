// T34: "Replace selection". A hold-⌘C result goes over the text it was made from, only while the
// same selection in the same field of the same window still has the keyboard.
import AppKit
import ApplicationServices
import KopumiCore

/// The editable selection a held ⌘C copied. It crosses threads: AX elements
/// are immutable references, asked one read at a time.
struct EditTarget: Equatable, @unchecked Sendable {
  let pid: pid_t
  let window: AXUIElement
  let element: AXUIElement
  /// The selected range (location, length).
  let selection: [Int]

  /// Off the main thread (AX can block: 150 ms at most). Nil unless app `pid` is in front and its
  /// focused element is editable text with something selected.
  static func read(pid: pid_t) -> EditTarget? {
    guard pid > 0, KeyTap.frontmost.withLock({ $0.pid }) == pid, !SecureInput.isOn(),
      // a terminal's output is a text area too, but a paste lands at its prompt
      let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
      !terminalApps.contains(bundle)
    else { return nil }
    let ax = AXRead(budget: 0.15, timeout: 0.05)
    let app = AXUIElementCreateApplication(pid)
    let focused = ax.element(app, kAXFocusedUIElementAttribute)
    // T48: Electron (Slack) shows its text only after an app asks for it; from the next try on
    if focused == nil, !isCodeApp(bundle), ChordPaste.electron(bundle) {
      AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
    guard let element = focused, let window = ax.element(app, kAXFocusedWindowAttribute),
      let role = ax.copy(element, kAXRoleAttribute) as? String,
      let selection = selection(of: element, ax),
      isEditable(role: role, settable: { settable(element, $0) })
    else { return nil }
    return EditTarget(pid: pid, window: window, element: element, selection: selection)
  }

  /// What's selected at ↩, while the panel has the keyboard. An app may report no focus then: the
  /// field is asked itself, and must sit in the app's main window with the same selection.
  static func now(_ was: EditTarget) -> EditTarget? {
    if let now = read(pid: was.pid) { return now }
    guard KeyTap.frontmost.withLock({ $0.pid }) == was.pid, !SecureInput.isOn() else { return nil }
    let ax = AXRead(budget: 0.15, timeout: 0.05)
    let app = AXUIElementCreateApplication(was.pid)
    guard ax.element(app, kAXFocusedUIElementAttribute).map({ $0 == was.element }) ?? true,
      let window = ax.element(app, kAXMainWindowAttribute),
      let selection = selection(of: was.element, ax)
    else { return nil }
    return EditTarget(pid: was.pid, window: window, element: was.element, selection: selection)
  }

  /// Location and length; nil when nothing is selected.
  private static func selection(of element: AXUIElement, _ ax: AXRead) -> [Int]? {
    guard let v = ax.copy(element, kAXSelectedTextRangeAttribute),
      CFGetTypeID(v) == AXValueGetTypeID()
    else { return nil }
    var range = CFRange()
    guard AXValueGetValue(unsafeDowncast(v, to: AXValue.self), .cfRange, &range), range.length > 0
    else { return nil }
    return [range.location, range.length]
  }

  /// Pure: a text field or area (or anything whose selection can be set) that also takes text. A
  /// read-only page or preview lets its selection be set, but not its text.
  static func isEditable(role: String, settable: (String) -> Bool) -> Bool {
    ([kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role)
      || settable(kAXSelectedTextRangeAttribute))
      && (settable(kAXValueAttribute) || settable(kAXSelectedTextAttribute))
  }

  private static func settable(_ e: AXUIElement, _ attr: String) -> Bool {
    var yes = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(e, attr as CFString, &yes) == .success && yes.boolValue
  }
}

/// What a held ⌘C opened the panel on.
struct JustCopied {
  var id: String?
  /// Where the copy was made, when that text can be replaced.
  var edit: EditTarget?
  /// ↩ found another selection, field or window: nothing was pasted, the result stays on screen.
  var moved = false
  /// T48: "Fix" puts its result over the selection by itself.
  var fix = false
}

extension PanelModel {
  /// ↩ would replace the text the shown result was made from.
  var replaces: Bool { justCopied.edit != nil && justCopied.id == actionClip }

  /// ↩ on a result: over the selection it came from, else the normal paste. When the selection is
  /// no longer there: pastes nothing, says so, and the next ↩ copies the result.
  func acceptResult(forcePlain: Bool) {
    if deliver() { return }  // T44: an action that only copies or keeps its result
    guard replaces, let edit = justCopied.edit else { return pasteResult(forcePlain: forcePlain) }
    if justCopied.moved { return copyResult() }
    let (gen, read) = (actionGen, readEdit)
    Task {
      let now = await Task.detached(priority: .userInitiated) { read(edit) }.value
      guard gen == actionGen, result != nil, isOpen(), replaces else { return }  // Esc meanwhile
      guard now == edit else {
        justCopied.moved = true
        return
      }
      guard let clip = saveResult() else { return }
      close()
      Paster.paste(
        clip, blobs: [], target: target?.bundleIdentifier, forcePlain: forcePlain, post: postPaste)
      if postPaste { Toast.showAtCaret(text: "Replaced · ⌘Z to undo", subtitle: nil) }
    }
  }

  func copyResult() {
    guard let clip = saveResult() else { return }
    close()
    Paster.paste(clip, blobs: [], forcePlain: true, post: false)
    if postPaste { Toast.show(text: "Result copied. Paste with ⌘V") }
  }
}
