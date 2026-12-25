// T23 (S15): one-time codes. Recognised at capture, stored as the code alone, unmasked, short-lived,
// never synced or indexed; offered first in the panel. Same rules as Android's Otp.kt, and
// protocol/vectors/classify.json ("otp") is the contract between them.
import Foundation
import KopumiCore
import SwiftUI

extension PanelModel {
  /// Hold ⌘V with no query: a live code in the first 10 rows moves to row 0. This overrides T24's
  /// "row 0 = latest copy" while a code is live: the code you just got is what you paste next.
  /// Pins come first in every list, so the 10 rows are counted after them.
  static func codeFirst(_ clips: [Clip], now: Int64 = nowMs()) -> [Clip] {
    let pins = clips.prefix(while: \.pinned).count
    guard let i = clips.prefix(pins + 10).firstIndex(where: { $0.isLiveCode(now: now) }), i > 0
    else {
      return clips
    }
    var out = clips
    out.insert(out.remove(at: i), at: 0)
    return out
  }

  /// ⌘K on a code: keep it as a normal clip (it then syncs).
  func keepCode() {
    guard let c = selected, c.kind == .otp else { return }
    try? store.keep(id: c.id)
    Sync.shared?.kick()
    refresh()
    selection = clips.firstIndex { $0.id == c.id } ?? 0
  }

  /// A paste from the panel: this Mac used it last, and a code goes within 60 s.
  func used(_ clip: Clip) {
    try? store.touch(id: clip.id)
    if clip.kind == .otp { try? store.expireSoon(id: clip.id) }
  }
}

/// "4:12": what's left of a code's life.
func codeCountdown(_ ms: Int64) -> String {
  let s = max(0, Int((ms + 999) / 1000))
  return "\(s / 60):" + String(format: "%02d", s % 60)
}

/// The first code seen in the panel says once how codes behave (users lose code sync on purpose).
enum CodeHint {
  static let key = "otpHintShown"
  /// True only for the first preview of a code ever, so the caption shows once.
  @MainActor static var showing: String?
  @MainActor static func text(for id: String, defaults: UserDefaults = .standard) -> String? {
    if showing == nil, !defaults.bool(forKey: key) {
      defaults.set(true, forKey: key)
      showing = id
    }
    guard showing == id else { return nil }
    return "Codes stay on this device and delete themselves after \(Prefs.otpTTL / 60_000) min."
  }
}

/// A live code's row icon: a ring that empties as its TTL runs out. Ticks only inside a code row.
struct CodeRing: View {
  let clip: Clip

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { ctx in
      let left = Double((clip.expiresAt ?? 0) - Int64(ctx.date.timeIntervalSince1970 * 1000))
      let total = Double(clip.pasted ? Store.pastedCodeTTL : Store.otpTTL)
      ZStack {
        Circle().stroke(.secondary.opacity(0.3), lineWidth: 1.5)
        Circle().trim(from: 0, to: max(0, min(1, left / total)))
          .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round)).rotationEffect(.degrees(-90))
        Image(systemName: ClipKind.otp.symbol).font(.system(size: 7, weight: .semibold))
      }
      .frame(width: 14, height: 14)
      .accessibilityLabel("one-time code, deletes in \(codeCountdown(Int64(left)))")
    }
    .frame(width: 16)
  }
}

/// The selected code, large and unmasked, with its countdown.
struct CodePreview: View {
  let clip: Clip

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(clip.text ?? "").font(.system(size: 34, weight: .medium, design: .monospaced))
        .textSelection(.enabled)
      TimelineView(.periodic(from: .now, by: 1)) { ctx in
        let left = (clip.expiresAt ?? 0) - Int64(ctx.date.timeIntervalSince1970 * 1000)
        Text("Deletes in \(codeCountdown(left)) · never synced · ⌘K Keep")
          .foregroundStyle(Theme.muted)
      }
      if let hint = CodeHint.text(for: clip.id) {
        Text(hint).font(.system(size: 11)).foregroundStyle(Theme.muted)
      }
    }
  }
}
