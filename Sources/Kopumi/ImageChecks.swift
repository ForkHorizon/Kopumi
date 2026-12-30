// T13 self-checks: the image pipeline (lossless PNG, size checked after transcoding, pixel dedupe,
// lazy paste types, sync payload, async previews). Part of `Kopumi --check`.
import AppKit
import ImageIO
import KopumiCore
import SwiftUI
import UniformTypeIdentifiers

/// A w×h RGBA picture: a smooth gradient (PNG shrinks it a lot), or random noise (it can't).
/// `poke` changes one pixel. `bits` 16 makes a 16-bit-per-channel image.
func testImage(_ w: Int, _ h: Int, noise: Bool = false, poke: Bool = false, bits: Int = 8)
  -> CGImage
{
  let bpc = bits / 8
  var px = [UInt8](repeating: 0, count: w * h * 4 * bpc)
  var rng = SystemRandomNumberGenerator()
  for y in 0..<h {
    for x in 0..<w {
      let i = (y * w + x) * 4 * bpc
      let v: [UInt8] =
        noise
        ? [UInt8.random(in: 0...255, using: &rng), .random(in: 0...255, using: &rng), 77, 255]
        : [UInt8(x * 255 / max(w - 1, 1)), UInt8(y * 255 / max(h - 1, 1)), 128, 255]
      for c in 0..<4 { px[i + c * bpc] = v[c] }  // 16-bit: one byte of each channel
    }
  }
  if poke { px[(h / 2 * w + w / 2) * 4 * bpc] ^= 0x01 }
  let info =
    CGImageAlphaInfo.premultipliedLast.rawValue
    | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)
  let ctx = CGContext(
    data: &px, width: w, height: h, bitsPerComponent: bits, bytesPerRow: w * 4 * bpc,
    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info)!
  return ctx.makeImage()!
}

func encoded(_ img: CGImage, _ type: UTType) -> Data {
  let out = NSMutableData()
  let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, img, nil)
  precondition(CGImageDestinationFinalize(dest), "encode \(type)")
  return out as Data
}

@MainActor
func checkImagePipeline() async throws {
  let pb = NSPasteboard(name: .init("kopumi-check-images-\(UUID())"))
  defer { pb.releaseGlobally() }
  @MainActor func snap(_ data: Data, _ type: NSPasteboard.PasteboardType) -> PasteSnapshot {
    pb.clearContents()
    pb.setData(data, forType: type)
    return Watcher.snapshot(pb, sourceApp: "com.apple.Preview")!
  }

  // A 5K Retina capture: ~59 MB of TIFF, stored as a lossless PNG under 20 MB, never dropped.
  let retina = testImage(5120, 2880)
  let tiff = encoded(retina, .tiff)
  expect(tiff.count > Watcher.maxBlobBytes, "fixture is over 20 MB: \(tiff.count)")
  var times: [Double] = []
  var big: PasteSnapshot?
  pb.clearContents()
  pb.setData(tiff, forType: .tiff)
  for _ in 0..<5 {
    let t0 = Date()
    big = Watcher.snapshot(pb, sourceApp: "com.apple.Preview")  // the main-actor part only
    times.append(Date().timeIntervalSince(t0) * 1000)
  }
  let sorted = times.sorted()
  print(
    String(
      format: "capture of a %.0f MB TIFF: main-thread part best %.1f ms, median %.1f ms (5 runs)",
      Double(tiff.count) / 1e6, sorted[0], sorted[2]))
  print(loadNote())
  // Best of 5: the floor isn't inflated by other load on the Mac (rule 11).
  expect(sorted[0] < 16, "main-thread part of a 59 MB TIFF copy took \(sorted[0]) ms")

  try await withTempStores { store, capturer in
    guard let saved = await capturer.ingest(big!) else { preconditionFailure("5K TIFF dropped") }
    let blobs = try store.blobs(id: saved.id)
    expect(
      blobs.count == 1 && blobs[0].uti == UTType.png.identifier
        && blobs[0].data.count < Watcher.maxBlobBytes,
      "5K TIFF stored as PNG: \(blobs.map { ($0.uti, $0.data.count) })")
    expect(
      saved.clip.meta["w"] == "5120" && saved.clip.meta["h"] == "2880"
        && saved.clip.meta["lossy"] == nil, "size, not lossy: \(saved.clip.meta.keys)")
    expect(saved.clip.contentHash == Watcher.hash("image", blobs[0].data), "hash of stored PNG")
    let back = CGImageSourceCreateWithData(blobs[0].data as CFData, nil)
      .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }!
    expect(ImagePipeline.pixelKey(back) == ImagePipeline.pixelKey(retina), "PNG is lossless")

    // Same pixels as PNG and as TIFF: one clip. One pixel different: two.
    let small = testImage(64, 48)
    let a = await capturer.ingest(snap(encoded(small, .png), .png))!
    let b = await capturer.ingest(snap(encoded(small, .tiff), .tiff))!
    expect(a.id == b.id, "cross-container duplicate is one clip")
    expect(try store.blobs(id: a.id).map(\.uti) == [UTType.png.identifier], "first bytes kept")
    let c = await capturer.ingest(snap(encoded(testImage(64, 48, poke: true), .png), .png))!
    expect(c.id != a.id, "a one-pixel difference is a new clip")
    expect(try store.liveCount() == 3, "three clips: 5K, small, poked")
    // At launch, the same pixels in another container are already kept.
    expect(
      await capturer.ingest(snap(encoded(small, .tiff), .tiff), ifNew: true) == nil,
      "launch capture: pixels already kept")
    // A deleted clip's pixels are free again.
    try store.delete(id: c.id)
    let c2 = await capturer.ingest(snap(encoded(testImage(64, 48, poke: true), .png), .png))!
    expect(c2.id != c.id, "re-copy after delete is a new clip")
  }

  let noise = try await checkLossyAndDepth()

  try checkBackfill()
  try checkImageFiles(pb)
  try await checkLazyPaste(small: testImage(64, 48))
  checkImagePayload(noise: noise)
  try await checkPreviewCache()
  print("image pipeline passed")
}

