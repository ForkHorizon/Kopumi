// T21 checks: LinkCleaner against protocol/vectors/links.json (the same file Android runs).
import AppKit

private struct LinkVector: Decodable {
  let `in`: String
  let out: String?
  let removed: Int
}

@MainActor
func checkLinkCleaner() throws {
  let vectors = try vector("links.json", [LinkVector].self)
  precondition(vectors.count >= 25, "links.json: \(vectors.count) vectors")
  for v in vectors {
    let text = LinkCleaner.cleanText(v.in)
    precondition(text?.text == v.out, "cleanText \(v.in): \(text?.text ?? "nil")")
    precondition((text?.removed ?? 0) == v.removed, "removed \(v.in): \(text?.removed ?? 0)")
    // a lone link also goes through `clean` directly (what the url.clean action uses)
    let ns = v.in as NSString
    let found = LinkCleaner.finder!.matches(
      in: v.in, range: NSRange(location: 0, length: ns.length))
    guard found.count == 1, found[0].range.length == ns.length,
      LinkCleaner.trimEnd(ns, found[0].range) == ns.length
    else { continue }
    let url = LinkCleaner.clean(v.in)
    precondition(url?.url == v.out && (url?.removed.count ?? 0) == v.removed, "clean \(v.in)")
  }

  // Only the first 20k characters are scanned; the rest is kept as is.
  let pad = String(repeating: "a", count: LinkCleaner.scanLimit)
  let late = pad + " https://e.com/?fbclid=1"
  precondition(LinkCleaner.cleanText(late) == nil, "past the scan limit")
  precondition(
    LinkCleaner.cleanText("https://e.com/?fbclid=1 " + pad)?.text == "https://e.com/ " + pad)
  // up to 3 redirect rounds: a 4th wrapper is left (its own params still cleaned)
  var url = "https://example.com/?utm_source=x"
  for _ in 0..<4 {
    url =
      "https://slack-redir.net/link?url=" + url.addingPercentEncoding(
        withAllowedCharacters: .alphanumerics)!
  }
  let r = LinkCleaner.clean(url)
  precondition(
    r?.url.hasPrefix("https://slack-redir.net/link?url=") == true && r?.removed.count == 3)

  // forPaste: never a secret, a picture or files; off with the pref
  func clip(_ text: String, kind: ClipKind = .url, sensitive: Bool = false) -> Clip {
    Clip(
      id: "c", kind: kind, text: text, title: nil, sourceApp: nil, sensitive: sensitive,
      lastUsedAt: 0)
  }
  let dirty = "https://youtu.be/x?si=1"
  precondition(LinkCleaner.forPaste(clip(dirty), enabled: true)?.text == "https://youtu.be/x")
  precondition(LinkCleaner.forPaste(clip(dirty), enabled: false) == nil, "pref off")
  precondition(LinkCleaner.forPaste(clip(dirty, sensitive: true), enabled: true) == nil, "secret")
  precondition(LinkCleaner.forPaste(clip(dirty, kind: .files), enabled: true) == nil, "files")
  precondition(LinkCleaner.forPaste(clip(dirty, kind: .code), enabled: true) == nil, "code as is")

  // The tap's hop: whoever takes the gate first pastes; keys typed meanwhile wait behind the paste
  let gate = CleanGate()
  precondition(gate.take() && !gate.take(), "taken once")
  var q = ReplayQueue<String>()
  q.armEmpty()
  precondition(q.armed && !q.hold("⏎"), "keys wait for the cleaned paste")
  let steps = q.flush().map { if case .replay(let e) = $0 { e } else { "⌘V" } }
  precondition(steps == ["⌘V", "⏎"] && !q.armed && q.flush().isEmpty, "paste, then the keys")

  try checkLinkPastes()
}

