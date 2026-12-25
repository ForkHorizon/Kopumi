// What goes over the wire: pull replies, push batches, and pictures and files as sealed blobs.
import Foundation
import UniformTypeIdentifiers

/// A pulled record; the relay also sends seq/ts/dev, which only it needs.
public struct Envelope: Decodable, Sendable {
  public let id: String
  public let data: String
}

public struct PullReply: Decodable, Sendable {
  public let records: [Envelope]
  public let seq: Int64
  public let more: Bool
  public let ep: Int?  // the account's key epoch (T39)
  public let account: Bool?  // false: the relay doesn't know this account
}

public enum SyncWire: Sendable {
  /// A sealed record bigger than this stays on this device: the relay refuses it (its MAX_DATA).
  public static let maxSealedRecord = 400_000
  /// One POST stays well under the relay's 10 MB body limit.
  public static let maxBatchBytes = 8_000_000
  /// A single file's contents, or a picture as sent.
  public static let maxFileBytes = 8_000_000

  /// A sealed record up to this long fits into a push to an iPhone (T41).
  public static let maxInline = 3072

  /// Spaces after the JSON, so that short records have one of three sizes: sealed 1, 2 or 3 KB
  /// (protocol/SYNC.md, "Padding"). Every record, or the relay would see which ones go to an iPhone.
  public static func padded(_ json: Data) -> Data {
    guard let size = [740, 1508, 2276].first(where: { json.count <= $0 }) else { return json }
    return json + Data(repeating: 0x20, count: size - json.count)
  }

  /// Splits pending records into one POST's worth: sealed envelopes up to maxBatchBytes, and the
  /// records too big to ever sync.
  public static func pack(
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
}

/// A copied file's contents as stored (files up to 8 MB), with its MIME type.
public func filePayload(_ blobs: [Blob]) -> (mime: String, data: Data)? {
  guard let b = blobs.first(where: { $0.uti != UTType.fileURL.identifier }),
    b.data.count <= SyncWire.maxFileBytes
  else { return nil }
  return (UTType(b.uti)?.preferredMIMEType ?? "application/octet-stream", b.data)
}

/// The picture to send for an image clip: the stored bytes as they are (capture already made them
/// PNG/HEIC/…, T13). Legacy TIFF rows go as PNG, and anything over 8 MB as HEIC, halved until it
/// fits. Re-encodes: call it off the main actor. Nil if it isn't a picture.
public func imagePayload(_ blobs: [Blob]) -> (mime: String, data: Data)? {
  guard let b = blobs.first(where: { UTType($0.uti)?.conforms(to: .image) == true }),
    let type = UTType(b.uti)
  else { return nil }
  let limit = SyncWire.maxFileBytes
  if !type.conforms(to: .tiff), b.data.count <= limit {
    return (type.preferredMIMEType ?? "image/png", b.data)
  }
  guard let n = ImagePipeline.normalize(b.data, maxBytes: limit, withKey: false) else { return nil }
  return (n.type.preferredMIMEType ?? "image/png", n.data)
}
