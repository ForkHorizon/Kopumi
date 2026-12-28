// T47: templates. A pin flagged as one has its `{…}` placeholders filled in when it's pasted; no other
// clip is ever expanded. Grammar: protocol/TEMPLATE.md; twins: Template.kt, protocol/template.mjs.
import Foundation

public enum Template {
  public enum Token: Equatable, Sendable {
    case text(String)
    case input(String, default: String?)
    case date(format: String?, days: Int)
    case time, clipboard, cursor
  }

  /// A value to ask for before the paste.
  public struct Field: Equatable, Sendable {
    public let name: String
    public let fallback: String?  // `{input:Name=fallback}`
  }

  public static func parse(_ text: String) -> [Token] {
    let u = Array(text.unicodeScalars)
    var (out, plain, i) = ([Token](), String.UnicodeScalarView(), 0)
    while i < u.count {
      let c = u[i]
      if c == "{" || c == "}", i + 1 < u.count, u[i + 1] == c {  // {{ and }}
        plain.append(c)
        i += 2
        continue
      }
      // up to the first }, on one line, no { between; not a known placeholder: as it stands
      if c == "{",
        let end = u[(i + 1)...].firstIndex(where: { "{}\n\r".unicodeScalars.contains($0) }),
        u[end] == "}"
      {
        var body = String.UnicodeScalarView()
        body.append(contentsOf: u[(i + 1)..<end])
        if let t = token(String(body)) {
          if !plain.isEmpty { out.append(.text(String(plain))) }
          plain = .init()
          out.append(t)
        } else {
          plain.append(contentsOf: u[i...end])
        }
        i = end + 1
        continue
      }
      plain.append(c)
      i += 1
    }
    if !plain.isEmpty { out.append(.text(String(plain))) }
    return out
  }

  private static func token(_ body: String) -> Token? {
    switch body {
    case "time": return .time
    case "clipboard": return .clipboard
    case "cursor": return .cursor
    default: break
    }
    let input = scalar(/input:([^=]*)(?:=(.*))?/)
    if let m = body.wholeMatch(of: input) {
      let name = m.1.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        .precomposedStringWithCanonicalMapping  // one name, however its accents are spelled
      guard !name.isEmpty, name.unicodeScalars.count <= 32 else { return nil }
      return .input(name, default: m.2.map(String.init))
    }
    let date = scalar(/date(?:([+-])([0-9]{1,4})d)?(?::(.+))?/)
    if let m = body.wholeMatch(of: date) {
      let format = m.3.map(String.init)
      if let format, runs(format) == nil { return nil }
      return .date(format: format, days: (m.1 == "-" ? -1 : 1) * (m.2.flatMap { Int($0) } ?? 0))
    }
    return nil
  }

  /// By code point, like the other platforms: an accent may follow the `=`, and `.` is anything.
  private static func scalar<T>(_ r: Regex<T>) -> Regex<T> {
    r.matchingSemantics(.unicodeScalar).dotMatchesNewlines()
  }

  /// What to ask for, in order, each name once. `{clipboard}` too when there's nothing to put there.
  public static func fields(_ tokens: [Token], clipboard: String?) -> [Field] {
    var out: [Field] = []
    for t in tokens {
      let f: Field
      switch t {
      case .input(let name, let fallback): f = Field(name: name, fallback: fallback)
      case .clipboard where clipboard == nil: f = Field(name: "clipboard", fallback: nil)
      default: continue
      }
      if let i = out.firstIndex(where: { $0.name == f.name }) {
        if out[i].fallback == nil { out[i] = f }
      } else {
        out.append(f)
      }
    }
    return out
  }

  /// What is pasted, and where the first `{cursor}` was (UTF-16). A field left out has its fallback.
  /// Values go in as they are, never parsed again.
  public static func render(
    _ tokens: [Token], inputs: [String: String], now: Int64, zone: TimeZone = .current,
    clipboard: String?
  ) -> (text: String, cursor: Int?) {
    var values = inputs
    for f in fields(tokens, clipboard: clipboard) where values[f.name] == nil {
      values[f.name] = f.fallback ?? ""
    }
    var (out, cursor) = ("", Int?.none)
    for t in tokens {
      switch t {
      case .text(let s): out += s
      case .input(let name, _): out += values[name] ?? ""
      case .date(let format, let days): out += date(format ?? "yyyy-MM-dd", days, now, zone)
      case .time: out += date("HH:mm", 0, now, zone)
      case .clipboard: out += clipboard ?? values["clipboard"] ?? ""
      case .cursor: cursor = cursor ?? out.utf16.count
      }
    }
    return (out, cursor)
  }

  // MARK: Dates: a small fixed set of letters, so that every device prints the same

