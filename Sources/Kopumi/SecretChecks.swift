// T08 self-checks: masked labels, secrets searchable by their title only, ⌘U both ways, shredding.
import Foundation
import SQLite3

@MainActor
func checkSecretHandling() throws {
  checkSecretLabels()
  let path = NSTemporaryDirectory() + "kopumi-t08-\(UUID()).sqlite"
  defer {
    for ext in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + ext) }
  }
  let t = SecretDB(try Store(path: path, deviceId: "mac"))
  expect(try t.count("PRAGMA secure_delete") == 1, "secure_delete on")
  let (secretId, snap, hash) = try checkSecretCaptureAndMark(t)
  let remarked = try checkSecretUnmark(t, secretId, snap, hash)
  try checkSecretShred(t, remarked, path)
  // Hidden from screen sharing unless the user opted out.
  if UserDefaults.standard.object(forKey: Prefs.hideFromShareKey) == nil {
    expect(Prefs.sharingType == .none, "hidden from screen sharing by default")
  }
  print("secret checks passed")
}

@MainActor
private func checkSecretLabels() {
  // Labels: a known prefix and the last 4, else the kind; never the value, never a password's end.
  expect(maskedLabel("sk_live_abcdefghijkl9f2A", sourceApp: nil) == "sk_live_…9f2A", "prefix label")
  expect(maskedLabel("Hunter2!pass", sourceApp: nil) == "•••• password", "password label")
  expect(maskedLabel("4111 1111 1111 1111", sourceApp: nil) == "•••• card · …1111", "card label")
  expect(maskedLabel("marked by hand only", sourceApp: nil) == "•••• secret · …only", "⌘U label")
  let pinned = Clip(
    id: "p", kind: .text, text: "sk_live_abcdefghijkl9f2A", title: nil, sourceApp: nil,
    sensitive: true, lastUsedAt: 0, pinned: true)
  expect(!pinned.label.contains("abcdefghijkl"), "a pinned secret stays masked")
}

private let token = "ghp_q8ZtR2mVx7LpN4sKw9YbC3dF6hJ1gU5eA0oI"

/// The check store plus the few raw queries the secret checks need.
@MainActor
private struct SecretDB {
  let s: Store
  init(_ s: Store) { self.s = s }
  func count(_ sql: String, _ args: [Any?] = []) throws -> Int {
    var n = -1
    try s.run(sql, args) { n = Int(sqlite3_column_int($0, 0)) }
    return n
  }
  func ftsHits(_ q: String) throws -> Int {
    try count("SELECT count(*) FROM clips_fts WHERE clips_fts MATCH ?", ["\"\(q)\""])
  }
  func row(_ id: String) throws -> (sensitive: Bool, deleted: Bool, dirty: Bool)? {
    var r: (Bool, Bool, Bool)?
    try s.run("SELECT sensitive, deleted, dirty FROM clips WHERE id=?", [id]) {
      r = (
        sqlite3_column_int($0, 0) != 0, sqlite3_column_int($0, 1) != 0,
        sqlite3_column_int($0, 2) != 0
      )
    }
    return r
  }
}

@MainActor
private func checkSecretCaptureAndMark(_ t: SecretDB) throws -> (String, PasteSnapshot, String) {
  let s = t.s
  // A captured secret: flagged with a synthetic title, found by it, never by its value.
  let snap = PasteSnapshot(changeCount: 1, sourceApp: nil, payload: .text(token, rich: []))
  let built = Watcher.build(snap)!
  expect(built.sensitive && built.title == "secret GitHub token", "title \(built.title ?? "-")")
  let secretId = try s.upsert(built, now: 1)
  expect(try t.ftsHits(token) == 0, "secret text not indexed")
  expect(try s.search(SearchQuery("github"), limit: 9, now: 2).map(\.id) == [secretId], "by label")
  expect(try s.search(SearchQuery(token), limit: 9, now: 2).isEmpty, "never by value")
  try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")

  // ⌘U "Mark as secret" on a plain clip that synced and has an embedding.
  let plain = "release notes draft for the launch"
  var c = NewClip(kind: .text, text: plain, contentHash: Watcher.hash("text", Data(plain.utf8)))
  let plainId = try s.upsert(c, now: 3)
  try s.saveEnrichment(id: plainId, title: nil, ocr: nil, embedding: ("m", [1, 2]), now: 3)
  try s.setPinned(id: plainId, true, now: 3)
  try s.run("UPDATE clips SET dirty=0 WHERE id=?", [plainId])  // pushed
  expect(try t.ftsHits("launch") == 1, "plain indexed, also after an update (enrichment)")
  let markedId = try s.setSecret(id: plainId, true, now: 4)!
  expect(markedId != plainId, "re-keyed")
  expect(try t.row(plainId)! == (false, true, true), "old id is a pending tombstone")
  expect(try s.pendingSync(limit: 9).contains { $0.id == plainId && $0.deleted }, "tombstone syncs")
  expect(try t.row(markedId)! == (true, false, true), "new row is a secret")
  expect(try s.pendingSync(limit: 9).allSatisfy { $0.id != markedId }, "secret never pushed")
  expect(try t.ftsHits("launch") == 0, "marked: no FTS text")
  expect(try t.count("SELECT count(*) FROM embeddings") == 0, "marked: no embedding")
  expect(try s.search(SearchQuery("secret"), limit: 9, now: 5).count == 2, "both secrets by label")
  expect(try s.clips(ids: [markedId], now: 5).first?.pinned == true, "re-key keeps the pin")
  // A re-copy of text marked by hand (the classifier doesn't flag it) never stores rich text on it.
  c.blobs = [("public.rtf", Data("{\\rtf1 launch}".utf8))]
  expect(try s.upsert(c, now: 5) == markedId, "re-copy lands on the secret")
  expect(try t.row(markedId)!.sensitive, "still a secret (MAX)")
  expect(
    try t.count("SELECT count(*) FROM blobs WHERE clipId=?", [markedId]) == 0, "no rich text")
  return (secretId, snap, built.contentHash)
}

