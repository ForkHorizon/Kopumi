// T34: QR codes in pictures. Read by the enricher, kept behind the OCR text (local only, never
// synced) so search finds a picture by its payload; and the QR code of a copied link.
import AppKit
import CoreImage.CIFilterBuiltins
import Vision

enum QR {
  /// What every code in the picture says, without repeats.
  @concurrent
  static func payloads(_ image: Data) async -> [String] {
    var req = DetectBarcodesRequest()
    req.symbologies = [.qr, .aztec, .dataMatrix]
    guard let found = try? await req.perform(on: image) else { return [] }
    var seen: Set<String> = []
    return found.compactMap(\.payloadString).filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// Starts each payload in the `ocr` column. A control character, so text that only reads "QR: …"
  /// never counts as a code, and a payload may have lines of its own (a contact card).
  private static let mark = "\u{1E}QR: "

  /// The `ocr` column: the text, then one marked entry per payload; nil when there's neither.
  static func join(text: String?, payloads: [String]) -> String? {
    let parts = (text.map { [$0] } ?? []) + payloads.map { mark + $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n")
  }

  static func split(_ ocr: String) -> (text: String?, payloads: [String]) {
    let parts = ocr.components(separatedBy: "\n" + mark)
    // no text: the column starts with a payload
    if parts[0].hasPrefix(mark) {
      return (nil, [String(parts[0].dropFirst(mark.count))] + parts.dropFirst())
    }
    return (parts[0], Array(parts.dropFirst()))
  }

  /// `text` as a QR code, black on white; nil when it's too long for one.
  static func image(_ text: String, scale: CGFloat = 8) -> CGImage? {
    let f = CIFilter.qrCodeGenerator()
    f.message = Data(text.utf8)
    f.correctionLevel = "M"
    guard let code = f.outputImage else { return nil }
    let out = code.transformed(by: .init(scaleX: scale, y: scale))
    return CIContext().createCGImage(out, from: out.extent)
  }
}

extension Store {
  /// `cols` 16: bit 0 = a code in the picture, bit 1 = text in it.
  static let ocrBits =
    "CASE WHEN clips.ocr IS NULL THEN 0 ELSE (instr(clips.ocr, char(30)) > 0) "
    + "+ 2 * (instr(clips.ocr, char(30)) <> 1) END"

  func ocr(id: String) throws -> String? {
    var out: String?
    try run("SELECT ocr FROM clips WHERE id=? AND deleted=0 AND sensitive=0", [id]) {
      out = self.text($0, 0)
    }
    return out
  }

  /// Once: pictures read before T34 go through the enricher again, for their codes.
  /// The enricher keeps the text they already have.
  func rescanPictures() throws {
    guard try kv("qr.scanned") == nil else { return }
    try run("UPDATE clips SET enrichedAt=NULL WHERE kind='image' AND deleted=0 AND sensitive=0")
    try setKV("qr.scanned", "1")
  }
}

extension Capturer {
  func rescanPictures() { try? store.rescanPictures() }
  func ocrText(_ id: String) -> String? {
    (try? store.ocr(id: id)).flatMap { $0 }.map(QR.split)?.text
  }
}
