// A8: with "Open at login" on, a copy of Kopumi that launchd didn't start leaves for launchd's copy
// (Autostart.swift). If Shortcuts started it, macOS brings the action to this process and no other:
// it is run here first. This copy has no icon, window, capture or key tap.
import AppKit
import KopumiCore

/// Whether the copy may leave. Times are seconds of uptime. Pure.
struct HandOverWait {
  /// For a first action: nothing says at launch whether one is coming.
  static let first = 3.0
  /// After one: its answer has to get out, and the shortcut may have another.
  static let more = 2.0

  private var running = 0
  private var served = false
  private var until: Double

  init(now: Double, first: Double = first) { until = now + first }

  mutating func began() { (running, served) = (running + 1, true) }
  mutating func ended(now: Double) { (running, until) = (running - 1, now + Self.more) }

  /// `active`: the user opened Kopumi (Finder, Spotlight), so no action is coming. Shortcuts opens it
  /// in the background.
  func isOver(active: Bool, now: Double) -> Bool {
    running == 0 && (now >= until || (active && !served))
  }
}

/// Runs the app's event loop, which brings the actions, until they are done. `db`: the history; nil
/// when another copy has it (`running.lock`): then the actions say to try again. Opening it twice at
/// once isn't safe: after an update both would migrate it.
@MainActor
func waitForShortcuts(db: String?, deviceId: String, first: Double = HandOverWait.first) {
  if let db {
    ShortcutsAccess.open = {
      let capturer = Capturer(store: try Store(path: db, deviceId: deviceId), tell: { _ in })
      // No dot and no sync here: launchd's copy sends what is unsent once it runs.
      return ShortcutsAccess(capturer: capturer, onRead: {}, onSaved: {})
    }
  }
  ShortcutsAccess.wait = HandOverWait(now: ProcessInfo.processInfo.systemUptime, first: first)
  let app = NSApplication.shared
  let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
    MainActor.assumeIsolated {
      let now = ProcessInfo.processInfo.systemUptime
      guard ShortcutsAccess.wait.isOver(active: app.isActive, now: now) else { return }
      app.stop(nil)
      // `stop` takes effect after the next event
      if let event = NSEvent.otherEvent(
        with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
      {
        app.postEvent(event, atStart: true)
      }
    }
  }
  app.run()
  timer.invalidate()
  ShortcutsAccess.close()
}
