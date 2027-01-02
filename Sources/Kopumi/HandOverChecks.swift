// A8 self-checks: a copy that Shortcuts started finishes its action before launchd's copy takes over.
import Foundation
import KopumiCore

@MainActor
func checkHandOver() async throws {
  checkHandOverWait()
  checkLeaving()
  try await withTempStores { store, _ in
    let saved = try await handOverCopy(store.path)
    expect(saved == "saved\nleft\n", "the action first, then it leaves: \(saved)")
    let clips = try store.recent(limit: 9)
    expect(
      clips.map(\.text) == ["from a shortcut"] && clips[0].sourceApp == "shortcuts",
      "in the history: \(clips)")
    // another copy has the history: not touched, and the user is told
    let busy = try await handOverCopy(nil)
    expect(busy == "notRunning\nleft\n", "while another copy runs: \(busy)")
    expect(try store.recent(limit: 9).count == 1, "nothing more saved")
  }
  print("hand over: a shortcut's action is finished first")
}

private func checkHandOverWait() {
  var w = HandOverWait(now: 100)
  expect(!w.isOver(active: false, now: 102.9), "an action may still come")
  expect(w.isOver(active: false, now: 103), "none came")
  expect(w.isOver(active: true, now: 100), "opened by the user: at once")
  w.began()
  expect(!w.isOver(active: false, now: 999) && !w.isOver(active: true, now: 999), "still running")
  w.began()
  w.ended(now: 200)
  expect(!w.isOver(active: false, now: 999), "the second one still runs")
  w.ended(now: 300)
  expect(!w.isOver(active: true, now: 301.9), "its answer has to get out")
  expect(w.isOver(active: false, now: 302), "done")
}

private func checkLeaving() {
  func steps(_ change: Bool?, alone: Bool) -> [String] {
    var out: [String] = []
    let left = Autostart.leave(
      change: change, alone: alone, wait: { out.append("wait \($0)") },
      start: {
        out.append("start")
        return true
      })
    return out + ["\(left)"]
  }
  expect(steps(nil, alone: true) == ["wait true", "start", "true"], "waits, then starts the agent")
  expect(
    steps(nil, alone: false) == ["wait false", "start", "true"], "another copy has the history")
  expect(steps(true, alone: true) == ["start", "true"], "the switch's own copy doesn't wait")
}

/// This program as such a copy, in its own process: `waitForShortcuts` runs the app's event loop.
private func handOverCopy(_ db: String?) async throws -> String {
  let p = Process()
  let out = Pipe()
  p.executableURL = Bundle.main.executableURL
  p.arguments = ["--check-hand-over"] + (db.map { [$0] } ?? [])
  p.standardOutput = out
  try p.run()
  return await Task.detached {
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
  }.value
}

/// The child's side: a Save Text action, as macOS would bring it, in a copy that is about to leave.
/// It leaves because the action is done, never because 10 minutes are over: no tight time limit.
@MainActor
func runHandOverCopy() -> Never {
  let db = CommandLine.arguments.drop { $0 != "--check-hand-over" }.dropFirst().first
  Task.detached {
    let action = SaveTextIntent()
    action.text = "from a shortcut"
    do {
      _ = try await action.perform()
      print("saved")
    } catch { print(error) }
  }
  let start = ProcessInfo.processInfo.systemUptime
  waitForShortcuts(db: db, deviceId: "check", first: 600)
  print(ProcessInfo.processInfo.systemUptime - start < 600 ? "left" : "the action wasn't counted")
  exit(0)
}
