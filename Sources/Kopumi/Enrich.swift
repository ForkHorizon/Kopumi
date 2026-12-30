// Background enrichment: embeddings, OCR, and on-device titles for stored clips.
import Foundation
import KopumiCore
import NaturalLanguage
import Vision

/// On-device sentence embeddings (NLContextualEmbedding, one model per script: Latin, Cyrillic, …).
actor Embedder {
  private var models: [String: NLContextualEmbedding] = [:]  // by modelIdentifier

  /// Embeds a clip with the model for its language.
  func embed(_ text: String) async -> (model: String, vector: [Float])? {
    let text = String(text.prefix(2000))
    let lang = NLLanguageRecognizer.dominantLanguage(for: text) ?? .english
    guard
      let fresh = NLContextualEmbedding(language: lang)
        ?? NLContextualEmbedding(language: .english),
      let model = await load(fresh),
      let v = vector(model, text, lang)
    else { return nil }
    return (model.modelIdentifier, v)
  }

  /// Embeds a search query with a specific model, so it's comparable with clips from that model.
  func embed(_ text: String, modelID: String) async -> [Float]? {
    guard let fresh = models[modelID] ?? NLContextualEmbedding(modelIdentifier: modelID),
      let model = await load(fresh)
    else { return nil }
    return vector(model, text, nil)
  }

  /// Loads a model without running it (T17's panel-open warm-up).
  func warm(modelID: String) async {
    if let m = models[modelID] ?? NLContextualEmbedding(modelIdentifier: modelID) {
      _ = await load(m)
    }
  }

  private func load(_ m: NLContextualEmbedding) async -> NLContextualEmbedding? {
    if let cached = models[m.modelIdentifier] { return cached }
    if !m.hasAvailableAssets {  // first use of a script downloads its model (once, system-wide)
      let ok = await withCheckedContinuation { c in
        m.requestAssets { result, _ in c.resume(returning: result == .available) }
      }
      guard ok else { return nil }
    }
    do { try m.load() } catch {
      print("embedding model:", error)
      return nil
    }
    models[m.modelIdentifier] = m
    return m
  }

  /// Mean-pooled token vectors, L2-normalised (so cosine similarity = dot product).
  private func vector(_ m: NLContextualEmbedding, _ text: String, _ lang: NLLanguage?) -> [Float]? {
    guard let r = try? m.embeddingResult(for: text, language: lang) else { return nil }
    var sum = [Double](repeating: 0, count: m.dimension)
    var n = 0
    r.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { v, _ in
      for i in v.indices where i < sum.count { sum[i] += v[i] }
      n += 1
      return true
    }
    let norm = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return n > 0 && norm > 0 ? sum.map { Float($0 / norm) } : nil
  }
}

enum OCR {
  @concurrent
  static func text(_ image: Data) async -> String? {
    var req = RecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.automaticallyDetectsLanguage = true
    guard let obs = try? await req.perform(on: image) else { return nil }
    let s = obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    return s.isEmpty ? nil : s
  }
}

/// Slow, async enrichment after capture: OCR for images, an embedding for search by meaning,
/// and an on-device title for long clips. Secrets are never enriched. Its DB access goes through
/// the Capturer (never the main thread's connection), and it waits while the panel is open.
@MainActor
final class Enricher {
  /// Set while the ⌘V panel is open: the panel gets the CPU, enrichment waits.
  static var paused = false
  let capturer: Capturer
  let embedder: Embedder
  private var running = false

  init(capturer: Capturer, embedder: Embedder) {
    self.capturer = capturer
    self.embedder = embedder
  }

  func kick() {
    guard !running else { return }  // the running loop re-queries the DB, so it picks up new clips
    running = true
    Task(priority: .utility) {
      await capturer.rescanPictures()  // T34, once
      await drain()
      running = false
    }
  }

  private func drain() async {
    while true {
      while Self.paused { try? await Task.sleep(for: .milliseconds(250)) }
      guard let job = (try? await capturer.nextToEnrich()) ?? nil else { return }
      do {
        try await enrich(job.clip, image: pictureData(job.blobs))
      } catch {
        print("enrich:", error)
        return  // don't spin on a DB error
      }
    }
  }

  /// A picture's title: its first line of text.
  nonisolated static func title(ocr: String?) -> String? {
    ocr?.split(whereSeparator: \.isNewline).first.map { "Image — " + $0.prefix(50) }
  }

  /// T08: the text of a picture that shows a secret is never indexed, embedded or made a title that
  /// syncs. Copying it from the picture still works: it is read again then (PictureText).
  nonisolated static func openText(_ ocr: String?) -> String? {
    ocr.flatMap { isSensitive($0) || !secretRanges($0).isEmpty ? nil : $0 }
  }

  private func enrich(_ clip: Clip, image: Data?) async throws {
    guard !clip.sensitive else {
      return try await capturer.saveEnrichment(id: clip.id, title: nil, ocr: nil, embedding: nil)
    }
    var title: String?
    var ocr: String?
    var payloads: [String] = []
    if clip.kind == .image, let image {
      // read before (T34's re-scan for codes): keep that text, a failed read must not erase it
      ocr = await capturer.ocrText(clip.id)
      if ocr == nil { ocr = await OCR.text(image) }
      ocr = Self.openText(ocr)
      payloads = await QR.payloads(image)
      title = Self.title(ocr: ocr)
      // never the payload itself: it may be a password or a login code, and titles sync
      if title == nil, !payloads.isEmpty { title = "Image — QR code" }
    }
    var embedding: (model: String, vector: [Float])?
    if let body = clip.text ?? ocr, !body.isEmpty {
      embedding = await embedder.embed(body)
    }
    if let text = clip.text, needsTitle(clip.kind, text) {
      title = await OnDeviceAI.title(for: text)
    }
    try await capturer.saveEnrichment(
      id: clip.id, title: title, ocr: QR.join(text: ocr, payloads: payloads), embedding: embedding)
  }
}

/// Long or multi-line clips get a generated title; short ones are their own title.
func needsTitle(_ kind: ClipKind, _ text: String) -> Bool {
  [.text, .code, .json, .table].contains(kind)
    && (text.count > 200 || text.split(whereSeparator: \.isNewline).count > 3)
}

extension Store {
  func embeddingModels() throws -> [String] {
    var out: [String] = []
    try run("SELECT DISTINCT model FROM embeddings") { out.append(self.text($0, 0)!) }
    return out
  }

  func embeddings(model: String) throws -> [(id: String, vector: [Float])] {
    var out: [(String, [Float])] = []
    try run("SELECT clipId, vec FROM embeddings WHERE model=?", [model]) {
      out.append((self.text($0, 0)!, [Float](data: self.blob($0, 1))))
    }
    return out
  }
}
