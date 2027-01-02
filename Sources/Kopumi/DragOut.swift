// A7: a row of the panel dragged out with the mouse and dropped on another app or the Finder. It carries
// what a paste "as copied" would; a picture is also a file, written only when the target asks for one.
import AppKit
import KopumiCore
import SwiftUI
import UniformTypeIdentifiers

/// The panel's drag: the pressed row, and the session that leaves the panel.
@MainActor
final class DragOut: NSObject, NSDraggingSource {
  /// Less is a click.
  static let threshold: CGFloat = 4
  /// A row's right end with its ⌘N badge: only the icon and the label start a drag.
  static let badge: CGFloat = 32

  /// A secret is never dragged: every app the pointer passes could read it. Nor is a picture that isn't
  /// downloaded yet, or a file that is gone.
  nonisolated static func canDrag(
    _ clip: Clip,
    fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
  ) -> Bool {
    if clip.sensitive || clip.kind == .otp || clip.cloud { return false }
    if clip.kind == .image { return true }
    guard let text = clip.text, !text.isEmpty else { return false }
    return clip.kind != .files || text.split(separator: "\n").allSatisfy { fileExists(String($0)) }
  }

  /// Without the file URL of a picture copied in Finder once that file is gone: a drop would take the dead
  /// URL, not the picture.
  nonisolated static func withoutDeadFile(_ blobs: [Blob]) -> [Blob] {
    blobs.filter {
      $0.uti != UTType.fileURL.identifier
        || URL(dataRepresentation: $0.data, relativeTo: nil)
          .map { FileManager.default.fileExists(atPath: $0.path) } == true
    }
  }

  /// What the drag's pasteboard gets; empty: the picture is gone.
  static func items(for clip: Clip, blobs: [Blob]) -> [NSPasteboardWriting] {
    guard clip.kind == .image else { return Paster.objects(clip, blobs: blobs, style: .asCopied) }
    return PicturePromise(clip, blobs: blobs).map { [$0] } ?? []
  }

  struct Press {
    let id: String
    let at: NSPoint
    /// Read while the mouse is still: a big picture never holds up the first movement.
    var items: [NSPasteboardWriting] = []
  }

  private weak var model: PanelModel?
  private(set) var press: Press?
  /// The clip being dragged, its picture, and the panel it comes from.
  private var dragged: (id: String, picture: PicturePromise?, window: NSWindow?)?
  private var endedAt: TimeInterval = 0
  var active: Bool { dragged != nil }
  /// Checks swap it: no real drag ever starts there.
  var begin: (NSView, [NSDraggingItem], NSEvent, DragOut) -> Void = {
    $0.beginDraggingSession(with: $1, event: $2, source: $3)
  }

  init(model: PanelModel) { self.model = model }

  /// Not in the practice, and not while the editor or a name field has the keyboard.
  private var allowed: Bool {
    model.map { $0.demo == nil && !$0.pin.isTyping && $0.skill.form == nil } ?? false
  }

  /// The mouse went down on a row's icon or label.
  @discardableResult
  func pressed(_ id: String, at point: NSPoint) -> Task<Void, Never>? {
    (press, dragged) = (nil, nil)
    guard allowed, let store = model?.store else { return nil }
    press = Press(id: id, at: point)
    return Task {
      // on the Capturer's connection, like the previews; checks have none
      let read =
        if let capturer = Capturer.shared {
          await capturer.clipAndBlobs(id: id)
        } else { try? store.clipAndBlobs(id: id) }
      guard let (clip, stored) = read,
        let blobs = await Task.detached(operation: {  // may ask a slow disk
          Self.canDrag(clip) ? Self.withoutDeadFile(stored) : nil
        }).value,
        press?.id == id, press?.at == point
      else { return }
      press?.items = Self.items(for: clip, blobs: blobs)
    }
  }

  func released() { press = nil }

  /// The mouse moved with the button down. true: it is a drag now.
  func moved(_ e: NSEvent, in row: NSView) -> Bool {
    guard !active, let p = press, !p.items.isEmpty, allowed,
      hypot(e.locationInWindow.x - p.at.x, e.locationInWindow.y - p.at.y) >= Self.threshold,
      let view = row.window?.contentView  // not the row: the list may be rebuilt meanwhile
    else { return active }
    // made a secret (⌘U, another device) or deleted since the press: what was read then stays here
    guard let now = try? model?.store.clip(id: p.id), !now.sensitive else {
      press = nil
      return false
    }
    let frame = row.convert(row.bounds, to: view)
    let image = Self.picture(of: frame, in: view)
    let items = p.items.enumerated().map { i, item in
      let d = NSDraggingItem(pasteboardWriter: item)
      d.setDraggingFrame(frame, contents: i == 0 ? image : nil)
      return d
    }
    (press, dragged) = (nil, (p.id, p.items.first as? PicturePromise, row.window))
    // a ⌘ let go, or a picture that lands, would paste and close the panel under the drag
    model?.disarm()
    model?.cancelDownload()
    begin(view, items, e, self)
    return true
  }

  /// The row as the list shows it, so nothing the list hides.
  private static func picture(of frame: NSRect, in view: NSView) -> NSImage? {
    guard let rep = view.bitmapImageRepForCachingDisplay(in: frame) else { return nil }
    view.cacheDisplay(in: frame, to: rep)
    let image = NSImage(size: frame.size)
    image.addRepresentation(rep)
    return image
  }

