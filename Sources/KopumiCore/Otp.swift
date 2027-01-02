// T23 (S15): one-time codes. Recognised at capture, stored as the code alone, unmasked, short-lived,
// never synced or indexed. Same rules as Android's Otp.kt, and protocol/vectors/classify.json ("otp")
// is the contract between them. The panel's part is OtpPanel.swift in the Mac app.
import Foundation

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
/// A code inside a message: not glued to letters, other digits, prices, versions or colours, and
/// not a count ("4821 lines").
private let codeToken =
  #"(?<![\p{L}\p{N}$€£₽¥+#/.,-])(?<![0-9][ -])([A-Z]{1,3}-[0-9]{4,8}|[0-9]{3}[- ][0-9]{3}|[0-9]{4,8})"#
  + #"(?![\p{L}\p{N}€£₽¥%$]|[ .,:/-][0-9]|[ \u00A0](?:lines?|loc|rows?|files?|bytes?|[kmgt]b|chars?"#
  + #"|characters?|words?|tokens?|users?|people|items?|times|points?|mm|cm|km|kg|ms|usd|eur|gbp|pln"#
  + #"|rub|uah|строк\p{L}*|файл\p{L}*|символ\p{L}*|руб\p{L}*|linii|zł)(?![\p{L}\p{N}])"#
  + #"|[ ]for (?:[$€£]|[0-9]{1,3} ?%))"#
/// The words for a code, whole words only: "codebase", "verified" or "Kodak" say nothing, and a "zip
/// code" or "promo code" is none.
private let codeWord =
  #"(?<![\p{L}\p{N}])(?<!(?:zip|postal|area|country|promo|discount|coupon|gift|error|status|source"#
  + #"|qr|bar|exit|exited with|return|response|http|region|dial|dialing|product|item|voucher"#
  + #"|referral|tax|building|dress|colou?r|sort|swift|branch|class|module)[ -]?)"#
  + #"(?:one[- ]time (?:code|password|passcode|pin)|(?:pass)?code|otp"#
  + #"|pin(?:[- ]?(?:code|код|kod))?|код|пароль|kod"#
  + #"|(?:bestätigungs|sicherheits|verifizierungs|anmelde|zugangs|einmal)code|c[oó]digo|codice)"#
  + #"(?![\p{L}\p{N}])"#
private let codeSpace = #"[ \t\r\n\u00A0]"#
/// "your code: 4829", "code 4829", "код подтверждения 4829"; after "code for X" / "code to sign in"
/// only with a real link (`:`, "is"); "your code. 4829" when it ends there. A number that is merely
/// near the word is not a code: "Code review for ticket 48213".
private let codeAfterWord = icu(
  codeWord
    + #"(?: \([\p{L}0-9 ]{2,30}\)| (?:подтвер|підтвер|доступ|безопасн|вход|авториз|проверк|weryfikac"#
    + #"|autoryz|potwierdz|dostęp)\p{L}*(?: [а-яё]{3,16}(?=:))?| d[ei] \p{L}{4,16})?"#
    + #"(?:(?: (?:for|to|from|with|on|at|для|от|в|do|para|de|für|zum|zur|per|pour|expires"#
    + #"|valid|действителен|gilt|ważny)(?![\p{L}\p{N}])"#
    + #"[^.!?:\n=]{1,40}?)?"# + codeSpace
    + #"{0,2}(?::|[—–-](?= )|(?:is|es|ist|lautet|est(?: le)?|è|é|jest|это)(?![\p{L}\p{N}]):?"#
    + #"|(?<=kod|jny|cji) to(?![\p{L}\p{N}])"#
    + #"|(?<=(?:your|ваш|twój|ihr|dein)[^.!?:\n]{0,20} (?:code|код|kod))\."#
    + #"(?=[ \t\r\n]{1,4}[A-Z0-9 -]{4,12}\.?\z)))?"# + codeSpace
    + #"{0,4}[*"'«“]{0,2}"# + codeToken,
  .caseInsensitive)
/// "4829 is your Google code", "4829 — ваш код", "4829 is the OTP".
private let codeBeforeWord = icu(
  codeToken + #"[*"'»”]{0,2}"# + codeSpace
    + #"{0,2}(?:(?:(?:is|es|ist|est|è|é|to|jest|это|[—–-])"# + codeSpace
    + #"{0,2})?(?:your|ваш|твой|tu|su|seu|twój|ihr|dein|votre|il tuo)(?![\p{L}\p{N}])"#
    + #"[^.!?:\n0-9]{0,40}?"#
    + codeSpace + "|(?:is(?: the)?|[—–-])" + codeSpace + "(?=otp|one|код|пароль|kod))" + codeWord
    + #"(?![ -](?:review|base|change|freeze|style|path|block|coverage|owner|quality|snippet|sample"#
    + #"|example|page|smell|generat|comment|cleanup|sign))"#,
  .caseInsensitive)
