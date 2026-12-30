// T02 self-checks: capture, writes and enrichment off the main thread (part of `Kopumi --check`).
import AppKit
import KopumiCore
import SQLite3
import UniformTypeIdentifiers

/// Two connections to one throwaway database: the main thread's and the Capturer's.
@MainActor
func withTempStores(_ body: @MainActor (Store, Capturer) async throws -> Void) async throws {
  let path = NSTemporaryDirectory() + "kopumi-check-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let main = try Store(path: path, deviceId: "check")
  let write = try Store(path: path, deviceId: "check")
  write.forbidMain = true
  try await body(main, Capturer(store: write))
}

/// Load next to every timing (the Mac may be busy with other work): `uptime` and the top CPU users.
func loadNote() -> String {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/sh")
  p.arguments = ["-c", "uptime; top -l 2 -o cpu -n 5 -stats pid,command,cpu | tail -6"]
  let out = Pipe()
  p.standardOutput = out
  try? p.run()
  p.waitUntilExit()
  return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}

private func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }

/// One clip as a comparable string (blobs by hash).
private func describeClip(_ c: NewClip?) -> String {
  guard let c else { return "nil" }
  let blobs = c.blobs.map { "\($0.uti)=\(Watcher.hash("b", $0.data))" }
  return
    "\(c.kind)|\(c.text ?? "-")|\(c.sourceApp ?? "-")|\(c.meta.sorted { $0.key < $1.key })|"
    + "\(c.contentHash)|\(c.sensitive)|\(blobs)|\(c.derivedFrom ?? "-")"
}
private func same(_ got: NewClip?, _ want: NewClip?, _ what: String) {
  precondition(
    describeClip(got) == describeClip(want),
    "\(what): \(describeClip(got)) != \(describeClip(want))")
}

/// `build(snapshot(pb))` gives exactly the clip the one-step capture gave before T02.
@MainActor
func checkCaptureParity() throws {
  let pb = NSPasteboard(name: .init("kopumi-check-parity-\(UUID())"))
  defer { pb.releaseGlobally() }
  let rtf = Data("{\\rtf1 hi}".utf8)
  // Text with rich text kept.
  pb.clearContents()
  pb.setString("hello there", forType: .string)
  pb.setData(rtf, forType: .rtf)
  same(
    Watcher.capture(pb, sourceApp: "com.apple.TextEdit"),
    NewClip(
      kind: .text, text: "hello there", sourceApp: "com.apple.TextEdit",
      contentHash: Watcher.hash("text", Data("hello there".utf8)),
      blobs: [(NSPasteboard.PasteboardType.rtf.rawValue, rtf)]), "text")
  // URL: kind and meta from the classifier.
  pb.clearContents()
  pb.setString("https://example.com/a", forType: .string)
  let url = classify("https://example.com/a")
  same(
    Watcher.capture(pb, sourceApp: nil),
    NewClip(
      kind: .url, text: "https://example.com/a",
      contentHash: Watcher.hash("text", Data("https://example.com/a".utf8))
    ).with(meta: url.meta), "url")
  // A secret: flagged, rich text dropped.
  let secret = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz"
  pb.clearContents()
  pb.setString(secret, forType: .string)
  pb.setData(rtf, forType: .rtf)
  same(
    Watcher.capture(pb, sourceApp: nil),
    NewClip(
      kind: classify(secret).kind, text: secret,
      contentHash: Watcher.hash("text", Data(secret.utf8)), sensitive: true
    ).with(meta: classify(secret).meta), "secret")
  // Image bytes.
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  let png = rep.representation(using: .png, properties: [:])!
  pb.clearContents()
  pb.setData(png, forType: .png)
  same(
    Watcher.capture(pb, sourceApp: "x"),
    NewClip(
      kind: .image, text: nil, sourceApp: "x",
      contentHash: Watcher.hash("image", png),
      blobs: [(NSPasteboard.PasteboardType.png.rawValue, png)]
    ).with(meta: pngMeta(png)), "image")
  // Concealed (password manager): nothing at all.
  pb.clearContents()
  pb.setString("hunter2", forType: .string)
  pb.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
  precondition(Watcher.snapshot(pb, sourceApp: nil) == nil, "concealed: no snapshot")
  try checkCaptureParityFiles(pb, png: png)
  print("capture parity passed")
}

