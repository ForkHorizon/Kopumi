// T32 in the panel: ⌥M toggles Markdown for the selected clip, the preview shows what lands, a
// browser site remembers the choice after two picks, and "Copy as Markdown". Kept out of
// PanelModel/PanelView so they stay small.
import AppKit

struct MarkdownState {
  /// ⌥M pressed on this clip: its Markdown is on or off, whatever the default.
  var toggle: (id: String, on: Bool)?
  /// Conversions by clip id, made off the main thread (nil inside: nothing worth offering).
  var done: [String: MarkdownResult?] = [:]
  var loading: Set<String> = []
  /// The focused page's host when ↩ pastes into a browser (read once per open).
  var host: String?
  var hostRead = false
}

extension PanelModel {
  /// ⌥M for the selected clip: its offer, whether it's on and what it pastes; nil until the
  /// conversion is ready and changes something.
  var markdown: (offer: MarkdownOffer, on: Bool, result: MarkdownResult)? {
    guard let c = selected, let o = offer(c), case let r?? = md.done[c.id] else { return nil }
    return (o.offer, md.toggle?.id == c.id ? md.toggle!.on : o.on, r)
  }

  /// ⌥M's hint, only when it would change what lands.
  var markdownHint: String? {
    guard let m = markdown else { return nil }
    return switch (m.offer, m.on) {
    case (.toMarkdown, false): "Markdown"
    case (.toMarkdown, true): "No Markdown"
    case (.toRich, false): "Format Markdown"
    case (.toRich, true): "Keep Markdown text"
    }
  }

  private func offer(_ c: Clip) -> (offer: MarkdownOffer, on: Bool)? {
    let target = targetBundle
    return markdownOffer(
      for: c, target: target, remembered: MarkdownSites.remembered(target, md.host))
  }

  /// ⌥M: false when there's nothing to toggle (the key is then typed).
  func toggleMarkdown() -> Bool {
    guard let c = selected, let m = markdown else { return false }
    md.toggle = (c.id, !m.on)
    return true
  }

  /// Converts the selected clip for its target, once per open, off the main thread (the blobs are
  /// read on the Capturer's connection). Checks and snapshots have no Capturer: right here.
  func prepareMarkdown() {
    guard let c = selected, md.done[c.id] == nil, !md.loading.contains(c.id), let o = offer(c)
    else { return }
    let (id, text, kind, clean) = (c.id, c.text ?? "", c.kind, Prefs.cleanLinksOnPaste)
    guard let capturer = Capturer.shared else {
      let blobs = o.offer == .toMarkdown ? (try? store.blobs(id: id)) ?? [] : []
      md.done[id] = convertForPaste(
        o.offer, text: text, kind: kind, blobs: blobs, cleanLinks: clean)
      return
    }
    md.loading.insert(id)
    let gen = shown
    Task {
      let blobs = o.offer == .toMarkdown ? await capturer.richBlobs(id: id) : []
      let r = await onBigStack {
        convertForPaste(o.offer, text: text, kind: kind, blobs: blobs, cleanLinks: clean)
      }
      guard gen == shown else { return }  // reopened meanwhile: the state was reset
      md.loading.remove(id)
      md.done[id] = r
    }
  }

  /// What ↩ writes for `clip`: its Markdown variant when ⌥M is on, else the clip as is. Not
  /// converted yet (a quick ⌘N, ↩ right away): converted now up to 100 KB, bigger pastes as before.
  /// A browser site learns an explicit choice.
  func markdownPaste(_ clip: Clip, _ blobs: [Blob]) -> (Clip, [Blob]) {
    if !md.hostRead, let app = target, MarkdownSites.known(app.bundleIdentifier) {
      // the async read hasn't landed: ≤ 0.2 s now
      (md.host, md.hostRead) = (webHost(pid: app.processIdentifier), true)
    }
    guard let o = offer(clip) else { return (clip, blobs) }
    let toggled = md.toggle?.id == clip.id
    let on = toggled ? md.toggle!.on : o.on
    let small =
      blobs.allSatisfy { $0.data.count <= 100_000 } && (clip.text?.utf8.count ?? 0) <= 100_000
    let r =
      on
      ? md.done[clip.id]
        ?? (small
          ? convertForPaste(
            o.offer, text: clip.text ?? "", kind: clip.kind, blobs: blobs,
            cleanLinks: Prefs.cleanLinksOnPaste) : nil) : nil
    if toggled, o.offer == .toMarkdown, let b = targetBundle, browserApps.contains(b),
      let h = md.host
    {
      MarkdownSites.picked(b, h, on: on)
    }
    return r.map { markdownVariant(clip, $0) } ?? (clip, blobs)
  }

