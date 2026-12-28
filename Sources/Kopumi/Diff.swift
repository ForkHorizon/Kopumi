// T28: word-level diff of an AI edit against its original, and "meaning drift" flags (facts the
// edit changed). Stdlib `CollectionDifference` plus NSDataDetector for links; pure and nonisolated.
import Foundation
import KopumiCore

enum Diff {
  enum Kind { case same, removed, added }
  struct Segment: Equatable {
    var kind: Kind
    var text: String
    var flagged = false  // holds a fact that may have changed (drift)
  }
  struct Result {
    var segments: [Segment]
    var keptRatio: Double  // share of the original's words kept
    var changes: Int
    var words: (before: Int, after: Int)
    var drifted: [String]  // facts of the original missing from the result
  }

  /// O(ND): longer texts aren't diffed.
  static let cap = 6_000
  /// And tokens: per-character scripts (CJK, Thai) make up to 6k tokens a side; the diff can't be
  /// cancelled midway, so a full rewrite of one would burn seconds of CPU.
  static let tokenCap = 3_000
  /// Below this share of kept words the result is a rewrite: no diff shown.
  static let minKept = 0.4

  /// CJK (and Thai, Lao, Burmese, Khmer): no spaces between words, so each character is a token.
  private static func isCJK(_ c: Character) -> Bool {
    c.unicodeScalars.first.map {
      (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value)
        || (0xF900...0xFAFF).contains($0.value) || (0x20000...0x2FA1F).contains($0.value)
        || (0x0E00...0x0EFF).contains($0.value) || (0x1000...0x109F).contains($0.value)
        || (0x1780...0x17FF).contains($0.value)
    } ?? false
  }
  private static func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }

  /// Words, and runs of whitespace/punctuation between them; CJK falls back to characters.
  static func tokens(_ s: String) -> [Substring] {
    var out: [Substring] = []
    var start = s.startIndex
    for i in s.indices.dropFirst() {
      let p = s[s.index(before: i)]
      let c = s[i]
      if isCJK(p) || isCJK(c) || isWord(p) != isWord(c) {
        out.append(s[start..<i])
        start = i
      }
    }
    if start < s.endIndex { out.append(s[start...]) }
    return out
  }

  /// Nil when either side is over `cap`.
  static func compute(_ a: String, _ b: String) -> Result? {
    guard a.count <= cap, b.count <= cap else { return nil }
    let ta = tokens(a)
    let tb = tokens(b)
    guard ta.count <= tokenCap, tb.count <= tokenCap else { return nil }
    var removed = Set<Int>()
    var inserted = Set<Int>()
    for change in tb.difference(from: ta) {
      switch change {
      case .remove(let o, _, _): removed.insert(o)
      case .insert(let o, _, _): inserted.insert(o)
      }
    }
    let lost = facts(missingFrom: a, in: b).map(\.range)  // marked in removed text
    // and in added text, unless the original had it in another case ("friday" → "Friday")
    let known = Set(
      ta.map { $0.lowercased() } + facts(a, strict: false).map { $0.text.lowercased() })
    let new = facts(missingFrom: b, in: a).filter { !known.contains($0.text.lowercased()) }
      .map(\.range)
    func touches(_ t: Substring, _ ranges: [Range<String.Index>]) -> Bool {
      ranges.contains { $0.overlaps(t.startIndex..<t.endIndex) }
    }
    var segs: [Segment] = []
    func add(_ kind: Kind, _ t: Substring, _ flagged: Bool) {
      if let last = segs.last, last.kind == kind, last.flagged == flagged {
        segs[segs.count - 1].text += t
      } else {
        segs.append(Segment(kind: kind, text: String(t), flagged: flagged))
      }
    }
    var (i, j, kept, changes, inChange) = (0, 0, 0, 0, false)
    while i < ta.count || j < tb.count {
      if i < ta.count, removed.contains(i) || j >= tb.count {
        add(.removed, ta[i], touches(ta[i], lost))
        i += 1
      } else if j < tb.count, inserted.contains(j) || i >= ta.count {
        add(.added, tb[j], touches(tb[j], new))
        j += 1
      } else {
        let word = ta[i].contains(where: isWord)
        if word { kept += 1 }
        add(.same, ta[i], false)
        (i, j) = (i + 1, j + 1)
        if word { inChange = false }  // spaces between two edits don't split the change
        continue
      }
      if !inChange { changes += 1 }
      inChange = true
    }
    let before = ta.count { $0.contains(where: isWord) }
    let after = tb.count { $0.contains(where: isWord) }
    return Result(
      segments: segs, keptRatio: before == 0 ? (a == b ? 1 : 0) : Double(kept) / Double(before),
      changes: changes, words: (before, after), drifted: driftedFacts(original: a, result: b))
  }

  // MARK: meaning drift

  private static let link = try? NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue)

  /// Numbers, URLs, emails, @mentions, code spans and proper nouns: `strict` skips capitalized words
  /// at the start of a sentence or line (a capital there says nothing).
  static func facts(_ s: String, strict: Bool) -> [(text: String, range: Range<String.Index>)] {
    var out = exactFacts(s)
    func take(_ r: Range<String.Index>) {
      guard !out.contains(where: { $0.range.overlaps(r) }) else { return }
      out.append((String(s[r]), r))
    }
    let capital = (try? Regex(#"\b\p{Lu}[\p{L}\p{N}'’-]*"#)).map { s.ranges(of: $0) } ?? []
    for r in capital {
      let w = s[r]
      if w.count < 2 || w.hasPrefix("I'") || w.hasPrefix("I’") { continue }  // I, I'll, I’m
      let before = s[..<r.lowerBound].last { !$0.isWhitespace || $0.isNewline }  // "\r\n" is one
      if strict, before.map({ $0.isNewline || ".!?:-•*\"“(".contains($0) }) ?? true { continue }
      take(r)
    }
    return out.sorted { $0.range.lowerBound < $1.range.lowerBound }  // in reading order
  }

  /// Without the capitalized words: what no edit may change at all (T48's gate). An earlier kind
  /// claims its range first (links come first, so an email's @ is never a mention).
  static func exactFacts(_ s: String) -> [(text: String, range: Range<String.Index>)] {
    var out: [(text: String, range: Range<String.Index>)] = []
    func take(_ r: Range<String.Index>) {
      guard !out.contains(where: { $0.range.overlaps(r) }) else { return }
      out.append((String(s[r]), r))
    }
    let all = NSRange(s.startIndex..., in: s)
    for m in link?.matches(in: s, range: all) ?? [] { Range(m.range, in: s).map(take) }  // + emails
    let kinds = [#"`[^`\n]+`"#, #"@\w(?:[\w.-]*\w)?"#, #"\d[\d.,]*\d|\d"#].compactMap {
      try? Regex($0)
    }
    for re in kinds { for r in s.ranges(of: re) { take(r) } }
    return out
  }

  /// Facts of `a` (strict) that `b` doesn't have, counted per occurrence.
  static func facts(missingFrom a: String, in b: String) -> [(
    text: String, range: Range<String.Index>
  )] {
    var bag = [String: Int]()
    for f in facts(b, strict: false) { bag[f.text, default: 0] += 1 }
    return facts(a, strict: true).filter {
      guard let n = bag[$0.text], n > 0 else { return true }
      bag[$0.text] = n - 1
      return false
    }
  }

  /// "1 fact may have changed": advisory, never blocks the paste.
  static func driftLabel(_ n: Int) -> String { "\(n) fact\(n == 1 ? "" : "s") may have changed" }

  /// Advisory only ("may have changed"): a reformatted date or a reordered list can show here.
  static func driftedFacts(original: String, result: String) -> [String] {
    var seen = Set<String>()
    return facts(missingFrom: original, in: result).map(\.text).filter { seen.insert($0).inserted }
  }
}