/// A 2×2 PNG's meta: size, and the record thumbnail (T14).
private func pngMeta(_ png: Data) -> [String: String] {
  [
    "w": "2", "h": "2", "bytes": "\(png.count)",
    "thumb": ImagePipeline.recordThumb(png)!.base64EncodedString(), "thumbMime": "image/jpeg",
  ]
}

/// Part of checkCaptureParity: Finder file copies.
@MainActor
private func checkCaptureParityFiles(_ pb: NSPasteboard, png: Data) throws {
  // One small file: its bytes and stamp, read in build (off main), not in snapshot.
  let dir = NSTemporaryDirectory() + "kopumi-parity-\(UUID())"
  try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let file = URL(fileURLWithPath: dir + "/notes.txt")
  try Data("file body".utf8).write(to: file)
  let info = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
  pb.clearContents()
  pb.writeObjects([file as NSURL])
  guard case .files(_, let single)? = Watcher.snapshot(pb, sourceApp: nil)?.payload,
    single?.size == 9
  else { preconditionFailure("file snapshot holds only the stat") }
  let stamp = "\n\(info.fileSize!)\n\(info.contentModificationDate!.timeIntervalSince1970)"
  same(
    Watcher.capture(pb, sourceApp: nil),
    NewClip(
      kind: .files, text: file.path,
      contentHash: Watcher.hash("files", Data((file.path + stamp).utf8)),
      blobs: [(UTType.plainText.identifier, Data("file body".utf8))]
    ).with(meta: ["count": "1", "file": "notes.txt", "bytes": "9"]), "small file")
  // One image file: an image clip plus its file URL.
  let picture = URL(fileURLWithPath: dir + "/shot.png")
  try png.write(to: picture)
  pb.clearContents()
  pb.writeObjects([picture as NSURL])
  same(
    Watcher.capture(pb, sourceApp: nil),
    NewClip(
      kind: .image, text: nil,
      contentHash: Watcher.hash("image", png),
      blobs: [
        (UTType.png.identifier, png),
        (NSPasteboard.PasteboardType.fileURL.rawValue, Data(picture.absoluteString.utf8)),
      ]
    ).with(meta: pngMeta(png).merging(["file": "shot.png"]) { a, _ in a }), "image file")
}

/// A 10 MB copy: the main-thread part only reads the pasteboard; the Capturer builds and stores it.
@MainActor
func checkCaptureOffMain() async throws {
  let pb = NSPasteboard(name: .init("kopumi-check-offmain-\(UUID())"))
  defer { pb.releaseGlobally() }
  let big = String(repeating: "lorem ipsum dolor sit amet 0123456789\n", count: 10_000_000 / 38)
  pb.clearContents()
  pb.setString(big, forType: .string)
  var times: [Double] = []
  var snap: PasteSnapshot?
  for _ in 0..<5 {
    let t0 = Date()
    snap = Watcher.snapshot(pb, sourceApp: "com.apple.TextEdit")
    times.append(Date().timeIntervalSince(t0) * 1000)
  }
  // Best of 5: the floor isn't inflated by other load on the Mac.
  print(
    String(
      format: "capture of 10 MB: main-thread part best %.1f ms, median %.1f ms (5 runs)",
      times.min()!, median(times)))
  print(loadNote())
  precondition(times.min()! < 16, "main-thread part of a 10 MB copy took \(times.min()!) ms")
  try await withTempStores { store, capturer in
    let saved = await capturer.ingest(snap!)
    precondition(saved?.clip.text?.count == big.count, "built off main")
    expect(try store.clip(id: saved!.id)?.text?.count == big.count, "row visible to the main store")
    // Image bytes and a single file go the same way.
    let img = Data(repeating: 7, count: 10_000_000)
    let image = await capturer.ingest(
      PasteSnapshot(changeCount: 1, sourceApp: nil, payload: .image(uti: "x", data: img))
    )
    expect(try store.blobs(id: image!.id).first?.data.count == img.count, "image row")
  }
}