  private static let letters: Set<String> = [
    "yyyy", "yy", "MMMM", "MMM", "MM", "M", "dd", "d", "EEEE", "EEE", "HH", "H", "mm", "m", "ss",
  ]
  private static let months = [
    "January", "February", "March", "April", "May", "June", "July", "August", "September",
    "October", "November", "December",
  ]
  private static let weekdays = [
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
  ]

  /// The format cut into runs of one letter and other characters; nil with a run not in `letters`.
  private static func runs(_ format: String) -> [String]? {
    var out: [String] = []
    for c in format.unicodeScalars {
      if c.properties.isAlphabetic, c.isASCII, out.last?.unicodeScalars.last == c {
        out[out.count - 1].unicodeScalars.append(c)
      } else {
        out.append(String(c))
      }
    }
    let ok = out.allSatisfy { r in
      letters.contains(r) || !r.unicodeScalars.contains { $0.isASCII && $0.properties.isAlphabetic }
    }
    return ok ? out : nil
  }

  /// `days` are calendar days, whatever the clocks do in between.
  private static func date(_ format: String, _ days: Int, _ now: Int64, _ zone: TimeZone) -> String
  {
    let at = Date(timeIntervalSince1970: Double(now) / 1000)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    // the wall clock here, written as if it were UTC's
    let wall = at.addingTimeInterval(Double(zone.secondsFromGMT(for: at) + days * 86_400))
    let c = utc.dateComponents(
      [.year, .month, .day, .weekday, .hour, .minute, .second], from: wall)
    let two = { (n: Int) in n < 10 ? "0\(n)" : "\(n)" }
    return (runs(format) ?? []).map { r in
      switch r {
      case "yyyy": String(c.year!)
      case "yy": two(c.year! % 100)
      case "MMMM": months[c.month! - 1]
      case "MMM": String(months[c.month! - 1].prefix(3))
      case "MM": two(c.month!)
      case "M": String(c.month!)
      case "dd": two(c.day!)
      case "d": String(c.day!)
      case "EEEE": weekdays[c.weekday! - 1]
      case "EEE": String(weekdays[c.weekday! - 1].prefix(3))
      case "HH": two(c.hour!)
      case "H": String(c.hour!)
      case "mm": two(c.minute!)
      case "m": String(c.minute!)
      case "ss": two(c.second!)
      default: r
      }
    }.joined()
  }

  // MARK: Making one

  /// "email", "url", "phone": what a field with this name (or "email2") holds; nil: anything.
  public static func kind(ofField name: String) -> SubItem.Kind? {
    switch name.lowercased().trimmingCharacters(in: .decimalDigits) {
    case "email": .email
    case "url": .link
    case "phone": .phone
    default: nil
    }
  }

  /// The name for a field that held `value`: what it is, when it's nothing but that.
  private static func fieldName(_ value: String) -> String? {
    // textParts leaves out a part that is the whole text, hence the dot
    guard let p = textParts("· " + value).first, p.value == value else {
      return classify(value).kind == .url ? "url" : nil
    }
    return p.kind == .email ? "email" : p.kind == .link ? "url" : p.kind == .phone ? "phone" : nil
  }

  /// ⌘I: `text` with `range` turned into a field, named after what it holds ("email") or `text1`…; and
  /// that name and what was there. A text that is no template yet keeps its `{{` as it reads.
  /// nil: nothing on one line was selected, or it cuts through a placeholder.
  public static func makeField(
    in text: String, range: Range<String.Index>, isTemplate: Bool
  ) -> (text: String, name: String, value: String)? {
    let word = text[range].drop(while: \.isWhitespace)
    guard let last = word.lastIndex(where: { !$0.isWhitespace }) else { return nil }
    let value = String(word[...last])
    guard !value.contains(where: \.isNewline) else { return nil }
    let escape = { (s: Substring) -> String in
      isTemplate
        ? String(s)
        : s.replacingOccurrences(of: "{{", with: "{{{{").replacingOccurrences(
          of: "}}", with: "}}}}")
    }
    var (before, after) = (escape(text[..<word.startIndex]), escape(text[last...].dropFirst()))
    let old = parse(before + escape(word[...last]) + after).filter(\.isPlaceholder)
    // an odd { in front would make the new one's a {{
    if before.reversed().prefix(while: { $0 == "{" }).count % 2 == 1 { before += "{" }
    let used = Set(fields(old, clipboard: nil).map(\.name))
    let base = fieldName(value)
    var (name, n) = (base ?? "text1", 1)
    while used.contains(name) {
      n += 1
      name = "\(base ?? "text")\(n)"
    }
    after = "{input:\(name)}" + after
    guard parse(before + after).filter(\.isPlaceholder).count == old.count + 1 else { return nil }
    return (before + after, name, value)
  }
}

extension Template.Token {
  fileprivate var isPlaceholder: Bool { if case .text = self { false } else { true } }
}
