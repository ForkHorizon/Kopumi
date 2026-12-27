// Cloud actions: run the user's own AI CLI (Codex, Claude Code, …) on their subscription.
import Foundation
import KopumiCore

struct CloudError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

enum CloudAI {
  /// Prompt goes in on stdin, the answer comes back on stdout. Model/reasoning come from the CLI's config.
  static let presets: [(name: String, command: String)] = [
    ("Codex", "codex exec --skip-git-repo-check --sandbox read-only --ephemeral --color never -"),
    // T29: no tools and no MCP servers: it can only read the prompt and print text.
    (
      "Claude Code",
      #"claude -p --tools "" --strict-mcp-config --no-session-persistence --output-format text"#
    ),
  ]
  /// T29: the Claude preset before the tool lockdown. A stored copy is upgraded once, at launch.
  /// Consent keys contain the command, so those users are asked again: intended (it changed).
  static let oldClaudeCommand = "claude -p --no-session-persistence --output-format text"
  static let maxCharacters = 200_000
  // ponytail: high-reasoning CLIs take 30 s+ even for tiny prompts; make this a setting if 5 min bites.
  static let timeout: Duration = .seconds(300)
  static let commandKey = "cloudCommand"

  /// Empty = cloud actions off, the default until the user picks a CLI.
  static var command: String {
    get { UserDefaults.standard.string(forKey: commandKey) ?? "" }
    set { UserDefaults.standard.set(newValue, forKey: commandKey) }
  }
  static var isEnabled: Bool { !command.trimmingCharacters(in: .whitespaces).isEmpty }
  static var name: String {
    presets.first { $0.command == command }?.name ?? executable(command) ?? "your CLI"
  }
  /// A command that is no preset: Kopumi can't tell what it may do (Settings and consent warn).
  static func isCustom(_ command: String) -> Bool {
    let set = !command.trimmingCharacters(in: .whitespaces).isEmpty
    return set && !presets.contains { $0.command == command }
  }

  static func migrate(_ defaults: UserDefaults = .standard) {
    if defaults.string(forKey: commandKey) == oldClaudeCommand {
      defaults.set(presets[1].command, forKey: commandKey)
    }
  }

  /// The program `command -v` must find: the first word that isn't a `NAME=value` prefix.
  static func executable(_ command: String) -> String? {
    command.split(whereSeparator: \.isWhitespace).first { !$0.contains("=") }.map(String.init)
  }

  /// `command -v` answers per program, cached for this launch (a missing CLI = exit 127 on click).
  @MainActor static var found: [String: Bool] = [:]  // snapshots seed it

  /// Cloud actions show only when a command is set and its program exists. Unknown yet: hidden,
  /// and a lookup starts (launch and Settings look it up ahead).
  @MainActor static var isReady: Bool {
    guard isEnabled, let exe = executable(command) else { return false }
    if let f = found[exe] { return f }
    found[exe] = false  // one lookup at a time
    Task { await check(command) }
    return false
  }

  @MainActor @discardableResult
  static func check(_ command: String) async -> Bool {
    guard let exe = executable(command) else { return false }
    let quoted = "'" + exe.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    do {
      _ = try await run("", command: "command -v " + quoted, within: .seconds(5))
      found[exe] = true
    } catch is CancellationError {  // no answer (Settings closed): keep what was known
      return found[exe] ?? false
    } catch {
      found[exe] = false  // not found, or the login shell took over 5 s (Test marks it found)
    }
    return found[exe]!
  }

  @MainActor private static var detected: [String]?

  /// Preset CLIs installed on this Mac ("Codex", "Claude Code"), looked up once per launch.
  @MainActor static func detectInstalled() async -> [String] {
    if let detected { return detected }
    var names: [String] = []
    for p in presets where await check(p.command) { names.append(p.name) }
    if !Task.isCancelled { detected = names }
    return names
  }

  /// Asked once per CLI and action, because the clip's text leaves the Mac.
  static func hasConsent(_ actionID: String) -> Bool {
    UserDefaults.standard.bool(forKey: consentKey(actionID))
  }
  static func grantConsent(_ actionID: String) {
    UserDefaults.standard.set(true, forKey: consentKey(actionID))
  }
  /// For every CLI (T44: an imported action always asks first).
  static func revokeConsent(_ actionID: String) {
    let d = UserDefaults.standard
    for key in d.dictionaryRepresentation().keys
    where key.hasPrefix("cloudConsent.") && key.hasSuffix("." + actionID) {
      d.removeObject(forKey: key)
    }
  }
  private static func consentKey(_ id: String) -> String { "cloudConsent.\(command).\(id)" }

  static func describe(_ error: Error) -> String { error.localizedDescription }

  /// `text` nil: the task already holds it (T44's `{{text}}`).
  static func prompt(task: String, text: String?) -> String {
    let keep =
      (task + (text ?? "")).contains("⟦SECRET_")
      ? " Keep every ⟦SECRET_n⟧ placeholder exactly as it is." : ""
    return """
      You are a text tool inside a clipboard app. Do not run commands, read files or edit anything. \
      Reply with only the result: no preamble, no explanation, no code fences unless the result is code.\(keep)

      Task: \(task)
      """ + (text.map { "\n\nText:\n" + $0 } ?? "")
  }