/// Panel, tap and capture: the cleaned string lands, the original stays one chord away.
@MainActor
private func checkLinkPastes() throws {
  let pb = NSPasteboard(name: .init("kopumi-check-links"))
  let hud = UserDefaults(suiteName: "kopumi-check-links")!
  hud.removePersistentDomain(forName: "kopumi-check-links")
  let saved = (Paster.pasteboard, Paster.hudDefaults, Paster.onCleanWrite)
  defer {
    (Paster.pasteboard, Paster.hudDefaults, Paster.onCleanWrite) = saved
    Paster.cleanPending.withLock { $0 = nil }
    pb.releaseGlobally()
    hud.removePersistentDomain(forName: "kopumi-check-links")
  }
  let pref = UserDefaults.standard.object(forKey: Prefs.cleanLinksKey)
  defer { UserDefaults.standard.set(pref, forKey: Prefs.cleanLinksKey) }
  UserDefaults.standard.set(true, forKey: Prefs.cleanLinksKey)  // not the user's own setting
  Paster.pasteboard = pb
  Paster.hudDefaults = hud
  hud.set(3, forKey: "cleanedLinkHUDs")  // no toast windows from checks
  let dirty = "See https://www.youtube.com/watch?v=x&si=abc&utm_source=y now"
  let clean = "See https://www.youtube.com/watch?v=x now"
  let rich = Clip(
    id: "r", kind: .text, text: dirty, title: nil, sourceApp: nil, sensitive: false, lastUsedAt: 0)
  let blobs: [Blob] = [
    ("public.html", Data("<a href=\"https://www.youtube.com/watch?v=x&si=abc\">l</a>".utf8)),
    ("public.rtf", Data("{\\rtf1 x}".utf8)),
  ]
  // ↩: the cleaned string only; the rich blobs (dirty href) are dropped
  let n = Paster.paste(rich, blobs: blobs, target: "com.apple.TextEdit", post: false)
  precondition(n == 2 && pb.string(forType: .string) == clean, "cleaned paste")
  precondition(pb.data(forType: .html) == nil && pb.data(forType: .rtf) == nil, "no dirty href")
  // ⌥↩ / ⌥⌘N: the exact original text (plain)
  _ = Paster.paste(rich, blobs: blobs, target: "com.apple.TextEdit", forcePlain: true, post: false)
  precondition(pb.string(forType: .string) == dirty && pb.data(forType: .html) == nil, "original")
  // a secret is never rewritten
  let secret = Clip(
    id: "s", kind: .url, text: "https://e.com/?fbclid=1", title: nil, sourceApp: nil,
    sensitive: true, lastUsedAt: 0)
  precondition(Paster.paste(secret, blobs: [], post: false) == 0, "secret untouched")
  precondition(pb.string(forType: .string) == "https://e.com/?fbclid=1")

  // Quick ⌘V: the copy's cleaned text is written only while the pasteboard still holds that copy
  var wrote: Int?
  Paster.onCleanWrite = { wrote = $0 }
  pb.clearContents()
  pb.setString(dirty, forType: .string)
  Paster.cleanPending.withLock {
    $0 = .init(changeCount: pb.changeCount - 1, text: clean, removed: 2)
  }
  Paster.writeCleanPending(to: pb)
  precondition(pb.string(forType: .string) == dirty && wrote == nil, "stale: native paste")
  Paster.cleanPending.withLock { $0 = .init(changeCount: pb.changeCount, text: clean, removed: 2) }
  Paster.writeCleanPending(to: pb)
  precondition(pb.string(forType: .string) == clean && wrote == pb.changeCount, "tap write")
  precondition(Paster.lastWrite == pb.changeCount && Paster.cleanPending.withLock { $0 == nil })
  // the pref turned off after the copy: nothing written, and nothing left pending
  UserDefaults.standard.set(false, forKey: Prefs.cleanLinksKey)
  pb.clearContents()
  pb.setString(dirty, forType: .string)
  Paster.cleanPending.withLock { $0 = .init(changeCount: pb.changeCount, text: clean, removed: 2) }
  Paster.writeCleanPending(to: pb)
  precondition(pb.string(forType: .string) == dirty && Paster.cleanPending.withLock { $0 == nil })
  UserDefaults.standard.set(true, forKey: Prefs.cleanLinksKey)

  // The HUD: the first 3 times only
  hud.set(0, forKey: "cleanedLinkHUDs")
  precondition(
    [takeHUD(hud), takeHUD(hud), takeHUD(hud), takeHUD(hud)] == [true, true, true, false])

  try checkLinkCapture(pb, dirty: dirty, clean: clean)
}

