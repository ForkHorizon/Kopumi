// T23 (S15): one-time codes. Recognised at capture, stored as the code alone, unmasked, short-lived,
// never synced or indexed; offered first in the panel. Same rules as Android's Otp.kt, and
// protocol/vectors/classify.json ("otp") is the contract between them.
import Foundation
import SwiftUI

/// Apps whose short numbers are codes (SMS, mail, authenticators), on every platform.
let codeApps: Set<String> = [
  "com.apple.MobileSMS", "com.apple.mail", "com.authy.authy-mac",
  "com.google.android.apps.messaging", "com.google.android.gm",
  "com.samsung.android.messaging", "com.google.android.apps.authenticator2",
  "com.azure.authenticator", "com.authy.authy",
]

// ICU here, java.util.regex on Android: [0-9], not \d (ICU's \d takes any script's digits).
private func icu(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
  // literals that `--check` runs: a typo fails there at once
  do { return try NSRegularExpression(pattern: p, options: o) } catch {
    preconditionFailure("bad regex \(p): \(error)")
  }
}
private let strongCode = icu(#"^(?:[A-Z]{1,3}-)?[0-9]{4,8}\z|^[0-9]{3}[- ][0-9]{3}\z"#)
private let yearLike = icu(#"^(?:19|20)[0-9]{2}\z"#)
/// A code inside a message: not glued to letters, other digits, prices, versions or colours.
private let codeToken = icu(
  #"(?<![\p{L}\p{N}$€£₽¥+#/.,-])(?<![0-9][ -])(?:[A-Z]{1,3}-[0-9]{4,8}|[0-9]{3}[- ][0-9]{3}|[0-9]{4,8})"#
    + #"(?![\p{L}\p{N}€£₽¥%$]|[ .,:/-][0-9])"#)
private let codeKeyword = icu(
  #"(?<![\p{L}\p{N}])(?:code|passcode|verif|otp(?!\p{L})|pin(?!\p{L})|one[- ]time|код|пароль"#
    + #"|подтвержд|одноразов|bestätigungscode|código|codigo|kod)"#, .caseInsensitive)
/// "zip code", "promo code": the word before a keyword that makes it no code at all.
private let notCodeBefore = icu(
  #"(?:zip|postal|area|country|promo|discount|coupon|gift|error|status|source|qr|bar)[ -]?\z"#,
  .caseInsensitive)

/// What both platforms trim (Swift's and Kotlin's own whitespace sets differ).
private let codeTrim = CharacterSet(
  charactersIn: " \t\n\u{0B}\u{0C}\r\u{85}\u{A0}\u{2028}\u{2029}\u{3000}")

/// The one-time code in `text` as typed, or nil (then it's normal text).
/// Strong: the whole clip is a code: 6–8 digits, or 4–5 from a known code app. Message (≤ 300
/// UTF-16 units, no `= { }`): the token closest to a keyword, at most 40 characters away.
/// `maxLength`: T22's code chip looks into longer clips too.
func otpCode(_ text: String, sourceApp: String?, maxLength: Int = 300) -> String? {
  let s = text.trimmingCharacters(in: codeTrim)
  let ns = s as NSString
  let all = NSRange(location: 0, length: ns.length)
  if strongCode.firstMatch(in: s, range: all) != nil {
    let digits = s.count(where: \.isASCIIDigitChar)
    let ok = (6...8).contains(digits) || sourceApp.map(codeApps.contains) == true
    return ok && yearLike.firstMatch(in: s, range: all) == nil ? s : nil
  }
  guard ns.length <= maxLength, !s.contains(where: { "={}".contains($0) }) else { return nil }
  // Turkish İ/ı fold differently in ICU and Java: the same letters for both (UTF-16 length kept)
  let folded = s.replacingOccurrences(of: "\u{130}", with: "I")
    .replacingOccurrences(of: "\u{131}", with: "i")
  let keywords = codeKeyword.matches(in: folded, range: all).map(\.range).filter {
    let from = max(0, $0.location - 12)
    let before = ns.substring(with: NSRange(location: from, length: $0.location - from))
    let range = NSRange(location: 0, length: (before as NSString).length)
    return notCodeBefore.firstMatch(in: before, range: range) == nil
  }
  guard !keywords.isEmpty else { return nil }
  var best: (gap: Int, code: String)?
  for m in codeToken.matches(in: s, range: all) {
    let token = ns.substring(with: m.range)
    if yearLike.firstMatch(in: token, range: NSRange(location: 0, length: m.range.length)) != nil {
      continue
    }
    let gap = keywords.map { k in
      max(0, max(m.range.location - NSMaxRange(k), k.location - NSMaxRange(m.range)))
    }.min()!
    if gap <= 40, gap < best?.gap ?? .max { best = (gap, token) }
  }
  return best?.code
}

extension Character {
  fileprivate var isASCIIDigitChar: Bool { ("0"..."9").contains(self) }
}

/// "Code 482 913": 6 or 8 bare digits are grouped in halves, anything else shows as typed.
func otpLabel(_ code: String?) -> String {
  let c = code ?? ""
  guard [6, 8].contains(c.count), c.allSatisfy(\.isASCIIDigitChar) else { return "Code " + c }
  return "Code \(c.prefix(c.count / 2)) \(c.suffix(c.count / 2))"
}

extension Clip {
  /// A code still here and not pasted yet (pasted ones fade and go within 60 s).
  func isLiveCode(now: Int64) -> Bool {
    kind == .otp && !pasted && (expiresAt ?? .max) > now
  }
}

extension Store {
  static var otpTTL: Int64 { Prefs.otpTTL }
  static let pastedCodeTTL: Int64 = 60_000

  /// A code was pasted: it goes within 60 s (never later than it would have) and shows faded.
  func expireSoon(id: String, now: Int64 = nowMs()) throws {
    try run(
      """
      UPDATE clips SET expiresAt=min(coalesce(expiresAt, ?1), ?1),
        meta=json_set(CASE WHEN json_valid(meta) THEN meta ELSE '{}' END, '$.pasted', '1')
        WHERE id=?2 AND kind='otp' AND deleted=0
      """, [now + Self.pastedCodeTTL, id])
  }

  /// ⌘K: the code becomes a normal clip (indexed, synced, no expiry); a copy of it later stays one.
  func keep(id: String, now: Int64 = nowMs()) throws {
    var hash: String?
    try run("SELECT contentHash FROM clips WHERE id=? AND kind='otp' AND deleted=0", [id]) {
      hash = self.text($0, 0)
    }
    guard let hash else { return }
    try stamped(
      """
      UPDATE clips SET kind='text', sensitive=0, expiresAt=NULL, title=NULL, meta=NULL,
        enrichedAt=NULL, updatedAt=max(?1, updatedAt + 1), dirty=1 WHERE id=?2
      """, [id], now: now)
    try refreshSearchText(id: id)  // T26: a kept code is searchable
    try run("INSERT OR REPLACE INTO kv(key, value) VALUES(?,?)", [Self.notSecretKey(hash), "1"])
  }
}

extension PanelModel {
  /// Hold ⌘V with no query: a live code in the first 10 rows moves to row 0. This overrides T24's
  /// "row 0 = latest copy" while a code is live: the code you just got is what you paste next.
  /// Pins come first in every list, so the 10 rows are counted after them.
  static func codeFirst(_ clips: [Clip], now: Int64 = nowMs()) -> [Clip] {
    let pins = clips.prefix(while: \.pinned).count
    guard let i = clips.prefix(pins + 10).firstIndex(where: { $0.isLiveCode(now: now) }), i > 0
    else {
      return clips
    }
    var out = clips
    out.insert(out.remove(at: i), at: 0)
    return out
  }

  /// ⌘K on a code: keep it as a normal clip (it then syncs).
  func keepCode() {
    guard let c = selected, c.kind == .otp else { return }
    try? store.keep(id: c.id)
    Sync.shared?.kick()
    refresh()
    selection = clips.firstIndex { $0.id == c.id } ?? 0
  }

  /// A paste from the panel: this Mac used it last, and a code goes within 60 s.
  func used(_ clip: Clip) {
    try? store.touch(id: clip.id)
    if clip.kind == .otp { try? store.expireSoon(id: clip.id) }
  }
}

/// "4:12": what's left of a code's life.
func codeCountdown(_ ms: Int64) -> String {
  let s = max(0, Int((ms + 999) / 1000))
  return "\(s / 60):" + String(format: "%02d", s % 60)
}

/// The first code seen in the panel says once how codes behave (users lose code sync on purpose).
enum CodeHint {
  static let key = "otpHintShown"
  /// True only for the first preview of a code ever, so the caption shows once.
  @MainActor static var showing: String?
  @MainActor static func text(for id: String, defaults: UserDefaults = .standard) -> String? {
    if showing == nil, !defaults.bool(forKey: key) {
      defaults.set(true, forKey: key)
      showing = id
    }
    guard showing == id else { return nil }
    return "Codes stay on this device and delete themselves after \(Prefs.otpTTL / 60_000) min."
  }
}

/// A live code's row icon: a ring that empties as its TTL runs out. Ticks only inside a code row.
struct CodeRing: View {
  let clip: Clip

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { ctx in
      let left = Double((clip.expiresAt ?? 0) - Int64(ctx.date.timeIntervalSince1970 * 1000))
      let total = Double(clip.pasted ? Store.pastedCodeTTL : Store.otpTTL)
      ZStack {
        Circle().stroke(.secondary.opacity(0.3), lineWidth: 1.5)
        Circle().trim(from: 0, to: max(0, min(1, left / total)))
          .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round)).rotationEffect(.degrees(-90))
        Image(systemName: ClipKind.otp.symbol).font(.system(size: 7, weight: .semibold))
      }
      .frame(width: 14, height: 14)
      .accessibilityLabel("one-time code, deletes in \(codeCountdown(Int64(left)))")
    }
    .frame(width: 16)
  }
}

/// The selected code, large and unmasked, with its countdown.
struct CodePreview: View {
  let clip: Clip

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(clip.text ?? "").font(.system(size: 34, weight: .medium, design: .monospaced))
        .textSelection(.enabled)
      TimelineView(.periodic(from: .now, by: 1)) { ctx in
        let left = (clip.expiresAt ?? 0) - Int64(ctx.date.timeIntervalSince1970 * 1000)
        Text("Deletes in \(codeCountdown(left)) · never synced · ⌘K Keep")
          .foregroundStyle(Theme.muted)
      }
      if let hint = CodeHint.text(for: clip.id) {
        Text(hint).font(.system(size: 11)).foregroundStyle(Theme.muted)
      }
    }
  }
}