  /// Runs `command` through a login shell (so the user's PATH and CLI config apply) in an empty
  /// folder. Cancelling the task or hitting the timeout terminates the CLI. `onStderr` gets the
  /// newest stderr line as it arrives (the panel shows it on a slow run).
  @concurrent
  static func run(
    _ prompt: String, command: String = command, within limit: Duration = timeout,
    onStderr: (@Sendable (String) -> Void)? = nil
  ) async throws -> String {
    guard prompt.count <= maxCharacters else {  // refused before anything starts
      throw CloudError(
        message: "Too long to send (\(prompt.count.formatted()) characters, limit "
          + "\(maxCharacters.formatted())).")
    }
    try Task.checkCancellation()  // an action cancelled before it started never spawns the CLI
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kopumi-cloud")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", "exec " + command]  // exec: terminate() reaches the CLI itself
    p.currentDirectoryURL = dir
    let (input, output, errors) = (Pipe(), Pipe(), Pipe())
    (p.standardInput, p.standardOutput, p.standardError) = (input, output, errors)
    // Exit is awaited, not waitUntilExit(): that blocks on run-loop notifications, which pool
    // threads don't service, and it could hang forever after a cancel. Set before run() so an
    // instant exit is buffered, never missed.
    let (exited, exit) = AsyncStream<Void>.makeStream()
    p.terminationHandler = { _ in exit.finish() }
    try p.run()
    let killer = Task {
      try await Task.sleep(for: limit)
      p.terminate()
    }
    defer { killer.cancel() }
    let (out, err) = await withTaskCancellationHandler {
      // Readers first, writer on its own: a CLI that prints before it has read all of a big prompt
      // (over the ~64 KB pipe buffer) would otherwise block us writing while it blocks writing.
      async let out = readAll(output.fileHandleForReading)
      async let err = readAll(errors.fileHandleForReading, onLine: onStderr)
      let stdin = input.fileHandleForWriting
      let data = Data(prompt.utf8)
      // A CLI that exits without reading fails the write (EPIPE): its exit status tells the story.
      let writer = Task.detached {
        try? stdin.write(contentsOf: data)
        try? stdin.close()
      }
      let result = await (out, err)
      await writer.value
      return result
    } onCancel: {
      p.terminate()
    }
    for await _ in exited {}  // ends when the process has exited
    try Task.checkCancellation()
    return try result(p, out, err, limit)
  }

  private static func result(_ p: Process, _ out: Data, _ err: Data, _ limit: Duration) throws
    -> String
  {
    if p.terminationReason == .uncaughtSignal {
      throw CloudError(message: "\(name) took longer than \(limit) and was stopped.")
    }
    let text = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard p.terminationStatus == 0, !text.isEmpty else {
      let tail = String(decoding: err, as: UTF8.self).split(separator: "\n").suffix(3).joined(
        separator: " ")
      let hint = p.terminationStatus == 127 ? " Is it installed? Change it in the Kopumi menu." : ""
      throw CloudError(message: "\(name) failed (exit \(p.terminationStatus)).\(hint) \(tail)")
    }
    return text
  }

  // ponytail: blocks a pool thread per stream while the CLI runs; fine for one action at a time.
  @concurrent
  private static func readAll(_ h: FileHandle, onLine: (@Sendable (String) -> Void)? = nil) async
    -> Data
  {
    guard let onLine else { return (try? h.readToEnd()) ?? Data() }
    var all = Data()
    while true {
      let chunk = h.availableData  // what is there now; empty = end of file
      if chunk.isEmpty { return all }
      all.append(chunk)
      // ponytail: a line split across two chunks shows as two pieces; it's only a progress hint.
      for line in String(decoding: chunk, as: UTF8.self).split(whereSeparator: \.isNewline)
      where !line.allSatisfy(\.isWhitespace) {
        onLine(String(line))
      }
    }
  }
}

/// T29: secrets in a clip become ⟦SECRET_n⟧ before a cloud CLI sees it, and come back in its
/// answer. Only what `secretRanges` knows is masked: never call the result "safe".
enum Redactor {
  /// `known`: an earlier mask of the same text, kept and numbered on (T44).
  static func mask(_ s: String, known: [String: String] = [:]) -> (
    masked: String, map: [String: String]
  ) {
    var out = ""
    var map = known  // placeholder → secret
    // secret → placeholder: the same value, the same name
    var byValue = Dictionary(known.map { ($1, $0) }) { a, _ in a }
    var at = s.startIndex
    for r in secretRanges(s) {
      let value = String(s[r])
      let name =
        byValue[value]
        ?? {
          let n = "⟦SECRET_\(byValue.count + 1)⟧"
          (byValue[value], map[n]) = (n, value)
          return n
        }()
      out += s[at..<r.lowerBound] + name
      at = r.upperBound
    }
    return (out + s[at...], map)
  }

  static func unmask(_ s: String, _ map: [String: String]) -> String {
    // newest first: a later mask may have covered an earlier placeholder. Any case: a step or a
    // model may have changed it.
    map.sorted { ($0.key.count, $0.key) > ($1.key.count, $1.key) }.reduce(s) {
      $0.replacingOccurrences(of: $1.key, with: $1.value, options: .caseInsensitive)
    }
  }
}
