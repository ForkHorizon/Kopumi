// What sync sends for a picture or file, the QR code image, and a download's progress hook.
import AppKit
import CoreImage.CIFilterBuiltins
import Foundation
import UniformTypeIdentifiers

extension Sync {
  /// Splits pending records into one POST's worth: sealed envelopes up to maxBatchBytes, and the
  /// records too big to ever sync.
  nonisolated static func pack(
    _ pending: [SyncRecord], writer: String, epoch: Int = 0, seal: (SyncRecord) throws -> String
  ) rethrows -> (batch: [SyncRecord], envelopes: [[String: Any]], tooBig: [SyncRecord]) {
    var batch: [SyncRecord] = []
    var envelopes: [[String: Any]] = []
    var tooBig: [SyncRecord] = []
    var bytes = 0
    for r in pending {
      let data = try seal(r)
      if data.utf8.count > maxSealedRecord {
        tooBig.append(r)
        continue
      }
      if bytes + data.utf8.count > maxBatchBytes, !batch.isEmpty { break }
      bytes += data.utf8.count
      batch.append(r)
      // `dev` is the writer (this device), the relay's tie-break; the creator is inside the record.
      envelopes.append(["id": r.id, "ts": r.updatedAt, "dev": writer, "data": data, "ep": epoch])
    }
    return (batch, envelopes, tooBig)
  }

  /// Text for a relay code (the typed meaning is `RelayError`).
  nonisolated static func relayError(_ code: Int) -> String { RelayError(code).text }
}

/// Hands the data task to `Sync.get`'s progress poll.
final class TaskWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var _task: URLSessionTask?
  var task: URLSessionTask? { lock.withLock { _task } }
  func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
    lock.withLock { _task = task }
  }
}

/// QR code for an invite, crisp at `size` points.
func qrImage(_ text: String, size: CGFloat) -> CGImage? {
  let f = CIFilter.qrCodeGenerator()
  f.message = Data(text.utf8)
  f.correctionLevel = "M"
  guard let img = f.outputImage else { return nil }
  let scale = (size * 2 / img.extent.width).rounded(.down)
  return CIContext().createCGImage(
    img.transformed(by: .init(scaleX: scale, y: scale)),
    from: img.extent.applying(.init(scaleX: scale, y: scale)))
}

/// A copied file's contents as stored (Watcher keeps only files up to 8 MB), with its MIME type.
func filePayload(_ blobs: [Blob]) -> (mime: String, data: Data)? {
  guard let b = blobs.first(where: { $0.uti != NSPasteboard.PasteboardType.fileURL.rawValue }),
    b.data.count <= Watcher.maxFileSyncBytes
  else { return nil }
  return (UTType(b.uti)?.preferredMIMEType ?? "application/octet-stream", b.data)
}

/// The picture to send for an image clip: the stored bytes as they are (capture already made them
/// PNG/HEIC/…, T13). Legacy TIFF rows go as PNG, and anything over 8 MB as HEIC, halved until it
/// fits. Re-encodes: call it off the main actor. Nil if it isn't a picture.
nonisolated func imagePayload(_ blobs: [Blob]) -> (mime: String, data: Data)? {
  guard let b = blobs.first(where: { UTType($0.uti)?.conforms(to: .image) == true }),
    let type = UTType(b.uti)
  else { return nil }
  let limit = 8_000_000
  if !type.conforms(to: .tiff), b.data.count <= limit {
    return (type.preferredMIMEType ?? "image/png", b.data)
  }
  guard let n = ImagePipeline.normalize(b.data, maxBytes: limit, withKey: false) else { return nil }
  return (n.type.preferredMIMEType ?? "image/png", n.data)
}
