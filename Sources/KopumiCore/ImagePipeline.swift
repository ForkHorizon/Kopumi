// Image normalization (T13): lossless PNG for uncompressed captures, the size limit checked after
// transcoding, a full-resolution pixel key for dedupe, and ImageIO thumbnails. Pure, no main actor:
// runs on the Capturer, in detached tasks, and in the lazy paste provider.
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImagePipeline: Sendable {
  public struct Normalized: Sendable {
    public var data: Data
    public var type: UTType
    /// Re-encoded lossy (HEIC) or downscaled to fit: `meta.lossy`, shown in the preview header.
    public var lossy: Bool
    /// "WxH:" + SHA-256 of the full-resolution pixels; nil when pixels can't prove sameness
    /// (several frames, deeper than 8 bits): then only identical bytes dedupe.
    public var pixelKey: String?
    var width: Int
    var height: Int
  }

  /// Bigger raw input isn't even read (a 256 MB TIFF is already ~8K × 8K × 4).
  public static let maxInputBytes = 256_000_000
  /// A stored picture is at most this big.
  public static let maxStoredBytes = 20_000_000
  /// Already compressed: stored as copied.
  static let keptTypes: [UTType] = [.png, .jpeg, .heic, .heif, .gif, .webP]

  /// The bytes to store for a copied picture: as is when compressed, else lossless PNG (ICC and
  /// 16-bit kept; the original when the PNG write fails); then, only when over `maxBytes`, HEIC at
  /// 0.85, halving the size until it fits. Nil only when the bytes aren't a decodable image.
  public static func normalize(_ data: Data, maxBytes: Int = maxStoredBytes, withKey: Bool = true)
    -> Normalized?
  {
    guard data.count <= maxInputBytes,
      let src = CGImageSourceCreateWithData(data as CFData, nil),
      let srcType = CGImageSourceGetType(src).flatMap({ UTType($0 as String) }),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { return nil }
    var out = Normalized(
      data: data, type: srcType, lossy: false,
      pixelKey: withKey && CGImageSourceGetCount(src) == 1 && img.bitsPerComponent <= 8
        ? pixelKey(img, orientation: orientation(src)) : nil,
      width: img.width, height: img.height)
    if !keptTypes.contains(where: srcType.conforms), let png = encode(src, as: .png) {
      (out.data, out.type) = (png, .png)
    }
    if out.data.count > maxBytes {
      var side = max(img.width, img.height)
      var maxPixel: Int?  // nil = full size
      while true {
        if let d = encode(src, as: .heic, quality: 0.85, maxPixel: maxPixel), d.count <= maxBytes {
          (out.data, out.type, out.lossy) = (d, .heic, true)
          break
        }
        // HEIC encoder missing (never on Apple Silicon): JPEG instead, same halving.
        if let d = encode(src, as: .jpeg, quality: 0.85, maxPixel: maxPixel), d.count <= maxBytes {
          (out.data, out.type, out.lossy) = (d, .jpeg, true)
          break
        }
        guard side > 1 else { return nil }
        side = max(1, side / 2)
        maxPixel = side
      }
    }
    return out
  }

  /// The first image of `src` as `type`. Full size copies it with its metadata (ICC, depth,
  /// orientation); `maxPixel` downsamples (orientation applied).
  public static func encode(
    _ src: CGImageSource, as type: UTType, quality: Double? = nil, maxPixel: Int? = nil
  ) -> Data? {
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)
    else { return nil }
    let props = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
    if let maxPixel {
      guard let thumb = thumbnail(src, maxPixel: maxPixel) else { return nil }
      CGImageDestinationAddImage(dest, thumb, props)
    } else {
      CGImageDestinationAddImageFromSource(dest, src, 0, props)
    }
    return CGImageDestinationFinalize(dest) ? out as Data : nil
  }

  /// Any decodable picture as `type` (the lazy TIFF/PNG on paste).
  public static func encode(_ data: Data, as type: UTType) -> Data? {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap { encode($0, as: type) }
  }

  /// Same pixels in any container → the same key; any single-pixel difference → another key.
  /// Rendered in the image's own RGB space (no gamut clipping; sRGB otherwise) as RGBA8; the EXIF
  /// orientation is part of the key. Nil if the full-size buffer can't be made.
  /// ponytail: one full-size render (~59 MB for 5K), once per capture, off main.
  public static func pixelKey(_ img: CGImage, orientation: Int = 1) -> String? {
    let (w, h) = (img.width, img.height)
    let space =
      img.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
      ?? CGColorSpace(name: CGColorSpace.sRGB)
    guard let space,
      let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let px = ctx.data
    else { return nil }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: px, count: w * h * 4))
    return "\(w)x\(h)o\(orientation):" + digest.map { String(format: "%02x", $0) }.joined()
  }

  static func orientation(_ src: CGImageSource) -> Int {
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    return props?[kCGImagePropertyOrientation] as? Int ?? 1
  }

  /// The thumbnail sealed into an image record (T14): JPEG on white, long side ≤ 256 px, at most
  /// 16 KB. Quality steps down, then the side halves, until it fits. Nil if it can't be made.
  public static let recordThumbBytes = 16_384
  public static func recordThumb(_ data: Data) -> Data? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    var side = 256
    while side >= 16 {
      guard let t = thumbnail(src, maxPixel: side), let flat = onWhite(t) else { return nil }
      for q in [0.7, 0.5, 0.35, 0.2] {
        let out = NSMutableData()
        guard
          let dest = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(
          dest, flat, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
        if CGImageDestinationFinalize(dest), out.length <= recordThumbBytes { return out as Data }
      }
      side /= 2
    }
    return nil
  }

  /// JPEG has no alpha: a transparent picture goes on white, not black.
  private static func onWhite(_ img: CGImage) -> CGImage? {
    guard
      let ctx = CGContext(
        data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: img.width, height: img.height))
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    return ctx.makeImage()
  }

  /// A downsampled, orientation-corrected image no larger than `maxPixel` on its long side.
  public static func thumbnail(_ data: Data, maxPixel: Int) -> CGImage? {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap { thumbnail($0, maxPixel: maxPixel) }
  }

  /// From a file, read lazily (a huge image file isn't loaded whole).
  public static func thumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { thumbnail($0, maxPixel: maxPixel) }
  }

  public static func thumbnail(_ src: CGImageSource, maxPixel: Int) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(
      src, 0,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
      ] as CFDictionary)
  }
}

