// T33: where a copy came from. The page URL (or document) and window title are read through
// Accessibility at ⌘C, off the main thread, cleaned, and kept in the clip's `meta` as `src`,
// `srcTitle` and `srcLabel`. What the panel does with them is SourcePanel.swift.
import AppKit
import KopumiCore
import SQLite3
import Synchronization

// MARK: - Reading it

extension SourceContext {
  /// The focused window's title and its page or document. Never on the main or the tap thread: an
  /// app that hangs costs one 50 ms call, then the read gives up.
  static func read(pid: pid_t, bundle: String?) -> SourceContext? {
    dispatchPrecondition(condition: .notOnQueue(.main))
    let ax = AXRead(budget: 0.15, timeout: 0.05)
    let app = AXUIElementCreateApplication(pid)
    guard let window = ax.element(app, kAXFocusedWindowAttribute) else { return nil }
    let title = ax.copy(window, kAXTitleAttribute) as? String ?? ""
    let isBrowser = bundle.map(browserApps.contains) == true
    // without a title there's no telling whether a browser window is private
    if isBrowser, title.isEmpty { return nil }
    if isPrivateTitle(title) { return SourceContext(isPrivate: true) }
    var url = ax.url(window, kAXDocumentAttribute)
    if isBrowser, url?.hasPrefix("http") != true { url = ax.page(app, outermost: true) }
    return SourceContext(url: url.flatMap(sanitize), title: title)
  }

  /// ponytail: the title is all there is (no private flag in Accessibility). Chrome's title in every
  /// language it ships, Safari's and Firefox's in common ones; a browser that says it otherwise
  /// belongs in Settings → ignored apps.
  static func isPrivateTitle(_ title: String) -> Bool {
    let t = title.lowercased()
    return [
      "private browsing", "incognito", "inprivate", "private window", "инкогнито",
      "частный доступ", "личный доступ", "приватн", "inkognito", "privates surfen",
      "privates fenster", "privater modus", "navigation privée", "navegación privada",
      "ventana privada", "incógnit", "navegação privada", "navegação anôn", "navegação anón",
      "janela privada", "janela anôn", "navigazione privata", "finestra anonima", "privénavigatie",
      "privé-navigatie", "privévenster", "tryb prywatny", "przeglądanie prywatne", "无痕", "無痕",
      "隐私浏览", "私密浏览", "私密瀏覽", "プライベート", "シークレット", "시크릿", "개인정보 보호",
      // Chrome's "$1 (Incognito)", in brackets where the word is an ordinary one
      "(ማንነትን የማያሳውቅ)", "(التصفح المتخفي)", "(ছদ্মবেশী)", "(incògnit)", "(anonymní režim)",
      "(anonym)", "(ανώνυμη περιήγηση)", "(ناشناس)", "(છૂપી)", "(גלישה בסתר)", "(गुप्त)",
      "(anonimno)", "(inkognitó mód)", "(samaran)", "(ಅದೃಶ್ಯ)", "(ആള്\u{200D}മാറാട്ടം)",
      "(modo anônimo)", "(anonimni način)", "(без архивирања)", "(hali fiche)", "(மறைநிலை)",
      "(అజ్ఞాతంగా)", "(โหมดไม่ระบุตัวตน)", "(gizli mod)", "(анонімний перегляд)", "(پوشیدگی)",
      "(ẩn danh)",
    ].contains { t.contains($0) }
  }

  /// The page an app says its copy came from: Chromium writes it on every copy, WebKit's types come
  /// with a copied link. Best effort (undocumented types); web URLs only.
  @MainActor
  static func fromPasteboard(_ pb: NSPasteboard) -> String? {
    let titled = NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")  // [[urls], [titles]]
    let raw =
      pb.string(forType: .init("org.chromium.source-url"))
      ?? (pb.propertyList(forType: titled) as? [[String]])?.first?.first
      ?? pb.string(forType: .URL)
    return raw?.lowercased().hasPrefix("http") == true ? raw : nil
  }

