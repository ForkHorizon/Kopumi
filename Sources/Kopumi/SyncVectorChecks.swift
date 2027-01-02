// Shared protocol vectors replayed on real Stores: sync scenarios and fuzz, and the pure merge cases
// (split out of SyncChecks.swift; part of --check).
import Foundation
import KopumiCore
import SQLite3

private struct MergeVector: Decodable {
  struct Expect: Decodable {
    let record: [String: AnyJSON]
    let needsPush: Bool
  }
  let name: String
  let local, remote: SyncRecord
  let expect: Expect
  let commutes: Bool
}

/// protocol/vectors/merge.json: the pure merge, both ways where it commutes (same as Kotlin).
func checkMergeVectors() throws {
  let vs = try vector("merge.json", [MergeVector].self)
  func json(_ r: SyncRecord) throws -> [String: AnyJSON] {
    try JSONDecoder().decode([String: AnyJSON].self, from: JSONEncoder().encode(r))
  }
  func same(_ a: [String: AnyJSON], _ b: [String: AnyJSON]) -> Bool {  // missing = null
    Set(a.keys).union(b.keys).allSatisfy { (a[$0] ?? .null) == (b[$0] ?? .null) }
  }
  for v in vs {
    let (m, push) = SyncRules.merge(v.local, v.remote)
    let got = try json(m)
    precondition(same(got, v.expect.record), "merge vector \(v.name): \(got)")
    precondition(push == v.expect.needsPush, "merge vector \(v.name): needsPush \(push)")
    if v.commutes {
      let back = try json(SyncRules.merge(v.remote, v.local).record)
      precondition(same(back, v.expect.record), "merge vector \(v.name) doesn't commute")
    }
  }
  precondition(vs.count >= 200, "merge vectors: \(vs.count)")
}

private struct SyncVector: Decodable {
  struct Step: Decodable {
    let op: String
    var on, id, text, image, data, from, to: String?
    var now: Int64?
    var record: SyncRecord?
    var expectChanged, pinned, template: Bool?
    var name: String?
    var maxItems: Int?
    var expectIds, ids, expectApplied: [String]?
    var expectJson: [String: [String: AnyJSON]]?
    var pickAfter: Int64?
    var live: Bool?
    /// Present: check the pick; `.null` = nothing picked.
    var expectPick: JSONValue?
    private enum CodingKeys: String, CodingKey {
      case op, on, id, text, image, data, from, to, now, record, expectChanged, pinned, maxItems
      case expectIds, ids, expectApplied, expectJson, pickAfter, expectPick, live, name, template
    }
    init(from d: Decoder) throws {
      let c = try d.container(keyedBy: CodingKeys.self)
      op = try c.decode(String.self, forKey: .op)
      for (k, path) in [
        (CodingKeys.on, \Step.on), (.id, \.id), (.text, \.text), (.image, \.image), (.data, \.data),
        (.from, \.from), (.to, \.to),
      ] { self[keyPath: path] = try c.decodeIfPresent(String.self, forKey: k) }
      now = try c.decodeIfPresent(Int64.self, forKey: .now)
      record = try c.decodeIfPresent(SyncRecord.self, forKey: .record)
      expectChanged = try c.decodeIfPresent(Bool.self, forKey: .expectChanged)
      pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned)
      template = try c.decodeIfPresent(Bool.self, forKey: .template)
      name = try c.decodeIfPresent(String.self, forKey: .name)
      maxItems = try c.decodeIfPresent(Int.self, forKey: .maxItems)
      expectIds = try c.decodeIfPresent([String].self, forKey: .expectIds)
      ids = try c.decodeIfPresent([String].self, forKey: .ids)
      expectApplied = try c.decodeIfPresent([String].self, forKey: .expectApplied)
      expectJson = try c.decodeIfPresent([String: [String: AnyJSON]].self, forKey: .expectJson)
      pickAfter = try c.decodeIfPresent(Int64.self, forKey: .pickAfter)
      live = try c.decodeIfPresent(Bool.self, forKey: .live)
      // decodeIfPresent turns an explicit null into nil: tell it apart from a missing key.
      if c.contains(.expectPick) {
        expectPick =
          try c.decodeNil(forKey: .expectPick)
          ? .null : .str(try c.decode(String.self, forKey: .expectPick))
      }
    }
  }
  struct Expect: Decodable {
    var live, pending, blobs: [String]?
    var rows: [String: [String: JSONValue]]?
  }
  let name: String
  var pending: String?
  var platforms: [String]?
  let devices: [String]
  let steps: [Step]
  var exactRows: Bool?
  let expect: [String: Expect]
}

