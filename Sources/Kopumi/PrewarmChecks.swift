// T16 checks: prewarm freshness, the slider floor, Store.version, and show() applying a prewarm
// with no main-thread database read.
import AppKit
import KopumiCore

/// Pure rules: when a prewarm may be shown, the cached caret, the hold slider's floor.
func checkPrewarmRules() {
  let s: UInt64 = 1_000_000_000
  let p = Prewarmed(
    pid: 42, caret: CGRect(x: 1, y: 2, width: 3, height: 4), clips: [], unread: [], thumbs: [:],
    storeVersion: 7, at: 10 * s)
  precondition(Prewarmed.isFresh(p, pid: 42, version: 7, now: 10 * s + s / 2), "fresh")
  precondition(!Prewarmed.isFresh(p, pid: 43, version: 7, now: 10 * s), "other target app")
  precondition(!Prewarmed.isFresh(p, pid: nil, version: 7, now: 10 * s), "no target app")
  precondition(!Prewarmed.isFresh(p, pid: 42, version: 8, now: 10 * s), "store written since")
  precondition(!Prewarmed.isFresh(p, pid: 42, version: 7, now: 11 * s), "a second old")
  precondition(!Prewarmed.isFresh(p, pid: 42, version: 7, now: 9 * s), "clock before it: never")
  precondition(Prewarmed.caretUsable(p, pid: 42, now: 10 * s), "a write doesn't move the caret")
  precondition(!Prewarmed.caretUsable(p, pid: 43, now: 10 * s), "caret of another app")

  // The prewarmed caret wins, even when AX had none (then the mouse, never another field's caret).
  let far = CGRect(x: 7, y: 7, width: 1, height: 1)
  precondition(Prewarmed.caret(p, pid: 42, now: 10 * s) { far } == p.caret, "prewarmed caret")
  let noCaret = Prewarmed(
    pid: 42, caret: nil, clips: [], unread: [], thumbs: [:], storeVersion: 7, at: 10 * s)
  precondition(
    Prewarmed.caret(noCaret, pid: 42, now: 10 * s) { far } == nil, "no caret then: mouse, no AX")
  precondition(Prewarmed.caret(p, pid: 43, now: 10 * s) { far } == far, "other app: ask now")
  precondition(Prewarmed.caret(nil, pid: 42, now: 10 * s) { far } == far, "no prewarm: ask now")

  let e = Caret.Entry(element: 5, rect: CGRect(x: 9, y: 9, width: 1, height: 1), at: 10 * s)
  precondition(Caret.cached(e, element: 5, now: 12 * s) == e.rect, "same element, recent")
  precondition(Caret.cached(e, element: nil, now: 12 * s) == e.rect, "element unknown: last one")
  precondition(Caret.cached(e, element: 6, now: 12 * s) == nil, "another field")
  precondition(Caret.cached(e, element: 5, now: 16 * s) == nil, "too old")
  precondition(Caret.cached(nil, element: 5, now: 10 * s) == nil, "nothing cached")

  precondition(Prefs.holdFloor(keyRepeatMs: 0) == 200, "never below 200")
  precondition(Prefs.holdFloor(keyRepeatMs: 225) == 250, "above the key repeat delay")
  precondition(Prefs.holdFloor(keyRepeatMs: 250) == 250, "on the grid")
  precondition(Prefs.holdFloor(keyRepeatMs: 600) == 300, "capped: the 300 ms default stays valid")
  precondition(Prefs.manualHoldDelayMs >= Prefs.minHoldMs, "Prefs never returns less")
}

/// The prewarm end to end on a temp store: read off main, applied by show's `prepare()` without a
/// single main-thread query (the main store traps if touched), never applied once stale or cancelled.
@MainActor
func checkPrewarm() async throws {
  let path = NSTemporaryDirectory() + "kopumi-prewarm-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  try await prewarmScenario(path)  // its connections are closed before the files go
}

