// Latency budgets (T16): signpost intervals on the hot paths, and the numbers for the debug overlay.
import Foundation
import KopumiCore
import os

/// Intervals, viewable in Instruments (Logging / os_signpost): `show` (main-thread work at show
/// time), `vDownToFirstFrame`, `keystrokeToResults`, `arrowToPreview`, `enterToPost`.
/// Budgets (checked by `Kopumi --bench`): show ≤ 16 ms, results ≤ 16 ms at 5k clips,
/// preview ≤ 16 ms, ⏎ → post ≤ 30 ms of main-thread work.
enum Latency {
  static let signposter = OSSignposter(subsystem: "com.daliys.kopumi", category: "latency")

  /// The last measured ms per interval, for the debug overlay. Written in debug builds only.
  @MainActor static var last: [String: Double] = [:]

  static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
  static func ms(since t0: UInt64, to t1: UInt64 = now()) -> Double {
    t1 > t0 ? Double(t1 - t0) / 1e6 : 0
  }

  /// Runs `body` inside a signpost interval named `name` (main thread).
  @MainActor static func measure<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
    let span = signposter.beginInterval(name)
    #if DEBUG
      let t0 = now()
    #endif
    defer {
      signposter.endInterval(name, span)
      #if DEBUG
        last["\(name)"] = ms(since: t0)
      #endif
    }
    return try body()
  }

  @MainActor static func record(_ name: String, _ ms: Double) {
    #if DEBUG
      last[name] = ms
    #endif
  }

  /// One line for the debug overlay: "arrowToPreview 0.4 · show 3.1 · …".
  @MainActor static var summary: String {
    last.sorted { $0.key < $1.key }.map { "\($0.key) \(String(format: "%.1f", $0.value))" }
      .joined(separator: " · ")
  }
}
