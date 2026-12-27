// T44: actions as plain JSON files: the format, the local steps (pure text, never a shell, a
// process, a file or the network) and the prompt's placeholders.
import AppKit
import KopumiCore

/// One `<id>.json` in the Actions folder.
struct ActionFile: Equatable, Identifiable, Sendable {
  enum Engine: String, Codable { case onDevice, cloud }
  /// What ↩ does with the result: paste it, only copy it, or only keep it in the history.
  enum Output: String, Codable { case paste, copy, clip }
  struct AI: Codable, Equatable {
    var engine: Engine
    var prompt: String
  }

  var id: String
  var name: String
  var symbol: String?
  var kinds: [ClipKind]
  var apps: [String]?  // bundle ids; nil = everywhere
  var steps: [Step] = []
  var ai: AI?
  var output = Output.paste
  var hidden: Bool?

  /// Why it can't be used, or nil.
  var problem: String? {
    if id.isEmpty || name.trimmingCharacters(in: .whitespaces).isEmpty { return "no id or name" }
    if kinds.isEmpty { return "“kinds” is empty" }
    if steps.isEmpty, ai == nil { return "it has no steps and no prompt" }
    if let ai, ai.prompt.allSatisfy(\.isWhitespace) { return "the prompt is empty" }
    // each may stand for the whole clip: a shared file can't fill the memory
    if let ai, ai.prompt.components(separatedBy: "{{").count > 21 {
      return "the prompt has more than 20 placeholders"
    }
    return steps.lazy.compactMap(\.problem).first
  }
}

// In an extension, so the memberwise initializer stays.
extension ActionFile: Codable {
  /// `steps` and `output` may be left out; everything else that is wrong is an error.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
    kinds = try c.decode([ClipKind].self, forKey: .kinds)
    apps = try c.decodeIfPresent([String].self, forKey: .apps)
    steps = try c.decodeIfPresent([Step].self, forKey: .steps) ?? []
    ai = try c.decodeIfPresent(AI.self, forKey: .ai)
    output = try c.decodeIfPresent(Output.self, forKey: .output) ?? .paste
    hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden)
  }

  static func parse(_ data: Data) throws -> ActionFile {
    do {
      let file = try JSONDecoder().decode(ActionFile.self, from: data)
      if let why = file.problem { throw StepError(message: why) }
      return file
    } catch let e as DecodingError {
      throw StepError(message: Self.describe(e))
    }
  }

  /// One line: what's wrong and where.
  private static func describe(_ e: DecodingError) -> String {
    switch e {
    case .keyNotFound(let key, _): return "“\(key.stringValue)” is missing"
    case .dataCorrupted(let c), .typeMismatch(_, let c), .valueNotFound(_, let c):
      let at = c.codingPath.map { $0.intValue.map { "\($0 + 1)" } ?? $0.stringValue }
      return (at.isEmpty ? "" : at.joined(separator: " ") + ": ") + c.debugDescription
    @unknown default: return e.localizedDescription
    }
  }
}

struct StepError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// One local step. In JSON a name (`"trim"`), or a name with its arguments (`{"join": {"sep": ", "}}`).
enum Step: Equatable, Sendable {
  enum Plain: String, CaseIterable, Sendable {
    case extractURLs, trim, dedupeLines, sortLines, upper, lower, title, cleanURL
    case prettyJSON, minifyJSON, base64Encode, base64Decode, urlEncode, urlDecode
  }
  case plain(Plain)
  case regexExtract(pattern: String)
  case regexReplace(pattern: String, with: String)
  case join(sep: String)
  case split(sep: String)

  var name: String {
    switch self {
    case .plain(let p): p.rawValue
    case .regexExtract, .regexReplace: "regex"
    case .join: "join"
    case .split: "split"
    }
  }

  /// As the import review and Settings show it.
  var summary: String {
    func q(_ s: String) -> String { s.debugDescription }
    return switch self {
    case .plain(let p): p.rawValue
    case .regexExtract(let p): "regexExtract \(q(p))"
    case .regexReplace(let p, let with): "regexReplace \(q(p)) → \(q(with))"
    case .join(let sep): "join \(q(sep))"
    case .split(let sep): "split \(q(sep))"
    }
  }

  var pattern: String? {
    switch self {
    case .regexExtract(let p), .regexReplace(let p, _): p
    default: nil
    }
  }

  var problem: String? {
    if case .split("") = self { return "split needs a separator" }
    guard let pattern else { return nil }
    let ok = !pattern.isEmpty && (try? NSRegularExpression(pattern: pattern)) != nil
    return ok ? nil : "not a valid regex: \(pattern)"
  }
}

