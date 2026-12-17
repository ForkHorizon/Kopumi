// T22 checks: subItems against protocol/vectors/subitems.json (the same file Android runs), the
// panel's chips, and type:url finding links inside a text.
import AppKit

private struct SubItemVector: Decodable {
  struct Item: Decodable {
    let kind: String
    let value: String
  }
  let `in`: String
  let out: [Item]
}

@MainActor
func checkSubItems() throws {
  let vectors = try vector("subitems.json", [SubItemVector].self)
  precondition(vectors.count >= 15, "subitems.json: \(vectors.count) vectors")
  for v in vectors {
    let got = subItems(v.in, clean: true).map { "\($0.kind) \($0.value)" }
    let want = v.out.map { "\($0.kind) \($0.value)" }
    precondition(got == want, "subItems(\(v.in.debugDescription)) = \(got), want \(want)")
  }
  // the link cleaner's toggle off: the link as written
  precondition(
    subItems("Read https://example.com/p?utm_source=x&id=2 now", clean: false)
      == [.init(kind: .link, value: "https://example.com/p?utm_source=x&id=2")])
  // only the first 20k characters are scanned
  let pad = String(repeating: "a ", count: LinkCleaner.scanLimit / 2)
  precondition(subItems(pad + "https://e.com/x mail e@x.com").isEmpty, "past the scan limit")
  precondition(subItems("https://e.com/x mail e@x.com " + pad).count == 2, "inside the limit")
  let cut =
    String(repeating: "a ", count: LinkCleaner.scanLimit / 2 - 5) + "https://e.com/abcdefghij"
  precondition(subItems(cut).isEmpty, "a link cut by the limit isn't whole: no chip")

  // ⌥1–3 and ⇧⌥1–3 only: ⌘1, ⌥⌘1, a typed 1 or ! and ⌃⌥1 are never a chip
  let opt: NSEvent.ModifierFlags = .option
  precondition(
    chipKey(code: 18, flags: opt)! == (0, false) && chipKey(code: 20, flags: opt)! == (2, false))
  precondition(chipKey(code: 19, flags: [.option, .shift])! == (1, true))
  for flags: NSEvent.ModifierFlags in [
    [], .command, .shift, [.command, .option], [.control, .option],
  ] {
    for code: UInt16 in [18, 19, 20] {
      precondition(chipKey(code: code, flags: flags) == nil, "\(code)")
    }
  }
  precondition(chipKey(code: 21, flags: opt) == nil && chipKey(code: 17, flags: opt) == nil)
  precondition(chipKey(code: 18, flags: [.option, .capsLock])! == (0, false), "caps lock ignored")

  // secrets, pictures and files: never any chip
  let message = "Meeting link: https://zoom.us/j/1 — call +1 415 555 0100 or mail bob@x.com"
  func clip(_ kind: ClipKind, sensitive: Bool = false) -> Clip {
    Clip(
      id: "c", kind: kind, text: message, title: nil, sourceApp: nil, sensitive: sensitive,
      lastUsedAt: 0)
  }
  precondition(subItems(of: clip(.text)).count == 3)
  precondition(subItems(of: clip(.text, sensitive: true)).isEmpty, "secret")
  precondition(subItems(of: clip(.image)).isEmpty && subItems(of: clip(.files)).isEmpty)
  // a clip marked "Not a secret" can still hold one: that part is never a chip
  let creds = Clip(
    id: "k", kind: .text, text: "repo https://bob:hunter2pass@git.example.com/x or mail bob@x.com",
    title: nil, sourceApp: nil, sensitive: false, lastUsedAt: 0)
  precondition(subItems(of: creds).map(\.kind) == [.email], "\(subItems(of: creds))")

  // ⌥ held: the chord shows with the chips, and alone when ⌥↩ changes nothing
  let plain = PastePlan(style: .plain, label: "plain text")
  precondition(heldHints(.option, plain: plain, chips: true)?.map(\.0) == ["⌥↩", "⌥1–3"])
  precondition(heldHints(.option, plain: nil, chips: true)?.map(\.0) == ["⌥1–3"])
  precondition(heldHints(.option, plain: nil, chips: false) == nil)

  try checkChipsPanel(message)
  try checkLinkInsideSearch()
}