/// Shared sync scenarios and seeded fuzz sequences (protocol/vectors/sync-*.json, format in
/// SYNC.md) through the real Store methods, one in-memory store per device.
@MainActor
func checkSyncScenarioVectors() throws {
  var ran = 0
  for file in ["sync-scenarios.json", "sync-fuzz.json"] {
    for v in try vector(file, [SyncVector].self) {
      if let task = v.pending {
        print("skipped sync vector \"\(v.name)\": pending \(task)")
      } else if let only = v.platforms, !only.contains("mac") {
        print("skipped sync vector \"\(v.name)\": \(only.joined(separator: ", ")) only")
      } else {
        try runSyncVector(v)
        ran += 1
      }
    }
  }
  precondition(ran >= 212, "sync vectors ran: \(ran)")
}

@MainActor
private func runSyncVector(_ v: SyncVector) throws {
  var stores: [String: Store] = [:]
  for d in v.devices { stores[d] = try Store(path: ":memory:", deviceId: d) }
  for (i, s) in v.steps.enumerated() {
    let ok = try runSyncStep(s, stores: stores, default: v.devices[0])
    precondition(ok == nil, "sync vector \"\(v.name)\": step \(i) \(s.op): \(ok ?? "")")
  }
  for (dev, e) in v.expect {
    if let bad = try syncMismatch(stores[dev]!, e, exactRows: v.exactRows == true) {
      preconditionFailure("sync vector \"\(v.name)\": \(dev) \(bad)")
    }
  }
}

/// Runs one step; returns what didn't match, or nil.
@MainActor
private func runSyncStep(_ s: SyncVector.Step, stores: [String: Store], default dev: String) throws
  -> String?
{
  let st = stores[s.on ?? dev]!
  let now = s.now ?? 0
  let id = s.id ?? ""
  switch s.op {
  case "upsertLocal":
    if let img = s.image {
      let d = Data(img.utf8)
      let c = NewClip(
        kind: .image, text: nil, contentHash: Watcher.hash("image", d), blobs: [("public.png", d)])
      try st.upsert(c, now: now, id: id)
    } else if let t = s.text {
      let c = NewClip(
        kind: classify(t).kind, text: t, contentHash: Watcher.hash("text", Data(t.utf8)),
        sensitive: isSensitive(t))
      try st.upsert(c, now: now, id: id)
    }
  case "applyRemote":
    guard let r = s.record else { return "no record" }
    let changed = try st.applyRemote(r, now: now) != nil
    if let want = s.expectChanged, changed != want { return "changed \(changed)" }
  case "saveBlob": try st.saveBlob(id: id, uti: "public.data", data: Data((s.data ?? "").utf8))
  case "prune": try st.prune(maxItems: s.maxItems ?? 0, now: now)
  case "markAllDirty": try st.markAllDirty()
  case "pendingSync":
    let recs = try st.pendingSync(limit: 100_000)
    let got = recs.map(\.id).sorted()
    if got != (s.expectIds ?? []).sorted() { return "\(got)" }
    // The pushed JSON holds these fields (unknown ones included, T10).
    for (rid, want) in s.expectJson ?? [:] {
      guard let r = recs.first(where: { $0.id == rid }) else { return "no record \(rid)" }
      let json = try JSONDecoder().decode([String: AnyJSON].self, from: JSONEncoder().encode(r))
      for (k, w) in want where json[k] != w {
        return "\(rid) json \(k) = \(String(describing: json[k]))"
      }
    }
  case "ackSynced":
    let ids = Set(s.ids ?? [])
    try st.markSynced(try st.pendingSync(limit: 100_000).filter { ids.contains($0.id) })
  case "delete": try st.delete(id: id, now: now)
  case "setPinned": try st.setPinned(id: id, s.pinned ?? false, now: now)
  case "setName": try st.setName(id: id, s.name, now: now)
  case "setTemplate": try st.setTemplate(id: id, s.template ?? false, now: now)
  case "touch": try st.touch(id: id, now: now)
  case "clearHistory": try st.clearHistory(now: now)
  case "deliver":
    guard let from = stores[s.from ?? ""], let to = stores[s.to ?? ""] else { return "devices" }
    let batch = try from.pendingSync(limit: 100_000)
    let merged = try batch.compactMap { try to.applyRemote($0, now: now) }
    let applied = merged.map(\.id).sorted()
    try from.markSynced(batch)
    if let want = s.expectApplied, applied != want { return "applied \(applied)" }
    if let want = s.expectPick {
      let got = remotePick(
        merged, me: to.deviceId, after: s.pickAfter ?? 0, now: now, live: s.live ?? true)
      if (got.map { JSONValue.str($0.id) } ?? .null) != want { return "picked \(got?.id ?? "nil")" }
    }
  default: return "unknown op"
  }
  return nil
}

