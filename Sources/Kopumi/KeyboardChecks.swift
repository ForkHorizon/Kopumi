// T42 checks: the iPhone keyboard's ranking, spacing and undo (KopumiCore/KeyboardRank.swift).
import Foundation
import KopumiCore

private let now: Int64 = 1_800_000_000_000
private let minute: Int64 = 60_000

private func clip(
  _ id: String, _ text: String?, _ kind: ClipKind = .text, ago: Int64 = 60, secret: Bool = false
) -> Clip {
  Clip(id: id, kind: kind, text: text, sensitive: secret, lastUsedAt: now - ago * minute)
}

@MainActor
func checkKeyboardRank() throws {
  var pinned = clip("pin", "address", ago: 900)
  pinned.pinned = true
  let clips = [
    clip("note", "buy milk", ago: 1),
    clip("secret", "https://bob:hunter2pass@git.example.com", .url, ago: 2, secret: true),
    clip("long", "Notes: see https://b.com/x, mail ann@b.com or call +1 415 555 0100.", ago: 3),
    clip("url", "https://a.com", .url, ago: 40), clip("mail", "me@a.com", .email, ago: 50),
    clip("again", "it was https://a.com again", ago: 55),
    clip("tel", "+1 415 555 0199", .phone, ago: 60), pinned,
    clip("pic", nil, .image, ago: 70),
  ]
  func ids(_ f: FieldContext) -> [String] { rank(clips, field: f).map(\.id) }
  let plain = ["pin", "note", "secret", "long", "url", "mail", "again", "tel", "pic"]
  precondition(ids(.plain) == plain && ids(.code) == plain, "\(ids(.plain))")
  // The link from the prose has no comma; one that is a clip of its own isn't listed twice.
  precondition(ids(.url) == ["url", "long https://b.com/x"] + plain.filter { $0 != "url" })
  precondition(ids(.email) == ["mail", "long ann@b.com"] + plain.filter { $0 != "mail" })
  precondition(ids(.phone) == ["tel", "long +1 415 555 0100"] + plain.filter { $0 != "tel" })
  let part = rank(clips, field: .url)[1]
  precondition(part.isPart && part.clip.id == "long" && part.clip.text == "https://b.com/x")
  precondition(!matches(clips, .url).contains { $0.clip.id == "secret" }, "a secret never moves up")

  precondition(newest(clips)?.id == "note" && newest(Array(clips[1...]))?.id == "long", "secret")
  precondition(newest([clip("o", "482913", .otp, ago: 0, secret: true)]) == nil)
  func hero(_ f: FieldContext) -> String? {
    newest(clips, above: rank(clips, field: f), field: f)?.id
  }
  precondition(hero(.plain) == "note" && hero(.code) == "note")
  precondition(hero(.url) == nil && hero(.email) == nil, "what the field asks for comes first")
  let link = [clip("l", "https://c.com", .url, ago: 0), clips[0]]
  precondition(newest(link, above: rank(link, field: .url), field: .url)?.id == "l")
  precondition(newest(link, above: rank(link, field: .email), field: .email)?.id == "l", "no email")
  var used = clip("used", "old address", ago: 0)  // put in just now, copied long ago
  used.copiedAt = now - 300 * minute
  precondition(newest([used, clips[0]])?.id == "note", "a paste isn't a copy")
  used.lastUsedElsewhere = true
  precondition(newest([used, clips[0]])?.id == "used", "copied again on the Mac")
  checkFreshCode()
  checkSmartJoin()
  checkKeyboardUndo()
  try checkCutTexts()
  print("keyboard checks passed")
}

private func checkFreshCode() {
  var copied = clip("o", "482913", .otp, ago: 1, secret: true)
  copied.expiresAt = now + minute
  let message = clip("m", "Your code is 771200. Don't share it.", ago: 2)
  precondition(freshCode([message, copied], now: now)?.text == "482913")
  copied.pasted = true
  let next = freshCode([message, copied], now: now)
  precondition(next?.text == "771200" && next?.kind == .otp && next?.sensitive == true)
  precondition(freshCode([clip("n", "482913", ago: 1)], now: now)?.text == "482913")
  precondition(freshCode([clip("n", "482913", ago: 9)], now: now) != nil)
  precondition(freshCode([clip("n", "482913", ago: 11)], now: now) == nil, "11 minutes: too old")
  precondition(freshCode([clip("n", "482913", ago: -300)], now: now) == nil, "a clock far ahead")
  precondition(freshCode([clip("s", "482913", ago: 1, secret: true)], now: now) == nil, "secret")
  precondition(freshCode([clip("t", "buy milk", ago: 1)], now: now) == nil)
  var old = clip("k", "482913", ago: 0)
  old.copiedAt = now - 180 * minute
  precondition(freshCode([old], now: now) == nil, "put in just now, but an old number")
}

