// One clip as the panel and menus show it (split out of Store.swift).
import CryptoKit
import Foundation

public struct Clip: Sendable {
  public let id: String
  public let kind: ClipKind
  public internal(set) var text: String?
  public let title: String?
  public var sourceApp: String?
  public let sensitive: Bool
  public let lastUsedAt: Int64
  public var pinned = false
  /// Last copied or pasted on another device (`lastUsedBy`, T10), for the panel's badge (T11).
  public var lastUsedElsewhere = false
  public var lastUsedBy: String?
  /// A picture stored lossy to fit (`meta.lossy`, T13): "compressed" in the preview header.
  public var lossy = false
  /// An image from another device whose picture isn't here yet (T14), with the sealed thumbnail
  /// (`meta.thumb`, base64; nil when the sender gave none) and its size (`meta.bytes`).
  public var cloud = false
  public var thumb: String?
  public var bytes: Int?
  /// T19: the device that first stored it (a glyph if not this Mac), its blob UTIs (paste label).
  public var deviceId: String?
  public var blobTypes: Set<String> = []
  /// T23: when a secret or a one-time code deletes itself; `pasted`: a code pasted already (faded).
  public var expiresAt: Int64?
  public var pasted = false
  /// The stored meta (without a picture's thumbnail): the source keys (T33, SourceContext.swift).
  public var meta: [String: String] = [:]
  /// T34: a picture with a QR code or text in it, as the enricher found (QR.swift).
  public var hasQR = false
  public var hasText = false
  /// Last copied or received here; unlike `lastUsedAt`, not moved by a paste.
  public var copiedAt: Int64?
  /// T47: the user's short name for a pin, and whether its `{…}` placeholders are filled in on a paste.
  public var name: String?
  public var template = false

  /// T42: when it was last new: copied here, or last used on another device.
  public var newAt: Int64 { lastUsedElsewhere ? lastUsedAt : copiedAt ?? lastUsedAt }

  /// One-line title for menus and lists.
  public var label: String {
    // Never a secret's value, pinned or not. A one-time code shows: it's read and typed by hand.
    if kind == .otp, text != nil { return otpLabel(text) }
    if sensitive { return maskedLabel(text, sourceApp: sourceApp) }
    if pinned {
      return "📌 " + (name.map { $0 + " — " } ?? "")
        + Clip(  // after a name comes the text itself, not the made-up title
          id: id, kind: kind, text: text, title: name == nil ? title : nil, sourceApp: sourceApp,
          sensitive: false, lastUsedAt: lastUsedAt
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

// In extensions, so the generated initializer with every field stays, for reading rows.
extension Clip {
  /// One that isn't in the history: shown, pasted or tested, never stored.
  public init(
    id: String, kind: ClipKind, text: String?, sensitive: Bool, lastUsedAt: Int64 = 0
  ) {
    self = Clip(
      id: id, kind: kind, text: text, title: nil, sourceApp: nil, sensitive: sensitive,
      lastUsedAt: lastUsedAt)
  }

  /// For a list in little memory: a longer text ends at the last whole word within `limit` bytes.
  func cut(to limit: Int) -> Clip {
    guard let t = text, t.utf8.count > limit else { return self }
    let head = t.prefix(limit)  // characters, so at least as much as `limit` bytes
    if head.endIndex == t.endIndex { return self }
    var c = self
    c.text = String(head.lastIndex(where: \.isWhitespace).map { head[..<$0] } ?? head)
    return c
  }

  /// The same clip for a paste with another text; its title, pin and marks don't come along, but the
  /// template flag does: nothing made from one leaves this device.
  public func carrying(_ text: String?, kind: ClipKind, sensitive: Bool) -> Clip {
    var c = Clip(
      id: id, kind: kind, text: text, title: nil, sourceApp: sourceApp, sensitive: sensitive,
      lastUsedAt: lastUsedAt)
    c.template = template
    return c
  }
}

public typealias Blob = (uti: String, data: Data)

public struct NewClip: Sendable {
  public var kind: ClipKind
  public var text: String?
  public var sourceApp: String?
  public var meta: [String: String] = [:]
  public var contentHash: String
  public var sensitive = false
  public var blobs: [Blob] = []
  public var derivedFrom: String?
  /// Images: the same pixels already in history make this a re-copy of that clip (T13).
  public var pixelKey: String?
  /// Set for secrets only: the searchable stand-in for their text ("secret Stripe key from 1Password").
  public var title: String?
  /// Set for an edit only (A3): it isn't a copy, so a new row keeps the old clip's time and a row that
  /// is there already its own.
  public var copiedAt: Int64?
}

extension NewClip {
  public init(
    kind: ClipKind, text: String? = nil, sourceApp: String? = nil, contentHash: String,
    blobs: [Blob] = []
  ) {
    (self.kind, self.text, self.sourceApp) = (kind, text, sourceApp)
    (self.contentHash, self.blobs) = (contentHash, blobs)
  }

  public init(kind: ClipKind, text: String?, contentHash: String, sensitive: Bool) {
    self.init(kind: kind, text: text, contentHash: contentHash)
    self.sensitive = sensitive
  }

  public func with(meta: [String: String]) -> NewClip {
    var c = self
    c.meta = meta
    return c
  }
}

/// `<prefix>:` + SHA-256 hex of the raw bytes (SYNC.md "Record"; vectors/hash.json).
public func contentHash(prefix: String, data: Data) -> String {
  prefix + ":" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

extension Array where Element == Float {
  public var data: Data { withUnsafeBufferPointer { Data(buffer: $0) } }
  public init(data: Data) { self = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
}
