// "Saved to Kopumi" preview: a small thumbnail in the corner when an image is saved, so a screenshot
// taken to the clipboard (which macOS shows nothing for) still gives feedback. Clicks pass through.
import AppKit
import KopumiCore
import SwiftUI

@MainActor
enum Toast {
  private static var panel: NSPanel?
  private static var hide: DispatchWorkItem?
  private static var gen = 0  // bumped by every toast: an old one's fade never takes a newer down

  static func show(_ image: NSImage, text: String? = nil, seconds: Double = 1.5) {
    present(ToastView(image: image, text: text), width: 220, seconds: seconds)
  }

  /// A stored picture: downsampled off the main thread (no full decode here), then shown (T13).
  static func show(picture data: Data, text: String? = nil, seconds: Double = 1.5) {
    Task.detached(priority: .utility) {
      guard let thumb = ImagePipeline.thumbnail(data, maxPixel: 440) else { return }  // 220 pt @2x
      await MainActor.run {
        show(NSImage(cgImage: thumb, size: .zero), text: text, seconds: seconds)
      }
    }
  }

  /// A one-line text HUD (non-activating, clicks pass through). T06/T18 extend it.
  static func show(text: String, seconds: Double = 2.5) {
    present(ToastView(text: text), width: 320, seconds: seconds)
  }

  // MARK: - Undo HUD (T18): at the caret, ~5 s, paused while hovered, never takes focus

  private static var undoPanel: HUDPanel?
  private static var undoHide: DispatchWorkItem?
  /// Bumped by every show and hide: a late caret read or an old fade never touches a newer HUD.
  private static var undoGen = 0
  static let undoSeconds: Double = 5
  /// A frame the HUD must not cover (the open panel).
  static var avoid: () -> NSRect? = { nil }

  /// `undo`: a HUD with an Undo button (UndoCenter.shared); otherwise the plain text toast.
  static func show(text: String, subtitle: String?, undo: Bool, extra: HUDExtra? = nil) {
    guard undo else { return show(text: subtitle.map { text + " · " + $0 } ?? text) }
    atCaret(UndoHUDView(text: text, subtitle: subtitle, extra: extra) { KeyTap.onUndo() })
  }

  /// T30: the same caret HUD without a button (the paste queue's "next: …"), ~2 s.
  static func showAtCaret(
    text: String, subtitle: String?, seconds: Double = 2, extra: HUDExtra? = nil,
    busy: Bool = false
  ) {
    atCaret(
      UndoHUDView(text: text, subtitle: subtitle, busy: busy, extra: extra, undo: nil),
      seconds: seconds)
  }

  private static func atCaret(_ view: UndoHUDView, seconds: Double = undoSeconds) {
    undoGen += 1
    let g = undoGen
    let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    Task.detached(priority: .userInitiated) {  // AX: up to 150 ms, never on main
      let caret = pid.flatMap { Caret.rect(pid: $0) }
      await MainActor.run {
        guard g == undoGen else { return }
        presentUndo(view, caret: caret, gen: g, seconds: seconds)
      }
    }
  }

  static func hideUndo() {
    undoGen += 1
    undoHide?.cancel()
    undoPanel?.orderOut(nil)
  }

  private static func presentUndo(
    _ view: UndoHUDView, caret: CGRect?, gen: Int, seconds: Double
  ) {
    let p = undoPanel ?? hudPanel()
    undoPanel = p
    p.sharingType = Prefs.sharingType
    let host = HUDHost(rootView: view)
    host.onHover = { inside in
      guard gen == undoGen else { return }
      if inside { undoHide?.cancel() } else { scheduleUndoHide(p, after: 2, gen: gen) }
    }
    p.contentView = host
    p.setContentSize(host.fittingSize)
    p.setFrameOrigin(hudOrigin(size: p.frame.size, caret: caret, avoid: avoid()))
    opaque(p)
    p.orderFrontRegardless()  // never makeKey: the target app keeps focus
    scheduleUndoHide(p, after: seconds, gen: gen)
  }

