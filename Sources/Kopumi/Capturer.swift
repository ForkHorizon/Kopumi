// The one writer for captures: builds clips off the main thread and stores them in order.
import Foundation
import UniformTypeIdentifiers

/// Serial: hashing, secret regexes, file reads and SQLite writes for every copy, screenshot and
/// double ⌘C merge, plus enrichment's DB access. Owns its own connection to the history file
/// (WAL + busy_timeout); the main thread keeps another one for UI reads.
actor Capturer {
  let store: Store

  init(store: Store) { self.store = store }

  /// Builds and stores one copy. `ifNew`: only when that content isn't in the history yet.
  func ingest(_ s: PasteSnapshot, ifNew: Bool = false) -> (id: String, clip: NewClip)? {
    guard let built = Watcher.build(s) else { return nil }
    let clip = store.notSecretApplied(built)
    try? store.dropExpiredSecrets()  // before dedupe: an expired secret copied again is new
    if ifNew, (try? store.has(contentHash: clip.contentHash)) != false { return nil }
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

  /// A ⌘⇧3 screenshot file: read and stored here, not on the main thread.
  func screenshot(_ path: String) -> Data? {
    guard let data = FileManager.default.contents(atPath: path), data.count < Watcher.maxBlobBytes
    else { return nil }
    let type = UTType(filenameExtension: (path as NSString).pathExtension) ?? .png
    do {
      _ = try save(
        NewClip(
          kind: .image, text: nil, sourceApp: "com.apple.screenshot.launcher",
          contentHash: Watcher.hash("image", data), blobs: [(type.identifier, data)]))
      return data
    } catch {
      print("screenshot:", error)
      return nil
    }
  }

  func prune() { try? store.prune(maxItems: Prefs.maxItems) }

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
