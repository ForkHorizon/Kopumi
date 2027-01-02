// A7 self-checks: what a dragged row carries (a private pasteboard), and the mouse handling, with made-up
// events sent to an invisible window of our own. No drag ever starts: `DragOut.begin` is swapped.
import AppKit
import KopumiCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
func checkDragOut() throws {
  try checkCanDrag()
  checkDragCarriesAPaste()
  try checkDragFiles()
  checkDragNames()
}

/// The rest, which waits for SwiftUI and for clips read off the main thread.
@MainActor
func checkDragFlow() async throws {
  for type in [UTType.png, .jpeg, .heic, .tiff] { try await checkDragPicture(type) }
  try await withDragPanel(checkRowMouse)
  try await withDragPanel(checkRowsThatStay)
  try await withDragPanel(checkSecretMeanwhile)
  try await withDragPanel(checkPictureFile)
  try await withDragPanel(checkDragEnd)
  try await withDragPanel(checkPanelDuringDrag)
}

private func clip(_ text: String?, _ kind: ClipKind, secret: Bool = false) -> Clip {
  Clip(id: "a7", kind: kind, text: text, sensitive: secret)
}

@MainActor
private func scratchPasteboard() -> NSPasteboard {
  NSPasteboard(name: .init("kopumi-check-drag-\(UUID())"))
}

/// Every type on `pb`, with its bytes.
private func contents(_ pb: NSPasteboard) -> [String: Data] {
  var out: [String: Data] = [:]
  for t in pb.types ?? [] { out[t.rawValue] = pb.data(forType: t) }
  return out
}

/// Criterion 1. The practice is in `checkRowsThatStay`.
private func checkCanDrag() throws {
  let here = checkTemp + "a7-here.txt"
  try Data("x".utf8).write(to: URL(filePath: here))
  var (cloud, template) = (clip(nil, .image), clip("Hi {input:Name}", .text))
  (cloud.cloud, template.template) = (true, true)
  let cases: [(String, Clip, Bool)] = [
    ("text", clip("words", .text), true), ("link", clip("https://a.b", .url), true),
    ("code", clip("let a = 1", .code), true), ("colour", clip("#ff8800", .color), true),
    ("a stored picture", clip(nil, .image), true), ("a template", template, true),
    ("files", clip("\(here)\n\(checkTemp)", .files), true),
    ("a missing file", clip("\(here)\n\(here).gone", .files), false),
    ("a secret", clip("hunter2", .text, secret: true), false),
    ("a one-time code", clip("482913", .otp, secret: true), false),
    ("a code not marked secret", clip("482913", .otp), false),
    ("not downloaded", cloud, false), ("nothing", clip("", .text), false),
  ]
  for (name, c, want) in cases { expect(DragOut.canDrag(c) == want, "can drag \(name)") }
}

/// Criteria 2 and 8: the same types and bytes as a paste as copied, and nothing on the clipboard.
@MainActor
private func checkDragCarriesAPaste() {
  let rich: [Blob] = [
    ("public.rtf", Data("{\\rtf1 {\\b words}}".utf8)), ("public.html", Data("<b>words</b>".utf8)),
  ]
  var template = clip("Hi {input:Name}", .text)
  template.template = true
  let (drag, paste) = (scratchPasteboard(), scratchPasteboard())
  defer { for pb in [drag, paste] { pb.releaseGlobally() } }
  for (c, blobs) in [
    (clip("words", .text), rich), (clip("ls\n\n", .code), []), (template, rich),
    (clip("https://a.b/?utm_source=x", .url), []),
  ] {
    let run = {
      drag.clearContents()
      drag.writeObjects(DragOut.items(for: c, blobs: blobs))
    }
    // the user may copy something meanwhile: only a write of ours would change it every time
    expect(
      (0..<50).contains { _ in
        let before = NSPasteboard.general.changeCount
        run()
        return NSPasteboard.general.changeCount == before
      }, "the clipboard isn't touched")
    Paster.write(c, blobs: blobs, style: .asCopied, to: paste)
    expect(drag.types == paste.types, "same types: \(drag.types ?? [])")
    let got = contents(drag)
    expect(got == contents(paste) && got["public.utf8-plain-text"] != nil, "same bytes")
    expect(blobs.allSatisfy { got[$0.uti] == $0.data }, "with its rich text")
  }
}

/// Criterion 4.
@MainActor
private func checkDragFiles() throws {
  let pb = scratchPasteboard()
  defer { pb.releaseGlobally() }
  let paths = ["a7 b.txt", "a7-a.txt", "a7-c.txt"].map { checkTemp + $0 }
  for p in paths { try Data(p.utf8).write(to: URL(filePath: p)) }
  pb.writeObjects(DragOut.items(for: clip(paths.joined(separator: "\n"), .files), blobs: []))
  let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
  expect(urls.map(\.path) == paths && urls.allSatisfy(\.isFileURL), "in order: \(urls)")
}

