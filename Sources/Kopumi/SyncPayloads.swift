// What sync sends for a picture or file, the QR code image, and a download's progress hook.
import AppKit
import CoreImage.CIFilterBuiltins
import Foundation
import KopumiCore
import UniformTypeIdentifiers

extension Sync {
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