@MainActor
private func prewarmScenario(_ path: String) async throws {
  let store = try Store(path: path, deviceId: "mac")

  // Store.version: a write bumps it, a read doesn't (a few tries: another check's background
  // write may land meanwhile).
  let quiet = try (0..<5).contains { _ in
    let v = Store.version.load(ordering: .acquiring)
    _ = try store.recent(limit: 5)
    return Store.version.load(ordering: .acquiring) == v
  }
  precondition(quiet, "a read doesn't bump the version")
  let v0 = Store.version.load(ordering: .acquiring)
  try store.upsert(textClip("old"), now: 1)
  precondition(Store.version.load(ordering: .acquiring) > v0, "a write bumps the version")
  // In a transaction the writes become visible at COMMIT: that bumps it too.
  try store.run("BEGIN IMMEDIATE")
  try store.run("INSERT INTO kv(key, value) VALUES('t16', '1')")
  let beforeCommit = Store.version.load(ordering: .acquiring)
  try store.run("COMMIT")
  precondition(Store.version.load(ordering: .acquiring) > beforeCommit, "COMMIT bumps the version")

  let png = pngData(width: 2400, height: 1600)
  let img = need(imageClip(png, uti: "public.png", sourceApp: nil))
  let imageId = try store.upsert(img, now: 2)
  try store.upsert(textClip("newest"), now: 3)

  let controller = PanelController(store: store, embedder: Embedder())
  let me = getpid()
  // again if another check's background write landed meanwhile: that rightly makes it stale
  for _ in 0..<5 {
    await controller.prewarm(pid: me)?.value
    if controller.prewarmed?.storeVersion == Store.version.load(ordering: .acquiring) { break }
  }
  let p = need(controller.prewarmed, "prewarm finished")
  precondition(p.clips.map(\.text) == ["newest", nil, "old"], "the empty-query list")
  precondition(p.thumbs[imageId] != nil, "the top image's thumbnail is ready")

  store.forbidMain = true  // any query on the main store now traps
  _ = controller.prepare(now: p.at)  // a busy Mac may need over the second it stays fresh
  // T19: the ↩ label at the first frame comes from the prewarmed row (rich text), no read
  precondition(controller.model.pastePlans?.main.label == "formatted", "label from the prewarm")
  store.forbidMain = false
  precondition(controller.prewarmed == nil, "used once")
  precondition(controller.model.clips.map(\.id) == p.clips.map(\.id), "applied the prewarmed list")
  precondition(controller.model.target?.processIdentifier == me, "the app frontmost at ⌘V-down")
  let thumb = controller.model.clips.first { $0.id == imageId }.flatMap(controller.model.image)
  precondition(thumb != nil, "the preview is a thumbnail at the first frame")

  // A write after the prewarm: it is never shown, the list is read again.
  await controller.prewarm(pid: me)?.value
  precondition(controller.prewarmed != nil, "prewarmed again")
  try store.upsert(textClip("copied during the hold"), now: 4)
  _ = controller.prepare()
  precondition(controller.model.clips.first?.text == "copied during the hold", "stale: read again")

  // A tap: the prewarm is cancelled and never lands.
  let task = controller.prewarm(pid: me)
  controller.cancelPrewarm()
  await task?.value
  precondition(controller.prewarmed == nil, "cancelled prewarm never lands")
}

/// The value, or the check fails with `message`.
func need<T>(_ value: T?, _ message: String = "missing value") -> T {
  guard let value else { preconditionFailure(message) }
  return value
}

/// A test picture (a gradient: cheap to encode, real pixels to decode).
func pngData(width: Int, height: Int) -> Data {
  let ctx = need(
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  let colors = [
    CGColor(red: 1, green: 0.4, blue: 0, alpha: 1), CGColor(red: 0, green: 0.3, blue: 1, alpha: 1),
  ]
  let g = need(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil))
  ctx.drawLinearGradient(
    g, start: .zero, end: CGPoint(x: width, y: height), options: [])
  let rep = NSBitmapImageRep(cgImage: need(ctx.makeImage()))
  return need(rep.representation(using: .png, properties: [:]))
}
