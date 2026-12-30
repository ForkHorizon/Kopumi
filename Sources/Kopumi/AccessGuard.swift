// Whether macOS lets Kopumi read copies, re-checked over time; the shared health model.
import AppKit
import KopumiCore
import os

/// Shared status for the icon, menu row and Settings. Secure Input (T05) and sync (T12) join here.
struct Health: Equatable {
  var access: AccessState
  var hook = KeyboardHookState.active

  static let pausedNote = "History paused by macOS: hold ⌘V and ⌘1–9 still paste saved clips"
  var menuNote: String? { access == .ok ? nil : Self.pausedNote }

  /// `doc.on.clipboard` with a slash through it (SF Symbols has no slashed clipboard). Template.
  @MainActor static let blockedIcon: NSImage = {
    let base = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)!
    let image = NSImage(size: base.size, flipped: false) { r in
      base.draw(in: r)
      let slash = NSBezierPath()
      slash.move(to: NSPoint(x: r.minX + 1, y: r.minY + 1))
      slash.line(to: NSPoint(x: r.maxX - 1, y: r.maxY - 1))
      slash.lineCapStyle = .round
      NSColor.black.set()
      slash.lineWidth = 3.5  // a gap either side of the slash, so it reads at menu-bar size
      NSGraphicsContext.current?.compositingOperation = .destinationOut
      slash.stroke()
      NSGraphicsContext.current?.compositingOperation = .sourceOver
      slash.lineWidth = 1.4
      slash.stroke()
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Kopumi: history paused by macOS"
    return image
  }()
}

@MainActor
final class AccessGuard: ObservableObject {
  static var shared: AccessGuard?
  @Published private(set) var state: AccessState
  @Published private(set) var ghosts: [GhostClip] = []
  var onChange: (_ old: AccessState, _ new: AccessState) -> Void = { _, _ in }
  /// Moved into `.asks`: the explainer shows at the next activation, then this clears.
  var sheetPending = false
  /// The last ghost being built (checks wait on it).
  private(set) var ghostTask: Task<Void, Never>?
  private let read: () -> NSPasteboard.AccessBehavior
  private var watchdog = CaptureWatchdog()
  private static let log = Logger(subsystem: "com.daliys.kopumi", category: "access")

  init(read: @escaping () -> NSPasteboard.AccessBehavior = { NSPasteboard.general.accessBehavior })
  {
    self.read = read
    state = AccessState.map(read())
    sheetPending = state == .asks
  }

  var health: Health { Health(access: state, hook: HookMonitor.shared?.state ?? .active) }

  /// Re-reads at activation, on wake and every 5 minutes.
  func start() {
    let check: @Sendable (Notification) -> Void = { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: check)
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: check)
    let t = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    t.tolerance = 60
    RunLoop.main.add(t, forMode: .common)  // the run loop keeps it for the app's lifetime
  }

  /// `manual` (Check Again) also clears a suspected block; otherwise only `.alwaysAllow` does,
  /// since `.default` is what macOS reports while the reads keep failing.
  func refresh(manual: Bool = false) {
    let b = read()
    let mapped = AccessState.map(b)
    if state == .deniedSuspected, mapped == .ok, !manual, b != .alwaysAllow { return }
    set(mapped)
  }

  /// One capture's result; three real failures in a row → `.deniedSuspected`.
  func record(_ o: CaptureOutcome) {
    if watchdog.record(o), state == .ok { set(.deniedSuspected) }
  }

  private func set(_ new: AccessState) {
    let old = state
    guard new != old else { return }
    state = new
    watchdog = CaptureWatchdog()
    if new == .asks { sheetPending = true }
    if new == .ok { ghosts = [] }
    Self.log.notice(
      "pasteboard access \(old.label, privacy: .public) → \(new.label, privacy: .public)")
    onChange(old, new)
  }

  /// A copy made while reads are off: what kind it is (detect APIs, no alert) and where from.
  func ghost(_ pb: NSPasteboard, app: String?) {
    let at = Date()
    let previous = ghostTask
    nonisolated(unsafe) let pb = pb  // ponytail: NSPasteboard isn't Sendable but is thread-safe
    ghostTask = Task {
      await previous?.value  // keep them in order
      let found =
        (try? await pb.detectedPatterns(for: [
          \.probableWebURL, \.links, \.emailAddresses, \.phoneNumbers, \.number,
        ])) ?? []
      let kind =
        found.contains(\.probableWebURL) || found.contains(\.links)
        ? "a link"
        : found.contains(\.emailAddresses)
          ? "an email address"
          : found.contains(\.phoneNumbers)
            ? "a phone number" : found.contains(\.number) ? "a number" : "something"
      // LaunchServices is slow the first time: not on the main thread
      let name = await Task.detached { app.flatMap(AppNames.name) }.value
      let label = "Copied \(kind)" + (name.map { " in \($0)" } ?? "")
      guard state != .ok else { return }  // access came back meanwhile
      ghosts = GhostClip.pruned(ghosts + [GhostClip(label: label, at: at)], now: Date())
    }
  }

  /// Snapshot only: shows a state without asking macOS.
  func force(_ s: AccessState, ghosts g: [GhostClip] = []) {
    state = s
    ghosts = g
  }
}
