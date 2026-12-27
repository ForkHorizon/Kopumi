// `Kopumi --diagnostics`.
import Foundation
import KopumiCore

/// Milliseconds since the process started (kernel start time), for the launch log line.
func msSinceProcessStart() -> Int {
  guard let t = processInfo(getpid())?.kp_proc.p_starttime else { return -1 }
  return Int(Date().timeIntervalSince1970 * 1000) - (t.tv_sec * 1000 + Int(t.tv_usec) / 1000)
}

/// `Kopumi --diagnostics`: the saved parts of the report, from the database opened read-only.
@MainActor func printDiagnostics() throws {
  let path = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appending(path: "Kopumi/kopumi.sqlite").path
  let device = UserDefaults(suiteName: Paster.bundleId)?.string(forKey: "deviceId") ?? ""
  let store = try Store(path: path, deviceId: device, readOnly: true)
  var d = SyncDiagnostics(status: SyncStatus(), live: false)
  store.fillDiagnostics(&d, account: nil)
  print(diagnosticsReport(d), terminator: "")
}
