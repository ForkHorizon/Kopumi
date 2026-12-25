// Picture and file downloads (T14), out of the sync loop: text records are applied, pushed and
// auto-applied at once, and pictures follow. 3 downloads at a time, one per id, fresh first.
import Foundation
import KopumiCore

/// Download priority, higher first.
enum BlobPriority: Int, Comparable {
  case normal
  /// Copied in the last 2 min (T11's freshness window): it may still go on the pasteboard.
  case fresh
  /// The user asked (the "not yet read" footer, T16's hold prefetch).
  case high
  /// A paste waits on it.
  case now
  static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

enum BlobError: Error, Equatable {
  /// 404: not uploaded yet, or expired. Retried with a growing delay.
  case notFound
  case noAccount
  /// The clip was deleted while its picture downloaded: nothing saved.
  case deleted
}

/// ponytail: main-actor bookkeeping (a few dictionaries) instead of an actor, because the Store it
/// saves through is main-actor too; the network and the decrypt run off main inside `fetch`.
@MainActor
final class BlobFetcher {
  /// One download: GET, open, save. `progress(received, expected)`, expected -1 when unknown.
  typealias Fetch =
    @MainActor (
      _ id: String, _ progress: @escaping @MainActor (Int64, Int64) -> Void
    ) async throws -> Void

  nonisolated static let maxConcurrent = 3
  var fetch: Fetch
  /// A picture landed (auto-apply follow-up, OCR, the panel).
  var onBlob: (String) -> Void = { _ in }
  var now: () -> Int64 = nowMs
  private(set) var queue: [(id: String, priority: BlobPriority)] = []
  private(set) var inFlight: [String: Task<Void, Never>] = [:]
  private var waiters: [String: [CheckedContinuation<Void, Error>]] = [:]
  private var watchers: [String: [(Int64, Int64) -> Void]] = [:]
  /// Downloads that failed lately: id → not before. 404s back off 30 s, 1 min, 2 min … 1 h.
  private(set) var retryAt: [String: Int64] = [:]
  private var misses: [String: Int] = [:]
  /// Most downloads at once, and every start in order (checks).
  private(set) var peak = 0
  private(set) var starts: [String] = []

  init(fetch: @escaping Fetch) { self.fetch = fetch }

  /// Queues downloads (never twice: one queued or in flight only moves up). A recent failure waits
  /// out its retry unless the user asked (`.high`, `.now`).
  func enqueue(_ ids: [String], priority: BlobPriority = .normal) {
    let t = now()
    for id in ids where inFlight[id] == nil {
      if priority < .high, (retryAt[id] ?? 0) > t { continue }
      if let i = queue.firstIndex(where: { $0.id == id }) {
        if queue[i].priority >= priority { continue }
        queue.remove(at: i)
      }
      queue.insert((id, priority), at: queue.firstIndex { $0.priority < priority } ?? queue.count)
    }
    pump()
  }

  /// For T16 (the ⌘V hold): start these soon, nobody waits.
  func prefetch(_ ids: [String]) { enqueue(ids, priority: .high) }

  /// Downloads `id` ahead of everything queued (or joins the download in flight) and returns when
  /// it is saved. Throws its failure.
  func fetchNow(_ id: String, progress: @escaping (Int64, Int64) -> Void = { _, _ in }) async throws
  {
    watchers[id, default: []].append(progress)
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      waiters[id, default: []].append(c)
      enqueue([id], priority: .now)
    }
  }

  var busy: Bool { !inFlight.isEmpty || !queue.isEmpty }

  private func pump() {
    while inFlight.count < Self.maxConcurrent, !queue.isEmpty {
      let id = queue.removeFirst().id
      starts.append(id)
      if starts.count > 200 { starts.removeFirst(100) }  // checks only look at the last few
      inFlight[id] = Task {
        do {
          try await fetch(id) { got, of in
            for w in self.watchers[id] ?? [] { w(got, of) }
          }
          finished(id, nil)
        } catch {
          finished(id, error)
        }
      }
      peak = max(peak, inFlight.count)
    }
  }

  private func finished(_ id: String, _ error: Error?) {
    inFlight[id] = nil
    watchers[id] = nil
    let waiting = waiters.removeValue(forKey: id) ?? []
    if let error {
      let n = (misses[id] ?? 0) + 1
      misses[id] = n
      retryAt[id] = now() + Self.retryDelay(error, misses: n)
      for c in waiting { c.resume(throwing: error) }
    } else {
      (retryAt[id], misses[id]) = (nil, nil)
      onBlob(id)
      for c in waiting { c.resume() }
    }
    pump()
  }

  /// 404 (not uploaded yet): 30 s doubling to 1 h. Anything else: 10 min, as before.
  nonisolated static func retryDelay(_ e: Error, misses: Int) -> Int64 {
    guard e as? BlobError == .notFound else { return 10 * 60_000 }
    return min(30_000 << Int64(min(max(misses - 1, 0), 10)), 60 * 60_000)
  }
}

/// Which missing pictures download on their own (T14). Small ones, anything on an unmetered
/// network, and fresh ones always; a record without `meta.bytes` (an older app) as before.
enum BlobPolicy {
  nonisolated static let smallBytes = 2_000_000
  nonisolated static func eager(bytes: Int?, expensive: Bool, fresh: Bool) -> Bool {
    guard let bytes else { return true }
    return bytes <= smallBytes || !expensive || fresh
  }
}

/// A fresh remote picture `onApplied` picked before it downloaded (T14): it goes on the pasteboard
/// when it lands, unless something was copied or pasted here since, or it is no longer fresh.
struct PendingImageApply: Equatable {
  let id: String
  let decidedAt: Int64
  /// The clip's last use (on the other device): the freshness window counts from it.
  let lastUsedAt: Int64

  func ready(landed: String, lastLocal: Int64, now: Int64) -> Bool {
    landed == id && lastLocal <= decidedAt && now - lastUsedAt <= Freshness.freshMs
  }
}

extension PanelModel {
  /// The footer's "Download": every missing picture, ahead of the eager queue.
  func downloadUnread() {
    Sync.shared?.fetcher.enqueue(unread, priority: .high)
  }
}
