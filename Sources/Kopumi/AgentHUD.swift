// T45: what an agent's call shows: the menu-bar dot, the consent question, an offered clip.
import AppKit
import KopumiCore
import SwiftUI

/// The menu-bar icon has a dot for 3 s after an agent got something.
@MainActor
enum AgentDot {
  private(set) static var until = Date.distantPast
  static let icon: NSImage = {
    let clip = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
    let size = clip?.size ?? NSSize(width: 16, height: 16)
    let image = NSImage(size: NSSize(width: size.width + 5, height: size.height), flipped: false) {
      clip?.draw(in: NSRect(origin: .zero, size: size))
      NSBezierPath(ovalIn: NSRect(x: $0.maxX - 5, y: $0.maxY - 5, width: 5, height: 5)).fill()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Kopumi: an agent or shortcut just used your clipboard history"
    return image
  }()

  static func show() {
    until = Date().addingTimeInterval(3)
    refreshStatusIcon()
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.1) {
      MainActor.assumeIsolated { refreshStatusIcon() }
    }
  }
}

/// The consent question and an offered clip: top centre, never takes focus.
@MainActor
enum AgentHUD {
  private static var panel: HUDPanel?
  private static var hide: DispatchWorkItem?
  /// Runs once when the HUD goes away without a click.
  private static var expired: (() -> Void)?

  static func ask(
    _ c: AgentClient, _ done: @escaping (AgentConsent.Answer?, Bool) -> Void
  ) -> Bool {
    present(question(c, done), seconds: 30) { done(nil, false) }
  }

  static func question(
    _ c: AgentClient, _ done: @escaping (AgentConsent.Answer?, Bool) -> Void
  ) -> AgentHUDView {
    AgentHUDView(
      title: "“\(c.name)” wants to read your clipboard history",
      detail: "Started by \(URL(fileURLWithPath: c.peer.agent).lastPathComponent). Its AI model, "
        + "usually in the cloud, will see the clips it asks for. Kopumi removes the secrets it "
        + "recognises.",
      buttons: [
        ("Allow for session", { dismiss { done(nil, true) } }),
        ("Always", { dismiss { done(.always, false) } }),
        ("Deny", { dismiss { done(.deny, false) } }),
      ])
  }

  /// The one way an agent's text gets on the pasteboard: the user's click.
  static func offer(_ clip: Clip, from client: String) -> Bool {
    present(
      AgentHUDView(
        title: "“\(client)” offers a clip",
        detail: preview(clip.text ?? ""),
        buttons: [
          (
            "Copy",
            {
              dismiss {
                Paster.paste(clip, blobs: [], forcePlain: true, post: false)
                Toast.show(text: "Copied: ⌘V pastes it")
              }
            }
          ),
          ("Dismiss", { dismiss {} }),
        ]), seconds: 15
    ) {}
  }

  /// Says when it isn't all of the text: a click copies the whole.
  static func preview(_ text: String) -> String {
    // empty ones too: a last line break runs a command
    let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
    guard text.count > 150 || lines > 1 else { return text }
    return "\(SourceContext.oneLine(text).prefix(150))… (\(text.count) characters, \(lines) lines)"
  }

  private static func present(
    _ view: AgentHUDView, seconds: Double, _ onExpire: @escaping () -> Void
  ) -> Bool {
    guard expired == nil else { return false }
    let p = panel ?? Toast.hudPanel()
    panel = p
    p.sharingType = Prefs.sharingType
    let host = HUDHost(rootView: view)
    p.contentView = host
    p.setContentSize(host.fittingSize)
    let screen =
      NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    if let vf = screen?.visibleFrame {
      p.setFrameOrigin(NSPoint(x: vf.midX - p.frame.width / 2, y: vf.maxY - p.frame.height - 12))
    }
    p.orderFrontRegardless()  // never makeKey: the app you type in keeps focus
    expired = onExpire
    let work = DispatchWorkItem { MainActor.assumeIsolated { dismiss(onExpire) } }
    hide = work
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    return true
  }

  private static func dismiss(_ then: () -> Void) {
    guard expired != nil else { return }  // a second click on a closing HUD
    expired = nil
    hide?.cancel()
    panel?.orderOut(nil)
    then()
  }
}

struct AgentHUDView: View {
  let title: String
  let detail: String
  let buttons: [(title: String, run: () -> Void)]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title).font(.system(size: 13, weight: .semibold))
      Text(detail).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(4)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 16) {
        ForEach(buttons, id: \.title) { b in
          Button(b.title, action: b.run).buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Theme.hairline, in: .rect(cornerRadius: 5))
        }
      }
    }
    .padding(14)
    .frame(width: 380, alignment: .leading)
    .foregroundStyle(Theme.ink)
    .background(Theme.surface, in: .rect(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
  }
}