private func checkDragNames() {
  let ms: Int64 = 1_798_000_000_000
  for (uti, ext) in [("public.png", "png"), ("public.jpeg", "jpeg"), ("public.heic", "heic")] {
    let name = PicturePromise.name(ms: ms, uti: uti)
    let shape = /Kopumi \d{4}-\d\d-\d\d \d\d\.\d\d\.\d\d\.([a-z]+)/
    expect(name.wholeMatch(of: shape).map { String($0.1) } == ext, name)
  }
  expect(PicturePromise.name(ms: ms, uti: "x") != PicturePromise.name(ms: ms + 1000, uti: "x"), "s")
}

/// Criterion 3: the picture as stored, TIFF and PNG when asked, and a file with the same bytes.
@MainActor
private func checkDragPicture(_ type: UTType) async throws {
  let pb = scratchPasteboard()
  defer { pb.releaseGlobally() }
  let data = encoded(testImage(64, 48), type)
  weak var released: PicturePromise?
  do {
    let items = DragOut.items(for: clip(nil, .image), blobs: [(type.identifier, data)])
    let promise = items.first as? PicturePromise
    released = promise
    guard items.count == 1, let promise else { fatalError("one item, a file promise too") }
    let encodes = LazyImage.encodes
    expect(pb.writeObjects(items), "on the pasteboard")
    promise.addImageTypes(to: pb)
    expect(LazyImage.encodes == encodes, "nothing encoded as the drag starts")
    expect(pb.data(forType: .init(type.identifier)) == data, "\(type): as stored")
    for t in [NSPasteboard.PasteboardType.tiff, .png] where type != .tiff || t == .tiff {
      let rep = pb.data(forType: t).flatMap { NSBitmapImageRep(data: $0) }
      expect(rep?.pixelsWide == 64, "\(type): \(t.rawValue) when asked")
    }
    let receivers =
      pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    expect(receivers.map(\.fileTypes) == [[type.identifier]], "a file: \(receivers)")

    let name = promise.filePromiseProvider(promise, fileNameForType: type.identifier)
    expect(UTType(filenameExtension: (name as NSString).pathExtension) == type, name)
    expect(promise.operationQueue(for: promise) !== OperationQueue.main, "off the main thread")
    let url = URL(filePath: checkTemp + name)
    var failure: Error? = CocoaError(.fileWriteUnknown)
    promise.filePromiseProvider(promise, writePromiseTo: url) { failure = $0 }
    let written = try Data(contentsOf: url)
    expect(failure == nil, "written")
    expect(
      contentHash(prefix: "", data: written) == contentHash(prefix: "", data: data), "same bytes")
    let nowhere = URL(filePath: checkTemp + "a7-none/" + name)
    promise.filePromiseProvider(promise, writePromiseTo: nowhere) { failure = $0 }
    expect(failure != nil, "a failed write is told")
  }
  pb.clearContents()
  try await until("the promise is let go of") { released == nil }
  expect(DragOut.items(for: clip(nil, .image), blobs: []).isEmpty, "no bytes, no drag")
}

/// Polls. The limit only ends a hang: nothing here is timed.
@MainActor
private func until(_ what: String, _ done: () -> Bool) async throws {
  for _ in 0..<30_000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
  expect(done(), what)
}

/// The panel's view in a window far off every screen, invisible and never key. SwiftUI takes clicks only in
/// a window that is ordered in.
private final class FarWindow: NSPanel {
  override var canBecomeKey: Bool { false }
}

@MainActor
private final class DragPanel {
  let store: Store
  let controller: PanelController
  let window: FarWindow
  var begun: [[NSDraggingItem]] = []
  var closed = 0
  var model: PanelModel { controller.model }
  var drag: DragOut { controller.model.drag }

