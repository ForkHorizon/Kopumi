// F4: a history that a newer Kopumi changed: this one offers the copy made before that update.
import AppKit
import KopumiCore

/// Opens the history (repaired if it is damaged). One of a newer version is never changed: the user
/// goes back to the copy, or quits.
@MainActor func openHistory(_ path: String, deviceId: String) throws -> (
  store: Store, repaired: Bool
) {
  let opened: (store: Store, repaired: Bool)
  do {
    opened = try Store.openRepairing(path: path, deviceId: deviceId)
  } catch let error as DBError where error.refused == .newer {
    offerCopy(path, error)
    try Store.restoreUpgradeCopy(path: path)
    opened = try Store.openRepairing(path: path, deviceId: deviceId)
  }
  opened.store.dropUpgradeCopies(olderThan: Prefs.maxAgeDays)
  if Store.upgradedUncopied.withLock({ $0 }) {
    DispatchQueue.main.async {
      Toast.show(text: "History updated without a copy: a part of it is damaged", seconds: 6)
    }
  }
  return opened
}

/// Returns once the user chose the copy, and said so twice; quits otherwise.
@MainActor private func offerCopy(_ path: String, _ error: DBError) {
  print("cannot open the history:", error)
  NSApplication.shared.setActivationPolicy(.accessory)
  NSApplication.shared.activate()
  let date = Store.upgradeCopyDate(path: path)
  while newerHistoryAlert(error.localizedDescription, copy: date).runModal()
    == .alertFirstButtonReturn, let date
  {
    if restoreCopyAlert(date).runModal() == .alertFirstButtonReturn { return }
  }
  exit(1)
}

@MainActor func newerHistoryAlert(_ message: String, copy: Date?) -> NSAlert {
  let a = NSAlert()
  a.alertStyle = .critical
  a.messageText = "Kopumi can't open your history"
  a.informativeText = message
  if let copy { a.addButton(withTitle: "Restore the Copy from \(copyDate(copy))") }
  a.addButton(withTitle: "Quit")
  return a
}

@MainActor func restoreCopyAlert(_ date: Date) -> NSAlert {
  let a = NSAlert()
  a.messageText = "Restore the copy from \(copyDate(date))?"
  a.informativeText =
    "Clips copied since \(copyDate(date)) that didn't sync are lost on this Mac. "
    + "Secrets are not restored."
  a.addButton(withTitle: "Restore").hasDestructiveAction = true
  a.addButton(withTitle: "Cancel")
  return a
}

private func copyDate(_ date: Date) -> String {
  date.formatted(date: .abbreviated, time: .shortened)
}
