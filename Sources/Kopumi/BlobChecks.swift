// T14 checks: BlobFetcher (single-flight, the cap of 3, priority, retries), the eager policy, the
// auto-apply follow-up rule, and the thumbnail in meta.
import AppKit
import KopumiCore
import UniformTypeIdentifiers

@MainActor
func checkBlobFetcher() async throws {
  var clock: Int64 = 1_000_000
  var calls: [String: Int] = [:]
  var running = 0
  var maxRunning = 0
  let f = BlobFetcher { id, progress in
    calls[id, default: 0] += 1
    running += 1
    maxRunning = max(maxRunning, running)
    defer { running -= 1 }
    progress(5, 10)
    try await Task.sleep(for: .milliseconds(30))
    if id.hasPrefix("missing") { throw BlobError.notFound }
    if id.hasPrefix("broken") { throw SyncError("boom") }
  }
  f.now = { clock }
  var landed: [String] = []
  f.onBlob = { landed.append($0) }
  func settle() async throws {
    for _ in 0..<3000 where f.busy { try await Task.sleep(for: .milliseconds(10)) }
    precondition(!f.busy, "fetcher settles")
  }

  // Cap and priority: three start at once, then the user's ask, then fresh, then the rest in order.
  f.enqueue(["n1", "n2", "n3", "n4", "n5"])
  f.enqueue(["f1"], priority: .fresh)
  f.prefetch(["h1"])
  f.enqueue(["n1", "n4", "n4"])  // in flight / queued: never twice
  precondition(f.inFlight.count == 3, "3 at once: \(f.inFlight.count)")
  var progressSeen = false
  // joins the one in flight
  try await f.fetchNow("n1") { got, of in progressSeen = got == 5 && of == 10 }
  try await settle()
  precondition(maxRunning == BlobFetcher.maxConcurrent && f.peak == 3, "cap: \(maxRunning)")
  precondition(
    f.starts == ["n1", "n2", "n3", "h1", "f1", "n4", "n5"], "priority order: \(f.starts)")
  precondition(calls.values.allSatisfy { $0 == 1 }, "single-flight: \(calls)")
  precondition(Set(landed) == Set(f.starts) && progressSeen, "onBlob for each: \(landed)")

  // A paste jumps the queue: queued behind three in flight, it starts next.
  f.enqueue(["a1", "a2", "a3", "a4"])
  async let pasted: Void = f.fetchNow("p1")
  try await pasted
  let p1 = f.starts.firstIndex(of: "p1")!
  let a4 = f.starts.firstIndex(of: "a4")!
  precondition(p1 < a4, "the paste goes before the queue: \(f.starts)")
  try await settle()

  // 404: retried 30 s later, then 1 min; a normal enqueue waits, the user's ask doesn't.
  f.enqueue(["missing1"])
  try await settle()
  precondition(f.retryAt["missing1"] == clock + 30_000, "404 backs off 30 s")
  f.enqueue(["missing1"])
  precondition(!f.busy, "not before its retry")
  clock += 30_001
  f.enqueue(["missing1"])
  try await settle()
  precondition(f.retryAt["missing1"] == clock + 60_000, "then 1 min")
  var threw = false
  do { try await f.fetchNow("missing1") } catch { threw = (error as? BlobError) == .notFound }
  precondition(threw && calls["missing1"] == 3, "fetchNow skips the wait and reports the 404")
  f.enqueue(["broken1"])
  try await settle()
  precondition(f.retryAt["broken1"] == clock + 600_000, "other failures: 10 min")
  precondition(!landed.contains("missing1") && !landed.contains("broken1"), "no onBlob on failure")
  precondition(BlobFetcher.retryDelay(BlobError.notFound, misses: 30) == 3_600_000, "1 h cap")
  try checkBlobRules()
  print("blob fetcher passed")
  try await checkLan()  // T49 (LanChecks.swift)
  try await checkLanFiles()  // T49 phase 2 (LanFileChecks.swift)
}

