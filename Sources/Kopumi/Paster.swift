// Paster: put a clip back on the pasteboard and paste it.
import AppKit
import KopumiCore
import Synchronization
import UniformTypeIdentifiers

/// Puts a clip back on the pasteboard and pastes it into the frontmost app.
@MainActor
enum Paster {
  /// changeCount of our own last write, so the Watcher doesn't re-capture it.
  static var lastWrite = -1
  /// T48: the fix chord's own ⌘C is on its way: the Watcher must not take it for a copy.
  static var awaitingCopy = false
  /// When the user last put something on the pasteboard through Kopumi (paste from history, ⌘C⌘C).
  static var lastUseMs: Int64 = 0
  /// Kopumi's last pasteboard writes (T11): one rewritten by another process (new changeCount, same
  /// content) is still recognised as ours and never captured, restamped or pushed again.
  static var recentWrites = EchoRing()
  /// Where `paste` writes: `--bench` swaps in a private one, never the user's clipboard.
  static var pasteboard = NSPasteboard.general

  /// nspasteboard.org: who wrote the pasteboard. Never `com.apple.is-remote-clipboard` (that's Apple's).
  static let sourceType = NSPasteboard.PasteboardType("org.nspasteboard.source")
  /// A remote clip Kopumi applied; its value is the record id.
  static let remoteType = NSPasteboard.PasteboardType("com.kopumi.remote")
  nonisolated static let bundleId = "com.daliys.kopumi"

  /// Call right after every Kopumi write to `pb`: the changeCount fast path plus the echo ring, keyed by
  /// the content hash a capture of it would get (text first, then PNG, then TIFF, like `Watcher.read`).
  /// `imageHash`: a picture Kopumi wrote, hashed from its stored bytes, so the pasteboard isn't read
  /// back (that would run the lazy TIFF encode, T13).
  static func remember(
    _ pb: NSPasteboard, id: String?, imageHash: String? = nil, now: Int64 = nowMs()
  ) {
    lastWrite = pb.changeCount
    var hash = imageHash
    if hash != nil {
    } else if let t = pb.string(forType: .string), !t.isEmpty {
      hash = Watcher.hash("text", Data(t.utf8))
    } else if let img = [NSPasteboard.PasteboardType.png, .tiff].lazy.compactMap({
      pb.data(forType: $0)
    })
    .first(where: { !$0.isEmpty }), img.count < Watcher.maxBlobBytes  // bigger: never captured
    {
      hash = Watcher.hash("image", img)  // ponytail: hashes up to 20 MB on main, ~10 ms
    }
    recentWrites.add(hash: hash, id: id, at: now)
  }

  /// `target` = bundle id of the app receiving the paste; drives context-aware formatting.
  /// `post`: false only puts it on the pasteboard (a late download whose app is no longer in front, T14).
  /// `forcePlain` (⌥↩, ⌥⌘N) is the raw paste: plain text and links as copied (T21).
  /// Returns how many link trackers were removed.
  @discardableResult
  static func paste(
    _ clip: Clip, blobs: [Blob], target: String? = nil, forcePlain: Bool = false, post: Bool = true
  ) -> Int {
    // T21: links pasted without trackers; the rich blobs carry the dirty href, so they're dropped
    let link = forcePlain ? nil : LinkCleaner.forPaste(clip)
    let (clip, blobs) =
      link.map {
        (
          clip.carrying($0.text, kind: clip.kind, sensitive: false), [Blob]()
        )
      } ?? (clip, blobs)
    defer { if let link { cleanedHUD(link.removed) } }
    // T19: the same plan the panel's "↩ Paste to …" label shows
    let plan = pastePlan(
      for: clip, blobTypes: Set(blobs.map(\.uti)), target: target, forcePlain: forcePlain)
    let pb = pasteboard
    write(clip, blobs: blobs, style: plan.style, to: pb)
    remember(
      pb, id: clip.id,
      imageHash: clip.kind == .image && !clip.sensitive
        ? pictureData(blobs).map { Watcher.hash("image", $0) } : nil)
    lastUseMs = nowMs()
    // T20: a quiet receipt, only when the terminal filter dropped something
    if plan.cleaned > 0 {
      Toast.show(text: "Removed \(plan.cleaned) hidden character\(plan.cleaned == 1 ? "" : "s")")
    }
    let removed = link?.removed ?? 0
    guard post else { return removed }
    // the menu-bar paste has no target: the frontmost app is where ⌘V would land
    let app = target ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    guard shouldPostPaste(target: app, passthrough: KeyTap.isPassthrough) else {
      Toast.show(text: passthroughNote)  // the VM reads ⌘V itself
      return removed
    }
    Task {
      try? await Task.sleep(for: .milliseconds(80))  // let the menu close and focus return
      KeyTap.postPaste()
    }
    return removed
  }