/// Compares one device's store with its `expect`; returns what differs, or nil.
@MainActor
private func syncMismatch(_ st: Store, _ e: SyncVector.Expect, exactRows: Bool) throws -> String? {
  var rows: [String: [String: JSONValue]] = [:]
  try st.run(
    """
    SELECT id, kind, deleted, pinned, sensitive, updatedAt, lastUsedAt, deviceId, pinnedAt,
      title, titleSrc, lastUsedBy, name, template FROM clips
    """
  ) { q in
    let str = { (i: Int32) in st.text(q, i).map(JSONValue.str) ?? .null }
    let flag = { (i: Int32) in JSONValue.bool(sqlite3_column_int64(q, i) != 0) }
    let num = { (i: Int32) in JSONValue.num(sqlite3_column_int64(q, i)) }
    rows[st.text(q, 0) ?? ""] = [
      "kind": str(1), "deleted": flag(2), "pinned": flag(3), "sensitive": flag(4),
      "updatedAt": num(5), "lastUsedAt": num(6), "deviceId": str(7), "pinnedAt": num(8),
      "title": str(9), "titleSrc": str(10), "lastUsedBy": str(11),
      "name": str(12), "template": flag(13),
    ]
  }
  // F12: a secret's text is sealed in its row: as the store reads it back
  for id in rows.keys {
    rows[id]?["text"] = try st.record(id: id)?.text.map(JSONValue.str) ?? .null
  }
  if let want = e.live, case let got = try st.recent(limit: 100_000, now: 0).map(\.id), got != want
  {
    return "live \(got)"
  }
  if let want = e.pending, case let got = try st.pendingSync(limit: 100_000).map(\.id).sorted(),
    got != want
  {
    return "pending \(got)"
  }
  if let want = e.blobs {
    var got: [String] = []
    try st.run("SELECT DISTINCT clipId FROM blobs ORDER BY clipId") {
      got.append(st.text($0, 0) ?? "")
    }
    if got != want { return "blobs \(got)" }
  }
  let wantRows = e.rows ?? [:]
  if exactRows, Set(rows.keys) != Set(wantRows.keys) { return "row ids \(rows.keys.sorted())" }
  for (id, fields) in wantRows {
    for (k, want) in fields where rows[id]?[k] != want {
      return "\(id) \(k) = \(rows[id]?[k].map(\.description) ?? "(no row)"), want \(want)"
    }
  }
  return nil
}

/// One step or expectation value in protocol/vectors/sync-*.json (format in SYNC.md).
private enum JSONValue: Decodable, Equatable, CustomStringConvertible {
  case bool(Bool)
  case num(Int64)
  case str(String)
  case null
  init(from d: Decoder) throws {
    let c = try d.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let b = try? c.decode(Bool.self) {
      self = .bool(b)
    } else if let n = try? c.decode(Int64.self) {
      self = .num(n)
    } else {
      self = .str(try c.decode(String.self))
    }
  }
  var description: String {
    switch self {
    case .bool(let b): "\(b)"
    case .num(let n): "\(n)"
    case .str(let s): s.debugDescription
    case .null: "null"
    }
  }
}
