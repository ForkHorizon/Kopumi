// Image normalization (T13): lossless PNG for uncompressed captures, the size limit checked after
// transcoding, a full-resolution pixel key for dedupe, and ImageIO thumbnails. Pure, no main actor:
// runs on the Capturer, in detached tasks, and in the lazy paste provider.
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImagePipeline {
  struct Normalized {
    var data: Data
    var type: UTType
    /// Re-encoded lossy (HEIC) or downscaled to fit: `meta.lossy`, shown in the preview header.
    var lossy: Bool
    /// "WxH:" + SHA-256 of the full-resolution pixels; nil when pixels can't prove sameness
    /// (several frames, deeper than 8 bits): then only identical bytes dedupe.
    var pixelKey: String?
    var width: Int
    var height: Int
  }

  /// Bigger raw input isn't even read (a 256 MB TIFF is already ~8K × 8K × 4).
  static let maxInputBytes = 256_000_000
  /// Already compressed: stored as copied.
  static let keptTypes: [UTType] = [.png, .jpeg, .heic, .heif, .gif, .webP]

  /// The bytes to store for a copied picture: as is when compressed, else lossless PNG (ICC and
  /// 16-bit kept; the original when the PNG write fails); then, only when over `maxBytes`, HEIC at
  /// 0.85, halving the size until it fits. Nil only when the bytes aren't a decodable image.
  static func normalize(_ data: Data, maxBytes: Int = Watcher.maxBlobBytes, withKey: Bool = true)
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
  static func encode(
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
  static func encode(_ data: Data, as type: UTType) -> Data? {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap { encode($0, as: type) }
  }

  /// Same pixels in any container → the same key; any single-pixel difference → another key.
  /// Rendered in the image's own RGB space (no gamut clipping; sRGB otherwise) as RGBA8; the EXIF
  /// orientation is part of the key. Nil if the full-size buffer can't be made.
  /// ponytail: one full-size render (~59 MB for 5K), once per capture, off main.
  static func pixelKey(_ img: CGImage, orientation: Int = 1) -> String? {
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

  /// A downsampled, orientation-corrected image no larger than `maxPixel` on its long side.
  static func thumbnail(_ data: Data, maxPixel: Int) -> CGImage? {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap { thumbnail($0, maxPixel: maxPixel) }
  }

  /// From a file, read lazily (a huge image file isn't loaded whole).
  static func thumbnail(_ url: URL, maxPixel: Int) -> CGImage? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { thumbnail($0, maxPixel: maxPixel) }
  }

  static func thumbnail(_ src: CGImageSource, maxPixel: Int) -> CGImage? {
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
  func has(contentHash: String, pixelKey: String? = nil) throws -> Bool {
    var found = false
    try run(
      "SELECT 1 FROM clips WHERE (contentHash=? OR pixelKey=?) AND deleted=0 LIMIT 1",
      [contentHash, pixelKey]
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

extension Watcher {
  /// A picture as stored (T13): normalized (PNG instead of TIFF, lossy only past 20 MB), hashed
  /// over the stored bytes (the other device's twin rule sees the same hash), with its pixel key and
  /// size. Bytes ImageIO can't decode are kept as copied when they fit, as before.
  nonisolated static func imageClip(_ img: Data, uti: String, sourceApp: String?) -> NewClip? {
    guard let n = ImagePipeline.normalize(img) else {
      guard img.count < maxBlobBytes else { return nil }
      return NewClip(
        kind: .image, text: nil, sourceApp: sourceApp, contentHash: hash("image", img),
        blobs: [(uti, img)])
    }
    var meta = ["w": "\(n.width)", "h": "\(n.height)"]
    if n.lossy { meta["lossy"] = "1" }
    var clip = NewClip(
      kind: .image, text: nil, sourceApp: sourceApp, meta: meta,
      contentHash: hash("image", n.data), blobs: [(n.type.identifier, n.data)])
    clip.pixelKey = n.pixelKey
    return clip
  }
}