  /// A panel with buttons (also AgentHUD's): takes clicks, never becomes key.
  static func hudPanel() -> HUDPanel {
    let p = HUDPanel(
      contentRect: NSRect(x: 0, y: 0, width: 300, height: 48),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    p.level = .statusBar
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    p.ignoresMouseEvents = false
    p.hidesOnDeactivate = false
    p.backgroundColor = .clear
    p.isOpaque = false
    p.hasShadow = true
    p.isReleasedWhenClosed = false
    return p
  }

  private static func scheduleUndoHide(_ p: NSPanel, after seconds: Double, gen: Int) {
    undoHide?.cancel()
    let work = DispatchWorkItem {
      MainActor.assumeIsolated {
        guard gen == undoGen else { return }
        fadeOut(p) { gen == undoGen }
      }
    }
    undoHide = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }

  /// Fades `p` out and takes it down, unless something newer is on it by then (`mine` false).
  /// By a timer, not the animation's end: with the display off macOS never ends an animation.
  static func fadeOut(_ p: NSPanel, mine: @escaping @MainActor () -> Bool) {
    NSAnimationContext.runAnimationGroup {
      $0.duration = 0.3
      p.animator().alphaValue = 0
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      MainActor.assumeIsolated { if mine() { p.orderOut(nil) } }
    }
  }

  /// Fully visible again; the animator's own write also ends a fade still running on `p`.
  static func opaque(_ p: NSPanel) {
    NSAnimationContext.runAnimationGroup {
      $0.duration = 0
      p.animator().alphaValue = 1
    }
    p.alphaValue = 1
  }

  /// Just below the caret (above it when there's no room); else bottom-centre of the mouse screen.
  /// With `avoid` (the open panel): just below it, or above it when there's no room.
  static func hudOrigin(size: NSSize, caret: CGRect?, avoid: NSRect? = nil) -> NSPoint {
    if let r = avoid,
      let vf = (NSScreen.screens.first { $0.frame.intersects(r) } ?? NSScreen.main)?
        .visibleFrame.insetBy(dx: 8, dy: 8)
    {
      var o = NSPoint(x: r.midX - size.width / 2, y: r.minY - size.height - 8)
      if o.y < vf.minY { o.y = r.maxY + 8 }
      o.x = min(max(o.x, vf.minX), vf.maxX - size.width)
      o.y = min(max(o.y, vf.minY), vf.maxY - size.height)
      return o
    }
    // AX rects are top-left based; Cocoa is bottom-left.
    let anchor = caret.map {
      NSPoint(x: $0.minX, y: (NSScreen.screens.first?.frame.height ?? 0) - $0.maxY)
    }
    let screen =
      NSScreen.screens.first { $0.frame.contains(anchor ?? NSEvent.mouseLocation) } ?? NSScreen.main
    guard let vf = screen?.visibleFrame.insetBy(dx: 8, dy: 8) else { return .zero }
    guard let anchor else { return NSPoint(x: vf.midX - size.width / 2, y: vf.minY + 72) }
    var o = NSPoint(x: anchor.x, y: anchor.y - size.height - 8)
    if o.y < vf.minY { o.y = anchor.y + 28 }
    o.x = min(max(o.x, vf.minX), vf.maxX - size.width)
    o.y = min(max(o.y, vf.minY), vf.maxY - size.height)
    return o
  }

  private static func present(_ view: ToastView, width: CGFloat, seconds: Double) {
    let size = NSSize(width: width, height: 170)
    let p =
      panel
      ?? {
        let p = NSPanel(
          contentRect: NSRect(origin: .zero, size: size),
          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.ignoresMouseEvents = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        panel = p
        return p
      }()
    p.sharingType = Prefs.sharingType
    p.contentView = NSHostingView(rootView: view.frame(width: size.width))
    p.setContentSize(p.contentView?.fittingSize ?? size)
    // Bottom-right of the screen with the mouse, where macOS shows its own screenshot thumbnail.
    let screen =
      NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    if let vf = screen?.visibleFrame {
      p.setFrameOrigin(NSPoint(x: vf.maxX - p.frame.width - 16, y: vf.minY + 16))
    }
    opaque(p)
    p.orderFrontRegardless()
    hide?.cancel()
    gen += 1
    let g = gen
    let work = DispatchWorkItem {
      MainActor.assumeIsolated { fadeOut(p) { g == gen } }
    }
    hide = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
  }
}

struct ToastView: View {
  var image: NSImage?
  var text: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let image {
        Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 110)
          .overlay(Rectangle().strokeBorder(Theme.hairline))
        Label("Saved to Kopumi", systemImage: "checkmark").font(.system(size: 12, weight: .medium))
      }
      if let text { Text(text).font(.system(size: 12, weight: .medium)) }
    }
    .padding(12)
    .foregroundStyle(Theme.ink)
    .background(Theme.surface, in: .rect(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
  }
}

/// Never key or main: a click on Undo leaves the app you type in focused.
final class HUDPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

/// Takes the first click (a non-key panel) and reports hover for pausing the HUD.
final class HUDHost<Content: View>: NSHostingView<Content> {
  var onHover: (Bool) -> Void = { _ in }
  private var area: NSTrackingArea?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area { removeTrackingArea(area) }
    let a = NSTrackingArea(
      rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(a)
    area = a
  }
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    onHover(true)
  }
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    onHover(false)
  }
}

struct UndoHUDView: View {
  let text: String
  let subtitle: String?
  var busy = false  // T48: a spinner
  var extra: HUDExtra?
  let undo: (() -> Void)?  // nil: no Undo button (T30's queue HUD)
  @State private var extraDone = false

  var body: some View {
    HStack(spacing: 14) {
      if busy { ProgressView().controlSize(.small) }
      VStack(alignment: .leading, spacing: 2) {
        Text(text).font(.system(size: 12, weight: .medium)).lineLimit(1).layoutPriority(1)
        if let subtitle { Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.muted) }
      }
      Spacer(minLength: 0)
      if let extra, !extraDone {
        Button(extra.title) {
          extra.run()
          extraDone = true
        }
        .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
      }
      if let undo {
        Button(action: undo) {
          HStack(spacing: 5) {
            Text("Undo").font(.system(size: 12, weight: .semibold))
            Text("⌘⌥Z").font(.system(size: 11)).foregroundStyle(Theme.muted)
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Undo")
      }
    }
    .padding(.horizontal, 12).padding(.vertical, 9)
    .frame(minWidth: 220, maxWidth: 460)  // T27: room for a second button
    .foregroundStyle(Theme.ink)
    .background(Theme.surface, in: .rect(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
    .fixedSize()
  }
}
