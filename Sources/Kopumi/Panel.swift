// The floating Cmd+V panel window: show/hide, key handling, caret placement.
import AppKit
import KopumiCore
import SQLite3
import SwiftUI
import Synchronization

/// Borderless panel that takes keyboard focus without activating Kopumi,
/// so the app you're pasting into stays frontmost.
final class KopumiPanel: NSPanel {
  override var canBecomeKey: Bool { true }

  /// A3: an edited clip stays as typed: no curly quotes, long dashes or text replacements in code.
  override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
    if let editor = responder as? NSTextView, editor.isEditable, !editor.isFieldEditor {
      editor.isAutomaticQuoteSubstitutionEnabled = false
      editor.isAutomaticDashSubstitutionEnabled = false
      editor.isAutomaticTextReplacementEnabled = false
      editor.isAutomaticSpellingCorrectionEnabled = false
    }
    return super.makeFirstResponder(responder)
  }
}

/// Drag handle on the panel's bottom edge, right edge or bottom-right corner: a borderless
/// window's own resize zone is too thin to grab. The top-left corner stays put.
final class ResizeGrip: NSView {
  private let position: NSCursor.FrameResizePosition

  init(_ position: NSCursor.FrameResizePosition, frame: NSRect, mask: NSView.AutoresizingMask) {
    self.position = position
    super.init(frame: frame)
    autoresizingMask = mask
  }

  required init?(coder: NSCoder) { nil }

  /// `content` filling a container, with grips laid over its edges.
  static func wrap(_ content: NSView) -> NSView {
    let size = NSSize(width: 720, height: 400)
    let box = NSView(frame: NSRect(origin: .zero, size: size))
    content.frame = box.bounds
    content.autoresizingMask = [.width, .height]
    box.addSubview(content)
    let t: CGFloat = 8
    box.addSubview(
      ResizeGrip(
        .bottom, frame: NSRect(x: 0, y: 0, width: size.width, height: t),
        mask: [.width, .maxYMargin]))
    box.addSubview(
      ResizeGrip(
        .right, frame: NSRect(x: size.width - t, y: 0, width: t, height: size.height),
        mask: [.height, .minXMargin]))
    box.addSubview(
      ResizeGrip(
        .bottomRight, frame: NSRect(x: size.width - 2 * t, y: 0, width: 2 * t, height: 2 * t),
        mask: [.minXMargin, .maxYMargin]))
    return box
  }

  override var mouseDownCanMoveWindow: Bool { false }
  /// Claims the drag; without it the panel background would move the window instead.
  override func mouseDown(with event: NSEvent) {}

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .frameResize(position: position, directions: .all))
  }

  override func mouseDragged(with e: NSEvent) {
    guard let w = window else { return }
    var f = w.frame
    let min = w.contentMinSize
    if position != .bottom { f.size.width = max(min.width, f.width + e.deltaX) }
    if position != .right {
      let h = max(min.height, f.height + e.deltaY)  // deltaY > 0 means the mouse moved down
      f.origin.y += f.height - h
      f.size.height = h
    }
    w.setFrame(f, display: true)
  }
}

@MainActor
final class PanelController {
  let model: PanelModel
  private let panel: KopumiPanel
  private var monitor: Any?
  private var flagsMonitor: Any?
  private var peekArmed = false
  private var modifierGen = 0
  /// T16: the app frontmost at ⌘V-down (pid, and its V-down time), and what the hold prewarmed.
  private var holdTarget: (pid: pid_t, vDownNs: UInt64)?
  private(set) var prewarmed: Prewarmed?
  private var prewarmTask: Task<Void, Never>?
  private var prewarmGen = 0
  /// Opened at the first prewarm; a failed open is tried again at the next one.
  private var openedReader: PrewarmReader?
  private var reader: PrewarmReader? {
    if openedReader == nil {
      openedReader = try? PrewarmReader(path: model.store.path, deviceId: model.store.deviceId)
    }
    return openedReader
  }