  /// The link of an HTML fragment that is nothing but one `<a href>`.
  static func loneLink(_ html: Data) -> String? {
    // one pass each: any page can put anything here, and a slow regex would hold up every copy
    guard html.count < 8192, let s = String(data: html, encoding: .utf8) else { return nil }
    let links = s.ranges(of: /<a\s/)
    guard links.count == 1, let open = s[links[0].lowerBound...].firstIndex(of: ">"),
      let close = s[open...].firstRange(of: "</a>"),
      let href = s[links[0].lowerBound...open].firstMatch(of: /href="(https?:[^"]+)"/)
    else { return nil }
    var inTag = false
    for ch in s[..<links[0].lowerBound] + s[close.upperBound...] {
      if ch == "<" { inTag = true }
      if !inTag, !ch.isWhitespace { return nil }
      if ch == ">" { inTag = false }
    }
    return inTag ? nil : String(href.1).replacing("&amp;", with: "&")
  }

  /// What a stored clip keeps: the page the pasteboard names, else the window's, with the window's
  /// title only when it's about that page. A window that couldn't be read keeps nothing: it may be
  /// a private one. Copies not made with ⌘C have no window of their own (`hinted` false: it was
  /// read later, maybe after a switch from a private one), so only a page on the pasteboard that
  /// is still the window's own counts.
  static func of(_ s: PasteSnapshot, _ clip: NewClip) -> SourceContext? {
    guard !clip.sensitive, s.via == nil, let window = s.source, !window.isPrivate else {
      return nil
    }
    var page = s.page
    if page == nil, let html = clip.blobs.first(where: { $0.uti == "public.html" }) {
      page = loneLink(html.data)
    }
    if let page, page != clip.text, let url = sanitize(page) {
      guard s.hinted else { return window.url == url ? SourceContext(url: url) : nil }
      let same = window.url == nil || window.url == url
      return SourceContext(url: url, title: same ? window.title : nil)
    }
    return s.hinted ? window : nil
  }
}

/// Accessibility reads with an end: each call gives up after `timeout`, all of them after
/// `budget`, and once an app fails to answer in time nothing more is asked of it.
final class AXRead {
  private let end: Date
  private let timeout: Float
  private var hung = false

  init(budget: TimeInterval, timeout: Float) {
    end = Date() + budget
    self.timeout = timeout
  }

  func copy(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
    guard !hung, Date() < end else { return nil }
    AXUIElementSetMessagingTimeout(e, timeout)
    var v: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(e, attr as CFString, &v)
    if status == .cannotComplete { hung = true }
    return status == .success ? v : nil
  }

  func element(_ e: AXUIElement, _ attr: String) -> AXUIElement? {
    guard let v = copy(e, attr), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return unsafeDowncast(v, to: AXUIElement.self)
  }

  func url(_ e: AXUIElement, _ attr: String) -> String? {
    let v = copy(e, attr)
    return (v as? URL)?.absoluteString ?? v as? String
  }

  /// The page around the focused element (its web area's AXURL): the nearest one, or the
  /// `outermost` (an editor's focus often sits in an iframe).
  func page(_ app: AXUIElement, outermost: Bool) -> String? {
    var found: String?
    var e = element(app, kAXFocusedUIElementAttribute)
    for _ in 0..<30 {
      guard let cur = e else { break }
      if copy(cur, kAXRoleAttribute) as? String == "AXWebArea" {
        found = url(cur, kAXURLAttribute) ?? found
        if !outermost { break }
      }
      e = element(cur, kAXParentAttribute)
    }
    return found
  }
}

/// One read in flight: started at ⌘C, collected by the capture of that copy.
final class SourceRead: Sendable {
  private static let queue = DispatchQueue(
    label: "com.daliys.kopumi.source", qos: .userInitiated)
  private let result = Mutex<SourceContext??>(nil)
  let app: String?
  let at: TimeInterval

  init(app: String?, at: TimeInterval, _ work: @escaping @Sendable () -> SourceContext?) {
    self.app = app
    self.at = at
    Self.queue.async { [self] in
      let r = work()
      result.withLock { $0 = .some(r) }
    }
  }

  /// Reads `app`'s window if it's still the one in front.
  @MainActor
  static func start(app: String?, at: TimeInterval) -> SourceRead? {
    guard let front = NSWorkspace.shared.frontmostApplication, let app,
      front.bundleIdentifier == app
    else { return nil }
    let pid = front.processIdentifier
    return SourceRead(app: app, at: at) { SourceContext.read(pid: pid, bundle: app) }
  }

  /// What it found; nil if it isn't done within `wait`: a hung app never holds a copy back longer.
  func value(within wait: TimeInterval = 0.05) async -> SourceContext? {
    let end = ProcessInfo.processInfo.systemUptime + wait
    while true {
      if let r = result.withLock({ $0 }) { return r }
      guard ProcessInfo.processInfo.systemUptime < end else { return nil }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

extension Watcher {
  /// ⌘C in `app`: read its window now, before the user moves on. Not while paused, not without
  /// pasteboard access, never in an ignored app.
  func stashSource(app: String?, at: TimeInterval) {
    let wanted = !Prefs.isPaused && access.state == .ok && !Self.isIgnored(app)
    pendingSource = wanted ? startSource(app, at) : nil
  }

  /// The read for this copy: the ⌘C's own if it's under 1 s old and the same app (`hinted`), else,
  /// for a page on the pasteboard, one started now (it only says whether the window is private).
  func sourceRead(_ stash: SourceRead?, _ s: inout PasteSnapshot, now: TimeInterval)
    -> SourceRead?
  {
    if let stash, now - stash.at < 1, stash.app == s.sourceApp {
      s.hinted = true
      return stash
    }
    return s.page == nil ? nil : startSource(s.sourceApp, now)
  }
}
