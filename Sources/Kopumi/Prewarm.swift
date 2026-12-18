// Prewarm (T16): during the ⌘V hold, compute off the main thread what the panel's first frame needs.
import AppKit
import Synchronization

extension Store {
  /// Bumped after every write on any connection in this process (T16): a prewarmed panel list read
  /// before the bump is stale.
  static let version = Atomic<Int>(0)
  static func bumpVersion() { version.add(1, ordering: .releasing) }
}

/// What the panel needs at show time, computed during the hold for the app frontmost at ⌘V-down.
struct Prewarmed: Sendable {
  let pid: pid_t
  /// AX caret rect (top-left based screen coordinates), nil when the app doesn't expose it.
  let caret: CGRect?
  /// The empty-query list (top 50), as `PanelModel.refresh()` would read it.
  let clips: [Clip]
  /// Pictures from other devices not here yet (the footer).
  let unread: [String]
  /// Preview thumbnails of the top image clips, by clip id.
  let thumbs: [String: CGImage]
  /// `Store.version` before the read: any write since makes the list stale.
  let storeVersion: Int
  /// When it was made (ns, CLOCK_UPTIME_RAW).
  let at: UInt64
  /// T24: the empty query's suggestions for the target, and whether a password field is focused.
  var suggested: [Suggestion] = []
  var secure = false

  static let maxAgeNs: UInt64 = 1_000_000_000

  /// Whether it may be shown: same target app, no store write since, under a second old.
  static func isFresh(_ p: Prewarmed, pid: pid_t?, version: Int, now: UInt64) -> Bool {
    p.pid == pid && p.storeVersion == version && now >= p.at && now - p.at < maxAgeNs
  }

  /// Where the panel goes: the prewarmed caret (nil = AX had none, it already tried the cache for
  /// that field: the mouse), else `live()` now (AX, then the cache), else the mouse.
  static func caret(_ p: Prewarmed?, pid: pid_t?, now: UInt64, live: () -> CGRect?) -> CGRect? {
    if let p, caretUsable(p, pid: pid, now: now) { return p.caret }
    return live()
  }

  /// The caret only needs the same target and age (a store write doesn't move it).
  static func caretUsable(_ p: Prewarmed, pid: pid_t?, now: UInt64) -> Bool {
    isFresh(p, pid: pid, version: p.storeVersion, now: now)
  }
}

/// The text caret of an app, by AX, with a short timeout and a per-app cache.
enum Caret {
  struct Entry: Sendable {
    let element: Int  // CFHash of the focused element
    let rect: CGRect
    let at: UInt64
  }
  /// The last caret per app, for a slow or failing AX answer. Any thread.
  static let cache = Mutex<[pid_t: Entry]>([:])
  static let cacheNs: UInt64 = 5_000_000_000

  /// Prefers a fresh AX answer, then the cached caret of the same app (same focused element, or the
  /// element couldn't be read), then nil (→ mouse). Any thread; at most three AX calls of 50 ms.
  /// ponytail: keyed per app; per window when an app with several windows needs it.
  static func rect(pid: pid_t, now: UInt64 = Latency.now()) -> CGRect? {
    guard pid > 0 else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.05)  // never hang on a frozen app; never retried
    var focused: CFTypeRef?
    var element: AXUIElement?
    if AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
      == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
    {
      element = unsafeDowncast(focused, to: AXUIElement.self)  // type id checked above
    }
    let hash = element.map { Int(bitPattern: CFHash($0)) }
    if let element, let r = bounds(element) {
      cache.withLock { $0[pid] = Entry(element: hash ?? 0, rect: r, at: now) }
      return r
    }
    return cache.withLock { cached($0[pid], element: hash, now: now) }
  }

  /// The cached caret if it's recent and for this element (or the element is unknown).
  static func cached(_ e: Entry?, element: Int?, now: UInt64) -> CGRect? {
    guard let e, now >= e.at, now - e.at < cacheNs, element == nil || element == e.element else {
      return nil
    }
    return e.rect
  }

  private static func bounds(_ element: AXUIElement) -> CGRect? {
    AXUIElementSetMessagingTimeout(element, 0.05)
    var range: CFTypeRef?
    var bounds: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range)
        == .success,
      let range,
      AXUIElementCopyParameterizedAttributeValue(
        element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds) == .success,
      let bounds, CFGetTypeID(bounds) == AXValueGetTypeID()
    else { return nil }
    var rect = CGRect.zero
    let value = unsafeDowncast(bounds, to: AXValue.self)  // type id checked above
    guard AXValueGetValue(value, .cgRect, &rect), rect != .zero else { return nil }
    return rect
  }
}

/// The prewarm's own read-only connection to the history file: never the main one (T16).
/// An actor, so two overlapping prewarms never share the connection.
actor PrewarmReader {
  private let store: Store
  /// Thumbnails it made, so a hold doesn't decode the same pictures again.
  private let thumbs: NSCache<NSString, CGImage> = {
    let c = NSCache<NSString, CGImage>()
    c.countLimit = 6  // the top three, twice over; the panel keeps its own ~20
    return c
  }()

  init(path: String, deviceId: String) throws {
    store = try Store(path: path, deviceId: deviceId, readOnly: true)
    store.forbidMain = true  // a read on the main thread through here traps (checks catch it)
  }

  /// The empty-query list, the footer's missing pictures, and thumbnails for the first `images`
  /// image clips. nil when cancelled or the read failed.
  func top(px: Int, target: String? = nil, images: Int = 3) -> (
    clips: [Clip], unread: [String], thumbs: [String: CGImage], suggested: [Suggestion]
  )? {
    guard let clips = try? store.search(SearchQuery(""), limit: 50), !Task.isCancelled else {
      return nil
    }
    let latest = PanelModel.latestId(clips)
    let suggested =
      Prefs.suggestions
      ? target.flatMap { try? store.suggestions(target: $0, latestId: latest) } : nil
    let since = nowMs() - 7 * 86_400_000  // as PanelModel.reset()
    let unread = ((try? store.missingBlobs(since: since, limit: 100)) ?? []).map(\.id)
    var out: [String: CGImage] = [:]
    for c in clips.lazy.filter({ $0.kind == .image && !$0.cloud && !$0.sensitive }).prefix(images) {
      guard !Task.isCancelled else { return nil }
      let key = "\(px):\(c.id)" as NSString
      if let t = thumbs.object(forKey: key) {
        out[c.id] = t
      } else if let data = pictureData((try? store.blobs(id: c.id)) ?? []),
        let t = ImagePipeline.thumbnail(data, maxPixel: px)
      {
        thumbs.setObject(t, forKey: key)
        out[c.id] = t
      }
    }
    return (clips, unread, out, suggested ?? [])
  }
}