/// Ordering, dedupe, the slow-copy placeholder, and prune-when-needed, through the Watcher queue.
@MainActor
func checkCaptureQueue() async throws {
  try await withTempStores { store, capturer in
    let pb = NSPasteboard(name: .init("kopumi-check-queue-\(UUID())"))
    defer { pb.releaseGlobally() }
    @MainActor func snap(_ t: String) -> PasteSnapshot {
      pb.clearContents()
      pb.setString(t, forType: .string)
      return Watcher.snapshot(pb, sourceApp: "app")!
    }
    // A big copy then a small one, queued back to back through the Watcher: stored in copy order
    // even though the first takes longer.
    let w = Watcher(store: store, capturer: capturer)
    w.ingest(snap(String(repeating: "x y ", count: 2_000_000)))
    w.ingest(snap("small"))
    await w.settled()
    expect(
      try store.recent(limit: 2).map { $0.text?.count ?? 0 } == [5, 8_000_000]
        && w.captures.map(\.id) == (try store.recent(limit: 2).map(\.id)).reversed(),
      "copy order")
    let second = try store.recent(limit: 1).first
    // Same text again: same row.
    expect(await capturer.ingest(snap("small"))?.id == second!.id, "dedupe")
    expect(await capturer.ingest(snap("small"), ifNew: true) == nil, "launch copy already kept")
    // Prune only when well over the limit.
    let max = Prefs.maxItems
    for i in 0..<(max + 50 - 2) { _ = try await capturer.save(textClip("fill \(i)")) }
    expect(try store.liveCount() == max + 50, "no prune at +50")
    _ = try await capturer.save(textClip("one more"))
    expect(try store.liveCount() == max, "pruned past +50")
  }
  let model = PanelModel(store: try Store(path: ":memory:", deviceId: "x"), embedder: Embedder())
  model.pendingChanged(1)
  model.pendingChanged(1)
  model.pendingChanged(-1)
  precondition(model.pending == 1, "one copy still saving")
  model.pendingChanged(-1)
  model.pendingChanged(-1)
  precondition(model.pending == 0, "never below zero")
}

/// Enrichment's DB calls go through the Capturer (its store fails on the main thread) and wait
/// while the panel is open.
@MainActor
func checkEnricherOffMain() async throws {
  try await withTempStores { store, capturer in
    try store.upsert(textClip("sk-ant-api03-abcdefghijklmnopqrstuvwxyz", secret: true), now: 1)
    let enricher = Enricher(capturer: capturer, embedder: Embedder())
    Enricher.paused = true
    defer { Enricher.paused = false }
    enricher.kick()
    try await Task.sleep(for: .milliseconds(400))
    expect(try store.nextToEnrich() != nil, "waits while the panel is open")
    Enricher.paused = false
    for _ in 0..<600 where try store.nextToEnrich() != nil {
      try await Task.sleep(for: .milliseconds(50))
    }
    expect(try store.nextToEnrich() == nil, "enriched once the panel closed")
  }
}