  init(store: Store, embedder: Embedder) {
    model = PanelModel(store: store, embedder: embedder)
    panel = KopumiPanel(
      contentRect: NSRect(x: 0, y: 0, width: 720, height: 400),
      styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: true)
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.isMovableByWindowBackground = true
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    let host = NSHostingView(rootView: PanelView(model: model))
    host.sizingOptions = []  // the panel owns its size; SwiftUI content never grows it
    panel.contentView = ResizeGrip.wrap(host)
    panel.contentMinSize = NSSize(width: 560, height: 300)
    panel.setFrameAutosaveName("KopumiPanel")  // drag any edge to resize; the size is remembered
    model.pasteIntoField = { [weak self] in
      guard let text = Paster.pasteboard.string(forType: .string),
        let editor = self?.panel.firstResponder as? NSTextView
      else { return }
      editor.insertText(text, replacementRange: editor.selectedRange())
    }
    ChordPaste.storedAsCode = { text in  // T31: what history made of the live clipboard
      let hash = Watcher.hash("text", Data(text.utf8))
      var code = false
      try? store.run(
        "SELECT kind='code' FROM clips WHERE contentHash IN (?,?) AND deleted=0",
        Store.storedHashes(hash)
      ) { code = sqlite3_column_int($0, 0) == 1 }
      return code
    }
    model.close = { [weak self] in self?.hide() }
    model.isOpen = { [weak self] in self?.monitor != nil }
    NotificationCenter.default.addObserver(
      forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
    ) {
      [weak self] _ in
      MainActor.assumeIsolated {
        // click outside → close; not while a row is dragged out: that may make another window key (A7)
        if self?.model.drag.active == false { self?.model.close() }
      }
    }
  }

  /// ⌘V went down (T16): read the caret, the list and the top thumbnails off the main thread, for
  /// the app frontmost then. Replaces an earlier prewarm. No AX call or DB read on main.
  @discardableResult
  func prewarm(pid: pid_t, vDownNs: UInt64 = 0) -> Task<Void, Never>? {
    cancelPrewarm()
    holdTarget = (pid, vDownNs)
    guard monitor == nil, let reader else { return nil }  // open: ⌘V cycles, nothing to prewarm
    let gen = prewarmGen
    let version = Store.version.load(ordering: .acquiring)  // before the read: see Store.version
    let px = PanelModel.thumbPixels
    let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    let task = Task.detached(priority: .userInitiated) { [weak self] in
      let span = Latency.signposter.beginInterval("prewarm")
      defer { Latency.signposter.endInterval("prewarm", span) }
      async let caret = Caret.rect(pid: pid)
      async let secure = Caret.isSecure(pid: pid)  // T24: no suggestions in a password field
      let top = await reader.top(px: px, target: bundle)
      let (rect, isSecure) = await (caret, secure)
      guard let top, !Task.isCancelled else { return }
      let p = Prewarmed(
        pid: pid, caret: rect, clips: top.clips, unread: top.unread, thumbs: top.thumbs,
        storeVersion: version, at: Latency.now(), suggested: top.suggested, secure: isSecure)
      await MainActor.run {
        guard let self, self.prewarmGen == gen else { return }  // cancelled or replaced meanwhile
        self.prewarmed = p
      }
    }
    prewarmTask = task
    return task
  }

  /// A tap (or anything else that ends the hold without the panel): drop the prewarm.
  func cancelPrewarm() {
    prewarmTask?.cancel()
    prewarmTask = nil
    prewarmed = nil
    prewarmGen += 1
    holdTarget = nil
  }

