// `Kopumi --bench` (T16): the latency budgets on a seeded 5k-clip history. Exits 1 when one fails.
import AppKit
import KopumiCore

/// Seeds a temp store with 5,000 clips (50 images, the top three 5K PNG/TIFF), then times the hot
/// main-thread paths. Each number is the median of `runs`. Nothing is shown on screen, no key is
/// posted, and the paste goes to a private pasteboard, never the user's clipboard.
@MainActor
func runBench(runs: Int = 9) async throws -> Bool {
  _ = NSApplication.shared
  let path = NSTemporaryDirectory() + "kopumi-bench-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  return try await bench(path, runs: runs)  // its connections are closed before the files go
}

@MainActor
private func bench(_ path: String, runs: Int) async throws -> Bool {
  var load = [0.0, 0, 0]
  getloadavg(&load, 3)
  print(
    String(format: "load average %.2f %.2f %.2f (may skew the numbers)", load[0], load[1], load[2]))
  let t0 = Latency.now()
  let store = try Store(path: path, deviceId: "bench")
  try seedBench(store)
  let top = try store.recent(limit: 3).map { pictureData(try store.blobs(id: $0.id))?.count ?? 0 }
  print(
    String(format: "seeded 5000 clips in %.1f s; top pictures ", Latency.ms(since: t0) / 1000)
      + top.map { String(format: "%.1f MB", Double($0) / 1e6) }.joined(separator: ", "))
  let controller = PanelController(store: store, embedder: Embedder())
  var b = BenchRun(controller: controller, runs: runs)
  try await b.timeShow()
  b.timeResults()
  b.timeArrow()
  b.timeEnter(store)
  try await b.timeSemantic(store, path: path)
  return b.report()
}

/// The samples of one `--bench` run, in ms.
@MainActor
private struct BenchRun {
  let controller: PanelController
  let runs: Int
  var prewarm: [Double] = []
  var show: [Double] = []
  var showCold: [Double] = []
  var results: [Double] = []
  var arrow: [Double] = []
  var enter: [Double] = []
  var oldScoring: [Double] = []
  var indexLoad: [Double] = []
  var indexTopK: [Double] = []
  var mergeMain: [Double] = []
  var previewReady = true
  var model: PanelModel { controller.model }

  func time(_ body: () -> Void) -> Double {
    let t = Latency.now()
    body()
    return Latency.ms(since: t)
  }

  /// ⌘V-down → prewarm (off main), then show's main-thread part: apply + layout. And without it.
  mutating func timeShow() async throws {
    for _ in 0..<runs {
      let t = Latency.now()
      await controller.prewarm(pid: getpid())?.value
      prewarm.append(Latency.ms(since: t))
      guard controller.prewarmed != nil else { throw DBError(message: "prewarm failed") }
      show.append(time { controller.layoutOffscreen(controller.prepare()) })
      previewReady = previewReady && model.selected.flatMap(model.image) != nil
      controller.cancelPrewarm()
      showCold.append(time { controller.layoutOffscreen(controller.prepare()) })
    }
  }

  /// Keystroke → keyword results (the main-thread FTS read).
  mutating func timeResults() {
    for _ in 0..<runs {
      for q in ["lor", "the", "pas", "zqx", "", "ipsum dol"] {
        results.append(time { model.query = q })
      }
    }
    model.query = ""
  }

  /// Arrow → preview over the top three (image) rows: move, look the picture up, lay out.
  mutating func timeArrow() {
    for _ in 0..<runs {
      model.selection = 0
      for _ in 0..<2 {
        var ready = true
        arrow.append(
          time {
            model.move(1)
            ready = model.selected.flatMap(model.image) != nil
            controller.layoutOffscreen()
          })
        previewReady = previewReady && ready
      }
    }
  }

  /// ⏎ → synthetic post: what `paste` does on main before the post (blobs read, use stamp,
  /// pasteboard write, echo hash), for the 5K picture and a text clip. The post itself is skipped.
  mutating func timeEnter(_ store: Store) {
    let pb = NSPasteboard(name: .init("com.daliys.kopumi.bench-\(UUID())"))
    Paster.pasteboard = pb  // never the user's clipboard
    defer {
      Paster.pasteboard = .general
      pb.releaseGlobally()
    }
    for _ in 0..<runs {
      for clip in [model.clips[0], model.clips[3]] {
        enter.append(
          time {
            let blobs = (try? store.blobs(id: clip.id)) ?? []
            try? store.touch(id: clip.id)
            Paster.paste(clip, blobs: blobs, target: "com.apple.TextEdit", post: false)
          })
      }
    }
  }

