// T37 (S29): Settings → Android. Grants Kopumi on the phone what only adb can (READ_LOGS), with the
// user's own adb over Wireless debugging, so nobody has to type commands.
import AppKit
import KopumiCore
import SwiftUI

enum AdbGrant {
  static let package = "com.daliys.kopumi"
  /// Where adb usually is, in this order; then whatever the login shell finds.
  static let candidates = [
    NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
    "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
  ]

  static func first(
    of paths: [String], isExecutable: (String) -> Bool = FileManager.default.isExecutableFile
  ) -> String? {
    paths.first(where: isExecutable)
  }

  static func find() async -> String? {
    if let path = first(of: candidates) { return path }
    // the last line: a login shell may print a greeting first
    let shell = try? await CloudAI.run("", command: "command -v adb", within: .seconds(5))
    guard let path = shell?.split(whereSeparator: \.isNewline).last.map(String.init),
      path.hasPrefix("/")
    else { return nil }
    return first(of: [path])
  }

  /// "192.168.1.5:37123" or "[fe80::1]:37123", as Wireless debugging shows it.
  static func isAddress(_ s: String) -> Bool {
    guard let m = s.wholeMatch(of: /(\[[0-9A-Fa-f:.]+\]|[0-9.]+):([0-9]{1,5})/),
      let port = Int(m.2), (1...65535).contains(port)
    else { return false }
    let v6 = m.1.hasPrefix("[")
    var parsed = in6_addr()
    return inet_pton(
      v6 ? AF_INET6 : AF_INET, v6 ? String(m.1.dropFirst().dropLast()) : String(m.1), &parsed) == 1
  }

  static func isCode(_ s: String) -> Bool { s.wholeMatch(of: /[0-9]{6}/) != nil }

  /// What's wrong with the input, or nil. No pairing address and no code: this Mac is already paired.
  static func problem(pair: String, code: String, connect: String) -> String? {
    if !(pair.isEmpty && code.isEmpty) {
      if !isAddress(pair) { return "The pairing address looks like 192.168.1.5:37123." }
      if !isCode(code) { return "The pairing code is 6 digits." }
    }
    if !isAddress(connect) {
      return "The connect address looks like 192.168.1.5:41234, from the Wireless debugging screen."
    }
    return nil
  }

  /// adb's arguments, one array per run: nothing goes through a shell.
  static func steps(pair: String, code: String, connect: String) -> [[String]] {
    let shell = ["-s", connect, "shell"]
    return (pair.isEmpty ? [] : [["pair", pair, code]]) + [
      ["connect", connect],
      shell + ["pm", "grant", package, "android.permission.READ_LOGS"],
      shell + ["appops", "set", package, "SYSTEM_ALERT_WINDOW", "allow"],
      shell + ["appops", "set", package, "GET_USAGE_STATS", "allow"],
    ]
  }

  /// adb exits 0 for some failures and only prints them.
  static func failed(_ args: [String], status: Int32, output: String) -> Bool {
    if status != 0 { return true }
    switch args.first {
    case "pair": return !output.contains("Successfully paired")
    case "connect": return !output.contains("connected to")
    default: return output.contains("Error:") || output.contains("Exception")
    }
  }

  /// Runs the steps in order and stops at the first that fails. True when all went through.
  @MainActor
  static func run(_ adb: String, _ steps: [[String]], print: @escaping @MainActor (String) -> Void)
    async -> Bool
  {
    // The server first, with no pipe: started by a later step it would keep that step's pipe open.
    _ = try? await exec(adb, ["start-server"], output: nil)
    for args in steps {
      // the code is spent after one pairing, but it needn't stay on screen
      print(
        "$ adb "
          + (args.first == "pair" ? ["pair", args[1], "••••••"] : args).joined(separator: " "))
      do {
        let (status, output) = try await exec(adb, args, output: print)
        if failed(args, status: status, output: output) {
          if status != 0, output.isEmpty { print("adb stopped (exit \(status)).") }
          return false
        }
      } catch {
        print(error.localizedDescription)
        return false
      }
    }
    return true
  }

  /// One adb run, stdout and stderr together, line by line. Stopped after 30 s (a phone that's gone).
  @MainActor
  private static func exec(
    _ adb: String, _ args: [String], output: (@MainActor (String) -> Void)?
  ) async throws -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: adb)
    p.arguments = args
    let pipe = output == nil ? nil : Pipe()
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = pipe ?? FileHandle.nullDevice
    p.standardError = pipe ?? FileHandle.nullDevice
    let (exited, exit) = AsyncStream<Void>.makeStream()
    p.terminationHandler = { _ in exit.finish() }
    try p.run()
    let killer = Task {
      try await Task.sleep(for: .seconds(30))
      p.terminate()
    }
    defer { killer.cancel() }
    var all = ""
    if let pipe, let output {
      for try await line in pipe.fileHandleForReading.bytes.lines {
        output(line)
        all += line + "\n"
      }
    }
    for await _ in exited {}
    return (p.terminationStatus, all)
  }
}

@MainActor
final class AndroidGrantModel: ObservableObject {
  @Published var adb: String?
  @Published var looking = true
  @Published var pair = ""
  @Published var code = ""
  @Published var connect = ""
  @Published var log = ""
  @Published var running = false

  func look() async {
    looking = true
    adb = await AdbGrant.find()
    looking = false
  }

  func grant() {
    let (pair, code, connect) = (trim(pair), trim(code), trim(connect))
    guard let adb, !running else { return }
    if let problem = AdbGrant.problem(pair: pair, code: code, connect: connect) {
      log = problem
      return
    }
    log = ""
    running = true
    Task {
      let steps = AdbGrant.steps(pair: pair, code: code, connect: connect)
      let ok = await AdbGrant.run(adb, steps) { self.log += $0 + "\n" }
      log +=
        ok
        ? "Done: open Kopumi on the phone. You can turn Wireless debugging off now."
        : "Stopped. Check the addresses (the phone changes them) and that both are on the same Wi-Fi."
      if ok { (self.pair, self.code) = ("", "") }  // the code works once
      running = false
    }
  }

  private func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct AndroidSection: View {
  @StateObject private var model = AndroidGrantModel()

  var body: some View {
    Section("Android") {
      note(
        "Lets Kopumi on your phone save every copy. On the phone open Developer options → Wireless "
          + "debugging, on the same Wi-Fi as this Mac.")
      if model.adb != nil {
        fields
      } else if !model.looking {
        note("Install Android platform-tools (brew install android-platform-tools)")
        Button("Check Again") { Task { await model.look() } }
      }
    }
    .task { await model.look() }
  }

  @ViewBuilder private var fields: some View {
    TextField("Pairing address", text: $model.pair, prompt: Text("192.168.1.5:37123"))
    TextField("Pairing code", text: $model.code, prompt: Text("123456"))
    note(
      "Both from “Pair device with pairing code”. Leave them empty if this Mac is already paired.")
    TextField("Connect address", text: $model.connect, prompt: Text("192.168.1.5:41234"))
    note("From the Wireless debugging screen itself (IP address & Port): its port is different.")
    HStack {
      Button(model.running ? "Granting…" : "Grant") { model.grant() }
        .disabled(model.running || model.connect.isEmpty)
      Spacer()
    }
    if !model.log.isEmpty {
      Text(model.log)
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }
}