/// The eager policy, the auto-apply follow-up rule, and saving a picture for a deleted clip.
private func checkBlobRules() throws {
  // The eager policy (T14 step 8).
  let mb = 1_000_000
  precondition(BlobPolicy.eager(bytes: nil, expensive: true, fresh: false), "old record: as before")
  precondition(BlobPolicy.eager(bytes: 2 * mb, expensive: true, fresh: false), "small")
  precondition(BlobPolicy.eager(bytes: 8 * mb, expensive: false, fresh: false), "unmetered")
  precondition(BlobPolicy.eager(bytes: 8 * mb, expensive: true, fresh: true), "fresh")
  precondition(
    !BlobPolicy.eager(bytes: 8 * mb, expensive: true, fresh: false), "big, metered: waits")

  // The auto-apply follow-up (T14 step 3).
  let p = PendingImageApply(id: "img", decidedAt: 1000, lastUsedAt: 900)
  precondition(p.ready(landed: "img", lastLocal: 500, now: 5000), "lands in time")
  precondition(!p.ready(landed: "other", lastLocal: 500, now: 5000), "another picture")
  precondition(!p.ready(landed: "img", lastLocal: 1001, now: 5000), "copied here since")
  precondition(!p.ready(landed: "img", lastLocal: 500, now: 900 + Freshness.freshMs + 1), "stale")
  // A clip deleted while its picture downloaded gets no orphan blob, and says so.
  let st = try Store(path: ":memory:", deviceId: "me")
  expect(try !st.saveBlob(id: "gone", uti: "public.png", data: Data([1])), "no clip: not saved")
}

/// T14 step 6: an image clip carries a ≤ 16 KB JPEG thumbnail and its size; a file only its size.
func checkThumbMeta() throws {
  // A noisy 4K picture: its thumbnail needs the quality loop to fit.
  let big = imageClip(
    encoded(testImage(3840, 2160, noise: true), .png), uti: "public.png", sourceApp: nil)!
  let small = imageClip(
    encoded(testImage(320, 200), .png), uti: "public.png", sourceApp: nil)!
  for c in [big, small] {
    let raw = Data(base64Encoded: c.meta["thumb"] ?? "")
    precondition(raw != nil && raw!.count <= ImagePipeline.recordThumbBytes, "thumb ≤ 16 KB")
    precondition(c.meta["thumbMime"] == "image/jpeg", "thumb mime")
    let t = ImagePipeline.thumbnail(raw!, maxPixel: 1000)
    precondition(t != nil && max(t!.width, t!.height) <= 256, "thumb decodes, ≤ 256 px")
    precondition(c.meta["bytes"] == "\(c.blobs[0].data.count)", "bytes = the stored picture")
  }
  // Read back alone, as the iPhone keyboard does (T42).
  let st = try Store(path: ":memory:", deviceId: "me")
  let kept = try st.upsert(small)
  expect(try st.recordThumb(id: kept)?.base64EncodedString() == small.meta["thumb"], "read")
  expect(try st.recordThumb(id: "gone") == nil, "no clip")
  // Transparent: on white, not black.
  let clear = imageClip(
    encoded(clearImage(64, 64), .png), uti: "public.png", sourceApp: nil)!
  let px = ImagePipeline.thumbnail(Data(base64Encoded: clear.meta["thumb"]!)!, maxPixel: 64)!
  let ctx = CGContext(
    data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  ctx.draw(px, in: CGRect(x: 0, y: 0, width: 1, height: 1))
  let p = ctx.data!.assumingMemoryBound(to: UInt8.self)
  precondition(p[0] > 240 && p[1] > 240 && p[2] > 240, "transparent → white: \(p[0])")
  // A single file: its size, never a thumbnail.
  let dir = NSTemporaryDirectory() + "kopumi-thumb-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let url = URL(fileURLWithPath: dir + "/notes.txt")
  try Data(repeating: 65, count: 1234).write(to: url)
  let file = Watcher.build(
    PasteSnapshot(
      changeCount: 1, sourceApp: nil,
      payload: .files([url], single: .init(isRegular: true, size: 1234, mtime: 1))))!
  precondition(file.meta["bytes"] == "1234" && file.meta["thumb"] == nil, "file: bytes only")
  print("thumb meta passed")
}

/// A fully transparent square.
func clearImage(_ w: Int, _ h: Int) -> CGImage {
  CGContext(
    data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
}
