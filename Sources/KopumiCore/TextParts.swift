// T22: the links, emails and phone numbers inside a text. The Mac's chips (SubItems.swift there) and
// the iPhone keyboard's rows (T42) use the same ones. Contract: protocol/vectors/subitems.json.
import Foundation

public struct SubItem: Equatable, Sendable {
  /// In chip order. `.code`: S15's one-time code in a recent message (T23), blurred until hovered.
  public enum Kind: CaseIterable, Sendable {
    case link, email, phone, code

    public var symbol: String {
      switch self {
      case .link: "link"
      case .email: "envelope"
      case .phone: "phone"
      case .code: ClipKind.otp.symbol
      }
    }
  }

  public let kind: Kind
  public let value: String

  public init(kind: Kind, value: String) { (self.kind, self.value) = (kind, value) }
}

/// Created once: an NSDataDetector is slow to make. Immutable, so safe from any thread.
private let partDetector = try? NSDataDetector(
  types: NSTextCheckingResult.CheckingType([.link, .phoneNumber]).rawValue)

/// Links are looked for in this many UTF-16 units of a text.
public let linkScanLimit = 20_000

/// Every link, email and phone number in `text` (its first 20k UTF-16 units), deduplicated, links
/// first. None when the only one is the whole clip (a plain URL clip needs no chip). `link`: what a
/// link is replaced with (the Mac takes trackers out).
public func textParts(
  _ text: String, sourceApp: String? = nil, link: (String) -> String = { $0 }
) -> [SubItem] {
  guard let d = partDetector else { return [] }
  let ns = text as NSString
  var scan = NSRange(location: 0, length: min(ns.length, linkScanLimit))
  if scan.length < ns.length {  // end at a space: a link or number cut by the limit isn't whole
    let space = ns.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: scan)
    scan.length = space.location == NSNotFound ? 0 : space.location
  }
  var found: [(item: SubItem, raw: String)] = []
  for m in d.matches(in: text, range: scan) {
    let raw = ns.substring(with: m.range)
    let scheme = m.url?.scheme?.lowercased()
    switch m.resultType {
    case .link where scheme == "mailto":
      let address = raw.replacing(/^mailto:/.ignoresCase(), with: "").split(separator: "?").first
      guard let address, !address.isEmpty else { continue }
      found.append((.init(kind: .email, value: String(address)), raw))
    // written with its scheme or www. (like Android's finder): a bare "example.com" is no chip
    case .link
    where ["http", "https"].contains(scheme) && raw.prefixMatch(of: /(?i)https?:\/\/|www\./) != nil:
      // sentence punctuation after a link isn't part of it (trimLinkEnd)
      let url = ns.substring(
        with: NSRange(
          location: m.range.location, length: trimLinkEnd(ns, m.range) - m.range.location))
      found.append((.init(kind: .link, value: link(url)), raw))
    case .link where scheme == "tel":
      let number = String(raw.dropFirst(4))
      if isPhone(number) { found.append((.init(kind: .phone, value: number), raw)) }
    case .phoneNumber where isPhone(raw):
      found.append((.init(kind: .phone, value: raw), raw))
    default: continue
    }
  }
  if found.count == 1, found[0].raw == text.trimmingCharacters(in: .whitespacesAndNewlines) {
    return []
  }
  var seen: Set<String> = []
  // a part that is a secret on its own (`user:pass@` in a link) never takes a chip slot
  let unique = found.map(\.item).filter {
    secretKind($0.value, sourceApp: sourceApp) == nil && seen.insert($0.value).inserted
  }
  return SubItem.Kind.allCases.flatMap { k in unique.filter { $0.kind == k } }
}

/// 7–15 digits, and not digits alone without a `+` (an order number or an id, as on Android).
private func isPhone(_ s: String) -> Bool {
  (7...15).contains(s.count(where: \.isNumber)) && !s.allSatisfy(\.isNumber)
}

/// Sentence punctuation after a link isn't part of it, nor an unbalanced `)` or `]`.
public func trimLinkEnd(_ s: NSString, _ r: NSRange) -> Int {
  func count(_ c: String, _ end: Int) -> Int {
    s.substring(with: NSRange(location: r.location, length: end - r.location)).count {
      String($0) == c
    }
  }
  var e = NSMaxRange(r)
  while e > r.location {
    let c = s.substring(with: NSRange(location: e - 1, length: 1))
    let unbalanced =
      (c == ")" && count("(", e) < count(")", e)) || (c == "]" && count("[", e) < count("]", e))
    guard ".,;:!?'*_~".contains(c) || unbalanced else { break }
    e -= 1
  }
  return e
}