  /// T21's quick-⌘V half: the cleaned string of the copy at `changeCount` (set by the Watcher once
  /// it's stored), so a tap pastes it. Written on main, read by the tap thread.
  /// T23: or the one-time code found in a copied message (`code` = its clip id): a tap pastes the
  /// code alone, as a secret (Concealed + Transient), and the code then goes within 60 s.
  struct CleanPending: Sendable {
    var changeCount: Int
    var text: String
    var removed: Int
    var code: String? = nil
  }
  nonisolated static let cleanPending = Mutex<CleanPending?>(nil)

  /// Main: called by the tap before it posts ⌘V. Writes the cleaned link (string only) if the
  /// pasteboard still holds the copy it was made from, marked as ours so it's never captured.
  static func writeCleanPending(to pb: NSPasteboard = .general) {
    guard let p = cleanPending.withLock({ $0 }) else { return }
    cleanPending.withLock { $0 = nil }  // used once; also when the pref went off meanwhile
    guard p.code != nil || Prefs.cleanLinksOnPaste, pb.changeCount == p.changeCount else { return }
    // the code out of a message
    let message = p.code != nil && pb.string(forType: .string) != p.text
    if p.code != nil {
      copySecret(p.text, to: pb)
    } else {
      pb.clearContents()
      pb.setString(p.text, forType: .string)
    }
    pb.setString(bundleId, forType: sourceType)
    remember(pb, id: nil)
    lastUseMs = nowMs()
    onCleanWrite(pb.changeCount)
    if let id = p.code { onCodePaste(id) } else { cleanedHUD(p.removed) }
    // the message itself is never stored: say so, the first 3 times
    if message, takeHUD(hudDefaults, key: "codeOnlyHUDs") {
      Toast.show(text: "Pasted just the code · the message stays where you copied it", seconds: 2)
    }
  }
  /// Tells the Watcher our write's changeCount, so it isn't seen as a new copy.
  static var onCleanWrite: (Int) -> Void = { _ in }
  /// T23: a code went out by a quick ⌘V (the app expires it soon).
  static var onCodePaste: (String) -> Void = { _ in }

  /// Where the HUD count lives; checks swap in their own.
  static var hudDefaults = UserDefaults.standard

  /// "2 trackers removed · ⌥↩ …", 1 s, only the first 3 times ever.
  static func cleanedHUD(_ removed: Int) {
    guard removed > 0, takeHUD(hudDefaults) else { return }
    Toast.show(text: "\(trackersLabel(removed)) · ⌥↩ in the panel pastes the original", seconds: 1)
  }
}

/// Counts one of the first 3 cleaned-link HUDs; false once 3 were shown.
func takeHUD(_ d: UserDefaults, key: String = "cleanedLinkHUDs") -> Bool {
  let shown = d.integer(forKey: key)
  guard shown < 3 else { return false }
  d.set(shown + 1, forKey: key)
  return true
}

/// "1 tracker removed", "3 trackers removed".
func trackersLabel(_ n: Int) -> String { "\(n) tracker\(n == 1 ? "" : "s") removed" }

extension Paster {