  /// Keys belong to the drag while it runs: its Esc must not close the panel too, also when it arrives
  /// after the drag's end. A made-up key may have no time (0).
  func owns(_ key: UInt16, at time: TimeInterval) -> Bool {
    active || (key == 53 && time > 0 && time <= endedAt)
  }

  /// The panel opens: the last drag's Esc can't come any more.
  func opened() { endedAt = 0 }

  /// Over: a drop another app took is a use, and closes the panel like a paste.
  func ended(_ operation: NSDragOperation) {
    guard let (id, _, window) = dragged else { return }
    (dragged, endedAt) = (nil, ProcessInfo.processInfo.systemUptime)
    // The drag took the mouse-up. SwiftUI's tap may still wait for it, and would miss the next click: it
    // gets one outside every row.
    if let window,
      let up = NSEvent.mouseEvent(
        with: .leftMouseUp, location: NSPoint(x: -1, y: -1), modifierFlags: [], timestamp: endedAt,
        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
    {
      window.sendEvent(up)
    }
    guard !operation.isEmpty else {
      if let window, window.isVisible, !window.isKeyWindow { window.makeKey() }
      return
    }
    try? model?.store.touch(id: id)
    Sync.shared?.kick()
    model?.close()
  }

  /// The clip is on the drag's pasteboard.
  func began(on pb: NSPasteboard) { dragged?.picture?.addImageTypes(to: pb) }

  // MARK: NSDraggingSource

  func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
    began(on: session.draggingPasteboard)
  }

  /// Nothing in Kopumi takes a clip: dropped back on the panel, it's a cancelled drag.
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { context == .outsideApplication ? .copy : [] }

  /// Always a copy, also with the ⌘ of "hold ⌘V" still down.
  func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

  func draggingSession(
    _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
  ) { ended(operation) }
}

extension Store {
  /// A live clip as it is now, with all its bytes.
  func clipAndBlobs(id: String) throws -> (clip: Clip, blobs: [Blob])? {
    try clip(id: id).map { ($0, try blobs(id: id)) }
  }
}

/// A picture on the drag's pasteboard: what a paste offers, and a file. It holds the bytes itself: the
/// file may be asked for after the panel closed.
final class PicturePromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate,
  NSPasteboardTypeOwner
{
  private static let queue = OperationQueue()
  private let item: NSPasteboardItem
  private let data: Data
  private let lazy: [NSPasteboard.PasteboardType]  // TIFF and PNG, unless it is one
  let fileName: String

  @MainActor
  init?(_ clip: Clip, blobs: [Blob]) {
    guard let (uti, data) = blobs.first(where: { pictureData([$0]) != nil }) else { return nil }
    (self.data, lazy) = (data, lazyImageTypes(blobs))
    item = Paster.item(clip, blobs: blobs, style: .asCopied, imageTypes: false)
    fileName = Self.name(ms: clip.copiedAt ?? clip.lastUsedAt, uti: uti)
    super.init()
    (fileType, delegate) = (uti, self)
  }

  /// "Kopumi 2027-01-02 09.41.07.png", by when it was copied.
  static func name(ms: Int64, uti: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let time = f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    return "Kopumi \(time).\(UTType(uti)?.preferredFilenameExtension ?? "bin")"
  }

  override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
    super.writableTypes(for: pasteboard) + item.types
  }

  override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
    item.data(forType: type) ?? super.pasteboardPropertyList(forType: type)
  }

  /// Encoded when an app asks, as on a paste. Not in `writableTypes`: for a type of ours that is only
  /// promised, a file promise provider gives nothing. The pasteboard holds on to `self` for it.
  func addImageTypes(to pb: NSPasteboard) {
    if !lazy.isEmpty { pb.addTypes(lazy, owner: self) }
  }

  func pasteboard(
    _ pb: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType
  ) { pb.setData(LazyImage.encode(data, type), forType: type) }

  func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType: String) -> String {
    fileName
  }

  func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

  func filePromiseProvider(
    _ provider: NSFilePromiseProvider, writePromiseTo url: URL,
    completionHandler: @escaping (Error?) -> Void
  ) {
    do {
      try data.write(to: url)
      completionHandler(nil)
    } catch { completionHandler(error) }
  }
}

/// Lies over a whole row. SwiftUI takes clicks as if it weren't there; a drag starts here, and never moves
/// the panel.
final class RowHandle: NSView {
  var id = ""
  weak var drag: DragOut?

  override var mouseDownCanMoveWindow: Bool { false }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with e: NSEvent) {
    let x = convert(e.locationInWindow, from: nil).x
    if x < bounds.width - DragOut.badge, !e.modifierFlags.contains(.control) {
      drag?.pressed(id, at: e.locationInWindow)
    }
    super.mouseDown(with: e)
  }

  override func mouseDragged(with e: NSEvent) {
    if drag?.moved(e, in: self) != true { super.mouseDragged(with: e) }
  }

  override func mouseUp(with e: NSEvent) {
    drag?.released()
    super.mouseUp(with: e)
  }
}

private struct RowHandleView: NSViewRepresentable {
  let id: String
  let drag: DragOut

  func makeNSView(context: Context) -> RowHandle { RowHandle() }
  func updateNSView(_ view: RowHandle, context: Context) { (view.id, view.drag) = (id, drag) }
}

extension View {
  /// Lets a row of the panel's list be dragged out.
  func draggedOut(_ id: String, _ model: PanelModel) -> some View {
    overlay { RowHandleView(id: id, drag: model.drag).accessibilityHidden(true) }
  }
}