  init(_ store: Store) {
    self.store = store
    controller = PanelController(store: store, embedder: Embedder())
    window = FarWindow(
      contentRect: NSRect(x: -20_000, y: -20_000, width: 720, height: 420),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.isMovableByWindowBackground = true  // like the real one
    model.postPaste = false
    model.reset()
    model.close = { [weak self] in self?.closed += 1 }
    drag.begin = { [weak self] _, items, _, _ in self?.begun.append(items) }
    window.contentView = ResizeGrip.wrap(NSHostingView(rootView: PanelView(model: model)))
    window.orderFrontRegardless()
  }

  var rows: [String: RowHandle] {
    var (out, views) = ([String: RowHandle](), [window.contentView!])
    while let v = views.popLast() {
      if v.isHidden { continue }  // SwiftUI keeps a removed row's view for the next one
      if let row = v as? RowHandle { out[row.id] = row }
      views += v.subviews
    }
    return out
  }

  /// A point of a row, `x` from its left (from its right when negative).
  func point(_ id: String, x: CGFloat = 60) -> NSPoint {
    guard let row = rows[id] else { fatalError("no row \(id)") }
    return row.convert(
      NSPoint(x: x < 0 ? row.bounds.width + x : x, y: row.bounds.midY), to: nil)
  }

  func send(_ type: NSEvent.EventType, _ at: NSPoint, clicks: Int = 1) {
    window.sendEvent(
      NSEvent.mouseEvent(
        with: type, location: at, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!)
  }

  /// The window shows the model's list.
  func laidOut() async throws {
    try await until("the rows are there") {
      self.window.contentView?.layoutSubtreeIfNeeded()
      return Set(self.rows.keys) == Set(self.model.clips.map(\.id))
    }
  }

  /// Presses the row and waits until its clip is read.
  func press(_ id: String) async throws -> NSPoint {
    let p = point(id)
    send(.leftMouseDown, p)
    try await until("read at the press") { self.drag.press?.items.isEmpty == false }
    return p
  }

  /// A drag of the row, begun.
  func start(_ id: String) async throws {
    let (p, n) = (try await press(id), begun.count)
    send(.leftMouseDragged, NSPoint(x: p.x + 5, y: p.y))
    expect(begun.count == n + 1 && drag.active, "the drag starts")
  }
}

/// Three texts (c is the newest), a secret and a picture, in a panel that is laid out.
@MainActor
private func withDragPanel(_ body: (DragPanel, [String: String]) async throws -> Void) async throws
{
  let path = checkTemp + "kopumi-check-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let store = try Store(path: path, deviceId: "check")
  var ids: [String: String] = [:]
  ids["picture"] = try store.upsert(
    need(imageClip(encoded(testImage(64, 48), .png), uti: "public.png", sourceApp: nil)),
    now: nowMs() - 9)
  ids["secret"] = try store.upsert(textClip("hunter2", secret: true), now: nowMs() - 8)
  for (i, t) in ["a", "b", "c"].enumerated() {
    ids[t] = try store.upsert(textClip("row \(t)"), now: nowMs() - 5 + Int64(i))
  }
  let (private_, saved) = (scratchPasteboard(), Paster.pasteboard)
  Paster.pasteboard = private_
  defer {
    Paster.pasteboard = saved
    private_.releaseGlobally()
  }
  let panel = DragPanel(store)
  defer {
    // no real drag ran that would have taken the mouse-up: AppKit still waits for it
    panel.send(.leftMouseUp, .zero)
    panel.window.orderOut(nil)
  }
  try await panel.laidOut()
  expect(panel.rows.count == ids.count, "every clip")
  try await body(panel, ids)
}

/// Criteria 5 and 7: clicks reach SwiftUI as before, 4 points make a drag, and the window stays.
@MainActor
private func checkRowMouse(_ p: DragPanel, _ ids: [String: String]) async throws {
  let (a, b, frame) = (ids["a"]!, ids["b"]!, p.window.frame)
  expect(p.model.selected?.id == ids["c"], "the newest first")
  p.send(.leftMouseDown, p.point(a))
  p.send(.leftMouseUp, p.point(a))
  try await until("a click selects") { p.model.selected?.id == a }
  expect(p.begun.isEmpty && p.closed == 0 && p.drag.press == nil, "and starts no drag")

  let at = try await p.press(b)
  p.send(.leftMouseDragged, NSPoint(x: at.x + 3, y: at.y))
  expect(p.begun.isEmpty && !p.drag.active, "3 points are a click")
  p.send(.leftMouseDragged, NSPoint(x: at.x + 3, y: at.y + 3))
  expect(p.begun.count == 1 && p.drag.active, "more than 4 are a drag")
  let item = p.begun[0][0]
  let pb = scratchPasteboard()
  defer { pb.releaseGlobally() }
  pb.writeObjects(p.begun[0].compactMap { $0.item as? NSPasteboardWriting })
  expect(p.begun[0].count == 1 && pb.string(forType: .string) == "row b", "that row's clip")
  let row = p.rows[b]!
  expect(
    item.draggingFrame == row.convert(row.bounds, to: p.window.contentView), "from where it was")
  expect(item.imageComponents?.first?.contents is NSImage, "with its picture")
  p.drag.ended([])

  // a click after a drag that never told SwiftUI of a mouse-up
  for (n, id) in [(1, ids["c"]!), (2, a)] {
    for click in 1...n {
      p.send(.leftMouseDown, p.point(id), clicks: click)
      p.send(.leftMouseUp, p.point(id), clicks: click)
    }
    try await until("\(n) clicks") { n == 1 ? p.model.selected?.id == id : p.closed == 1 }
    expect(p.begun.count == 1, "no drag")
  }
  expect(Paster.pasteboard.string(forType: .string) == "row a", "a double-click pastes")

  // what a right-click on the row finds on its way up; nothing is shown
  let right = NSEvent.mouseEvent(
    with: .rightMouseDown, location: p.point(a), modifierFlags: [], timestamp: 0,
    windowNumber: p.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
  let menu = sequence(first: p.rows[a]! as NSView, next: \.superview)
    .first { $0.menu(for: right) != nil }?.menu(for: right)
  expect(menu?.items.first?.title == "Name… (⌘R)", "a right-click has the row's menu")

  for (id, row) in p.rows {
    for x in [5, 60, -5] as [CGFloat] {
      let hit = p.window.contentView?.hitTest(p.point(id, x: x))
      expect(hit === row && !row.mouseDownCanMoveWindow, "a row never moves the panel")
    }
  }
  let empty = p.window.contentView?.hitTest(NSPoint(x: 5, y: p.window.frame.height - 5))
  expect(empty?.mouseDownCanMoveWindow == true, "its empty area does")
  expect(p.window.frame == frame, "the window didn't move")
}

/// Criterion 1, with the mouse: no drag of a secret, in the practice, or while a field is typed in.
@MainActor
private func checkRowsThatStay(_ p: DragPanel, _ ids: [String: String]) async throws {
  let m = p.model
  /// Presses and moves a row; `reads` false: not even read.
  func stays(_ what: String, _ id: String, x: CGFloat = 60, reads: Bool = false) async {
    let at = p.point(id, x: x)
    if reads { await p.drag.pressed(id, at: at)?.value } else { p.send(.leftMouseDown, at) }
    expect(reads || p.drag.press == nil, "\(what): not a press")
    expect(!reads || p.drag.press?.items.isEmpty == true, "\(what): nothing to drag")
    p.send(.leftMouseDragged, NSPoint(x: at.x + 30, y: at.y))
    expect(p.begun.isEmpty && !p.drag.active, "\(what) stays")
    p.drag.released()
  }
  await stays("a secret", ids["secret"]!, reads: true)
  await stays("the ⌘N badge", ids["a"]!, x: -10)
  m.demo = Practice.clips
  await stays("the practice", ids["a"]!)
  m.demo = nil
  expect(m.startEdit(), "⌘E")
  await stays("the editor", ids["a"]!)
  _ = m.back()
  m.select(ids["a"]!)
  expect(m.startRename(), "⌘R")
  await stays("a name field", ids["b"]!)
  _ = m.back()
  m.query = "row"
  try await p.laidOut()
  m.startSaveSearch()
  expect(m.pin.naming != nil, "⌘D")
  await stays("a search's name", ids["b"]!)
  _ = m.back()
  m.query = ""
  try await p.laidOut()
  // begun while the mouse is down already
  let at = try await p.press(ids["b"]!)
  expect(m.startEdit(), "⌘E during a press")
  p.send(.leftMouseDragged, NSPoint(x: at.x + 30, y: at.y))
  expect(p.begun.isEmpty, "stays too")
  _ = m.back()
  // gone meanwhile (another device deleted it)
  try p.store.delete(id: ids["c"]!)
  await stays("a deleted clip", ids["c"]!, reads: true)
  try await p.start(ids["picture"]!)
  expect(p.begun[0].first?.item is PicturePromise, "a picture goes as one")
  p.drag.ended([])
}

/// Criterion 1: a clip that became a secret, or was deleted, while the mouse was down.
@MainActor
private func checkSecretMeanwhile(_ p: DragPanel, _ ids: [String: String]) async throws {
  func stays(_ what: String, _ id: String, _ change: () throws -> Void) async throws {
    let at = try await p.press(id)
    try change()
    for x in [30, 60] as [CGFloat] {
      p.send(.leftMouseDragged, NSPoint(x: at.x + x, y: at.y))
      expect(p.begun.isEmpty && !p.drag.active && p.drag.press == nil, "\(what) stays")
    }
    p.send(.leftMouseUp, at)
  }
  try await stays("a clip flagged as it is", ids["a"]!) {
    let same = try p.store.upsert(textClip("row a", secret: true))
    expect(same == ids["a"], "the same row")
  }
  try await stays("a clip after ⌘U", ids["b"]!) {
    expect(try p.store.setSecret(id: ids["b"]!, true) != nil, "⌘U")
  }
}

/// Criterion 3: a picture copied in Finder brings its file's URL too, but only while that file is there.
@MainActor
private func checkPictureFile(_ p: DragPanel, _: [String: String]) async throws {
  let file = URL(filePath: checkTemp + "a7 picture.png")
  let data = encoded(testImage(40, 30), .png)
  try data.write(to: file)
  var new = need(imageClip(data, uti: "public.png", sourceApp: nil))
  new.blobs.append(("public.file-url", Data(file.absoluteString.utf8)))
  let id = try p.store.upsert(new)
  for there in [true, false] {
    if !there { try FileManager.default.removeItem(at: file) }
    await p.drag.pressed(id, at: .zero)?.value
    let pb = scratchPasteboard()
    defer { pb.releaseGlobally() }
    pb.writeObjects(p.drag.press?.items ?? [])
    expect(pb.string(forType: .fileURL) == (there ? file.absoluteString : nil), "file: \(there)")
    expect(pb.data(forType: .png) == data, "the picture, file: \(there)")
    expect(pb.canReadObject(forClasses: [NSFilePromiseReceiver.self]), "a promise: \(there)")
  }
  p.drag.released()
}

/// Criterion 6.
@MainActor
private func checkDragEnd(_ p: DragPanel, _ ids: [String: String]) async throws {
  let (id, session) = (ids["a"]!, NSDraggingSession())
  _ = Unmanaged.passRetained(session)  // it never ran: its dealloc would complain
  func used() throws -> Int64 { need(try p.store.clip(id: id)).lastUsedAt }
  let (before, source) = (try used(), p.drag as NSDraggingSource)
  try await p.start(id)
  source.draggingSession?(session, endedAt: .zero, operation: [])
  expect(try used() == before && p.closed == 0 && !p.drag.active, "cancelled: nothing happened")
  try await p.start(id)
  source.draggingSession?(session, endedAt: .zero, operation: .copy)
  expect(try used() > before && p.closed == 1 && !p.drag.active, "dropped: used, and closed")
  source.draggingSession?(session, endedAt: .zero, operation: .copy)
  expect(p.closed == 1, "once")
  expect(source.draggingSession(session, sourceOperationMaskFor: .outsideApplication) == .copy, "→")
  expect(source.draggingSession(session, sourceOperationMaskFor: .withinApplication) == [], "←")
  expect(source.ignoreModifierKeys?(for: session) == true, "a held ⌘ changes nothing")
}

/// The panel outlives the drag: not closed by another key window, by a key, or by a ⌘ let go.
@MainActor
private func checkPanelDuringDrag(_ p: DragPanel, _ ids: [String: String]) async throws {
  let (m, c) = (p.model, p.controller)
  expect(m.startEdit(), "⌘E")  // off screen a field gets the keyboard only when it moves
  try await until("the panel's editor") { c.focusedEditor?.window != nil }
  let window = need(c.focusedEditor?.window)
  _ = m.back()
  func loseKey() {
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
  }
  loseKey()
  expect(p.closed == 1, "a click outside closes the panel")
  m.step(1)
  expect(m.armed, "⌘V steps")
  try await p.start(ids["a"]!)
  expect(!m.armed, "a ⌘ let go pastes nothing now")
  let at = m.selection
  loseKey()
  m.step(1)
  expect(p.closed == 1 && !m.armed, "the panel stays")
  let esc = ProcessInfo.processInfo.systemUptime
  expect(c.handleKey(125, [], "") && m.selection == at, "keys are the drag's")
  p.drag.ended([])
  expect(m.startEdit(), "⌘E")
  expect(c.handleKey(53, [], "", at: esc) && m.pin.edit != nil, "also an Esc that comes late")
  expect(c.handleKey(53, [], "") && m.pin.edit == nil, "then it's the panel's")
  expect(c.handleKey(125, [], "", at: esc) && m.selection == at + 1, "no other key")
  expect(c.handleKey(126, [], "", at: 0) && m.selection == at, "nor one without a time")
  expect(p.drag.owns(53, at: esc) && !p.drag.owns(53, at: 0), "nor such an Esc")
  expect(!p.drag.owns(53, at: ProcessInfo.processInfo.systemUptime), "nor the next Esc")
  m.reset()
  expect(!p.drag.owns(53, at: esc), "nor any once the panel opens again")
  loseKey()
  expect(p.closed == 2, "and a click outside closes it")
}
