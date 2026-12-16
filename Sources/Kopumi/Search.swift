// Search: query syntax and filters (meaning-based search: VectorIndex.swift).
import Foundation

/// Search box syntax: free text plus `type:url`, `app:xcode`, `is:today`.
struct SearchQuery: Equatable {
  var text = ""
  var kind: ClipKind?
  var app: String?
  var today = false

  init(_ raw: String) {
    var words: [Substring] = []
    for w in raw.split(whereSeparator: \.isWhitespace) {
      let lw = w.lowercased()
      if lw.hasPrefix("type:"), let k = ClipKind(rawValue: String(lw.dropFirst(5))) {
        kind = k
      } else if lw.hasPrefix("app:"), lw.count > 4 {
        app = String(lw.dropFirst(4))
      } else if lw == "is:today" {
        today = true
      } else {
        words.append(w)
      }
    }
    text = words.joined(separator: " ")
  }

  func matches(_ c: Clip, startOfToday: Int64) -> Bool {
    (kind == nil || c.kind == kind)
      && (app == nil || (c.sourceApp ?? "").lowercased().contains(app!))
      && (!today || c.lastUsedAt >= startOfToday)
  }

  static func startOfToday() -> Int64 {
    Int64(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000)
  }
}