extension Step: Codable {
  private struct Name: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
  }

  init(from decoder: Decoder) throws {
    func bad(_ why: String) -> DecodingError {
      .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: why))
    }
    var name = ""
    var args: [String: String] = [:]
    if let bare = try? decoder.singleValueContainer().decode(String.self) {
      name = bare
    } else {
      let c = try decoder.container(keyedBy: Name.self)
      guard c.allKeys.count == 1 else { throw bad("a step is one name with its arguments") }
      name = c.allKeys[0].stringValue
      args = try c.decode([String: String].self, forKey: c.allKeys[0])
    }
    func arg(_ key: String) throws -> String {
      guard let v = args[key] else { throw bad("\(name) needs “\(key)”") }
      return v
    }
    switch name {
    case "regexExtract": self = .regexExtract(pattern: try arg("pattern"))
    case "regexReplace": self = .regexReplace(pattern: try arg("pattern"), with: try arg("with"))
    case "join": self = .join(sep: try arg("sep"))
    case "split": self = .split(sep: try arg("sep"))
    default:
      guard let p = Plain(rawValue: name) else { throw bad("unknown step “\(name)”") }
      self = .plain(p)
    }
  }

  func encode(to encoder: Encoder) throws {
    func put(_ name: String, _ args: [String: String]) throws {
      var c = encoder.container(keyedBy: Name.self)
      try c.encode(args, forKey: Name(stringValue: name))
    }
    switch self {
    case .plain(let p):
      var c = encoder.singleValueContainer()
      try c.encode(p.rawValue)
    case .regexExtract(let p): try put("regexExtract", ["pattern": p])
    case .regexReplace(let p, let with): try put("regexReplace", ["pattern": p, "with": with])
    case .join(let sep): try put("join", ["sep": sep])
    case .split(let sep): try put("split", ["sep": sep])
    }
  }
}

// MARK: - Running steps

enum LocalSteps {
  /// Per regex step, in CPU time: a busy Mac doesn't fail a good pattern.
  static let regexBudgetNs: UInt64 = 200_000_000
  /// UTF-16 units: a shared file can't fill the memory.
  static let maxOutput = 5_000_000
  /// Up to here a chain without a regex runs at once, on the main thread.
  static let instantBytes = 100_000

  static func isInstant(_ steps: [Step], _ text: String) -> Bool {
    text.utf8.count <= instantBytes && steps.allSatisfy { $0.pattern == nil }
  }

  /// The text through every step in order; the error names the step.
  static func run(_ steps: [Step], _ text: String) throws -> String {
    var out = text
    for (i, step) in steps.enumerated() {
      try Task.checkCancellation()
      let label = "Step \(i + 1) (\(step.name))"
      do {
        guard let next = try apply(step, out), !next.isEmpty else {
          throw StepError(message: "\(label) found nothing to work on")
        }
        guard next.utf16.count <= maxOutput else { throw tooBig }
        out = next
      } catch let e as Problem {
        throw StepError(message: "\(label) \(e.what)")
      }
    }
    return out
  }

  private struct Problem: Error { let what: String }
  private static let tooBig = Problem(what: "made the text too long")

  /// nil: the step doesn't apply to this text.
  private static func apply(_ step: Step, _ s: String) throws -> String? {
    switch step {
    case .plain(let p): return plain(p, s)
    case .regexExtract(let pattern): return try extract(pattern, s)
    case .regexReplace(let pattern, let with): return try replace(pattern, with, s)
    case .join(let sep):
      let all = lines(s)
      guard s.utf16.count + all.count * sep.utf16.count <= maxOutput else { throw tooBig }
      return all.joined(separator: sep)
    case .split(let sep): return s.components(separatedBy: sep).joined(separator: "\n")
    }
  }

  private static func plain(_ step: Step.Plain, _ s: String) -> String? {
    switch step {
    case .extractURLs: return urls(s).joined(separator: "\n")
    case .trim: return s.trimmingCharacters(in: .whitespacesAndNewlines)
    case .dedupeLines:
      var seen: Set<String> = []
      return lines(s).filter { seen.insert($0).inserted }.joined(separator: "\n")
    case .sortLines:
      return lines(s).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        .joined(separator: "\n")
    case .upper: return s.uppercased()
    case .lower: return s.lowercased()
    case .title: return s.capitalized
    case .cleanURL:  // a link that is clean already stays as it is
      return lines(s).map { LinkCleaner.clean($0.trimmingCharacters(in: .whitespaces))?.url ?? $0 }
        .joined(separator: "\n")
    case .prettyJSON: return formatJSON(s, pretty: true)
    case .minifyJSON: return formatJSON(s, pretty: false)
    case .base64Encode: return Data(s.utf8).base64EncodedString()
    case .base64Decode:
      return Data(base64Encoded: s.filter { !$0.isWhitespace })
        .flatMap { String(data: $0, encoding: .utf8) }
    case .urlEncode: return s.addingPercentEncoding(withAllowedCharacters: unreserved)
    case .urlDecode: return s.removingPercentEncoding
    }
  }

  private static let unreserved = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  private static func lines(_ s: String) -> [String] {
    s.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
  }

  private static func urls(_ s: String) -> [String] {
    let ns = s as NSString
    let found = LinkCleaner.finder?.matches(in: s, range: NSRange(location: 0, length: ns.length))
    return (found ?? []).map {
      let start = $0.range.location
      return ns.substring(
        with: NSRange(location: start, length: trimLinkEnd(ns, $0.range) - start))
    }
  }

  // MARK: Regex, stoppable

