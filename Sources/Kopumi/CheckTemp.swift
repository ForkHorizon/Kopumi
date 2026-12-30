// The one temporary folder of a check run (`--check`, `--check-sync`, `--snapshot`, `--bench`, …).
import Foundation

/// `kopumi-run-<pid>/` in the temporary folder: every file a check makes goes in here. Removed when
/// the process exits. A crash or a kill leaves it, and the next run removes it.
///
/// One folder, not a cleanup per file: Apple's SQLite keeps `-wal` and `-shm` even after a clean close
/// (SQLITE_FCNTL_PERSIST_WAL is on), and `defer` doesn't run on `exit()`, a failed precondition or a kill.
let checkTemp: String = {
  let base = NSTemporaryDirectory()
  removeDeadRuns(in: base)
  let dir = base + "kopumi-run-\(getpid())/"
  try? FileManager.default.removeItem(atPath: dir)  // a dead run that had this pid
  do {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
  } catch { fatalError("no temporary folder: \(error)") }
  atexit {
    for _ in 0..<100 {  // a thread still busy in there may add a file meanwhile
      try? FileManager.default.removeItem(atPath: checkTemp)
      if !FileManager.default.fileExists(atPath: checkTemp) { return }
      usleep(20_000)
    }
    print("check failed: left behind", checkTemp)
    fflush(nil)
    _exit(1)
  }
  return dir
}()

/// Removes the folders of runs whose process is gone. One that is still running is never touched: at
/// worst a reused pid keeps a dead run's folder a while longer.
func removeDeadRuns(in base: String) {
  let fm = FileManager.default
  for name in (try? fm.contentsOfDirectory(atPath: base)) ?? [] where name.hasPrefix("kopumi-run-")
  {
    guard let pid = pid_t(name.dropFirst("kopumi-run-".count)), pid > 0 else { continue }
    if kill(pid, 0) == -1, errno == ESRCH { try? fm.removeItem(atPath: base + name) }
  }
}

/// A dead run's folder goes, a live one's stays, and no check uses the temporary folder directly.
func checkTempFolder() throws {
  let fm = FileManager.default
  let base = checkTemp + "dead-runs/"
  let gone = Process()
  gone.executableURL = URL(filePath: "/usr/bin/true")
  try gone.run()
  gone.waitUntilExit()
  let names = [
    "kopumi-run-\(gone.processIdentifier)", "kopumi-run-\(getppid())", "kopumi-run-x", "x",
  ]
  for n in names { try fm.createDirectory(atPath: base + n, withIntermediateDirectories: true) }
  removeDeadRuns(in: base)
  let left = Set(try fm.contentsOfDirectory(atPath: base))
  expect(left == Set(names.dropFirst()), "only the dead run's folder goes: \(left)")

  let sources = URL(filePath: #filePath).deletingLastPathComponent()
  for file in (try? fm.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)) ?? []
  where file.pathExtension == "swift" {
    // CloudAI's is the app's own, one folder that is used again
    if ["CheckTemp.swift", "Cloud.swift"].contains(file.lastPathComponent) { continue }
    let text = try String(contentsOf: file, encoding: .utf8)
    for direct in ["NSTemporaryDirectory", "temporaryDirectory"] {
      expect(!text.contains(direct), "\(file.lastPathComponent): use checkTemp, not \(direct)")
    }
  }
}
