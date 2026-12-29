// Checks for T17: the stable keyword + meaning merge, the in-memory vector index, the query LRU.
import Foundation
import KopumiCore

private func clip(_ id: String) -> Clip {
  Clip(id: id, kind: .text, text: id, sensitive: false)
}

/// Pure parts: merge contract, scoring on a hand-made matrix, LRU eviction, cache key, debounce.
@MainActor
func checkSemanticMerge() throws {
  let keyword = [clip("a"), clip("b"), clip("c")]
  let m = PanelModel.mergeStable(keyword: keyword, meaning: [clip("c"), clip("d"), clip("d")])
  expect(m.clips.map(\.id) == ["a", "b", "c", "d"], "keyword order kept, dupes dropped")
  expect(m.relatedStart == 3, "related start at the keyword count")
  let only = PanelModel.mergeStable(keyword: [], meaning: [clip("x"), clip("y")])
  expect(only.clips.map(\.id) == ["x", "y"] && only.relatedStart == 0, "no keyword: meaning fills")

  let mx = VectorIndex.Matrix(ids: ["p", "q", "r"], values: [1, 0, 0.6, 0.8, 0, 1], dim: 2)
  let top = VectorIndex.topK(mx, query: [1, 0], k: 5, minScore: 0.3)
  expect(top.map(\.id) == ["p", "q"], "topK order and threshold: \(top)")
  expect(abs(top[1].score - 0.6) < 1e-6, "dot product score")
  expect(VectorIndex.topK(mx, query: [0, 1], k: 1, minScore: 0).map(\.id) == ["r"], "k limit")
  expect(VectorIndex.topK(mx, query: [1, 0, 0], k: 5, minScore: 0).isEmpty, "other dim: nothing")

  // real vectors all point much the same way: only what stands out for the query counts
  let near: [(String, Float)] = [("cat", 0.78), ("tax", 0.66), ("bus", 0.65), ("sql", 0.67)]
  let real = VectorIndex.Matrix(
    ids: near.map(\.0), values: near.flatMap { [$0.1, (1 - $0.1 * $0.1).squareRoot()] }, dim: 2)
  let out = VectorIndex.topK(real, query: [1, 0], k: 5, minScore: nil).map(\.id)
  expect(out == ["cat"], "no unrelated clips at 0.65: \(out)")
  let alone = VectorIndex.Matrix(ids: ["only"], values: [0.7, 0.71], dim: 2)
  expect(
    VectorIndex.topK(alone, query: [1, 0], k: 5, minScore: nil).count == 1, "nothing beside it")
  expect(PanelModel.meaningLimit(SearchQuery("pet resting")) == 30, "no filter")
  expect(PanelModel.meaningLimit(SearchQuery("pet type:url")) > 30, "a filter: more read before it")

  var lru = LRU<Int>(capacity: 2)
  lru.set("a", 1)
  lru.set("b", 2)
  _ = lru.get("a")  // a is now the newest
  lru.set("c", 3)
  expect(lru.get("b") == nil && lru.get("a") == 1 && lru.get("c") == 3, "LRU evicts the oldest")
  expect(lru.keys.count == 2, "LRU capacity")
  expect(
    VectorIndex.cacheKey(model: "m", text: " Pet Rest ")
      == VectorIndex.cacheKey(
        model: "m", text: "pet rest"), "whitespace/case: same cache key")
  expect(
    VectorIndex.cacheKey(model: "m", text: "x") != VectorIndex.cacheKey(model: "n", text: "x"),
    "keyed by model")
  expect(
    PanelModel.semanticDelay("foo ") == 0 && PanelModel.semanticDelay("foo,") == 0
      && PanelModel.semanticDelay("foo") == 120, "adaptive debounce")

  // The model: late hits append below, the highlight stays on its clip, a space doesn't refresh.
  let path = NSTemporaryDirectory() + "kopumi-merge-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  let store = try Store(path: path, deviceId: "mac")
  for (i, t) in ["foo one", "foo two", "bar"].enumerated() {
    try store.upsert(NewClip(kind: .text, text: t, contentHash: "merge\(i)"), now: 1_000 + Int64(i))
  }
  let model = PanelModel(store: store, embedder: Embedder())
  model.reset()
  model.query = "foo"
  let rows = model.clips.map(\.id)
  expect(rows.count == 2 && model.relatedStart == nil, "keyword first: \(model.clips.map(\.text))")
  model.selection = 1
  let bar = try store.search(SearchQuery("bar"), limit: 1)
  model.mergeIn([model.clips[0]] + bar)
  expect(model.clips.map(\.id) == rows + bar.map(\.id), "keyword rows never move")
  expect(model.relatedStart == 2 && model.selected?.id == rows[1], "highlight stays on its clip")
  expect(model.matchReason == "Matched words" && model.isRelated(2), "match reason")
  model.mergeIn([])  // a second merge for the same list is ignored
  expect(model.clips.count == 3, "one merge per list")
  model.query = "foo "  // only whitespace: same list, the related rows stay
  expect(model.clips.count == 3 && model.relatedStart == 2, "a trailing space doesn't refresh")
  model.selection = 2
  expect(model.matchReason == "Related by meaning", "related reason")
  model.query = "fo"
  expect(model.relatedStart == nil && model.clips.map(\.id) == rows, "new query: keyword only")
  model.query = ""  // cancels the pending meaning search
}

