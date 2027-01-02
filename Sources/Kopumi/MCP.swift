// T45: the MCP protocol by hand (tools only, no resources, prompts or sampling), and
// `Kopumi --mcp`: a stdio proxy to the running app (AgentServer.swift).
import Foundation
import KopumiCore

struct ToolResult {
  var text: String
  var data: [String: Any]?
  var isError = false
  /// Clips served, for the access log; nil: none were asked for (refused, waiting, a bad call).
  var count: Int?

  static func error(_ text: String) -> ToolResult { ToolResult(text: text, isError: true) }
}

enum MCP {
  static let versions = ["2025-11-25", "2025-06-18"]  // newest first
  static let off =
    "Kopumi isn't running or Agent access is off. Open Kopumi › Settings › Agent access."

  /// What one line from the client asks for. Client and server route with the same code, so both
  /// know which lines get exactly one reply line (all but `.none`).
  enum Routed {
    case none  // a notification, or a response to nothing we asked
    case reply(Data)
    case hello(client: String, reply: Data)
    case call(id: Any, tool: String, args: [String: Any])
  }

  static func route(_ line: Data) -> Routed {
    guard let json = try? JSONSerialization.jsonObject(with: line) else {
      return .reply(error(NSNull(), -32700, "Parse error"))
    }
    guard let o = json as? [String: Any] else {  // also a batch: gone since 2025-06-18
      return .reply(error(NSNull(), -32600, "Invalid request"))
    }
    guard let method = o["method"] as? String else {
      return o["result"] != nil || o["error"] != nil
        ? .none : .reply(error(NSNull(), -32600, "Invalid request"))
    }
    guard let id = o["id"] else { return .none }
    guard id is String || id is NSNumber else {
      return .reply(error(NSNull(), -32600, "Invalid request id"))
    }
    let params = o["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
      let client = (params["clientInfo"] as? [String: Any])?["name"] as? String
      let version = params["protocolVersion"] as? String
      return .hello(
        client: clientName(client), reply: result(id, hello(versions.first { $0 == version })))
    case "ping": return .reply(result(id, [:]))
    case "tools/list": return .reply(result(id, ["tools": tools]))
    case "tools/call":
      guard let tool = params["name"] as? String,
        tools.contains(where: { $0["name"] as? String == tool })
      else { return .reply(error(id, -32602, "Unknown tool")) }
      return .call(id: id, tool: tool, args: params["arguments"] as? [String: Any] ?? [:])
    default: return .reply(error(id, -32601, "Method not found"))
    }
  }

  private static func hello(_ version: String?) -> [String: Any] {
    [
      "protocolVersion": version ?? versions[0],
      "capabilities": ["tools": [String: Any]()],
      "serverInfo": [
        "name": "kopumi",
        "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
      ],
    ]
  }

  /// A client names itself: letters, digits and a few marks only, so it can't fake the prompt's
  /// text (line breaks, direction overrides).
  static func clientName(_ raw: String?) -> String {
    let ok = (raw ?? "").unicodeScalars.filter {
      $0.properties.isAlphabetic || $0.properties.numericType != nil
        || " -_.()".unicodeScalars.contains($0)
    }
    let name = SourceContext.oneLine(String(String.UnicodeScalarView(ok)))
    return name.isEmpty ? "Unknown agent" : String(name.prefix(40))
  }

  // MARK: Replies (one line each: JSONSerialization escapes line breaks)

  static func callReply(_ id: Any, _ r: ToolResult) -> Data {
    var out: [String: Any] = ["content": [["type": "text", "text": r.text]], "isError": r.isError]
    out["structuredContent"] = r.data
    return result(id, out)
  }

  static func error(_ id: Any, _ code: Int, _ message: String) -> Data {
    encode([
      "jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as [String: Any],
    ])
  }

  private static func result(_ id: Any, _ r: [String: Any]) -> Data {
    encode(["jsonrpc": "2.0", "id": id, "result": r])
  }