/// Lossy only when it must be (screenshots too), several frames never merged, 16 bits kept.
/// Returns the noise image (the payload check reuses it).
@MainActor
private func checkLossyAndDepth() async throws -> CGImage {
  // A ⌘⇧3 screenshot over 20 MB is kept too (lossy), not dropped.
  try await withTempStores { store, capturer in
    let path = NSTemporaryDirectory() + "kopumi-shot-\(UUID()).png"
    defer { try? FileManager.default.removeItem(atPath: path) }
    let shot = encoded(testImage(5120, 2880, noise: true), .png)
    expect(shot.count > Watcher.maxBlobBytes, "screenshot fixture over 20 MB")
    try shot.write(to: URL(fileURLWithPath: path))
    let stored = await capturer.screenshot(path)
    expect(stored != nil && stored!.count <= Watcher.maxBlobBytes, "big screenshot kept")
    expect(try store.recent(limit: 1).first?.lossy == true, "screenshot marked lossy")
  }

  // Animated GIFs with the same first frame: never merged (no pixel key for several frames).
  let gif = { () -> Data in
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, 2, nil)!
    CGImageDestinationAddImage(dest, testImage(16, 16), nil)
    CGImageDestinationAddImage(dest, testImage(16, 16, poke: true), nil)
    CGImageDestinationFinalize(dest)
    return out as Data
  }
  expect(ImagePipeline.normalize(gif())?.pixelKey == nil, "animated: no pixel key")

  // A picture that can't fit losslessly: HEIC, marked lossy; still over: halved until it fits.
  let noise = testImage(5120, 2880, noise: true)
  let noisy = ImagePipeline.normalize(encoded(noise, .tiff))!
  expect(
    noisy.lossy && noisy.type == .heic && noisy.data.count <= Watcher.maxBlobBytes,
    "noise: lossy HEIC \(noisy.type) \(noisy.data.count)")
  let clip = imageClip(encoded(noise, .tiff), uti: UTType.tiff.identifier, sourceApp: nil)!
  expect(clip.meta["lossy"] == "1" && clip.blobs[0].uti == UTType.heic.identifier, "meta.lossy")
  let tiny = ImagePipeline.normalize(
    encoded(testImage(800, 600, noise: true), .png), maxBytes: 20_000)!
  let tinySize = CGImageSourceCreateWithData(tiny.data as CFData, nil)
    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }!
  expect(
    tiny.lossy && tiny.data.count <= 20_000 && tinySize.width < 800,
    "halved until it fits: \(tiny.data.count) at \(tinySize.width)")
  expect(ImagePipeline.normalize(Data(repeating: 7, count: 100)) == nil, "not a picture")

  // 16-bit TIFF → 16-bit PNG.
  let deep = ImagePipeline.normalize(encoded(testImage(32, 32, bits: 16), .tiff))!
  let deepImg = CGImageSourceCreateWithData(deep.data as CFData, nil)
    .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }!
  expect(
    deep.type == .png && deepImg.bitsPerComponent == 16,
    "16-bit kept: \(deepImg.bitsPerComponent)")
  return noise
}