  /// T17: search by meaning over 5k random 512-d vectors. The old main-thread path (decode every
  /// blob + Swift dot loop) against the index (load once, then one vDSP_mmul), and the main-thread
  /// part that's left: live rows for the hits + the stable merge. No embedder (its cost is in
  /// `--check-ai`).
  mutating func timeSemantic(_ store: Store, path: String) async throws {
    var ids: [String] = []
    try store.run("SELECT id FROM clips WHERE deleted=0") { ids.append(store.text($0, 0)!) }
    func unit() -> [Float] {
      let v = (0..<512).map { _ in Float.random(in: -1...1) }
      let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
      return v.map { $0 / n }
    }
    try store.run("BEGIN")
    for id in ids {
      try store.saveEnrichment(id: id, title: nil, ocr: nil, embedding: ("bench", unit()))
    }
    try store.run("COMMIT")
    let index = try VectorIndex(path: path, deviceId: "bench")
    for _ in 0..<runs {
      let q = unit()
      oldScoring.append(
        time {
          let rows = (try? store.embeddings(model: "bench")) ?? []
          _ = rows.map { ($0.id, zip(q, $0.vector).reduce(0) { $0 + $1.0 * $1.1 }) }
            .filter { $0.1 >= 0.3 }
        })
      Store.bumpVersion()  // the next query reloads
      var t = Latency.now()
      _ = await index.topK(query: q, model: "bench", k: 30, minScore: -1)
      indexLoad.append(Latency.ms(since: t))
      t = Latency.now()
      let hits = await index.topK(query: q, model: "bench", k: 30, minScore: -1).map(\.id)
      indexTopK.append(Latency.ms(since: t))
      model.query = "lorem"
      let sq = SearchQuery("lorem")
      mergeMain.append(
        time {
          model.mergeIn(PanelModel.liveMeaning(ids: hits, store: store, sq))
        })
    }
    model.query = ""
  }

  /// Prints the table; false when a budget (on the median) or the ready preview failed.
  func report() -> Bool {
    func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }
    let rows: [(String, [Double], Double?)] = [
      ("threshold → first frame (main, prewarmed)", show, 16),
      ("keystroke → FTS results, 5k clips", results, 16),
      ("arrow → preview", arrow, 16),
      ("⏎ → synthetic post (prep)", enter, 30),
      ("meaning hits → list (main, live rows + merge)", mergeMain, 16),
      ("  info: old meaning scoring on main, 5k × 512", oldScoring, nil),
      ("  info: index reload, off main, 5k × 512", indexLoad, nil),
      ("  info: index topK, off main, 5k × 512", indexTopK, nil),
      ("  info: show without prewarm (main)", showCold, nil),
      ("  info: prewarm, off main (hold = \(Prefs.holdDelayMs) ms)", prewarm, nil),
    ]
    print("budget".padding(toLength: 52, withPad: " ", startingAt: 0) + "median     max   limit")
    var ok = previewReady
    for (name, xs, limit) in rows {
      let pass = limit.map { median(xs) <= $0 } ?? true
      ok = ok && pass
      print(
        name.padding(toLength: 50, withPad: " ", startingAt: 0)
          + String(format: "%8.2f %8.2f", median(xs), xs.max() ?? 0)
          + (limit.map { String(format: " %5.0f ms  %@", $0, pass ? "ok" : "FAIL") } ?? ""))
    }
    if !previewReady { print("FAIL: an image preview wasn't a ready thumbnail at the first frame") }
    print(ok ? "bench passed" : "bench FAILED")
    return ok
  }
}

/// 5,000 clips: text from a small vocabulary, 47 mid-size pictures, and on top three 5K ones
/// (two PNGs, one TIFF, partly noise so they're large) through the real image pipeline.
private func seedBench(_ store: Store) throws {
  let words = [
    "lorem", "ipsum", "dolor", "sit", "amet", "the", "quick", "brown", "fox", "password", "pasta",
    "theme", "https://example.com/page", "func", "return", "invoice", "meeting", "tomorrow",
  ]
  var rng = SystemRandomNumberGenerator()
  let mid = need(
    imageClip(benchPicture(1920, 1080, seed: 1), uti: "public.png", sourceApp: nil))
  var now: Int64 = 1_000
  for i in 0..<4_950 {
    let n = Int.random(in: 3...40, using: &rng)
    let text =
      (0..<n).map { _ in words.randomElement(using: &rng)! }.joined(separator: " ") + " \(i)"
    try store.upsert(NewClip(kind: .text, text: text, contentHash: "t:\(i)"), now: now)
    now += 1
    if i % 105 == 0, i / 105 < 47 {  // 47 pictures spread through history
      var c = mid
      (c.contentHash, c.pixelKey) = ("img:\(i)", nil)
      try store.upsert(c, now: now)
      now += 1
    }
  }
  let big = benchPicture(5120, 2880, seed: 2)
  let tiff = need(NSBitmapImageRep(data: benchPicture(5120, 2880, seed: 3))?.tiffRepresentation)
  let sources = [
    (big, "public.png"), (tiff, "public.tiff"), (benchPicture(5120, 2880, seed: 4), "public.png"),
  ]
  for (data, uti) in sources {
    try store.upsert(
      need(imageClip(data, uti: uti, sourceApp: "com.apple.Preview")), now: now)
    now += 1
  }
}

/// A PNG: a gradient with every fourth row noise, so it neither compresses away nor gets huge.
private func benchPicture(_ w: Int, _ h: Int, seed: UInt64) -> Data {
  let rep = need(
    NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4,
      bitsPerPixel: 32))
  let p = need(rep.bitmapData)
  var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
  for y in 0..<h {
    for i in 0..<w {
      let o = (y * w + i) * 4
      if y % 4 == 0 {
        x ^= x << 13
        x ^= x >> 7
        x ^= x << 17
        p[o] = UInt8(truncatingIfNeeded: x)
        p[o + 1] = UInt8(truncatingIfNeeded: x >> 8)
        p[o + 2] = UInt8(truncatingIfNeeded: x >> 16)
      } else {
        p[o] = UInt8(i * 255 / w)
        p[o + 1] = UInt8(y * 255 / h)
        p[o + 2] = UInt8(truncatingIfNeeded: seed &* 60)
      }
      p[o + 3] = 255
    }
  }
  return need(rep.representation(using: .png, properties: [:]))
}