@MainActor
private func checkSecretUnmark(
  _ t: SecretDB, _ secretId: String, _ snap: PasteSnapshot, _ hash: String
) throws -> String {
  let s = t.s
  // ⌘U "Not a secret": indexed, allowlisted, may sync; a re-copy or a remote echo isn't re-flagged.
  expect(try s.setSecret(id: secretId, false, now: 6) == secretId, "unmark keeps the id")
  expect(try t.row(secretId)! == (false, false, true), "unmarked, pending")
  expect(try t.ftsHits(token) == 1, "unmarked: indexed")
  expect(try s.pendingSync(limit: 9).contains { $0.id == secretId }, "unmarked syncs")
  let again = s.notSecretApplied(Watcher.build(snap)!)
  expect(!again.sensitive && again.title == nil, "re-copy not re-flagged")
  try s.upsert(again, now: 7)
  expect(try t.row(secretId)!.sensitive == false, "re-copy stays plain")
  var echo = try s.pendingSync(limit: 9).first { $0.id == secretId }!
  echo.updatedAt = 8
  echo.deviceId = "phone"
  try s.applyRemote(echo, now: 8)
  expect(try t.row(secretId)!.sensitive == false, "remote echo not re-flagged")
  expect(try s.setSecret(id: secretId, false) == nil, "already plain: no-op")
  // Marking again clears the allowlist.
  let remarked = try s.setSecret(id: secretId, true, now: 9)!
  expect(try s.kv(Store.notSecretKey(hash)) == nil, "allowlist cleared")
  expect(s.notSecretApplied(Watcher.build(snap)!).sensitive, "flagged again on copy")
  return remarked
}

@MainActor
private func checkSecretShred(_ t: SecretDB, _ remarked: String, _ path: String) throws {
  let s = t.s
  // Expiry shreds: no FTS row, blob or embedding left, WAL truncated.
  try s.run("INSERT INTO blobs(clipId, uti, data) VALUES(?, 'public.rtf', x'00')", [remarked])
  try s.run("INSERT INTO embeddings(clipId, model, vec) VALUES(?, 'm', x'00')", [remarked])
  let ftsBefore = try t.count("SELECT count(*) FROM clips_fts_docsize")
  try s.prune(maxItems: 100, now: 9 + Store.sensitiveTTL + 1)
  expect(try t.count("SELECT count(*) FROM clips WHERE sensitive=1") == 0, "secrets dropped")
  expect(
    try t.count("SELECT count(*) FROM clips_fts_docsize") == ftsBefore - 2, "their FTS rows gone")
  expect(try s.search(SearchQuery("secret"), limit: 9).isEmpty, "label gone")
  expect(try t.count("SELECT count(*) FROM blobs") == 0, "no blob left")
  expect(try t.count("SELECT count(*) FROM embeddings") == 0, "no embedding left")
  let wal = try FileManager.default.attributesOfItem(atPath: path + "-wal")[.size] as? Int
  expect(wal == 0, "WAL truncated (\(wal ?? -1) bytes)")
  try s.run("INSERT INTO clips_fts(clips_fts) VALUES('integrity-check')")
}
