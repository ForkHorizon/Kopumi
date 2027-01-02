// "Open at login": macOS (launchd) runs Kopumi, so it starts at login and again after a crash.
import AppKit
import ServiceManagement

/// The launch agent inside the app bundle (written by run.sh). launchd only restarts a process that
/// it started itself and that ended with a crash signal: quitting and Force Quit stay quit.
///
/// So with the switch on, a copy opened any other way (Finder, an update) starts the agent's copy and
/// leaves. Registering also starts that copy, and unregistering may end it: a change is therefore made
/// by a fresh copy, `Kopumi --autostart on|off`, after the running one has quit.
enum Autostart {
  static let label = "com.daliys.kopumi.autostart"
  static let flag = "--autostart"
  static let reopenKey = "reopenSettings"  // the switch in Settings was used: show them again

  private static var agent: SMAppService { .agent(plistName: label + ".plist") }
  /// Set before the UI starts, then only read.
  nonisolated(unsafe) private(set) static var failure: String?
  nonisolated(unsafe) private static var lockFile: Int32 = -1

  static var isOn: Bool { agent.status == .enabled }

  /// Why the switch is still off after turning it on.
  static var problem: String? {
    agent.status == .requiresApproval
      ? "Approve Kopumi in System Settings → General → Login Items." : failure
  }

  /// Quits, and a new copy makes the change.
  @MainActor static func turn(_ on: Bool, reopenSettings: Bool) {
    guard Bundle.main.bundleURL.pathExtension == "app" else {
      failure = "Only the built app can open at login."
      return
    }
    UserDefaults.standard.set(reopenSettings, forKey: reopenKey)
    relaunch([flag, on ? "on" : "off"])
  }

  /// `open` can't start a bare `swift run` binary as an app: only for a bundle.
  @MainActor static func relaunch(_ arguments: [String] = []) {
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-n", Bundle.main.bundleURL.path, "--args"] + arguments
    guard (try? open.run()) != nil else { return }
    open.waitUntilExit()  // it only hands the launch over
    if open.terminationStatus == 0 { NSApp.terminate(nil) }
  }

  /// `--autostart on|off`; nil without it, or in a terminal.
  static func change(_ arguments: [String], parent: pid_t = getppid()) -> Bool? {
    guard parent == 1, let i = arguments.firstIndex(of: flag) else { return nil }
    return ["on": true, "off": false][arguments.dropFirst(i + 1).first ?? ""]
  }

  /// Before the database is opened. True: another copy is or will be running, so this one must exit.
  /// `wait`: called before leaving, with true when this copy alone may open the history.
  @MainActor static func handOver(lock path: String, wait: (Bool) -> Void) -> Bool {
    guard getppid() == 1 else { return false }  // from a terminal (run.sh): stay there
    let managed = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
    let change = change(CommandLine.arguments)
    let old = SMAppService.mainApp.status == .enabled  // turned on before there was an agent
    guard managed || change != nil || old || isOn else {
      _ = lock(path, seconds: 0)
      return false
    }
    let alone = lock(path, seconds: 5)  // the copy that opened this one is still quitting
    if managed { return !alone }
    do {
      if change == false { try agent.unregister() }
      if change ?? old, !isOn { try agent.register() }
    } catch {
      print("open at login:", error)
      // unasked, at a normal start: the old login item stays, and still works
      if change != nil { failure = error.localizedDescription }
    }
    if change == false, old { try? SMAppService.mainApp.unregister() }
    if change == true, agent.status == .requiresApproval {
      SMAppService.openSystemSettingsLoginItems()
    }
    guard change != false, isOn else { return false }
    if old { try? SMAppService.mainApp.unregister() }
    return leave(change: change, alone: alone, wait: wait, start: startAgent)
  }

  /// The copy that makes the switch's change was opened by Kopumi itself: nothing to wait for. Any
  /// other may have been opened by Shortcuts, for an action that only this process gets.
  static func leave(change: Bool?, alone: Bool, wait: (Bool) -> Void, start: () -> Bool) -> Bool {
    if change == nil { wait(alone) }
    return start()
  }

  /// launchd's copy waits for the lock, so until this one has exited.
  private static func startAgent() -> Bool {
    let start = Process()
    start.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    start.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
    guard (try? start.run()) != nil else { return false }
    start.waitUntilExit()
    return start.terminationStatus == 0
  }

  /// Held until this process ends, however it ends. False: another copy still has it. Without a lock
  /// file (a full disk), true: better two copies than none.
  static func lock(_ path: String, seconds: Double) -> Bool {
    if lockFile < 0 { lockFile = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600) }
    guard lockFile >= 0 else { return true }
    let end = Date.now + seconds
    while flock(lockFile, LOCK_EX | LOCK_NB) != 0 {
      guard Date.now < end else { return false }
      usleep(50_000)
    }
    return true
  }
}

/// The arguments, the lock, and that run.sh writes the agent this code asks for.
func checkAutostart() throws {
  let args = ["Kopumi", Autostart.flag]
  expect(Autostart.change(args + ["on"], parent: 1) == true, "on")
  expect(Autostart.change(args + ["off"], parent: 1) == false, "off")
  expect(Autostart.change(args, parent: 1) == nil, "no value")
  expect(Autostart.change(args + ["on"], parent: 99) == nil, "not from a terminal")

  let path = checkTemp + "running.lock"
  let other = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
  expect(flock(other, LOCK_EX | LOCK_NB) == 0, "the other copy runs")
  expect(!Autostart.lock(path, seconds: 0.1), "it still runs")
  close(other)
  expect(Autostart.lock(path, seconds: 0), "it quit")

  let script = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../run.sh")
  let text = try String(contentsOf: script, encoding: .utf8)
  expect(text.contains("AGENT=\(Autostart.label)\n"), "run.sh writes another agent")
}
