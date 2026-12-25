// Pasteboard privacy (macOS 15.4+): whether Kopumi may read copies, a watchdog for reads that fail
// without notice, and content-free "ghost" rows for copies it didn't read.
import AppKit
import KopumiCore

enum AccessState: Equatable {
  case ok, asks, denied, deniedSuspected

  /// `.default` = no alert seen yet: treated as ok, the watchdog catches it if reads fail.
  static func map(_ b: NSPasteboard.AccessBehavior) -> AccessState {
    switch b {
    case .alwaysAllow, .default: .ok
    case .ask: .asks
    case .alwaysDeny: .denied
    @unknown default: .asks
    }
  }

  var label: String {
    switch self {
    case .ok: "Allowed"
    case .asks: "Asks"
    case .denied: "Denied"
    case .deniedSuspected: "Suspected blocked"
    }
  }
}

/// Why a pasteboard change stored nothing on purpose.
enum SkipReason: Equatable {
  case concealed, ignoredApp, paused, ownWrite, whitespace, tooBig, dropped, unsupported
}

enum CaptureOutcome: Equatable {
  case stored
  case skipped(SkipReason)
  /// The pasteboard had text, a file or a picture, and every read came back empty.
  case failed
}

/// Trips after 3 failed reads in a row; any stored or skipped copy starts the count over.
struct CaptureWatchdog {
  private(set) var fails = 0

  mutating func record(_ o: CaptureOutcome) -> Bool {
    fails = o == .failed ? fails + 1 : 0
    return fails >= 3
  }
}

/// A copy Kopumi didn't read: only its kind and app, never its contents. Memory only.
struct GhostClip: Equatable {
  var label: String
  var at: Date

  /// Newest last; at most 50, none older than 24 h.
  static func pruned(_ g: [GhostClip], now: Date) -> [GhostClip] {
    Array(g.filter { now.timeIntervalSince($0.at) < 86_400 }.suffix(50))
  }
}