  /// `demo`: the practice's clips, for this opening only (T35).
  func show(demo: [Clip]? = nil) {
    guard monitor == nil else { return }
    model.demo = demo
    let span = Latency.signposter.beginInterval("show")
    let t0 = Latency.now()
    let vDownNs = holdTarget?.vDownNs ?? 0
    Enricher.paused = true
    KeyTap.panelOpen = true
    KeyTap.setPanelVisible(true)
    model.plainTip = ChordPaste.takeTip()  // T31: once, after 5 ⌥↩
    Maintenance.panelOpen.store(true, ordering: .relaxed)
    let frame = prepare()
    panel.sharingType = Prefs.sharingType
    panel.setFrame(frame, display: false)
    panel.makeKeyAndOrderFront(nil)
    Latency.signposter.endInterval("show", span)
    Latency.record("show", Latency.ms(since: t0))
    if vDownNs > 0 {  // the next main-loop turn: the first frame is committed
      DispatchQueue.main.async {
        let ms = Latency.ms(since: vDownNs)
        Latency.signposter.emitEvent("vDownToFirstFrame", "\(Int(ms)) ms")
        MainActor.assumeIsolated { Latency.record("vDownToFirstFrame", ms) }
      }
    }
    // Peek = ⌥ alone, pressed after the panel opened (not ⌥ left over from hold ⌥⌘V), and over
    // as soon as a key is typed with it (⌥↩, ⌥-composed characters).
    peekArmed = !NSEvent.modifierFlags.contains(.option)
    flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
      // Not Caps Lock, fn or the numeric pad.
      let flags = e.modifierFlags.intersection([.command, .option, .control, .shift])
      MainActor.assumeIsolated {
        guard let self else { return }
        if !flags.contains(.option) { self.peekArmed = true }
        // never while cycling: ⌘ up with ⌥ held means "paste plain", not "show the secret"
        self.model.peek = self.peekArmed && flags == .option && !self.model.armed
        self.modifierHeld(flags)
      }
      return e
    }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      let code = e.keyCode
      let flags = e.modifierFlags
      let chars = e.charactersIgnoringModifiers ?? ""
      let at = e.timestamp
      let handled = MainActor.assumeIsolated {
        if self?.model.peek == true || flags.contains(.option) {  // ⌥ used for a key: no peek
          self?.model.peek = false
          self?.peekArmed = false
        }
        return self?.handleKey(code, flags, chars, at: at) ?? false
      }
      return handled ? nil : e
    }
  }

  /// T19: ⌘ or ⌥ alone for 500 ms filters the hint bar to its chords; any other change undoes it.
  private func modifierHeld(_ flags: NSEvent.ModifierFlags) {
    modifierGen += 1
    // no redraw on every flag change
    if model.trust.heldModifier != nil { model.trust.heldModifier = nil }
    guard flags == .command || flags == .option else { return }
    let gen = modifierGen
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.modifierGen == gen, self.monitor != nil else { return }
        self.model.trust.heldModifier = flags
      }
    }
  }

  /// The panel's frame while it's on screen (the Undo HUD keeps clear of it).
  var visibleFrame: NSRect? { panel.isVisible ? panel.frame : nil }

  func hide() {
    guard let m = monitor else { return }
    NSEvent.removeMonitor(m)
    monitor = nil
    if let f = flagsMonitor { NSEvent.removeMonitor(f) }
    flagsMonitor = nil
    model.peek = false
    modifierGen += 1
    model.trust.reset()
    Enricher.paused = false
    KeyTap.panelOpen = false
    Maintenance.panelOpen.store(false, ordering: .relaxed)
    panel.orderOut(nil)
    KeyTap.setPanelVisible(false)
    KeyTap.reset()
    if model.demo != nil {  // T35: the next hold must land in the practice window again
      model.demo = nil
      Windows.takeKeyBack(ReadinessModel.window)
    }
  }

  private func returnKey(_ flags: NSEvent.ModifierFlags) {
    let (option, shift) = (flags.contains(.option), flags.contains(.shift))
    if flags.contains(.command) { return model.queueReturn(option: option, shift: shift) }  // T30
    Latency.measure("enterToPost") { model.enter(forcePlain: option, shift: shift) }  // ⇧↩ T28
  }

  /// Returns true when the key was ours (not typed into the search field).
  func handleKey(
    _ code: UInt16, _ flags: NSEvent.ModifierFlags, _ chars: String,
    at time: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    if model.drag.owns(code, at: time) { return true }  // A7
    if model.demo != nil, !PanelModel.demoAllows(code: code, flags: flags, chars: chars) {
      return true  // T35: nothing that works on stored clips
    }
    // A3, A4: Esc, ↩ and the arrows belong to an input method while it composes
    if model.pin.edit != nil || model.pin.naming != nil,
      (panel.firstResponder as? NSTextView)?.hasMarkedText() == true
    {
      return false
    }
    if let ours = model.editKey(code, flags) ?? model.namingKey(code)
      ?? model.keepsTyping(code, flags)
    {
      return ours
    }
    switch code {
    // T30: ⇧↑/⇧↓ pick rows for a queue, ⌥↑/⌥↓ reorder a running one
    case 125 where flags.contains(.shift): model.pickMove(1)
    case 126 where flags.contains(.shift): model.pickMove(-1)
    case 125 where flags.contains(.option): model.queueReorder(1)
    case 126 where flags.contains(.option): model.queueReorder(-1)
    // T47: in a template's form
    case 125 where model.pin.form != nil: model.nextSuggestion(1)
    case 126 where model.pin.form != nil: model.nextSuggestion(-1)
    case 48 where model.pin.form != nil: model.nextField(flags.contains(.shift) ? -1 : 1)
    case 125: Latency.measure("arrowToPreview") { model.move(1) }  // ↓
    case 126: Latency.measure("arrowToPreview") { model.move(-1) }  // ↑
    case 48 where model.skill.form != nil || model.pin.rename != nil: break  // T44
    case 48 where model.result != nil: model.cycleView()  // ⇥ on a result: Diff/Result/Original
    case 48: if !model.acceptGhost() { model.toggleActions() }  // ⇥: the ghost filter (T25)
    case 36, 76:
      // T41: ⇧⌘↩ Send to iPhone (with picks or no iPhone it stays T30's)
      if flags.isSuperset(of: [.command, .shift]), !flags.contains(.option), model.sendToPhone() {
        return true
      }
      returnKey(flags)
    case 53: if !model.back() { hide() }  // esc
    // ⌘, ⌘P and ⌘U by the key that types them with ⌘ on this layout (not QWERTY 43/35)
    case KeyLayout.commaKey where flags.contains(.command): model.openSettings()
    case 51 where model.typesText: return false  // T44: ⌫ and ⌘⌫ edit the Ask, never the history
    case 51 where flags.contains(.command): model.deleteSelected()  // ⌘⌫
    case 51: return model.backspace()  // T25: drops a pill, else typed
    // ⌘Z: Kopumi's undo while one is pending, else the search field's own
    case KeyLayout.zKey where flags.contains(.command) && !flags.contains(.shift):
      return model.undo()
    case KeyLayout.pKey where flags.contains(.command): model.togglePin()
    case KeyLayout.uKey where flags.contains(.command): model.toggleSecret()
    case KeyLayout.kKey where flags.contains(.command): model.keepCode()  // T23: a code stays
    case KeyLayout.oKey where flags.contains(.command): return model.openSource()  // T33
    case KeyLayout.sKey where flags.contains(.command): return model.startSave()  // T44
    case KeyLayout.rKey where flags.contains(.command):
      return model.retryInCloud() || model.startRename()  // T47: names the pin
    case KeyLayout.iKey where flags.contains(.command): return model.makeField()  // T47
    case KeyLayout.eKey where flags.contains(.command): return model.startEdit()  // A3
    case KeyLayout.dKey where flags.contains(.command): model.startSaveSearch()  // A4
    case KeyLayout.pKey where flags.contains(.control): model.togglePill("pinned")  // T25
    case KeyLayout.tKey where flags.contains(.control): model.togglePill("today")
    case KeyLayout.mKey where flags.contains(.option) && !flags.contains(.command):
      return model.toggleMarkdown()  // T32
    default:
      if model.savedKey(code, flags) { return true }  // A4: ⌃1–9
      if model.actionKey(code, flags) { return true }  // T34: 1–9 run an action
      if model.actionChord(code, flags, chars) { return true }  // T44: ⌘⇧1–9 too
      if let k = chipKey(code: code, flags: flags) {  // ⌥1–3 / ⇧⌥1–3 (T22); no chip: typed
        return k.copy ? model.copySub(k.n) : model.pasteSub(k.n)
      }
      // the digit typed, else the key in the digit row (AZERTY: ⌘& is ⌘1, P-5)
      guard flags.contains(.command),
        let n = Int(chars) ?? PanelModel.digitRow.firstIndex(of: code).map({ $0 + 1 }),
        (1...9).contains(n)
      else { return false }
      model.paste(n - 1, forcePlain: flags.contains(.option), quick: true)  // ⌥⌘N: original (T21)
    }
    return true
  }

  /// Everything `show()` does before the panel is ordered front; returns its frame. Uses the
  /// app frontmost at ⌘V-down, and a fresh prewarm as is; otherwise reads the list (and the caret,
  /// 50 ms at most) now. `--bench` times this.
  func prepare(now: UInt64 = Latency.now()) -> NSRect {
    let target =
      holdTarget.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
      ?? NSWorkspace.shared.frontmostApplication
    let pid = target?.processIdentifier
    let p = prewarmed
    cancelPrewarm()
    model.target = target
    let fresh = p.map {
      Prewarmed.isFresh($0, pid: pid, version: Store.version.load(ordering: .acquiring), now: now)
    }
    // T24: no prewarm, the password-field probe runs beside the caret read, not after it.
    let secure = Mutex(fresh == true && p?.secure == true)
    let probed = DispatchGroup()
    if fresh != true, let pid {
      DispatchQueue.global(qos: .userInteractive).async(group: probed) {
        let s = Caret.isSecure(pid: pid)
        secure.withLock { $0 = s }
      }
    }
    let caret = Prewarmed.caret(p, pid: pid, now: now) { pid.flatMap { Caret.rect(pid: $0) } }
    probed.wait()
    model.secureField = secure.withLock { $0 }
    model.reset(prewarmed: fresh == true ? p : nil)
    return placement(caret: caret)
  }

  /// `--bench`: the frame applied and the view laid out, as at show time, but never on screen.
  func layoutOffscreen(_ frame: NSRect? = nil) {
    if let frame { panel.setFrame(frame, display: false) }
    panel.contentView?.layoutSubtreeIfNeeded()
  }

  /// Checks: the field that has the keyboard (and its text), laid out off screen.
  var focusedEditor: NSTextView? {
    layoutOffscreen()
    return panel.firstResponder as? NSTextView
  }
  var focusedText: String? { focusedEditor?.string }

  /// Below the text caret if the app exposes it, else at the mouse; kept on screen.
  private func placement(caret: CGRect?) -> NSRect {
    // AX rects are top-left based; Cocoa is bottom-left.
    let anchor =
      caret.map { r in
        NSPoint(x: r.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - r.maxY)
      } ?? NSEvent.mouseLocation
    let screen = NSScreen.screens.first { $0.frame.contains(anchor) } ?? NSScreen.main
    guard let vf = screen?.visibleFrame.insetBy(dx: 8, dy: 8) else { return panel.frame }
    // Never bigger than the screen, so every edge stays reachable for resizing.
    let size = NSSize(
      width: min(panel.frame.width, vf.width), height: min(panel.frame.height, vf.height))
    var o = NSPoint(x: anchor.x, y: anchor.y - size.height - 6)
    if o.y < vf.minY { o.y = anchor.y + 28 }  // no room below → above the caret
    o.x = min(max(o.x, vf.minX), vf.maxX - size.width)
    o.y = min(max(o.y, vf.minY), vf.maxY - size.height)
    return NSRect(origin: o, size: size)
  }
}

/// A copy still being stored: a blurred bar, no text (it's not known yet whether it's a secret).
struct SavingRow: View {
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "clock").fontWeight(.light).frame(width: 16)
      RoundedRectangle(cornerRadius: 3).fill(Theme.muted.opacity(0.5))
        .frame(width: 160, height: 9).blur(radius: 2)
      Spacer(minLength: 4)
    }
    .font(.system(size: 13))
    .foregroundStyle(Theme.muted)
    .padding(.horizontal, 10).padding(.vertical, 7)
    .accessibilityElement()
    .accessibilityLabel("Saving…")
  }
}