extension Store {
  /// Whether this content (or, for a picture, these pixels) is already in the history.
  public func has(contentHash: String, pixelKey: String? = nil) throws -> Bool {
    var found = false
    try run(
      "SELECT 1 FROM clips WHERE (contentHash IN (?,?) OR pixelKey=?) AND deleted=0\(Self.notHidden) LIMIT 1",
      Self.storedHashes(contentHash) + [pixelKey]
    ) { _ in found = true }
    return found
  }

  /// The contentHash of a live clip with the same pixels as `c` but other bytes (a PNG of a TIFF
  /// already kept): `upsert` bumps that clip instead (T13). Called inside its transaction.
  func pixelTwin(_ c: NewClip) throws -> String? {
    guard let key = c.pixelKey else { return nil }
    var twin: String?
    try run(
      "SELECT contentHash FROM clips WHERE pixelKey=? AND deleted=0 AND contentHash<>? LIMIT 1",
      [key, c.contentHash]
    ) { twin = self.text($0, 0) }
    return twin
  }
}

/// A picture as stored (T13): normalized (PNG instead of TIFF, lossy only past 20 MB), hashed
/// over the stored bytes (the other device's twin rule sees the same hash), with its pixel key and
/// size. Bytes ImageIO can't decode are kept as copied when they fit, as before.
/// `withKey` false: a picture that fits is never decoded in full (an iPhone extension's memory).
public func imageClip(
  _ img: Data, uti: String, sourceApp: String?, maxBytes: Int = ImagePipeline.maxStoredBytes,
  withKey: Bool = true
) -> NewClip? {
  guard let n = ImagePipeline.normalize(img, maxBytes: maxBytes, withKey: withKey) else {
    guard img.count < maxBytes else { return nil }
    return NewClip(
      kind: .image, text: nil, sourceApp: sourceApp,
      contentHash: contentHash(prefix: "image", data: img),
      blobs: [(uti, img)])
  }
  var meta = ["w": "\(n.width)", "h": "\(n.height)"]
  if n.lossy { meta["lossy"] = "1" }
  // T14: what a device without the picture yet shows, and the size its download policy reads.
  // ponytail: over 8 MB the copy sent is re-encoded smaller (imagePayload): `bytes` is then an upper bound.
  meta["bytes"] = "\(n.data.count)"
  if let thumb = ImagePipeline.recordThumb(n.data) {
    (meta["thumb"], meta["thumbMime"]) = (thumb.base64EncodedString(), "image/jpeg")
  }
  var clip = NewClip(
    kind: .image, text: nil, sourceApp: sourceApp, meta: meta,
    contentHash: contentHash(prefix: "image", data: n.data), blobs: [(n.type.identifier, n.data)])
  clip.pixelKey = n.pixelKey
  return clip
}

/// T14: the thumbnail and size of a picture not here yet (column 10 of Store.cols).
extension Store {
  struct CloudMeta: Decodable {
    var t: String?
    var b: String?
  }
  func cloudMeta(_ st: OpaquePointer) -> CloudMeta? {
    text(st, 10).flatMap { try? JSONDecoder().decode(CloudMeta.self, from: Data($0.utf8)) }
  }
}

extension Store {
  /// The thumbnail in an image's record, here or not: the picture itself isn't read (T42).
  public func recordThumb(id: String) throws -> Data? {
    var base64: String?
    try run(
      "SELECT json_extract(meta, '$.thumb') FROM clips WHERE id=? AND deleted=0 AND json_valid(meta)",
      [id]
    ) { base64 = self.text($0, 0) }
    return base64.flatMap { Data(base64Encoded: $0) }
  }
}

/// The picture among an image clip's blobs (a Finder copy also keeps its file URL).
public func pictureData(_ blobs: [Blob]) -> Data? {
  blobs.first { UTType($0.uti)?.conforms(to: .image) == true }?.data
}