  /// After a reopen: reads the focused page's host when the target is a browser.
  func readWebHost() {
    guard let app = target, let b = app.bundleIdentifier, browserApps.contains(b) else { return }
    let (pid, gen) = (app.processIdentifier, shown)
    Task {
      let host = await Task.detached(priority: .userInitiated) { webHost(pid: pid) }.value
      if gen == shown { (md.host, md.hostRead) = (host, true) }
    }
  }

  /// The action: the clip's Markdown on the clipboard (stored like any copy), whether or not it
  /// adds structure.
  func copyAsMarkdown(_ clip: Clip) {
    let (id, text, kind, clean) = (clip.id, clip.text ?? "", clip.kind, Prefs.cleanLinksOnPaste)
    let store = store
    Task {
      let blobs = await Capturer.shared?.richBlobs(id: id) ?? (try? store.blobs(id: id)) ?? []
      let md = await onBigStack {
        clipToMarkdown(text: text, kind: kind, blobs: blobs, cleanLinks: clean)
      }
      guard let md else {
        error = "Couldn't convert this clip to Markdown."
        return
      }
      let pb = Paster.pasteboard
      pb.clearContents()
      pb.setString(md, forType: .string)
      if isOpen() { close() }
      Toast.show(text: "Copied as Markdown")
    }
  }
}

extension MarkdownResult {
  /// The preview's text: the Markdown that lands, or the source that becomes formatted text.
  var preview: String {
    switch self {
    case .markdown(let md): md
    case .rich(_, _, let text): text
    }
  }
  var note: String {
    switch self {
    case .markdown: "Pastes as Markdown · ⌥M off"
    case .rich: "Pastes as formatted text · ⌥M keeps the Markdown"
    }
  }
}

/// Rich clips and tables, the ones "Copy as Markdown" can convert.
func canCopyAsMarkdown(_ clip: Clip) -> Bool {
  clip.kind == .table || !clip.blobTypes.isDisjoint(with: richTypes)
}

/// Browser + site pairs where the user picked Markdown: 2 picks make it the default there,
/// turning it off again forgets the site.
@MainActor
enum MarkdownSites {
  static var defaults = UserDefaults.standard  // checks swap in their own
  static let key = "markdownSites"

  /// Any site remembered for this browser (worth reading the host before a paste).
  static func known(_ browser: String?) -> Bool {
    guard let browser, browserApps.contains(browser) else { return false }
    return count.contains { $0.key.hasPrefix(browser + " ") && $0.value >= 2 }
  }

  static func remembered(_ browser: String?, _ host: String?) -> Bool {
    guard let browser, let host else { return false }
    return count[browser + " " + host] ?? 0 >= 2
  }

  static func picked(_ browser: String, _ host: String, on: Bool) {
    var c = count
    c[browser + " " + host] = on ? min((c[browser + " " + host] ?? 0) + 1, 2) : nil
    defaults.set(c, forKey: key)
  }

  private static var count: [String: Int] {
    defaults.dictionary(forKey: key) as? [String: Int] ?? [:]
  }
}

/// Runs `work` on a thread with a 64 MB stack (virtual), off the main thread: tidy and the HTML
/// walk recurse once per nesting level, and a detached task's 512 KB stack overflows on deep HTML.
func onBigStack<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
  await withCheckedContinuation { c in
    let t = Thread { c.resume(returning: work()) }
    t.stackSize = 64 << 20
    t.qualityOfService = .userInitiated
    t.start()
  }
}

/// The host of the page in front in a browser ("github.com"): the focused element's web area
/// (AXURL), else the window's AXDocument. Any thread; every AX call gives up after 0.1 s.
func webHost(pid: pid_t) -> String? {
  let end = Date().addingTimeInterval(0.2)
  func copy(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
    guard Date() < end else { return nil }  // 0.2 s in all (+ one call's 0.1 s timeout at most)
    AXUIElementSetMessagingTimeout(e, 0.1)
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success ? v : nil
  }
  func element(_ v: CFTypeRef?) -> AXUIElement? {
    guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(v, to: AXUIElement.self)
  }
  func host(_ v: CFTypeRef?) -> String? {
    let url = (v as? URL) ?? (v as? String).flatMap(URL.init(string:))
    return url?.host()?.lowercased().replacing(/^www\./, with: "")
  }
  let app = AXUIElementCreateApplication(pid)
  var e = element(copy(app, kAXFocusedUIElementAttribute))
  for _ in 0..<30 {  // up to the web area; 0.2 s at most in all, a hung app stops it sooner
    guard let cur = e else { break }
    if copy(cur, kAXRoleAttribute) as? String == "AXWebArea" {
      return host(copy(cur, kAXURLAttribute))
    }
    e = element(copy(cur, kAXParentAttribute))
  }
  return element(copy(app, kAXFocusedWindowAttribute)).flatMap {
    host(copy($0, kAXDocumentAttribute))
  }
}