/// The index: per-model matrices from the store, reloaded after a write, read off the main thread.
func checkVectorIndex() async throws {
  let path = NSTemporaryDirectory() + "kopumi-vectors-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  let store = try Store(path: path, deviceId: "mac")
  var ids: [String] = []
  for (i, v) in [[1, 0], [0.6, 0.8], [0, 1]].enumerated() {
    let id = try store.upsert(NewClip(kind: .text, text: "v\(i)", contentHash: "vec\(i)"))
    try store.saveEnrichment(id: id, title: nil, ocr: nil, embedding: ("m2", v.map(Float.init)))
    ids.append(id)
  }
  let other = try store.upsert(NewClip(kind: .text, text: "w", contentHash: "vec3"))
  try store.saveEnrichment(id: other, title: nil, ocr: nil, embedding: ("m3", [0, 0, 1]))
  let index = try VectorIndex(path: path, deviceId: "mac")  // its reads trap on the main thread
  var top = await index.topK(query: [1, 0], model: "m2", k: 5, minScore: 0.3).map(\.id)
  expect(top == [ids[0], ids[1]], "index scores the stored vectors")
  expect(
    await index.topK(query: [0, 0, 1], model: "m3", k: 5, minScore: 0.3).map(\.id) == [other],
    "one matrix per model and dimension")
  try store.delete(id: ids[0])  // a write: the index reloads at the next query
  top = await index.topK(query: [1, 0], model: "m2", k: 5, minScore: 0.3).map(\.id)
  expect(top == [ids[1]], "a deleted clip leaves the index: \(top)")
  let id = try store.upsert(NewClip(kind: .text, text: "new", contentHash: "vec4"))
  try store.saveEnrichment(id: id, title: nil, ocr: nil, embedding: ("m2", [0.8, 0.6]))
  top = await index.topK(query: [1, 0], model: "m2", k: 5, minScore: 0.3).map(\.id)
  expect(top == [id, ids[1]], "a new embedding joins the index: \(top)")

  // The final hop: hits are re-read as live rows. Deleted, expired-secret and secret clips never show.
  let gone = try store.upsert(NewClip(kind: .text, text: "gone", contentHash: "vec5"))
  try store.delete(id: gone)
  var secret = NewClip(kind: .text, text: "hunter2", contentHash: "vec6")
  secret.sensitive = true
  let live = try store.upsert(secret)
  secret.contentHash = "vec7"
  let expired = try store.upsert(secret, now: 1)  // its TTL ran out long ago
  let shown = await MainActor.run {
    PanelModel.liveMeaning(ids: [gone, live, expired, id, ids[1]], store: store, SearchQuery(""))
      .map(\.id)
  }
  expect(shown == [id, ids[1]], "only live, non-secret hits, in score order: \(shown)")
}

/// T17: query embedding vs scoring 5k vectors in the index (medians of 7; the load may skew both).
func timeEmbedVsScoring(_ e: Embedder, model: String, dim: Int) async {
  var load = [0.0, 0, 0]
  getloadavg(&load, 3)
  let n = 5_000
  let m = VectorIndex.Matrix(
    ids: (0..<n).map(String.init), values: (0..<n * dim).map { _ in Float.random(in: -0.1...0.1) },
    dim: dim)
  var embed: [Double] = []
  var score: [Double] = []
  for i in 0..<7 {
    var t = Latency.now()
    let q = await e.embed("pet resting \(i)", modelID: model) ?? []
    embed.append(Latency.ms(since: t))
    t = Latency.now()
    _ = VectorIndex.topK(m, query: q, k: 30, minScore: 0)
    score.append(Latency.ms(since: t))
  }
  func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }
  print(
    String(
      format: "query embed %.1f ms vs index scoring %.2f ms (5k × %d, medians of 7; load %.1f)",
      median(embed), median(score), dim, load[0]))
}