/// "Use 482913 to verify your account": six digits or more, since nothing says "code" ("Use 8443 to
/// log in to the console").
private let codeToUse = icu(
  #"(?<![\p{L}\p{N}])(?:use|enter|type|введите|используйте|wpisz|użyj)"# + codeSpace
    + "(?=[0-9]{6}|[0-9]{3}[- ]|[A-Z]{1,3}-)" + codeToken + codeSpace
    + "(?:to|as|for|для|чтобы|aby)" + codeSpace + #"[^.!?\n0-9]{0,20}?"#
    + #"(?:verif|confirm|log[ -]?in|sign[ -]?in|authent|activat|вход|войти|подтвер|zalogow|potwierdz)"#,
  .caseInsensitive)
/// The prefix is capitals ("G-4829"); the patterns above ignore case.
private let typedCode = icu(#"^(?:[A-Z]{1,3}-)?[0-9 -]+\z"#)

/// What both platforms trim (Swift's and Kotlin's own whitespace sets differ).
private let codeTrim = CharacterSet(
  charactersIn: " \t\n\u{0B}\u{0C}\r\u{85}\u{A0}\u{2028}\u{2029}\u{3000}")

/// The one-time code in `text` as typed, or nil (then it's normal text).
/// Strong: the whole clip is a code: 6–8 digits, or 4–5 from a known code app. Message (≤ 300
/// UTF-16 units, no `= { }`): a number that the sentence itself calls a code.
/// `maxLength`: T22's code chip looks into longer clips too.
public func otpCode(_ text: String, sourceApp: String?, maxLength: Int = 300) -> String? {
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
  for pattern in [codeAfterWord, codeBeforeWord, codeToUse] {
    for m in pattern.matches(in: folded, range: all) {
      let code = ns.substring(with: m.range(at: 1))
      let range = NSRange(location: 0, length: m.range(at: 1).length)
      if yearLike.firstMatch(in: code, range: range) == nil,
        typedCode.firstMatch(in: code, range: range) != nil
      {
        return code
      }
    }
  }
  return nil
}

extension Character {
  fileprivate var isASCIIDigitChar: Bool { ("0"..."9").contains(self) }
}

/// "Code 482 913": 6 or 8 bare digits are grouped in halves, anything else shows as typed.
public func otpLabel(_ code: String?) -> String {
  let c = code ?? ""
  guard [6, 8].contains(c.count), c.allSatisfy(\.isASCIIDigitChar) else { return "Code " + c }
  return "Code \(c.prefix(c.count / 2)) \(c.suffix(c.count / 2))"
}

extension Clip {
  /// A code still here and not pasted yet (pasted ones fade and go within 60 s).
  public func isLiveCode(now: Int64) -> Bool {
    kind == .otp && !pasted && (expiresAt ?? .max) > now
  }
}

extension Store {
  public static let otpMinutesKey = "otpMinutes"
  public static var otpTTL: Int64 { minutes(otpMinutesKey, 5) }
  /// Settings › Recognise one-time codes (on unless switched off).
  public static let otpDetectKey = "otpDetect"
  static var otpDetect: Bool { UserDefaults.standard.object(forKey: otpDetectKey) as? Bool ?? true }
  public static let pastedCodeTTL: Int64 = 60_000

  /// A code was pasted: it goes within 60 s (never later than it would have) and shows faded.
  public func expireSoon(id: String, now: Int64 = nowMs()) throws {
    try run(
      """
      UPDATE clips SET expiresAt=min(coalesce(expiresAt, ?1), ?1),
        meta=json_set(CASE WHEN json_valid(meta) THEN meta ELSE '{}' END, '$.pasted', '1')
        WHERE id=?2 AND kind='otp' AND deleted=0
      """, [now + Self.pastedCodeTTL, id])
  }

  /// ⌘K: the code becomes a normal clip (indexed, synced, no expiry); a copy of it later stays one.
  public func keep(id: String, now: Int64 = nowMs()) throws {
    var code: (text: String?, hash: String)?
    try run(
      "SELECT text, contentHash, sealed FROM clips WHERE id=? AND kind='otp' AND deleted=0", [id]
    ) { code = self.content($0, text: 0, hash: 1, sealed: 2) }
    guard let hash = code?.hash, let text = code?.text else { return }
    try freeHash(hash, for: id, sync: true)
    try stamped(
      """
      UPDATE clips SET kind='text', text=?3, contentHash=?4, sealed=NULL, sensitive=0,
        expiresAt=NULL, title=NULL, meta=NULL,
        enrichedAt=NULL, updatedAt=max(?1, updatedAt + 1), dirty=1 WHERE id=?2
      """, [id, text, hash], now: now)
    try refreshSearchText(id: id)  // T26: a kept code is searchable
    try run("INSERT OR REPLACE INTO kv(key, value) VALUES(?,?)", [Self.notSecretKey(hash), "1"])
  }
}
