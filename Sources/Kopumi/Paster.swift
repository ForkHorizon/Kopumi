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

  /// `target` = bundle id of the app receiving the paste; drives context-aware formatting.
  static func paste(_ clip: Clip, blobs: [Blob], target: String? = nil, forcePlain: Bool = false) {
    let style = pasteStyle(for: target, forcePlain: forcePlain)
    let pb = NSPasteboard.general
    pb.clearContents()
    if clip.sensitive, let t = clip.text {
      copySecret(pasteText(t, style), to: pb)  // concealed + transient: other managers skip it
    } else if clip.kind == .files, style == .asCopied, let paths = clip.text {
      pb.writeObjects(paths.split(separator: "\n").map { NSURL(fileURLWithPath: String($0)) })
    } else {
      let item = NSPasteboardItem()
      if style == .asCopied || clip.kind == .image {
        for b in blobs { item.setData(b.data, forType: .init(b.uti)) }
        if clip.kind == .image { addTIFF(item, blobs) }
      }
      if let t = clip.text { item.setString(pasteText(t, style), forType: .string) }
      pb.writeObjects([item])
    }
    lastWrite = pb.changeCount
    lastUseMs = nowMs()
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

  static let passthroughNote = "Copied — paste inside the VM"

  /// A synthetic ⌘V lands nowhere useful in a VM / remote desktop: there we only fill the clipboard.
  nonisolated static func shouldPostPaste(target: String?, passthrough: (String?) -> Bool) -> Bool {
    !passthrough(target)
  }
}

/// Many Mac apps paste only TIFF/PNG: a phone picture (WebP, HEIC, JPEG) gets a TIFF too (QA #21).
@MainActor
func addTIFF(_ item: NSPasteboardItem, _ blobs: [Blob]) {
  let types = Set(blobs.map(\.uti))
  guard !types.contains(UTType.tiff.identifier), !types.contains(UTType.png.identifier),
    let data = pictureData(blobs), let tiff = NSImage(data: data)?.tiffRepresentation
  else { return }
  item.setData(tiff, forType: .tiff)
}