  /// What a paste puts on `pb` for `style` (from `pastePlan`).
  static func write(_ clip: Clip, blobs: [Blob], style: PasteStyle, to pb: NSPasteboard) {
    // T47: a filled template stays off the user's other devices and out of other clipboard managers
    if clip.template {
      pb.prepareForNewContents(with: .currentHostOnly)
    } else {
      pb.clearContents()
    }
    if clip.sensitive, let t = clip.text {
      copySecret(pasteText(t, style), to: pb)  // concealed + transient: other managers skip it
    } else {
      pb.writeObjects(objects(clip, blobs: blobs, style: style))
    }
  }

  /// A clip that isn't a secret, outside Kopumi: what a paste and a drag (A7) carry.
  static func objects(_ clip: Clip, blobs: [Blob], style: PasteStyle) -> [NSPasteboardWriting] {
    if clip.kind == .files, style == .asCopied, let paths = clip.text {
      return paths.split(separator: "\n").map { NSURL(fileURLWithPath: String($0)) }
    }
    return [item(clip, blobs: blobs, style: style, imageTypes: true)]
  }

  /// `imageTypes` false: without TIFF and PNG on demand (a dragged picture has its own, DragOut.swift).
  static func item(_ clip: Clip, blobs: [Blob], style: PasteStyle, imageTypes: Bool)
    -> NSPasteboardItem
  {
    let item = NSPasteboardItem()
    if style == .asCopied || clip.kind == .image {
      for b in blobs { item.setData(b.data, forType: .init(b.uti)) }
      if clip.kind == .image, imageTypes { addImageTypes(item, blobs) }
    }
    if let t = clip.text { item.setString(pasteText(t, style), forType: .string) }
    item.setString(bundleId, forType: sourceType)
    if clip.template { item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) }
    return item
  }

  static let passthroughNote = "Copied — paste inside the VM"

  /// A synthetic ⌘V lands nowhere useful in a VM / remote desktop: there we only fill the clipboard.
  nonisolated static func shouldPostPaste(target: String?, passthrough: (String?) -> Bool) -> Bool {
    !passthrough(target)
  }
}

/// Many Mac apps paste only TIFF/PNG: a phone picture (WebP, HEIC, JPEG) offers them too (QA #21).
/// Lazily (T13): the stored type is written as is, TIFF (and PNG when the stored type is neither)
/// is encoded only if an app asks for it, so ⌘V stays instant. Gone if Kopumi quits first.
@MainActor
func addImageTypes(_ item: NSPasteboardItem, _ blobs: [Blob]) {
  let lazy = lazyImageTypes(blobs)
  guard let data = pictureData(blobs), !lazy.isEmpty else { return }
  let provider = LazyImage(data)
  if item.setDataProvider(provider, forTypes: lazy) { LazyImage.live.insert(provider) }
}

func lazyImageTypes(_ blobs: [Blob]) -> [NSPasteboard.PasteboardType] {
  let types = Set(blobs.map(\.uti))
  if types.contains(UTType.tiff.identifier) { return [] }
  return types.contains(UTType.png.identifier) ? [.tiff] : [.tiff, .png]
}

/// Encodes a picture on demand for `addImageTypes`; held here until the pasteboard lets go of it.
@MainActor
final class LazyImage: NSObject, NSPasteboardItemDataProvider {
  static var live: Set<LazyImage> = []
  /// Encodes run so far (checks: none until an app asks).
  nonisolated(unsafe) static var encodes = 0
  let data: Data

  init(_ data: Data) { self.data = data }

  nonisolated func pasteboard(
    _ pasteboard: NSPasteboard?, item: NSPasteboardItem,
    provideDataForType type: NSPasteboard.PasteboardType
  ) {
    if let out = Self.encode(data, type) { item.setData(out, forType: type) }
  }

  nonisolated static func encode(_ data: Data, _ type: NSPasteboard.PasteboardType) -> Data? {
    encodes += 1
    return ImagePipeline.encode(data, as: type == .tiff ? .tiff : .png)
  }

  nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
    Task { @MainActor in _ = Self.live.remove(self) }  // the calling thread isn't documented
  }
}