/// No index work at launch; the later check repopulates only a broken index. Launch-to-ready with
/// 5 000 clips (both connections opened + the first menu read) is printed.
@MainActor
func checkLaunchTime() async throws {
  let path = NSTemporaryDirectory() + "kopumi-launch-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  let seed = try Store(path: path, deviceId: "mac")
  try seed.run(
    """
    WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i < 4999)
    INSERT INTO clips(id, createdAt, updatedAt, lastUsedAt, deviceId, kind, text, contentHash)
      SELECT 'id' || i, i, i, i, 'mac', 'text', 'clip number ' || i || ' with some words', 't:' || i
      FROM n
    """)
  // A marker only the launch reindex would remove.
  try seed.run("INSERT INTO clips_fts(rowid, text) VALUES(99999999, 'zzlaunchmarker')")
  var times: [Double] = []
  var main: Store?
  for _ in 0..<5 {
    let t0 = Date()
    main = try Store(path: path, deviceId: "mac")
    _ = try Store(path: path, deviceId: "mac")  // the Capturer's
    _ = try main!.recent(limit: 10)  // the menu's first read
    times.append(Date().timeIntervalSince(t0) * 1000)
  }
  let t0 = Date()
  try seed.reindex()
  let reindexMs = Date().timeIntervalSince(t0) * 1000
  try seed.run("INSERT INTO clips_fts(rowid, text) VALUES(99999999, 'zzlaunchmarker')")
  print(
    String(
      format:
        "launch to ready with 5000 clips: median %.1f ms, best %.1f ms (5 runs); the old launch reindex alone: %.1f ms",
      median(times), times.min()!, reindexMs))
  print(loadNote())
  precondition(times.min()! < 200, "launch to ready took \(times.min()!) ms")
  expect(try main!.search("zzlaunchmarker", limit: 1).isEmpty, "marker has no row")
  var hits = 0
  try main!.run("SELECT count(*) FROM clips_fts WHERE clips_fts MATCH 'zzlaunchmarker'") {
    hits = Int(sqlite3_column_int($0, 0))
  }
  precondition(hits == 1, "launch did no index work")
  // The later check: a sound index is left alone, a broken one is repopulated.
  let write = try Store(path: path, deviceId: "mac")
  write.forbidMain = true
  let capturer = Capturer(store: write)
  await capturer.checkIndex()
  hits = 0
  try main!.run("SELECT count(*) FROM clips_fts WHERE clips_fts MATCH 'zzlaunchmarker'") {
    hits = Int(sqlite3_column_int($0, 0))
  }
  precondition(hits == 1, "a sound index is left alone (no repopulate)")
  expect(try main!.search("number 42", limit: 99).count > 0, "sound index kept")
  // Break the index (the app's connections are in defensive mode, the sqlite3 tool isn't).
  let corrupt = Process()
  corrupt.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
  corrupt.arguments = [
    path, "UPDATE clips_fts_data SET block=randomblob(length(block)) WHERE id>10",
  ]
  try corrupt.run()
  corrupt.waitUntilExit()
  precondition(
    (try? main!.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")) == nil,
    "index broken for the test")
  await capturer.checkIndex()
  try main!.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
  expect(try main!.search("number 4999", limit: 9).count == 1, "broken index repopulated")
  // T26: a broken trigram index is repopulated the same way (the seed rows had no searchText).
  try main!.run("UPDATE clips SET searchText=lower(text) WHERE deleted=0 AND sensitive=0")
  let corruptTri = Process()
  corruptTri.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
  corruptTri.arguments = [
    path, "UPDATE clips_tri_data SET block=randomblob(length(block)) WHERE id>10",
  ]
  try corruptTri.run()
  corruptTri.waitUntilExit()
  expect(
    (try? main!.run("INSERT INTO clips_tri(clips_tri) VALUES('integrity-check')")) == nil,
    "trigram index broken for the test")
  await capturer.checkIndex()
  try main!.run("INSERT INTO clips_tri(clips_tri) VALUES('integrity-check')")
  expect(try main!.search("ber 4999", limit: 9).count == 1, "broken trigram index repopulated")
}

/// Two connections to one file, both busy at once: no SQLITE_BUSY (WAL + busy_timeout).
func checkTwoConnections() async throws {
  let path = NSTemporaryDirectory() + "kopumi-two-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  _ = try Store(path: path, deviceId: "mac")  // schema
  let writer = Task.detached {
    let s = try Store(path: path, deviceId: "mac")
    for i in 0..<400 {
      try s.upsert(
        NewClip(
          kind: .text, text: "w \(i)", contentHash: "w:\(i)", blobs: [("b", Data(count: 4096))])
      )
    }
  }
  let other = Task.detached {
    let s = try Store(path: path, deviceId: "mac")
    var seen = 0
    for i in 0..<400 {
      seen = max(seen, try s.recent(limit: 50).count)
      _ = try s.search("w", limit: 20)
      if i % 4 == 0 { try s.upsert(textClip("r \(i)")) }  // also writes, like Sync on main
      if i % 4 == 2 {  // read-then-write transaction, like a sync pull
        let t = Int64(i + 1)
        try s.applyRemote(
          SyncRecord(
            id: uuidv7(now: t), deviceId: "phone", at: t, text: "remote \(i)",
            contentHash: "remote:\(i)"))
      }
    }
    return seen
  }
  try await writer.value
  let seen = try await other.value
  let final = try Store(path: path, deviceId: "mac").liveCount()
  precondition(seen > 0 && final == 600, "both loops ran without errors (\(final) rows)")
}

// MARK: - T03: event-driven capture

/// Which app a copy is attributed to, and when an unclear source with an ignored app is dropped.
func checkResolveSource() {
  let pw = "com.1password.1password"  // built-in ignored
  typealias H = Watcher.CopyHint
  let cases: [(String, H?, String?, String?, TimeInterval?, Watcher.SourceDecision)] = [
    // name, hint, prev, cur, switchedAt (lastTickAt = 10, now = 10.5)
    ("hint wins", H(app: "a", at: 10.2), "b", "b", nil, .app("a")),
    ("hint wins over a switch before it", H(app: "a", at: 10.2), "b", "a", 10.1, .app("a")),
    ("menu copy in ignored, ⌘Tab, ⌘C", H(app: "a", at: 10.2), pw, "a", 10.1, .drop),
    ("hint, switch before the last tick", H(app: "a", at: 10.2), pw, "a", 9.5, .app("a")),
    ("hint, then ⌘Tab to ignored", H(app: "a", at: 10.2), "a", pw, 10.3, .drop),
    ("hint in ignored, then ⌘Tab", H(app: pw, at: 10.2), pw, "a", 10.3, .drop),
    ("hint, then ⌘Tab, nothing ignored", H(app: "a", at: 10.2), "a", "b", 10.3, .app("a")),
    ("switch from ignored drops", nil, pw, "a", 10.1, .drop),
    ("switch to ignored drops", nil, "a", pw, 10.1, .drop),
    ("switch without ignored uses prev", nil, "a", "b", 10.1, .app("a")),
    ("no switch uses cur", nil, "a", "a", nil, .app("a")),
    ("switch before the last tick is no switch", nil, pw, "a", 9.5, .app("a")),
    ("stale hint ignored", H(app: "a", at: 9.0), "b", "b", nil, .app("b")),
    ("stale hint, switch to ignored", H(app: "a", at: 9.0), "a", pw, 10.1, .drop),
  ]
  for (name, hint, prev, cur, sw, want) in cases {
    let got = Watcher.resolveSource(
      hint: hint, apps: (prev, cur), switchedAt: sw, lastTickAt: 10, now: 10.5)
    expect(got == want, "resolveSource \(name): \(got)")
  }
  // A user-ignored app counts too.
  let saved = Prefs.ignoredApps
  defer { Prefs.ignoredApps = saved }
  Prefs.ignoredApps = ["com.example.kopumi-check"]
  expect(
    Watcher.resolveSource(
      hint: nil, apps: ("com.example.kopumi-check", "a"), switchedAt: 10.1, lastTickAt: 10,
      now: 10.5) == .drop, "resolveSource: Prefs.ignoredApps")
  // ⌘Tab chains: an ignored app passed through stays the candidate until the next tick.
  expect(Watcher.nextPrev(prev: "a", leaving: pw) == pw, "chain A → ignored → B keeps ignored")
  expect(Watcher.nextPrev(prev: "x", leaving: "a") == "x", "chain X → A → B keeps X")
  expect(Watcher.nextPrev(prev: pw, leaving: "a") == pw, "ignored stays until the next tick")
}

/// 250 ms / 50 ms leeway for 3 s after a hint or app switch, otherwise 1 s / 200 ms.
func checkAdaptiveInterval() {
  func iv(_ now: TimeInterval, _ last: TimeInterval?) -> [TimeInterval] {
    let r = Watcher.interval(now: now, lastHintOrSwitch: last)
    return [r.repeat, r.leeway]
  }
  expect(iv(100, nil) == [1, 0.2], "idle: 1 s")
  expect(iv(100, 99) == [0.25, 0.05], "just after a hint: 250 ms")
  expect(iv(100, 97.1) == [0.25, 0.05], "still fast before 3 s")
  expect(iv(100, 97) == [1, 0.2], "back to 1 s after 3 s")
}

/// An expired secret is hidden by every read path even before `prune` deletes it.
@MainActor
func checkSecretTTLRead() throws {
  try withTempStore { store in
    let plain = try store.upsert(textClip("plain"), now: 1)
    let secret = try store.upsert(textClip("sk-secret", secret: true), now: 2)
    let fresh = Int64(3)
    let expired = 2 + Store.sensitiveTTL + 1
    expect(try store.recent(limit: 10, now: fresh).count == 2, "fresh secret visible")
    expect(try store.recent(limit: 10, now: expired).map(\.id) == [plain], "recent hides expired")
    expect(
      try store.search(SearchQuery("secret"), limit: 10, now: expired).isEmpty,
      "search hides expired")
    expect(
      try store.clips(ids: [secret, plain], now: expired).map(\.id) == [plain],
      "clips(ids:) hides expired")
    expect(try store.clips(ids: [secret], now: fresh).count == 1, "fresh secret by id")
    // A capture hard-deletes expired secrets first, so the same secret copied again is fresh.
    try store.dropExpiredSecrets(now: expired)
    expect(try store.clips(ids: [secret], now: 0).isEmpty, "expired secret deleted")
  }
}