/// The selected clip only, cached by id and secret flag; ⌥N pastes the part alone (the source moves
/// to the top, nothing stored); ⇧⌥N stores a new clip.
@MainActor
private func checkChipsPanel(_ message: String) throws {
  try withTempStore { store in
    try store.upsert(NewClip(kind: .text, text: message, contentHash: "m"), now: nowMs() - 2000)
    try store.upsert(NewClip(kind: .text, text: "no parts here", contentHash: "p"), now: nowMs())
    let model = PanelModel(store: store, embedder: Embedder())
    var closed = 0
    model.close = { closed += 1 }
    model.reset()
    precondition(model.selected?.text == "no parts here" && model.chips.isEmpty)
    precondition(model.subClip(0) == nil && !model.pasteSub(0, post: false), "no chip: typed")
    model.selection = 1
    precondition(model.chips.map(\.kind) == [.link, .email, .phone], "\(model.chips)")
    model.trust.chips?.items = [.init(kind: .email, value: "cached@x.com")]
    precondition(model.chips.first?.value == "cached@x.com", "not recomputed for the same clip")
    model.selection = 0
    precondition(model.chips.isEmpty)
    model.selection = 1
    precondition(model.chips.count == 3, "recomputed for the new clip")
    let part = model.subClip(0)
    precondition(
      part?.text == "https://zoom.us/j/1" && part?.id == model.selected?.id
        && part?.kind == .text && part?.sensitive == false, "⌥1: the link alone, the source's id")
    precondition(model.subClip(3) == nil)
    // ⌥1 (post: false: never a key event from checks): just the value, plain; nothing stored
    let pb = NSPasteboard(name: .init("kopumi-check-t22"))
    let saved = Paster.pasteboard
    Paster.pasteboard = pb
    defer {
      Paster.pasteboard = saved
      // leaks into later checks otherwise
      (Paster.recentWrites, Paster.lastWrite) = (EchoRing(), -1)
      pb.releaseGlobally()
    }
    let sourceId = model.selected!.id
    precondition(model.pasteSub(0, post: false) && closed == 1)
    precondition(
      pb.string(forType: .string) == "https://zoom.us/j/1" && pb.data(forType: .rtf) == nil)
    let recent = try store.recent(limit: 10)
    precondition(
      recent.count == 2 && recent.first?.id == sourceId, "⌥1 stores nothing, moves the source up")
    // ⇧⌥3: the phone becomes its own clip, on the pasteboard
    model.reset()
    model.selection = model.clips.firstIndex { $0.id == sourceId }!
    let id = model.keepSub(2)
    precondition(
      pb.string(forType: .string) == "+1 415 555 0100" && Paster.lastWrite == pb.changeCount)
    let kept = try store.clip(id: id!)
    precondition(
      kept?.text == "+1 415 555 0100" && kept?.kind == .phone, "\(String(describing: kept))")
    // ⌘U marks it a secret: no chips, ⌥N is the search field's; "Not a secret" keeps the id: back
    model.selection = model.clips.firstIndex { $0.id == sourceId }!
    model.toggleSecret()
    precondition(
      model.selected?.sensitive == true && model.chips.isEmpty && model.subClip(0) == nil)
    model.toggleSecret()
    precondition(model.selected?.sensitive == false && model.chips.count == 3, "unmarked: chips")
  }
}

/// `type:url` alone: real links first, then texts with a link inside, never a secret.
@MainActor
private func checkLinkInsideSearch() throws {
  try withTempStore { store in
    try store.upsert(NewClip(kind: .url, text: "https://a.com", contentHash: "u"), now: 1)
    try store.upsert(NewClip(kind: .text, text: "see https://b.com", contentHash: "t"), now: 2)
    try store.upsert(
      NewClip(kind: .text, text: "https://c.com sk-x", contentHash: "s", sensitive: true), now: 3)
    try store.upsert(NewClip(kind: .text, text: "nothing", contentHash: "n"), now: 4)
    try store.upsert(NewClip(kind: .files, text: "/tmp/http://x", contentHash: "f"), now: 4)
    try store.upsert(NewClip(kind: .code, text: "import httpx", contentHash: "c"), now: 4)
    let all = try store.search(SearchQuery("type:url"), limit: 10, now: 5).compactMap(\.text)
    precondition(all == ["https://a.com", "see https://b.com"], "\(all)")
    // with words, the kind filter stays exact
    let words = try store.search(SearchQuery("type:url https"), limit: 10, now: 5).compactMap(
      \.text)
    precondition(words == ["https://a.com"], "\(words)")
    let email = try store.search(SearchQuery("type:email"), limit: 10, now: 5)
    precondition(email.isEmpty)
  }
}
