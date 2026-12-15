// The one writer for captures: builds clips off the main thread and stores them in order.
import Foundation
import UniformTypeIdentifiers

/// Serial: hashing, secret regexes, file reads and SQLite writes for every copy, screenshot and
/// double ⌘C merge, plus enrichment's DB access. Owns its own connection to the history file
/// (WAL + busy_timeout); the main thread keeps another one for UI reads.
actor Capturer {
  let store: Store
  /// The app's one Capturer (nil in checks and snapshots), for Settings.
  @MainActor static var shared: Capturer?

  init(store: Store) { self.store = store }

  /// Builds and stores one copy. `ifNew`: only when that content isn't in the history yet.
  func ingest(_ s: PasteSnapshot, ifNew: Bool = false) -> (id: String, clip: NewClip)? {
    guard let built = Watcher.build(s) else { return nil }
    let clip = store.notSecretApplied(built)
    try? store.dropExpiredSecrets()  // before dedupe: an expired secret copied again is new
    if ifNew, (try? store.has(contentHash: clip.contentHash, pixelKey: clip.pixelKey)) != false {
      return nil
    }
    if clip.meta["via"] == "universal-clipboard",
      (try? store.labelUniversalClipboard(
        contentHash: clip.contentHash, since: nowMs() - Freshness.freshMs)) == true
    {
      return nil
    }
    return (try? save(clip)).map { ($0, clip) }
  }

  /// Stores a clip (a merge, a screenshot); prunes only when well over the limit.
  func save(_ clip: NewClip) throws -> String {
    let id = try store.upsert(clip)
    // ponytail: the full prune runs only past +50 and when the panel or menu opens; a copy only
    // pays a count. Secret expiry is enforced at read time meanwhile.
    if try store.liveCount() > Prefs.maxItems + 50 { try store.prune(maxItems: Prefs.maxItems) }
    return id
  }

  /// A ⌘⇧3 screenshot file: read, normalized and stored here, not on the main thread. Returns the
  /// stored picture. A big one is kept too (T13), lossy only past 20 MB.
  func screenshot(_ path: String) -> Data? {
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    guard size <= ImagePipeline.maxInputBytes,
      let data = FileManager.default.contents(atPath: path),
      let clip = Watcher.imageClip(
        data, uti: (UTType(filenameExtension: (path as NSString).pathExtension) ?? .png).identifier,
        sourceApp: "com.apple.screenshot.launcher")
    else { return nil }
    do {
      _ = try save(clip)
      return clip.blobs[0].data
    } catch {
      print("screenshot:", error)
      return nil
    }
  }

  /// An image clip's picture, read on this connection, not the main one (panel previews, T13).
  func picture(id: String) -> Data? { pictureData((try? store.blobs(id: id)) ?? []) }

  func prune() {
    try? store.prune(maxItems: Prefs.maxItems)
    do {
      try store.enforceSize(
        maxBytes: Prefs.maxBytes, onFull: Prefs.onFull, archiveDir: Prefs.archiveDir)
    } catch { print("size limit:", error) }
  }

  /// Clear History: tombstones and shreds off the main thread.
  func clearHistory() { try? store.clearHistory() }

  /// Idle maintenance or "Compact now" (T09), on this actor's connection, never the main one.
  func maintain(budgetMs: Int, full: Bool = false, stop: @Sendable () -> Bool = { false }) {
    let t0 = uptimeMs()
    do {
      let steps = try store.maintain(budgetMs: budgetMs, full: full, stop: stop)
      print("maintenance: \(steps.joined(separator: ", ")) in \(uptimeMs() - t0) ms")
    } catch { print("maintenance:", error) }
  }

  func storage() -> (total: Int64, images: Int64, reclaimable: Int64)? { try? store.storage() }

  /// Launch no longer rebuilds the search index; this checks it later and repopulates it only
  /// when it's broken.
  func checkIndex() {
    do { try store.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')") } catch {
      print("search index:", error, "- repopulating")
      try? store.reindex()
    }
  }

  // MARK: - Enrichment (its DB access, off the main thread)

  func nextToEnrich() throws -> (clip: Clip, blobs: [Blob])? { try store.nextToEnrich() }

  func saveEnrichment(
    id: String, title: String?, ocr: String?, embedding: (model: String, vector: [Float])?
  ) throws {
    try store.saveEnrichment(id: id, title: title, ocr: ocr, embedding: embedding)
  }
}

extension Capturer {
  /// Double ⌘C: stores `previous` + newline + `new` and returns its text; nil when they can't be
  /// merged or the result is a secret.
  func merge(_ previous: Clip, into new: Clip) -> String? {
    guard let merged = Watcher.appended(previous, to: new), let text = merged.text,
      !isSensitive(text)
    else { return nil }
    do {
      _ = try save(merged)
      return text
    } catch {
      print("append:", error)
      return nil
    }
  }
}
