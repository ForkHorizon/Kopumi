// T45: Settings → Agent access: the switch, what agents may see, who asked, the log, and ready
// commands for connecting Claude Code, Codex and Cursor. A8: the same for Apple's Shortcuts.
import AppKit
import KopumiCore
import SwiftUI

struct AgentSection: View {
  @ObservedObject var access: AgentAccess
  @AppStorage(Prefs.agentAccessKey) private var on = false
  @AppStorage(Prefs.shortcutsAccessKey) private var shortcuts = false
  @AppStorage(Prefs.agentWindowKey) private var window = 24
  @AppStorage(Prefs.agentPinsOnlyKey) private var pinsOnly = false
  @State private var log: [AgentLogRow] = []

  var body: some View {
    Section("Agent access") {
      Toggle("Let AI agents read your clipboard history", isOn: $on)
        .onChange(of: on) { access.apply() }
      caption(
        "For agents on this Mac that speak MCP. Kopumi asks you the first time each one calls. What "
          + "an agent reads goes to its AI model, usually in the cloud. Secrets, one-time codes and "
          + "clips from ignored, password and banking apps are never given, and secrets recognised "
          + "inside other clips are removed; that is a safety net, not a guarantee.")
      if let problem = access.problem { caption(problem) }
      if on {
        ForEach(access.consent.known.sorted { $0.value.lastAt > $1.value.lastAt }, id: \.key) {
          client($0.key, $0.value)
        }
        connect
      }
      Toggle("Allow Shortcuts to read the history", isOn: $shortcuts)
      caption(
        "Actions for Apple's Shortcuts app: Get Recent Clips, Find Clips, Save Text. They see what "
          + "agents may see: recent clips and pins, never passwords or one-time codes. Saving text "
          + "works without this switch.")
      if on || shortcuts { limits }
    }
  }

  /// For every reader: agents and Shortcuts.
  @ViewBuilder private var limits: some View {
    Picker("Agents and Shortcuts see the last", selection: $window) {
      Text("1 hour").tag(1)
      Text("24 hours").tag(24)
      Text("7 days").tag(168)
    }
    .disabled(pinsOnly)
    Toggle("Only pinned clips", isOn: $pinsOnly)
    if !pinsOnly { caption("Pinned clips are always included.") }
    DisclosureGroup("Log of the last 7 days (newest 200 calls)") {
      if log.isEmpty { caption("No calls yet.") }
      ForEach(log) { row($0) }
    }
    .task(id: access.consent.known) { await readLog() }
    .task(id: access.shortcutReads) { await readLog() }
  }

  private func readLog() async { log = await Capturer.shared?.agentLog() ?? [] }

  @ViewBuilder private func client(_ key: String, _ c: AgentConsent.Known) -> some View {
    let session = access.consent.sessions.values.contains(key)
    LabeledContent {
      if c.answer == .always || session {
        Button("Revoke") { access.set(key, .deny) }
      } else {
        Button("Always allow") { access.set(key, .always) }
        if c.answer == nil { Button("Deny") { access.set(key, .deny) } }
      }
      Button("Forget") { access.forget(key) }.help("Kopumi asks again at its next call")
    } label: {
      Text(c.name)
      let state =
        c.answer == .deny
        ? "Denied"
        : c.answer == .always ? "Always allowed" : session ? "This session" : "Not allowed yet"
      Text("\(state) · last call \(AgentItem.age(c.lastAt, now: nowMs()))")
      Text(c.agent).lineLimit(1).truncationMode(.middle).help(c.agent)
    }
    if AgentConnect.isStale(c.proxy) {
      caption("It starts another copy of Kopumi (\(c.proxy)). Copy its command again below.")
    }
  }

  @ViewBuilder private var connect: some View {
    LabeledContent("Connect") {
      ForEach(AgentConnect.all(path: AgentConnect.path), id: \.name) { c in
        Button(c.name) {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(c.text, forType: .string)
          Toast.show(text: c.hint)
        }
      }
    }
    caption(
      "Copies the command or config to add Kopumi. The name an agent gives isn't proof: another "
        + "program running as you could use the same one.")
  }

  private func row(_ r: AgentLogRow) -> some View {
    let when = Date(timeIntervalSince1970: Double(r.at) / 1000)
    return LabeledContent {
      Text(r.count.map { "\($0) clip\($0 == 1 ? "" : "s")" } ?? "refused")
    } label: {
      Text("\(r.client) · \(r.tool)")
      Text("\(when.formatted(date: .abbreviated, time: .shortened)) \(r.args)").lineLimit(1)
    }
  }

  private func caption(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }
}

enum AgentConnect {
  static var path: String { Bundle.main.executableURL?.path ?? CommandLine.arguments[0] }

  /// The agent runs a Kopumi that isn't this one (moved from Downloads, a dev build).
  static func isStale(_ proxy: String) -> Bool {
    let real = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
    return !proxy.isEmpty && real(proxy) != real(path)
  }

  static func all(path: String) -> [(name: String, text: String, hint: String)] {
    // JSON's string escapes are TOML's too.
    let quoted =
      (try? JSONSerialization.data(
        withJSONObject: path, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
      .map { String(decoding: $0, as: UTF8.self) } ?? "\"\(path)\""
    let shell = path.replacing(/["$`\\]/) { "\\" + $0.output }
    return [
      (
        "Claude Code", "claude mcp add kopumi -- \"\(shell)\" --mcp", "Copied: run it in a terminal"
      ),
      (
        "Codex", "[mcp_servers.kopumi]\ncommand = \(quoted)\nargs = [\"--mcp\"]\n",
        "Copied: add it to ~/.codex/config.toml"
      ),
      (
        "Cursor",
        """
        {
          "mcpServers": {
            "kopumi": { "command": \(quoted), "args": ["--mcp"] }
          }
        }

        """, "Copied: add it to ~/.cursor/mcp.json"
      ),
    ]
  }
}
