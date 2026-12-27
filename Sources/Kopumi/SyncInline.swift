// The fast path of the live socket (T43): a hint that brings its record saves the pull. Whatever isn't
// plainly the next record goes through the normal pull. protocol/SYNC.md, "Inline record".
import Foundation
import KopumiCore

extension Sync {
  /// One sealed record, nil if it can't be opened or isn't the record it says it is.
  static func open(_ sealed: String, id: String, _ a: SyncAccount) -> SyncRecord? {
    guard let plain = try? a.open(sealed, id: id),
      let r = try? JSONDecoder().decode(SyncRecord.self, from: plain), r.id == id
    else { return nil }
    return r
  }

  /// A `{"seq"}` frame came: apply the record it brought, or pull.
  func hinted(_ frame: String, live: Bool) {
    if !applyInline(frame, live: live) { kick(.fresh, hint: live) }
  }

  /// Applies the record in a socket frame. False: the caller pulls as usual (after a failed run too,
  /// so the usual run clears the failure). There is no `await` in here, so no sync run can start
  /// between reading the cursor and saving it.
  func applyInline(_ frame: String, live: Bool) -> Bool {
    guard let a = account, case .healthy = state, direction() != .send,
      let rec = LiveHint.record(in: frame)
    else { return false }
    let started = nowMs()
    do {
      var applied: SyncRecord?
      switch try inlineDecision(
        cursor: cursor(a), recSeq: rec.seq, recDev: rec.dev, me: store.deviceId, running: running)
      {
      case .pull: return false
      case .ignore:
        // Our own write, so it's here. If not, another device has this one's id (a cloned Mac): pull.
        guard let mine = try store.record(id: rec.id), mine.updatedAt >= rec.ts else {
          return false
        }
      case .apply:
        guard let r = Self.open(rec.data, id: rec.id, a) else { return false }
        applied = try store.applyRemote(r)
        if live { liveRuns += 1 }
      }
      try store.setKV("cursor:" + a.id, String(rec.seq))
      apply(.success)
      if let applied {
        enqueueMissing()  // T14: a picture's record is small, its picture comes on its own
        onApplied([applied], live)
        print("sync: inline, applied in \(nowMs() - started) ms")
      }
      if hasUnsent { kick() }  // the merge may have made something to send back
      return true
    } catch {
      print("sync: inline record not applied, pulling")
      return false
    }
  }
}
