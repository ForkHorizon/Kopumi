// T42: what the iPhone keyboard offers for the field it is over, and how a clip is put in there. All of
// it pure: the keyboard itself is in KopumiIOS (Keyboard/).
import Foundation

/// What the text field asks for.
public enum FieldContext: Sendable {
  case plain, url, email, phone, code

  fileprivate var wants: (whole: ClipKind, part: SubItem.Kind)? {
    switch self {
    case .url: (.url, .link)
    case .email: (.email, .email)
    case .phone: (.phone, .phone)
    case .plain, .code: nil
    }
  }
}

public struct KeyboardRow: Identifiable, Sendable {
  public let id: String
  public let clip: Clip
  /// A link, email or number from inside the clip `clip.id`: goes in alone.
  public let isPart: Bool

  public init(id: String, clip: Clip, isPart: Bool) {
    (self.id, self.clip, self.isPart) = (id, clip, isPart)
  }
}

/// The clips for a field: what it asks for first (whole clips, then the ones inside longer texts),
/// then pinned, then the newest. A secret is never moved up.
public func rank(_ clips: [Clip], field: FieldContext) -> [KeyboardRow] {
  let sorted = clips.sorted {
    $0.pinned != $1.pinned ? $0.pinned : $0.lastUsedAt > $1.lastUsedAt
  }
  let first = matches(sorted, field)
  let shown = Set(first.map(\.id))
  return first
    + sorted.filter { !shown.contains($0.id) }.map { .init(id: $0.id, clip: $0, isPart: false) }
}

/// Only what `field` asks for; nothing for a plain one.
public func matches(_ clips: [Clip], _ field: FieldContext) -> [KeyboardRow] {
  guard let wants = field.wants else { return [] }
  let open = clips.filter { !$0.sensitive }
  let whole = open.filter { $0.kind == wants.whole }
  var seen = Set(whole.map { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) })
  var rows = whole.map { KeyboardRow(id: $0.id, clip: $0, isPart: false) }
  for c in open where ![wants.whole, .image, .files].contains(c.kind) {
    for p in textParts(c.text ?? "", sourceApp: c.sourceApp)
    where p.kind == wants.part && seen.insert(p.value).inserted {
      let part = c.carrying(p.value, kind: wants.whole, sensitive: false)
      rows.append(.init(id: c.id + " " + p.value, clip: part, isPart: true))
    }
  }
  return rows
}

/// "Just now", above `rows`: the newest clip of any device; never a secret or a code. Nil if the rows
/// start with something else that `field` asks for: that comes first.
public func newest(_ clips: [Clip], above rows: [KeyboardRow] = [], field: FieldContext = .plain)
  -> Clip?
{
  let clip = clips.filter { !$0.sensitive }.max { $0.newAt < $1.newAt }
  if let top = rows.first, top.id != clip?.id, top.clip.kind == field.wants?.whole { return nil }
  return clip
}

/// The newest one-time code that came in the last 10 minutes, as a code: a copied one that wasn't
/// pasted yet, or one in a message from another device.
public func freshCode(_ clips: [Clip], now: Int64) -> Clip? {
  // both ways: another device's clock may be ahead
  clips.filter { abs(now - $0.newAt) < 10 * 60_000 }
    .sorted { $0.newAt > $1.newAt }.lazy
    .compactMap { c in
      if c.kind == .otp { return c.isLiveCode(now: now) ? c : nil }
      guard !c.sensitive, ![.image, .files].contains(c.kind),
        let code = otpCode(c.text ?? "", sourceApp: c.sourceApp)
      else { return nil }
      return c.carrying(code, kind: .otp, sensitive: true)
    }.first
}

// MARK: putting it in

/// The text to insert between `before` and `after` (nil: the app doesn't say). In a plain field it is
/// set apart from the words around it; anywhere else, and for a secret, it goes in as it is.
public func smartJoin(
  before: String?, insert: String, after: String?, field: FieldContext = .plain,
  exact: Bool = false
) -> String {
  if exact { return insert }
  // One line break is one press of ⌫ everywhere.
  let text = insert.replacingOccurrences(of: "\r\n", with: "\n")
  // A line break at the end would press Return in an address bar.
  guard field == .plain else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
  guard let first = text.first, let last = text.last else { return text }
  let (left, right) = (before?.last, after?.first)
  if let left, let right, isWord(left), isWord(right) { return text }  // inside a word
  let gap = text.contains("\n") ? "\n" : " "
  var out = text
  if let left, isWord(left) || ".,;:!?)]}»”…".contains(left), opens(first) { out = gap + out }
  if let right, isWord(right), isWord(last) || ".,;:!?)]}»”…".contains(last) { out += gap }
  return out
}

/// A letter or digit of a script that puts spaces between words.
private func isWord(_ c: Character) -> Bool {
  guard c.isLetter || c.isNumber, let u = c.unicodeScalars.first else { return false }
  switch u.value {
  case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF: return false  // Thai, Lao, Burmese, Khmer
  // CJK and kana
  case 0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x3FFFF: return false
  default: return true
  }
}

/// Starts something new, so it needs a space after a word: not punctuation that belongs to it.
private func opens(_ c: Character) -> Bool {
  isWord(c) || "([{«“\"'@#$€£+/~<*_-".contains(c)
}

/// How many times ⌫ takes `inserted` out again: once a character, but in scripts that write vowels and
/// tones as marks (Hebrew, Arabic, Indic, Thai…) iOS takes one mark at a time (a zero-width
/// joiner goes with the one before it).
public func undoCount(_ inserted: String) -> Int {
  inserted.reduce(0) { n, c in
    switch c.unicodeScalars.first!.value {
    case 0x0590...0x109F, 0x1780...0x18AF, 0xA800...0xABFF:
      n + c.unicodeScalars.count { $0 != "\u{200D}" }
    default: n + 1
    }
  }
}

/// False if what stands before the cursor is no longer `inserted`: ⌫ would take something else. The
/// app may tell only the last line of it: nothing at all is right only after a line break.
public func canUndo(_ inserted: String, before: String?) -> Bool {
  guard let before, !before.isEmpty else {
    return inserted.last?.isNewline == true
  }
  return before.hasSuffix(inserted) || inserted.hasSuffix(before)
}