/// Capture publishes the cleaned text for the tap; the panel's hints and caption.
@MainActor
private func checkLinkCapture(_ pb: NSPasteboard, dirty: String, clean: String) throws {
  try withTempStore { store in
    let w = Watcher(
      store: store, capturer: Capturer(store: try Store(path: ":memory:", deviceId: "c")))
    w.pasteboard = pb
    Paster.cleanPending.withLock { $0 = nil }
    let no = { false }
    w.publishCleanLink(
      pb.changeCount, NewClip(kind: .text, text: "plain words", contentHash: "a"), storedSecret: no)
    precondition(Paster.cleanPending.withLock { $0 == nil }, "no rule matched: nothing pending")
    w.publishCleanLink(
      pb.changeCount, NewClip(kind: .text, text: dirty, contentHash: "b", sensitive: true),
      storedSecret: no)
    precondition(Paster.cleanPending.withLock { $0 == nil }, "secret: nothing pending")
    w.publishCleanLink(
      pb.changeCount, NewClip(kind: .text, text: dirty, contentHash: "b"), storedSecret: { true })
    precondition(Paster.cleanPending.withLock { $0 == nil }, "stored as a secret (⌘U)")
    w.publishCleanLink(
      pb.changeCount - 1, NewClip(kind: .text, text: dirty, contentHash: "c"), storedSecret: no)
    precondition(Paster.cleanPending.withLock { $0 == nil }, "copy already replaced")
    w.publishCleanLink(
      pb.changeCount, NewClip(kind: .text, text: dirty, contentHash: "d"), storedSecret: no)
    precondition(
      Paster.cleanPending.withLock { $0?.text == clean && $0?.removed == 2 }, "published")

    // Panel: ↩ says links are cleaned, ⌥↩ says original; the caption count is cached by id
    let id = try store.upsert(
      NewClip(
        kind: .text, text: dirty, contentHash: "text:" + dirty,
        blobs: [("public.rtf", Data("x".utf8))]), now: 1)
    let model = PanelModel(store: store, embedder: Embedder())
    model.reset()
    model.selection = model.clips.firstIndex { $0.id == id } ?? 0
    precondition(
      model.trackers(model.clips[model.selection]) == 2 && model.trust.trackers["\(id) false"] == 2)
    precondition(
      model.pastePlans?.main.label == "links cleaned"
        && model.pastePlans?.plain?.label == "original", "panel hints: \(model.pastePlans!)")
  }
}

/// The real capture path: a stored copy publishes its cleaned link, the next copy clears it, and a
/// re-copy of a clip marked secret (⌘U) never does.
@MainActor
func checkLinkCaptureFlow() async throws {
  try await withTempStores { store, capturer in
    let pb = NSPasteboard(name: .init("kopumi-check-link-flow-\(UUID())"))
    let pref = UserDefaults.standard.object(forKey: Prefs.cleanLinksKey)
    defer {
      pb.releaseGlobally()
      Paster.cleanPending.withLock { $0 = nil }
      UserDefaults.standard.set(pref, forKey: Prefs.cleanLinksKey)
    }
    UserDefaults.standard.set(true, forKey: Prefs.cleanLinksKey)
    (Paster.recentWrites, Paster.lastWrite) = (EchoRing(), -1)  // earlier checks' own writes
    let w = Watcher(store: store, capturer: capturer)
    w.pasteboard = pb
    w.lastCount = pb.changeCount
    @MainActor func copy(_ t: String) async {
      pb.clearContents()
      pb.setString(t, forType: .string)
      w.tick()
      await w.settled()
    }
    let dirty = "https://youtu.be/x?si=1"
    await copy(dirty)
    precondition(
      Paster.cleanPending.withLock {
        $0?.changeCount == pb.changeCount && $0?.text == "https://youtu.be/x"
      },
      "a stored copy publishes its cleaned link")
    pb.clearContents()
    pb.setString("other", forType: .string)
    w.tick()  // any newer copy: the pending link is gone at once
    precondition(Paster.cleanPending.withLock { $0 == nil }, "cleared by the next copy")
    await w.settled()
    let id = try store.recent(limit: 5).first { $0.text == dirty }!.id
    _ = try store.setSecret(id: id, true)
    await copy(dirty)
    precondition(Paster.cleanPending.withLock { $0 == nil }, "⌘U secret copied again: untouched")
  }
}
