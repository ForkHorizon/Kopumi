// T48: is an AI fix proofread-sized? Only then may it replace the text without asking. Pure.
import Foundation
import KopumiCore
import NaturalLanguage

enum FixGate {
  struct Change: Equatable {
    var old: String
    var new: String
  }
  struct Verdict {
    var changes: [Change]
    /// False: a rewrite, or something that must not change did. Shown in the diff bubble instead.
    var small: Bool
  }

  static let maxChanged = 0.15  // share of tokens
  static let maxLength = 0.10  // share of characters

  static func isProofreadSized(_ original: String, _ fixed: String) -> Bool {
    check(original, fixed).small
  }

  static func check(_ original: String, _ fixed: String) -> Verdict {
    let a = tokens(original)
    let b = tokens(fixed)
    // the diff can't be cancelled: a full rewrite of a long text would burn seconds of CPU
    guard a.count <= Diff.tokenCap, b.count <= Diff.tokenCap else {
      return .init(changes: [], small: false)
    }
    let (changes, changed) = compare(a, b)
    let small =
      Double(changed) <= maxChanged * Double(a.count)
      && negations(original) == negations(fixed)
      && !changes.contains(where: isOtherWord)
      && Double(abs(original.count - fixed.count)) <= maxLength * Double(original.count)
      && fixedMarks(original) == fixedMarks(fixed)
      && blankLines(original) == blankLines(fixed)
      && facts(original) == facts(fixed)
      && sentences(original) == sentences(fixed)
      && sameLanguage(original, fixed)
      && Diff.driftedFacts(original: original, result: fixed).isEmpty  // names too
    return .init(changes: changes, small: small)
  }

  /// T28's tokens, with a word's own apostrophe kept inside it ("don't" is one word).
  static func tokens(_ s: String) -> [String] {
    func isWord(_ t: String) -> Bool { t.contains { $0.isLetter || $0.isNumber } }
    var out: [String] = []
    for t in Diff.tokens(s) {
      let t = String(t)
      if out.count > 1, isWord(t), isWord(out[out.count - 2]), ["'", "’"].contains(out.last) {
        out[out.count - 2] += out.removeLast() + t
      } else {
        out.append(t)
      }
    }
    return out
  }

  /// The runs that differ, in reading order, and how many tokens they cover (the larger side).
  private static func compare(_ a: [String], _ b: [String]) -> ([Change], Int) {
    var removed = Set<Int>()
    var added = Set<Int>()
    for change in b.difference(from: a) {
      switch change {
      case .remove(let i, _, _): removed.insert(i)
      case .insert(let i, _, _): added.insert(i)
      }
    }
    var out: [Change] = []
    var (i, j, changed) = (0, 0, 0)
    while i < a.count || j < b.count {
      let (fromI, fromJ) = (i, j)
      while removed.contains(i) { i += 1 }
      while added.contains(j) { j += 1 }
      if i > fromI || j > fromJ {
        changed += max(i - fromI, j - fromJ)
        out.append(Change(old: a[fromI..<i].joined(), new: b[fromJ..<j].joined()))
      }
      (i, j) = (i + 1, j + 1)  // one token both have
    }
    return (out, changed)
  }

  /// Line breaks, tabs, Markdown marks and emoji, in order: a fix never touches them.
  private static func fixedMarks(_ s: String) -> [Character] {
    s.filter { c in
      c.isNewline || "\t*_#`~[]|<>".contains(c)
        || c.unicodeScalars.contains {
          $0.properties.isEmojiPresentation || $0.value == 0xFE0F
            || ($0.properties.isEmoji && $0.value > 0x238C)
        }
    }.map { $0 }
  }

  private static func blankLines(_ s: String) -> [Bool] {
    s.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map { $0.allSatisfy(\.isWhitespace) }
  }

  /// Links, emails, code spans, @mentions and numbers, each with how often it's there.
  private static func facts(_ s: String) -> [String: Int] {
    Diff.exactFacts(s).reduce(into: [:]) { $0[$1.text, default: 0] += 1 }
  }

  /// "not", "never", "don't" (also typed "dont"): one more or less turns the meaning around.
  /// ponytail: one set for six languages: a word that means something else in another one only
  /// makes a fix ask first. No French "ne": adding the missing one is a usual fix. Any other
  /// language is left to the other rules.
  private static func negations(_ s: String) -> Int {
    tokens(s.lowercased()).filter {
      negative.contains($0.filter { $0 != "'" && $0 != "’" })
    }.count
  }
  private static let negative: Set<String> = [
    "not", "no", "never", "none", "nobody", "nothing", "nor", "without", "cannot", "dont",
    "doesnt", "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent", "wasnt",
    "werent", "hasnt", "havent", "hadnt", "mustnt", "neednt", "aint",
    // German
    "nicht", "nichts", "nie", "niemals", "niemand", "kein", "keine", "keinen", "keinem", "keiner",
    "keines", "ohne", "weder",
    // French
    "pas", "jamais", "rien", "aucun", "aucune", "sans",
    // Spanish
    "nunca", "jamás", "nada", "nadie", "ningún", "ninguno", "ninguna", "tampoco", "sin", "ni",
    // Polish ("nie" is above)
    "nic", "nigdy", "nikt", "żaden", "żadna", "żadne", "bez", "ani",
    // Russian
    "не", "нет", "ни", "никогда", "ничего", "никто", "нельзя", "без",
  ]

  /// "accept" → "reject": another word, not a spelling of the same one. Short words change
  /// freely ("is" → "are").
  private static func isOtherWord(_ c: Change) -> Bool {
    let (a, b) = (Array(c.old.lowercased()), Array(c.new.lowercased()))
    guard a.count > 4, b.count > 4, (a + b).allSatisfy(\.isLetter) else { return false }
    let diff = b.difference(from: a)
    return max(diff.removals.count, diff.insertions.count) * 2 >= max(a.count, b.count)
  }

  private static func sentences(_ s: String) -> Int {
    let t = NLTokenizer(unit: .sentence)
    t.string = s
    return t.tokens(for: s.startIndex..<s.endIndex).count
  }

  /// Unsure about either (a few words, or many typos) says nothing: the other rules decide.
  static func sameLanguage(_ a: String, _ b: String) -> Bool {
    func language(_ s: String) -> NLLanguage? {
      let r = NLLanguageRecognizer()
      r.processString(s)
      return r.languageHypotheses(withMaximum: 1).first { $0.value > 0.6 }?.key
    }
    guard let x = language(a), let y = language(b) else { return true }
    return x == y
  }

  /// "Fixed 5: teh→the, recieve→receive, a→an, +2 more · ⌘Z": the toast is the diff. At most
  /// three pairs, fewer when long words wouldn't leave room for the ⌘Z (one line, 460 pt).
  static func toast(_ changes: [Change], room: Int = 46) -> String {
    var pairs: [String] = []
    for p in changes.prefix(3).map(label) {
      guard pairs.isEmpty || (pairs + [p]).joined(separator: ", ").count <= room else { break }
      pairs.append(p)
    }
    if changes.count > pairs.count { pairs.append("+\(changes.count - pairs.count) more") }
    return "Fixed \(changes.count): " + pairs.joined(separator: ", ") + " · ⌘Z"
  }

  static func label(_ c: Change) -> String {
    func short(_ s: String) -> String {
      let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.count > 20 ? t.prefix(19) + "…" : t
    }
    switch (short(c.old), short(c.new)) {
    case (let a, let b) where a == b: return "spacing"
    case ("", let b): return "+" + b
    case (let a, ""): return "−" + a
    case (let a, let b): return a + "→" + b
    }
  }
}
