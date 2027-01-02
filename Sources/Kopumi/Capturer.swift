// The one writer for captures: builds clips off the main thread and stores them in order.
import Foundation
import KopumiCore
import SQLite3
import UniformTypeIdentifiers

/// Serial: hashing, secret regexes, file reads and SQLite writes for every copy, screenshot and
/// double ⌘C merge, plus enrichment's DB access. Owns its own connection to the history file
/// (WAL + busy_timeout); the main thread keeps another one for UI reads.
actor Capturer {
  let store: Store
  /// The app's one Capturer (nil in checks and snapshots), for Settings.
  @MainActor static var shared: Capturer?

  /// Copies aren't being saved, and the user was told; said again after one that is.
  private var failing = false
  /// F12: the user was told once that secrets can't be stored.
  private var toldNoKey = false
  private let tell: @Sendable (String) -> Void

  init(
    store: Store,
    tell: @escaping @Sendable (String) -> Void = { text in
      Task { @MainActor in Toast.show(text: text, seconds: 6) }
    }
  ) {
    self.store = store
    self.tell = tell
  }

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
  func save(_ clip: NewClip, id: String? = nil) throws -> String {
    let id = try upsert(clip, id: id)
    // ponytail: the full prune runs only past +50 and when the panel or menu opens; a copy only
    // pays a count. Secret expiry is enforced at read time meanwhile.
    do {
      if try store.liveCount() > Prefs.maxItems + 50 {
        try store.prune(maxItems: Prefs.maxItems, maxAgeDays: Prefs.maxAgeDays)
      }
    } catch { print("prune:", error) }  // the clip is stored all the same
    return id
  }

  private func upsert(_ clip: NewClip, id: String?) throws -> String {
    do {
      let id = try store.upsert(clip, id: id)
      failing = false
      return id
    } catch let error as NoSecretKey {
      if !toldNoKey { tell(error.localizedDescription) }
      toldNoKey = true
      throw error
    } catch {
      print("copy not saved:", error)  // SQLite's words, never the clip's
      if !failing { tell("Your copies aren't being saved: \(dbTrouble(error))") }
      failing = true
      throw error
    }
  }

  /// A ⌘⇧3 screenshot file: read, normalized and stored here, not on the main thread. Returns the
  /// stored picture. A big one is kept too (T13), lossy only past 20 MB.
  func screenshot(_ path: String) -> Data? {
    let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
    guard size <= ImagePipeline.maxInputBytes,
      let data = FileManager.default.contents(atPath: path),
      let clip = imageClip(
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
  /// A7: a clip as it is now and all its bytes, for a drag.
  func clipAndBlobs(id: String) -> (clip: Clip, blobs: [Blob])? { try? store.clipAndBlobs(id: id) }
  /// T32: the HTML/RTF a Markdown conversion reads.
  func richBlobs(id: String) -> [Blob] {
    ((try? store.blobs(id: id)) ?? []).filter {
      richTypes.contains($0.uti) && $0.data.count <= markdownMaxBytes
    }
  }

  /// Clear History's commit (T18), off the main thread.
  func clearHistory(upToRowid: Int64, usedUpTo: Int64) throws {
    try store.clearHistory(upToRowid: upToRowid, usedUpTo: usedUpTo)
  }

  func prune() {
    try? store.prune(maxItems: Prefs.maxItems, maxAgeDays: Prefs.maxAgeDays)
    try? store.pruneAgentLog()  // T45
    do {
      try store.enforceSize(
        maxBytes: Prefs.maxBytes, onFull: Prefs.onFull, archiveDir: Prefs.archiveDir)
    } catch { print("size limit:", error) }
  }

  /// Idle maintenance or "Compact now" (T09), on this actor's connection, never the main one.
  func maintain(budgetMs: Int, full: Bool = false, stop: @Sendable () -> Bool = { false }) {
    let t0 = uptimeMs()
    store.dropUpgradeCopies(olderThan: Prefs.maxAgeDays)  // F4
    do {
      let steps = try store.maintain(budgetMs: budgetMs, full: full, stop: stop)
      print("maintenance: \(steps.joined(separator: ", ")) in \(uptimeMs() - t0) ms")
    } catch { print("maintenance:", error) }
  }

  func storage() -> (total: Int64, images: Int64, reclaimable: Int64)? { try? store.storage() }

  /// Launch no longer rebuilds the search index; this checks it later and repopulates it only
  /// when it's broken.
  func checkIndex() {
    do {
      try store.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
      // T26: a broken trigram index too (else maintenance stops at its optimize step)
      if Store.trigramOK {
        try store.run("INSERT INTO clips_tri(clips_tri) VALUES('integrity-check')")
      }
      // That says only that the index is sound in itself, not that every clip is in it.
      guard try store.int(Self.unindexed) == 0 else { throw DBError(message: "clips are missing") }
    } catch {
      print("search index:", error, "- repopulating")
      try? store.reindex()
    }
  }

  /// Live clips the search index lacks. (A row it has for no clip never shows: search joins them.)
  private static let unindexed = """
    SELECT count(*) FROM (SELECT rowid FROM clips WHERE deleted=0
      EXCEPT SELECT id FROM clips_fts_docsize)
    """

  // MARK: - Enrichment (its DB access, off the main thread)

  func nextToEnrich() throws -> (clip: Clip, blobs: [Blob])? { try store.nextToEnrich() }

  func saveEnrichment(
    id: String, title: String?, ocr: String?, embedding: (model: String, vector: [Float])?
  ) throws {
    try store.saveEnrichment(id: id, title: title, ocr: ocr, embedding: embedding)
  }
}

extension Capturer {
  /// Double ⌘C: stores `previous` + joiner + `new`; nil when they can't be merged or the result is
  /// a secret. A new row is held from sync (T18) until its undo window ends; `fresh` is false when
  /// the merged text was already in history (that row was only bumped).
  func merge(_ previous: Clip, into new: Clip) -> (id: String, text: String, fresh: Bool)? {
    guard let merged = Watcher.appended(previous, to: new), let text = merged.text,
      !isSensitive(text)
    else { return nil }
    let want = uuidv7()
    Store.updateHidden { $0.held.insert(want) }  // before the write: a sync poll may run any time
    do {
      let id = try save(merged, id: want)
      if id != want { Store.updateHidden { $0.held.remove(want) } }
      return (id, text, id == want)
    } catch {
      Store.updateHidden { $0.held.remove(want) }
      print("append:", error)
      return nil
    }
  }
}

/// Why a write to the history failed, for the user.
func dbTrouble(_ error: Error) -> String {
  (error as? DBError)?.code == SQLITE_FULL ? "the disk is full" : "the history can't be written"
}

/// The raw pasteboard contents of one copy, taken on the main thread and built into a clip later.
struct PasteSnapshot: Sendable {
  struct FileInfo: Sendable {
    var isRegular: Bool
    var size: Int
    var mtime: Double
    /// Part of the clip's hash: another size or time is another file.
    var stamp: String { "\n\(size)\n\(mtime)" }
  }
  enum Payload: Sendable {
    case text(String, rich: [Blob])  // + rtf/html
    case image(uti: String, data: Data)
    /// `single` = stat of the one file (nil for several files or when stat failed).
    case files([URL], single: FileInfo?)
  }
  var changeCount: Int
  var sourceApp: String?
  var payload: Payload
  /// "universal-clipboard" for a Universal Clipboard item.
  var via: String? = nil
  /// Hashes Kopumi itself wrote in the last 10 s, at the time of the read (T11).
  var echoes: Set<String> = []
  /// T33: the page the pasteboard names, the window the copy was made in, and whether that window
  /// was read at the ⌘C itself (SourceContext.of).
  var page: String? = nil
  var source: SourceContext? = nil
  var hinted = false
}