  private static func encode(_ o: [String: Any]) -> Data {
    (try? JSONSerialization.data(
      withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]))
      ?? Data()
  }

  // MARK: Tools

  static var tools: [[String: Any]] {
    let kind = prop(
      "string", "Only this kind", ["enum": ClipKind.allCases.filter { $0 != .otp }.map(\.rawValue)])
    let app = prop("string", "Only clips copied from this app, by name or bundle id")
    func limit(_ standard: Int, _ max: Int) -> [String: Any] {
      prop("integer", "How many", ["default": standard, "minimum": 1, "maximum": max])
    }
    return [
      tool(
        "recent", "The user's most recently used clips from the clipboard history, newest first.",
        ["n": limit(10, 50), "kind": kind, "app": app]),
      tool(
        "search",
        "Search the user's clipboard history by words and by meaning. The query also takes "
          + "type:url, app:safari, from:github, today, yesterday, week, pinned, and - to exclude.",
        [
          "query": prop("string", "What to look for"), "kind": kind, "app": app,
          "today": prop("boolean", "Only clips used today"), "limit": limit(10, 30),
        ], required: ["query"]),
      tool(
        "get_clip",
        "One clip's full text (a picture's recognised text), in parts: call again with next_offset.",
        [
          "id": prop("string", "The clip's id, from recent or search"),
          "offset": prop("integer", "Where to start", ["default": 0, "minimum": 0]),
          "max_tokens": prop(
            "integer", "Length of the part, about 4 characters a token",
            ["default": 2000, "minimum": 1, "maximum": 10000]),
        ], required: ["id"]),
      tool(
        "add_clip",
        "Save text to the user's clipboard history. It doesn't change the clipboard; offer_paste "
          + "shows the user a button that does.",
        [
          "text": prop("string", "The text to save"),
          "title": prop("string", "A short title"),
          "offer_paste": prop("boolean", "Offer it for pasting now", ["default": false]),
        ], required: ["text"], readOnly: false),
    ]
  }

  private static func prop(_ type: String, _ about: String, _ more: [String: Any] = [:])
    -> [String: Any]
  {
    ["type": type, "description": about].merging(more) { a, _ in a }
  }

  private static func tool(
    _ name: String, _ about: String, _ props: [String: Any], required: [String] = [],
    readOnly: Bool = true
  ) -> [String: Any] {
    [
      "name": name, "description": about,
      "inputSchema": ["type": "object", "properties": props, "required": required]
        as [String: Any],
      "annotations": [
        "readOnlyHint": readOnly, "destructiveHint": false, "openWorldHint": false,
      ],
    ]
  }
}

// MARK: - The proxy

/// `Kopumi --mcp`: lines from the agent go to the app and its replies come back. One at a time: the
/// app never speaks first. Never opens the database, a window or the key tap. Without the app it
/// answers by itself, so an agent never hangs; an app that starts (or restarts) later is picked up
/// at the next line.
struct MCPProxy {
  let path: String
  private var fd: Int32 = -1
  /// The client's `initialize`, told again to an app that (re)started.
  private var greeting: Data?
  private var buffer = Data()
  /// Longer than any call takes; the app hung, or its main thread did.
  static let patience = 30

  init(path: String) { self.path = path }

  private enum Failure: Error { case gone, slow }

  mutating func reply(to line: Data) -> Data? {
    let routed = MCP.route(line)
    if case .none = routed { return nil }  // the app ignores these too
    if case .hello = routed { greeting = nil }
    defer { if case .hello = routed { greeting = line } }
    do {
      do { return try exchange(line) } catch Failure.gone where fd < 0 { return try exchange(line) }
    } catch Failure.slow {
      return local(routed, "Kopumi didn't answer in time. Try again.")
    } catch {
      return local(routed, MCP.off)
    }
  }

  private func local(_ routed: MCP.Routed, _ why: String) -> Data? {
    switch routed {
    case .none: nil
    case .reply(let d), .hello(_, let d): d
    case .call(let id, _, _): MCP.callReply(id, .error(why))
    }
  }

  private mutating func exchange(_ line: Data) throws -> Data {
    if fd < 0 {
      guard let new = UnixSocket.connect(path) else { throw Failure.gone }
      fd = new
      buffer = Data()
      UnixSocket.timeout(fd, SO_RCVTIMEO, seconds: Self.patience)
      UnixSocket.timeout(fd, SO_SNDTIMEO, seconds: Self.patience)
      if let greeting { _ = try roundTrip(greeting) }
    }
    return try roundTrip(line)
  }

  private mutating func roundTrip(_ line: Data) throws -> Data {
    guard UnixSocket.write(fd, line + Data([10])) else { throw hangUp(.gone) }
    while true {
      if let end = buffer.firstIndex(of: 10) {
        let reply = Data(buffer[..<end])
        buffer = Data(buffer[(end + 1)...])
        return reply
      }
      var chunk = [UInt8](repeating: 0, count: 65536)
      let n = read(fd, &chunk, chunk.count)
      if n > 0 {
        buffer.append(contentsOf: chunk[..<n])
      } else if n == 0 || errno != EINTR {
        throw hangUp(n < 0 && errno == EAGAIN ? .slow : .gone)
      }
    }
  }

  /// A late reply must never answer the next line: the connection goes.
  private mutating func hangUp(_ why: Failure) -> Failure {
    close(fd)
    fd = -1
    return why
  }
}

/// Where the app listens; `--mcp <path>` (checks) names another place.
var agentSocketPath: String {
  FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Kopumi/agent.sock").path
}

func runMCPProxy(_ path: String) -> Never {
  var proxy = MCPProxy(path: path)
  while let line = readLine() {
    guard !line.allSatisfy(\.isWhitespace), let out = proxy.reply(to: Data(line.utf8)) else {
      continue
    }
    guard UnixSocket.write(STDOUT_FILENO, out + Data([10])) else { break }  // the agent is gone
  }
  exit(0)
}
