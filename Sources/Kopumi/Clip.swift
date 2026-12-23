// One clip as the panel and menus show it (split out of Store.swift).
import Foundation

struct Clip {
  let id: String
  let kind: ClipKind
  let text: String?
  let title: String?
  let sourceApp: String?
  let sensitive: Bool
  let lastUsedAt: Int64
  var pinned = false
  /// Last copied or pasted on another device (`lastUsedBy`, T10), for the panel's badge (T11).
  var lastUsedElsewhere = false
  /// A picture stored lossy to fit (`meta.lossy`, T13): "compressed" in the preview header.
  var lossy = false
  /// An image from another device whose picture isn't here yet (T14), with the sealed thumbnail
  /// (`meta.thumb`, base64; nil when the sender gave none) and its size (`meta.bytes`).
  var cloud = false
  var thumb: String?
  var bytes: Int?
  /// T19: the device that first stored it (a glyph if not this Mac), its blob UTIs (paste label).
  var deviceId: String?
  var blobTypes: Set<String> = []
  /// T23: when a secret or a one-time code deletes itself; `pasted`: a code pasted already (faded).
  var expiresAt: Int64?
  var pasted = false
  /// The stored meta (without a picture's thumbnail): the source keys (T33, SourceContext.swift).
  var meta: [String: String] = [:]
  /// T34: a picture with a QR code or text in it, as the enricher found (QR.swift).
  var hasQR = false
  var hasText = false

  /// One-line title for menus and lists.
  var label: String {
    // Never a secret's value, pinned or not. A one-time code shows: it's read and typed by hand.
    if kind == .otp { return otpLabel(text) }
    if sensitive { return maskedLabel(text, sourceApp: sourceApp) }
    if pinned {
      return "📌 "
        + Clip(
          id: id, kind: kind, text: text, title: title, sourceApp: sourceApp, sensitive: false,
          lastUsedAt: lastUsedAt
        ).label
    }
    if let title, !title.isEmpty { return title }
    let line: String
    switch kind {
    case .image: line = "Image"
    case .files:
      line = (text ?? "").split(separator: "\n").map { ($0 as NSString).lastPathComponent }.joined(
        separator: ", ")
    default:
      line =
        (text ?? "").split(whereSeparator: \.isNewline).first
        .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }
    return line.count > 60 ? line.prefix(60) + "…" : line
  }
}