/// Finder image files: `meta.file` follows the stored type; the file URL still pastes the file.
@MainActor
private func checkImageFiles(_ pb: NSPasteboard) throws {
  let dir = NSTemporaryDirectory() + "kopumi-images-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  for (name, type, want) in [
    ("scan.tiff", UTType.tiff, "scan.png"), ("photo.jpg", .jpeg, "photo.jpg"),
    ("shot.png", .png, "shot.png"),
  ] {
    let url = URL(fileURLWithPath: dir + "/" + name)
    try encoded(testImage(40, 30), type).write(to: url)
    pb.clearContents()
    pb.writeObjects([url as NSURL])
    let c = Watcher.capture(pb, sourceApp: "com.apple.finder")!
    expect(c.kind == .image && c.meta["file"] == want, "\(name) → \(c.meta["file"] ?? "-")")
    let ext = (want as NSString).pathExtension
    expect(
      UTType(filenameExtension: ext)?.identifier == c.blobs[0].uti,
      "\(name): extension matches the stored type")
    expect(
      c.blobs.last?.uti == NSPasteboard.PasteboardType.fileURL.rawValue, "\(name): file URL kept")
  }
}

/// ⌘V writes the stored type only; TIFF (and PNG) are encoded when an app asks (QA #21).
@MainActor
private func checkLazyPaste(small: CGImage) async throws {
  let pb = NSPasteboard(name: .init("kopumi-check-lazy-\(UUID())"))
  defer { pb.releaseGlobally() }
  for (type, lazyPNG) in [(UTType.heic, true), (.jpeg, true), (.png, false)] {
    let data = encoded(small, type)
    pb.clearContents()
    let item = NSPasteboardItem()
    item.setData(data, forType: .init(type.identifier))
    let before = LazyImage.encodes
    addImageTypes(item, [(type.identifier, data)])
    pb.writeObjects([item])
    expect(LazyImage.encodes == before, "\(type): nothing encoded at paste")
    let tiff = pb.data(forType: .tiff)
    expect(
      tiff.flatMap { NSBitmapImageRep(data: $0) }?.pixelsWide == 64, "\(type): TIFF on demand")
    expect(LazyImage.encodes == before + 1, "\(type): one encode, when asked")
    let png = pb.data(forType: .png)
    expect(
      lazyPNG ? LazyImage.encodes == before + 2 && png != nil : png == data,
      "\(type): PNG \(lazyPNG ? "on demand" : "as stored")")
  }
  pb.clearContents()  // the pasteboard lets go: the providers are released
  for _ in 0..<3000 where !LazyImage.live.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
  expect(LazyImage.live.isEmpty, "providers released: \(LazyImage.live.count)")
}

/// Sync sends stored bytes as is; a legacy TIFF goes as PNG, over 8 MB as HEIC.
private func checkImagePayload(noise: CGImage) {
  let png = encoded(testImage(16, 16), .png)
  expect(imagePayload([(UTType.png.identifier, png)]).map { $0.data == png } == true, "as stored")
  let heic = encoded(testImage(16, 16), .heic)
  expect(imagePayload([(UTType.heic.identifier, heic)])?.mime == "image/heic", "HEIC as is")
  expect(
    imagePayload([(UTType.tiff.identifier, encoded(testImage(16, 16), .tiff))])?.mime
      == "image/png", "legacy TIFF as PNG")
  let bigPNG = encoded(noise, .png)
  expect(bigPNG.count > 8_000_000, "fixture over 8 MB")
  let sent = imagePayload([(UTType.png.identifier, bigPNG)])
  expect(
    sent?.mime == "image/heic" && sent!.data.count <= 8_000_000,
    "over 8 MB: HEIC \(sent?.mime ?? "-") \(sent?.data.count ?? 0)")
}

