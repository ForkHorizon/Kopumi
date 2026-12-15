// "Saved to Kopumi" preview: a small thumbnail in the corner when an image is saved, so a screenshot
// taken to the clipboard (which macOS shows nothing for) still gives feedback. Clicks pass through.
import AppKit
import SwiftUI

@MainActor
enum Toast {
  private static var panel: NSPanel?
  private static var hide: DispatchWorkItem?

  static func show(_ image: NSImage) { present(ToastView(image: image), width: 220, seconds: 1.5) }

  /// A stored picture: downsampled off the main thread (no full decode here), then shown (T13).
  static func show(picture data: Data) {
    Task.detached(priority: .utility) {
      guard let thumb = ImagePipeline.thumbnail(data, maxPixel: 440) else { return }  // 220 pt @2x
      await MainActor.run { show(NSImage(cgImage: thumb, size: .zero)) }
    }
  }

  /// A one-line text HUD (non-activating, clicks pass through). T06/T18 extend it.
  static func show(text: String) { present(ToastView(text: text), width: 320, seconds: 2.5) }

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
    p.alphaValue = 1
    p.orderFrontRegardless()
    hide?.cancel()
    let work = DispatchWorkItem {
      NSAnimationContext.runAnimationGroup {
        $0.duration = 0.3
        p.animator().alphaValue = 0
      } completionHandler: {
        MainActor.assumeIsolated { p.orderOut(nil) }
      }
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