private func checkSmartJoin() {
  let cases: [(String?, String, String?, String)] = [
    (nil, "word", nil, "word"), ("", "word", "", "word"), ("see", "word", nil, " word"),
    ("see ", "word", nil, "word"), ("see\n", "word", nil, "word"), ("Hi,", "Ann", nil, " Ann"),
    ("see", " word", nil, " word"), ("see", ", and", nil, ", and"), ("(", "word", ")", "word"),
    ("see ", "word", "next", "word "), ("see ", "word ", "next", "word "),
    ("see", "word", " next", " word"), ("see ", "word", ", next", "word"), ("se", "X", "e", "X"),
    ("here:", "https://a.com", nil, " https://a.com"), ("https://a.com/", "path", nil, "path"),
    ("$", "25", nil, "25"), ("名前", "漢字", "です", "漢字"), ("see", "漢字", nil, "漢字"),
    ("see", "a\nb", "next", "a\nb"), ("list", "a\nb", " x", "\na\nb"), ("", "a\nb", "x", "a\nb\n"),
    ("слово", "ещё", nil, " ещё"), ("ok", "👍", nil, "👍"), ("x ", "a\r\nb", nil, "a\nb"),
    ("see", "", nil, ""),
  ]
  for (before, insert, after, want) in cases {
    let got = smartJoin(before: before, insert: insert, after: after)
    precondition(got == want, "\(before ?? "nil")|\(insert)|\(after ?? "nil") = \(got)")
  }
  precondition(smartJoin(before: "a", insert: "b", after: nil, field: .url) == "b")
  let address = smartJoin(before: "", insert: " https://a.com\n", after: "", field: .url)
  precondition(address == "https://a.com")
  precondition(smartJoin(before: "a", insert: "p w\r\n", after: "c", exact: true) == "p w\r\n")
}

private func checkKeyboardUndo() {
  precondition(undoCount("abc") == 3 && undoCount("👩‍👩‍👧‍👦🇺🇦") == 2 && undoCount("漢字かな") == 4)
  precondition(undoCount("e\u{301}\n") == 2 && undoCount("") == 0)
  precondition(undoCount("ที่") == 3 && undoCount("क्षि") == 4, "marks go one by one there")
  precondition(undoCount("क्\u{200D}ष") == 3, "a joiner isn't one more")
  precondition(canUndo(" word", before: "see word") && canUndo("a\nlast", before: "last"))
  precondition(canUndo("word\n", before: nil) && canUndo("word\n", before: ""), "a new line")
  precondition(!canUndo("word", before: nil) && !canUndo("word", before: ""), "another field")
  precondition(!canUndo("word", before: "see word and more"), "typed since")
}

/// The keyboard's list holds the beginning of long texts; a link at the end of it is whole or gone.
@MainActor
private func checkCutTexts() throws {
  try withTempStore { store in
    let long = String(repeating: "word ", count: 30) + "https://example.com/abcdef " + "tail"
    let id = try store.upsert(NewClip(kind: .text, text: long, contentHash: "l"), now: now)
    let cut = try store.prefixSearch(SearchQuery(""), limit: 5, now: now, textLimit: 160)
    precondition(cut.first?.text?.count == 149, "\(cut.first?.text?.count ?? 0)")
    precondition(matches(cut, .url).isEmpty)
    let one = try store.clip(id: id)
    precondition(one?.text == long, "one clip is whole")
    let whole = try store.prefixSearch(SearchQuery(""), limit: 5, now: now, textLimit: 4000)
    precondition(matches(whole, .url).map(\.clip.text) == ["https://example.com/abcdef"])
    // Under the limit in letters, over it in bytes: nothing is cut off.
    let cyrillic = String(repeating: "слово ", count: 20) + "https://example.com/z"
    try store.upsert(NewClip(kind: .text, text: cyrillic, contentHash: "c"), now: now)
    let full = try store.prefixSearch(SearchQuery(""), limit: 1, now: now, textLimit: 160)
    precondition(matches(full, .url).map(\.clip.text) == ["https://example.com/z"])
  }
}