/// Previews: nil at first (decoding off main), then a thumbnail no bigger than the preview.
@MainActor
private func checkPreviewCache() async throws {
  let store = try Store(path: ":memory:", deviceId: "x")
  for i in 0..<3 {
    try store.upsert(
      imageClip(
        encoded(testImage(20 + i, 20), .png), uti: UTType.png.identifier, sourceApp: nil)!,
      now: Int64(i + 1))
  }
  let big = imageClip(
    encoded(testImage(3000, 2000), .png), uti: UTType.png.identifier, sourceApp: nil)!
  try store.upsert(big, now: 10)  // the newest: selected
  let model = PanelModel(store: store, embedder: Embedder())
  model.reset()
  let first = model.clips[0]
  expect(model.image(for: first) == nil && model.thumbsLoading, "no decode on main: loads async")
  for _ in 0..<3000 where model.thumbsLoading { try await Task.sleep(for: .milliseconds(10)) }
  let img = model.image(for: first)
  let px = Int(img.map { max($0.size.width, $0.size.height) } ?? 0)  // size .zero: 1 pt = 1 px
  expect(px > 0 && px <= PanelModel.thumbPixels, "thumbnail at preview size: \(px)")
  // The neighbour was prefetched.
  expect(model.image(for: model.clips[1]) != nil, "selection +1 prefetched")
}

/// Idle maintenance turns pre-T13 TIFF rows into PNG (contentHash kept) and gives them a pixel key,
/// so a later copy of the same picture is a re-copy.
@MainActor
private func checkBackfill() throws {
  let store = try Store(path: ":memory:", deviceId: "x")
  let tiff = encoded(testImage(50, 40), .tiff)
  let legacy = Watcher.hash("image", tiff)
  let id = try store.upsert(
    NewClip(kind: .image, text: nil, contentHash: legacy, blobs: [(UTType.tiff.identifier, tiff)]))
  let steps = try store.maintain(budgetMs: 60_000)
  expect(steps.contains("pictures"), "backfill ran: \(steps)")
  let blobs = try store.blobs(id: id)
  expect(blobs.map(\.uti) == [UTType.png.identifier], "TIFF row now PNG: \(blobs.map(\.uti))")
  expect(try store.has(contentHash: legacy), "contentHash kept")
  let again = imageClip(
    encoded(testImage(50, 40), .png), uti: UTType.png.identifier, sourceApp: nil)!
  expect(try store.upsert(again) == id, "same pixels copied again: the old row")
}

/// A picture that wasn't loaded before the panel opened (one from a phone): the open preview shows it
/// once it is decoded, not only after another clip was selected.
@MainActor
func checkPreviewAppears() async throws {
  let store = try Store(path: ":memory:", deviceId: "check")
  let red = CGContext(
    data: nil, width: 1084, height: 2412, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  red.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
  red.fill(CGRect(x: 0, y: 0, width: 1084, height: 2412))
  try store.upsert(imageClip(encoded(red.makeImage()!, .png), uti: "public.png", sourceApp: nil)!)
  let model = PanelModel(store: store, embedder: Embedder())
  model.reset()
  let view = NSHostingView(rootView: panel(model))
  view.frame = NSRect(x: 0, y: 0, width: 720, height: 400)
  let window = NSWindow(
    contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentView = view
  func redPixels() -> Int {
    view.layoutSubtreeIfNeeded()
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    var n = 0
    for x in stride(from: 0, to: rep.pixelsWide, by: 8) {
      for y in stride(from: 0, to: rep.pixelsHigh, by: 8) {
        if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.redComponent > 0.8,
          c.greenComponent < 0.35, c.blueComponent < 0.35
        {
          n += 1
        }
      }
    }
    return n
  }
  expect(redPixels() == 0, "nothing decoded yet")
  for _ in 0..<500 where model.thumbsLoading || model.thumbsLoaded == 0 {
    try await Task.sleep(for: .milliseconds(20))
  }
  for _ in 0..<1500 where redPixels() < 50 { try await Task.sleep(for: .milliseconds(20)) }
  expect(redPixels() >= 50, "the open preview shows a picture once it is decoded")
}
