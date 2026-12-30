// Search by meaning (T17): clip vectors in memory, one matrix per model, scored off the main thread.
import Accelerate
import Foundation
import KopumiCore

/// All stored clip vectors of each model in one contiguous row-major matrix, scored with one
/// `vDSP_mmul` per model. Loads lazily through its own read-only connection (never the main one),
/// reloads after any store write (`Store.version`: enrich, delete, prune, sync, secret marking), and
/// drops the matrices after 5 idle minutes (~10 MB at 5k clips).
/// ponytail: brute force over every vector; fine to ~50k clips, an ANN index past that.
actor VectorIndex {
  struct Matrix {
    var ids: [String] = []
    var values: [Float] = []  // ids.count × dim
    var dim = 0
  }

  private let store: Store
  private var models: [String: Matrix] = [:]
  private var loadedVersion: Int?
  private var queries = LRU<[Float]>(capacity: 32)
  private var idle: Task<Void, Never>?
  static let idleDrop = Duration.seconds(300)

  init(path: String, deviceId: String) throws {
    store = try Store(path: path, deviceId: deviceId, readOnly: true)
    store.forbidMain = true  // a read on the main thread through here traps (checks catch it)
  }

  /// Panel opening: load the matrices and each model's embedding model before the first query.
  func warm(_ embedder: Embedder) async {
    reloadIfStale()
    for m in models.keys { await embedder.warm(modelID: m) }
  }

  /// Ids of the clips nearest to `text` across all models, best first (scores of two models only
  /// compare as standard scores).
  func search(_ text: String, embedder: Embedder, limit: Int) async -> [String] {
    reloadIfStale()
    let text = Self.normalized(text)  // what's embedded is what's keyed
    var scored: [(id: String, score: Float)] = []
    for m in models.keys {
      let key = m + "\0" + text
      var qv = queries.get(key)
      if qv == nil {
        qv = await embedder.embed(text, modelID: m)
        if let qv { queries.set(key, qv) }
      }
      if let qv { scored += topK(query: qv, model: m, k: limit, minScore: nil) }
    }
    return scored.sorted { $0.score > $1.score }.prefix(limit).map(\.id)
  }

  /// The `k` best rows of `model` for a query vector (L2-normalised, so cosine = dot product).
  func topK(query: [Float], model: String, k: Int, minScore: Float?) -> [(
    id: String, score: Float
  )] {
    reloadIfStale()
    guard let m = models[model] else { return [] }
    return Self.topK(m, query: query, k: k, minScore: minScore)
  }

  /// Standard deviations above the query's mean score that count as related. No fixed cosine does:
  /// Apple's vectors all point much the same way, and each query and model has its own level.
  /// Measured on 460 English and 100 Russian query–sentence pairs: unrelated ones score 0.65 and
  /// 0.86 (medians), related ones 0.71 and 0.90, so the old 0.3 kept everything. This keeps 81 % and
  /// 100 % of the related ones and drops 70 % and 74 % of the others.
  /// ponytail: in a long history the 10 best always pass; a better model would be the upgrade.
  static let related: Float = 0.5

  /// `minScore` nil: only what stands out for this query (`related`), scored in deviations.
  static func topK(_ m: Matrix, query: [Float], k: Int, minScore: Float?) -> [(
    id: String, score: Float
  )] {
    guard m.dim > 0, query.count == m.dim, !m.ids.isEmpty else { return [] }
    var scores = [Float](repeating: 0, count: m.ids.count)
    // (n × dim) · (dim × 1) = n scores
    vDSP_mmul(
      m.values, 1, query, 1, &scores, 1, vDSP_Length(m.ids.count), 1, vDSP_Length(m.dim))
    var cut = minScore ?? Self.related
    if minScore == nil {
      var (mean, deviation): (Float, Float) = (0, 0)
      vDSP_normalize(scores, 1, nil, 1, &mean, &deviation, vDSP_Length(scores.count))
      if deviation > 1e-4 {
        scores = scores.map { ($0 - mean) / deviation }
      } else {
        cut = -.infinity  // one clip, or all alike: nothing to compare with
      }
    }
    return zip(m.ids, scores).filter { $0.1 >= cut }.sorted { $0.1 > $1.1 }.prefix(k)
      .map { ($0.0, $0.1) }
  }

  /// "model\0query": only whitespace or case changed → same vector, no re-embedding.
  static func cacheKey(model: String, text: String) -> String { model + "\0" + normalized(text) }
  static func normalized(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private func reloadIfStale() {
    scheduleDrop()
    // read before the load: a write meanwhile reloads at the next query
    let version = Store.version.load(ordering: .acquiring)
    guard version != loadedVersion else { return }
    // ponytail: any write in the process reloads (~5 ms at 5k, off main); a per-table counter if
    // enrichment backfills ever make that matter.
    do {
      models = try Self.load(store)
      loadedVersion = version
    } catch {
      loadedVersion = nil  // a failed read is retried at the next query, never kept as current
    }
  }

  /// Every stored vector, one matrix per model (models embed in different dimensions).
  private static func load(_ store: Store) throws -> [String: Matrix] {
    var out: [String: Matrix] = [:]
    // ponytail: no ORDER BY; ties keep row order, which only matters for equal scores.
    try store.run("SELECT model, clipId, vec FROM embeddings") { st in
      let model = store.text(st, 0)!
      let blob = store.blob(st, 2)
      let dim = blob.count / MemoryLayout<Float>.size
      // in place: copying a Matrix out of the dictionary per row would copy its array (O(n²))
      guard dim > 0 else { return }  // a corrupt row never shifts or fixes the matrix
      if out[model] == nil { out[model] = Matrix(dim: dim) }
      guard out[model]!.dim == dim else { return }
      out[model]!.ids.append(store.text(st, 1)!)
      blob.withUnsafeBytes { out[model]!.values.append(contentsOf: $0.bindMemory(to: Float.self)) }
    }
    return out
  }

  private func scheduleDrop() {
    idle?.cancel()
    idle = Task {
      try? await Task.sleep(for: Self.idleDrop)
      guard !Task.isCancelled else { return }
      dropMatrices()
    }
  }

  private func dropMatrices() {
    models = [:]
    loadedVersion = nil
  }
}

/// T17's pure parts of the panel's meaning search: the merge, the debounce, the live-row filter.
extension PanelModel {
  func isRelated(_ i: Int) -> Bool { relatedStart.map { i >= $0 } ?? false }
  /// Why the selected row is listed, for the preview (nil without a search).
  var matchReason: String? {
    SearchQuery(query).text.isEmpty || selected == nil || filter.auto != nil
      ? nil : isRelated(selection) ? "Related by meaning" : "Matched words"
  }
  /// Live rows only: a clip deleted or a secret expired since the index loaded never shows.
  /// Secrets are never embedded; `!sensitive` also covers one marked after it was.
  nonisolated static func liveMeaning(
    ids: [String], store: Store, _ q: SearchQuery, limit: Int = 10
  )
    -> [Clip]
  {
    let today = SearchQuery.startOfToday()
    return Array(
      ((try? store.clips(ids: ids)) ?? [])
        .filter { !$0.sensitive && q.matches($0, startOfToday: today) }.prefix(limit))
  }

  /// How many meaning hits to read before `liveMeaning` applies the filters: with one on, the best
  /// 30 may all fall to it. ponytail: 300 rows on main; filter in the index if a rare app's clips
  /// still go missing.
  nonisolated static func meaningLimit(_ q: SearchQuery) -> Int {
    var words = SearchQuery("")
    words.text = q.text
    return q == words ? 30 : 300
  }

  /// A copy stored while the panel is open (P-11): it joins the list, the highlight stays on its
  /// clip and the related rows stay. Only an untouched list (no search, the top row) moves on to it.
  func refreshInPlace() {
    let keep = selection == 0 && typedQuery == SearchQuery("") ? nil : selected?.id
    let related = relatedStart.map { clips[$0...].map(\.id) }
    let (q, keyword) = keywordHits(nil)
    clips = arrange(keyword, q, suggested: nil)
    if let related {
      (clips, relatedStart) = Self.mergeStable(
        keyword: clips, meaning: Self.liveMeaning(ids: related, store: store, q))
    }
    selection = keep.flatMap { id in clips.firstIndex { $0.id == id } } ?? 0
  }

  /// Debounce before a meaning search (ms): none once a word is finished, else ~120 ms.
  static func semanticDelay(_ raw: String) -> Int {
    raw.last.map { $0.isWhitespace || $0.isPunctuation } == true ? 0 : 120
  }

  /// Keyword rows as they are, then the meaning hits not already listed. No keyword: meaning fills.
  nonisolated static func mergeStable(keyword: [Clip], meaning: [Clip]) -> (
    clips: [Clip], relatedStart: Int
  ) {
    var seen = Set(keyword.map(\.id))
    return (keyword + meaning.filter { seen.insert($0.id).inserted }, keyword.count)
  }
}

/// A tiny least-recently-used cache. ponytail: O(n) reordering; fine at 32 entries.
struct LRU<Value> {
  let capacity: Int
  private var items: [String: Value] = [:]
  private var order: [String] = []  // oldest first

  init(capacity: Int) { self.capacity = capacity }

  var keys: [String] { order }

  mutating func get(_ key: String) -> Value? {
    guard let v = items[key] else { return nil }
    touch(key)
    return v
  }

  mutating func set(_ key: String, _ value: Value) {
    items[key] = value
    touch(key)
    if order.count > capacity { items[order.removeFirst()] = nil }
  }

  private mutating func touch(_ key: String) {
    order.removeAll { $0 == key }
    order.append(key)
  }
}