  /// The first group when the pattern has one, else the whole match; one per line.
  private static func extract(_ pattern: String, _ s: String) throws -> String? {
    let ns = s as NSString
    var found: [String] = []
    try matches(pattern, s) { _, m in
      let group = m.numberOfRanges > 1 ? m.range(at: 1) : m.range
      if group.location != NSNotFound, group.length > 0 { found.append(ns.substring(with: group)) }
      return true
    }
    return found.joined(separator: "\n")
  }

  /// `with` may use $1, $2, …
  private static func replace(_ pattern: String, _ with: String, _ s: String) throws -> String {
    let ns = s as NSString
    let out = NSMutableString()
    var at = 0
    var fits = true
    let references = with.utf16.count { $0 == 0x24 }  // "$"
    try matches(pattern, s) { re, m in
      // before the replacement is built: one match may stand for the whole text, many times
      let longest = (0..<m.numberOfRanges).map { m.range(at: $0).length }.max() ?? 0
      fits = out.length + with.utf16.count + references * longest <= maxOutput
      guard fits else { return false }
      out.append(ns.substring(with: NSRange(location: at, length: m.range.location - at)))
      out.append(re.replacementString(for: m, in: s, offset: 0, template: with))
      at = NSMaxRange(m.range)
      fits = out.length <= maxOutput
      return fits
    }
    guard fits else { throw tooBig }
    out.append(ns.substring(from: at))
    return out as String
  }

  /// ICU calls the block back while it is still searching (`.reportProgress`), so a pattern that
  /// backtracks forever really stops: no thread is left behind.
  private static func matches(
    _ pattern: String, _ s: String, _ each: (NSRegularExpression, NSTextCheckingResult) -> Bool
  ) throws {
    let re = try NSRegularExpression(pattern: pattern)
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    var (late, gaveUp) = (false, false)
    re.enumerateMatches(
      in: s, options: .reportProgress, range: NSRange(location: 0, length: (s as NSString).length)
    ) { m, flags, stop in
      gaveUp = gaveUp || flags.contains(.internalError)
      late = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start > regexBudgetNs
      if late || Task.isCancelled || m.map({ !each(re, $0) }) == true { stop.pointee = true }
    }
    try Task.checkCancellation()
    if late { throw Problem(what: "took too long") }
    if gaveUp { throw Problem(what: "is too complex for this text") }
  }
}

// MARK: - Prompts

/// `{{name}}` → its value, in one pass: a value that holds braces itself is never expanded. Unknown
/// names stay as written.
func render(template: String, vars: [String: String]) -> String {
  template.replacing(/\{\{\s*(\w+)\s*\}\}/) { vars[String($0.1)] ?? String($0.0) }
}

/// The prompt with its placeholders filled in, and the clip's text for its own section: nil when
/// `{{text}}` already put it into the prompt.
func composePrompt(_ prompt: String, text: String, vars: [String: String]) -> (
  task: String, text: String?
) {
  let inline = render(template: prompt, vars: ["text": ""]) != prompt
  let task = render(template: prompt, vars: vars.merging(["text": text]) { $1 })
  return (task, inline ? nil : text)
}

/// Today as 2026-12-27, in the user's time zone.
func isoDay(_ date: Date = .now, _ zone: TimeZone = .current) -> String {
  date.formatted(Date.ISO8601FormatStyle(timeZone: zone).year().month().day())
}

// MARK: - As clip actions

extension ClipAction {
  static let userPrefix = "user."  // a file's id can never name a built-in or a special action
  static let askId = "ask"

  init(_ f: ActionFile) {
    let known = f.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    self.init(
      id: Self.userPrefix + f.id, title: f.name,
      symbol: known == nil ? "wand.and.stars" : f.symbol!, kinds: Set(f.kinds),
      engine: .chain(f.steps, f.ai))
    (output, apps) = (f.output, f.apps.map(Set.init))
  }

  /// What consent is remembered for: a built-in by its id, a user's by its id and prompt, so an
  /// edited or imported prompt asks again.
  var consentId: String {
    guard case .chain(_, let ai?) = engine else { return id }
    return String(contentHash(prefix: "", data: Data((id + "\0" + ai.prompt).utf8)).dropFirst())
  }

  static let builtIns = link + all + local + picture + cloud

  /// A copy to edit; nil for what no step or prompt can say (opening a link, QR codes, …).
  var duplicate: ActionFile? {
    let same: [String: Step.Plain] = [
      "json.pretty": .prettyJSON, "json.minify": .minifyJSON, "url.clean": .cleanURL,
      "case.upper": .upper, "case.lower": .lower, "case.title": .title,
    ]
    var f = ActionFile(
      id: id, name: title + " copy", symbol: symbol,
      kinds: kinds.sorted { $0.rawValue < $1.rawValue })
    switch engine {
    case .onDevice(let p): f.ai = .init(engine: .onDevice, prompt: p)
    case .cloud(let p): f.ai = .init(engine: .cloud, prompt: p)
    case .local:
      guard let step = same[id] else { return nil }
      f.steps = [.plain(step)]
    case .chain: return nil
    }
    return f
  }
}
