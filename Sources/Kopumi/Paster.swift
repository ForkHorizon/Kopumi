// Paster: put a clip back on the pasteboard and paste it.
import AppKit
import UniformTypeIdentifiers

/// Puts a clip back on the pasteboard and pastes it into the frontmost app.
@MainActor
enum Paster {
  /// changeCount of our own last write, so the Watcher doesn't re-capture it.
  static var lastWrite = -1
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
  static let bundleId = "com.daliys.kopumi"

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
  static func paste(
    _ clip: Clip, blobs: [Blob], target: String? = nil, forcePlain: Bool = false, post: Bool = true
  ) {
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
    guard post else { return }
    // the menu-bar paste has no target: the frontmost app is where ⌘V would land
    let app = target ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    guard shouldPostPaste(target: app, passthrough: KeyTap.isPassthrough) else {
      Toast.show(text: passthroughNote)  // the VM reads ⌘V itself
      return
    }
    Task {
      try? await Task.sleep(for: .milliseconds(80))  // let the menu close and focus return
      KeyTap.postPaste()
    }
  }

  /// What a paste puts on `pb` for `style` (from `pastePlan`).
  static func write(_ clip: Clip, blobs: [Blob], style: PasteStyle, to pb: NSPasteboard) {
    pb.clearContents()
    if clip.sensitive, let t = clip.text {
      copySecret(pasteText(t, style), to: pb)  // concealed + transient: other managers skip it
    } else if clip.kind == .files, style == .asCopied, let paths = clip.text {
      pb.writeObjects(paths.split(separator: "\n").map { NSURL(fileURLWithPath: String($0)) })
    } else {
      let item = NSPasteboardItem()
      if style == .asCopied || clip.kind == .image {
        for b in blobs { item.setData(b.data, forType: .init(b.uti)) }
        if clip.kind == .image { addImageTypes(item, blobs) }
      }
      if let t = clip.text { item.setString(pasteText(t, style), forType: .string) }
      item.setString(bundleId, forType: sourceType)
      pb.writeObjects([item])
    }
  }

  static let passthroughNote = "Copied — paste inside the VM"

  /// A synthetic ⌘V lands nowhere useful in a VM / remote desktop: there we only fill the clipboard.
  nonisolated static func shouldPostPaste(target: String?, passthrough: (String?) -> Bool) -> Bool {
    !passthrough(target)
  }
}

/// T11 constants, the same in Kotlin and in protocol/vectors/freshness.json (checked there).
enum Freshness {
  /// A remote copy older than this never takes over the pasteboard.
  static let freshMs: Int64 = 2 * 60_000
  /// Nor one stamped further ahead than the clock-skew cap (T10).
  static let futureMs: Int64 = Hlc.maxAhead
  /// A pull is live when a WS hint started it less than this before.
  static let liveMs: Int64 = 10_000
  /// Our own pasteboard write coming back within this is skipped.
  static let echoMs: Int64 = 10_000
  static let echoRing = 8
}

/// The last few Kopumi pasteboard writes (T11; same rules as Kotlin's echoAdd/isEcho and
/// protocol/vectors/freshness.json). A hash or record id written less than 10 s ago is our own echo.
struct EchoRing: Equatable {
  struct Entry: Equatable {
    var hash: String?
    var id: String?
    var at: Int64
  }
  private(set) var entries: [Entry] = []

  mutating func add(hash: String?, id: String?, at: Int64) {
    entries = Array((entries + [Entry(hash: hash, id: id, at: at)]).suffix(Freshness.echoRing))
  }

  func isEcho(hash: String?, id: String?, now: Int64) -> Bool {
    entries.contains {
      ((hash != nil && $0.hash == hash) || (id != nil && $0.id == id))
        && abs(now - $0.at) < Freshness.echoMs
    }
  }

  /// The hashes still inside the window, handed to the off-main build with a snapshot.
  func hashes(now: Int64) -> Set<String> {
    Set(entries.filter { abs(now - $0.at) < Freshness.echoMs }.compactMap(\.hash))
  }
}

/// Many Mac apps paste only TIFF/PNG: a phone picture (WebP, HEIC, JPEG) offers them too (QA #21).
/// Lazily (T13): the stored type is written as is, TIFF (and PNG when the stored type is neither)
/// is encoded only if an app asks for it, so ⌘V stays instant. Gone if Kopumi quits first.
@MainActor
func addImageTypes(_ item: NSPasteboardItem, _ blobs: [Blob]) {
  let types = Set(blobs.map(\.uti))
  guard let data = pictureData(blobs) else { return }
  var lazy: [NSPasteboard.PasteboardType] = []
  if !types.contains(UTType.tiff.identifier) { lazy.append(.tiff) }
  if !types.contains(UTType.tiff.identifier), !types.contains(UTType.png.identifier) {
    lazy.append(.png)
  }
  guard !lazy.isEmpty else { return }
  let provider = LazyImage(data)
  if item.setDataProvider(provider, forTypes: lazy) { LazyImage.live.insert(provider) }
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
    let t: UTType = type == .tiff ? .tiff : .png
    Self.encodes += 1
    if let out = ImagePipeline.encode(data, as: t) { item.setData(out, forType: type) }
  }

  nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
    Task { @MainActor in _ = Self.live.remove(self) }  // the calling thread isn't documented
  }
}
