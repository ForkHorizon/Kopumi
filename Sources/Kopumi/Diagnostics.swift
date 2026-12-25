// `Kopumi --diagnostics`.
import Foundation
import KopumiCore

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
