// T26 self-checks: searchNorm and substring search against protocol/vectors/search.json, the
// trigram index's guards (secrets, tombstones, 64 KB), every write path and the migration.
import Foundation
import KopumiCore
import SQLite3

private struct SubstringVectors: Decodable {
  struct Norm: Decodable { let `in`, out: String }
  struct Match: Decodable {
    struct C: Decodable {
      let text: String
      let sensitive: Bool?
    }
    let name, q: String
    let clips: [C]
    let expect: [String]
  }
  let norm: [Norm]
  let match: [Match]
}

@MainActor
func checkSubstringSearch() throws {
  expect(sqlite3_libversion_number() >= 3_043_000 && Store.trigramOK, "SQLite has trigram")
  let v = try vector("search.json", SubstringVectors.self)
  expect(v.norm.count >= 8 && v.match.count >= 8, "search vectors loaded")
  for c in v.norm {
    let got = searchNorm(c.in)
    expect(got == c.out, "searchNorm(\(c.in)) = \(got.debugDescription), want \(c.out)")
  }
  for m in v.match {
    try withTempStore { s in
      for (i, c) in m.clips.enumerated() {
        try s.upsert(textClip(c.text, secret: c.sensitive ?? false), now: Int64(i + 1))
      }
      let got = try s.search(m.q, limit: 50).compactMap(\.text)
      expect(got == m.expect, "\(m.name): \(got)")
    }
  }
  try checkTierOrderAndCap()
  try checkSubstringGuards()
  try checkSubstringWritePaths()
  try checkSubstringMigration()
  checkMatchText()
  try checkSameFile()
  print("substring search checks passed")
}

/// Index rows a trigram phrase finds (clips_tri is contentless: count only).
private func triHits(_ s: Store, _ phrase: String) throws -> Int {
  var n = 0
  try s.run("SELECT count(*) FROM clips_tri WHERE clips_tri MATCH ?", ["\"\(phrase)\""]) {
    n = Int(sqlite3_column_int($0, 0))
  }
  return n
}

private func searchText(_ s: Store, _ id: String) throws -> String? {
  var t: String?
  try s.run("SELECT searchText FROM clips WHERE id=?", [id]) { t = s.text($0, 0) }
  return t
}

@MainActor
private func checkTierOrderAndCap() throws {
  try withTempStore { s in
    try s.upsert(textClip("SELECT * FROM users JOIN orders"), now: 1)
    try s.upsert(textClip("superuser order"), now: 2)  // newer, a substring hit only
    let got = try s.search("user ord", limit: 10).compactMap(\.text)
    expect(got == ["SELECT * FROM users JOIN orders", "superuser order"], "tier A first: \(got)")
    let a = try s.prefixSearch(SearchQuery("user ord"), limit: 10, now: nowMs()).compactMap(\.text)
    expect(a == ["SELECT * FROM users JOIN orders"], "tier A alone unchanged")
    expect(try s.search("type:code ord", limit: 10).isEmpty, "tier B keeps the filters")
    expect(try s.search("user ord", limit: 1).count == 1, "limit holds across tiers")
    // A short Latin query: no scan when tier A has hits (only CJK, identifiers or no hits scan).
    try s.upsert(textClip("hydrant"), now: 3)
    try s.upsert(textClip("drop"), now: 3)
    let shortQ = try s.search("dr", limit: 10).compactMap(\.text)
    expect(shortQ == ["drop"], "no letter scan under word hits: \(shortQ)")

    // Only the first 64 KB: a word past it is not found by substring.
    let id = try s.upsert(textClip(String(repeating: "a", count: 70_000) + " zzqq"), now: 3)
    expect(try searchText(s, id)?.utf8.count == Store.searchTextCap, "capped at 64 KB")
    expect(try s.search("zqq", limit: 10).isEmpty && triHits(s, "zqq") == 0, "past the cap")
    let cjk = Store.searchTextFor(
      text: String(repeating: "變", count: 30_000), title: nil, ocr: nil, sensitive: false)
    expect(cjk?.utf8.count == 65_535 && cjk?.last == "變", "cap never splits a character")
  }
}

/// A secret or a tombstone has no searchText and no clips_tri row, on every path.
@MainActor
private func checkSubstringGuards() throws {
  try withTempStore { s in
    let secret = try s.upsert(textClip("pw sec_ret_zq1", secret: true), now: 1)
    expect(try searchText(s, secret) == nil && triHits(s, "ret_zq") == 0, "secret not indexed")
    let a = try s.upsert(textClip("note abc_turn_secret"), now: 2)
    expect(try triHits(s, "c_turn_s") == 1, "indexed while plain")
    let b = try s.setSecret(id: a, true, now: 3)!
    expect(try searchText(s, a) == nil && searchText(s, b) == nil, "marked secret: no searchText")
    expect(try triHits(s, "c_turn_s") == 0 && s.search("c_turn_s", limit: 9).isEmpty, "gone")
    let c = try s.upsert(textClip("bye xyz_tomb_stone"), now: 4)
    try s.tombstone(where: "id=?", [c], now: 5)
    expect(try searchText(s, c) == nil && triHits(s, "tomb_st") == 0, "tombstone not indexed")
    // A contentless delete only marks the row: maintenance's optimize takes the trigrams out.
    func residue(_ frag: String) throws -> Bool {
      var n = 0
      try s.run(
        "SELECT count(*) FROM clips_tri_data WHERE instr(block, CAST(? AS BLOB)) > 0", [frag]
      ) { n = Int(sqlite3_column_int($0, 0)) }
      return n > 0
    }
    // One trigram (terms are prefix-compressed, so only a whole term reads as raw bytes).
    expect(try residue("xyz"), "the delete left the trigrams (else this check proves nothing)")
    try s.maintain(budgetMs: 60_000, full: true, now: 6)
    expect(try !residue("xyz") && !residue("abc"), "optimize drops deleted trigrams")
    // Even a raw flag flip (an older build, a path that forgets the helper) clears it.
    let d = try s.upsert(textClip("raw qq_flip_me"), now: 6)
    try s.run("UPDATE clips SET sensitive=1 WHERE id=?", [d])
    expect(try searchText(s, d) == nil && triHits(s, "flip_m") == 0, "trigger clears searchText")
  }
}

@MainActor
private func checkSubstringWritePaths() throws {
  try withTempStore { s in
    // ⌘U "Not a secret": searchable again.
    let sec = try s.upsert(textClip("cfg un_secret_qq", secret: true), now: 1)
    _ = try s.setSecret(id: sec, false, now: 2)
    expect(try s.search("secret_q", limit: 9).count == 1, "unmarked secret is searchable")
    // OCR and title from enrichment.
    let pic = try s.upsert(textClip("pic"), now: 3)
    try s.saveEnrichment(id: pic, title: "Rcpt_Title", ocr: "receipt_no 12345", embedding: nil)
    expect(try s.search("ceipt_n", limit: 9).map(\.id) == [pic], "OCR substring")
    expect(try s.search("cpt_tit", limit: 9).map(\.id) == [pic], "title substring")
    // A synced clip.
    let r = SyncRecord(
      id: uuidv7(), deviceId: "phone", at: 4, text: "from phone remote_clip_xyz",
      contentHash: "h-remote")
    _ = try s.applyRemote(r, now: 5)
    expect(try s.search("ote_cli", limit: 9).map(\.id) == [r.id], "synced clip searchable")
    var gone = r
    gone.makeTombstone()
    gone.updatedAt = 6
    _ = try s.applyRemote(gone, now: 7)
    expect(try searchText(s, r.id) == nil && triHits(s, "ote_cli") == 0, "synced tombstone")
  }
}

/// A v9 database migrates: searchText is filled, clips_tri created and filled; a normal launch
/// after that never rebuilds clips_tri.
@MainActor
private func checkSubstringMigration() throws {
  let path = checkTemp + "kopumi-tri-\(UUID()).sqlite"
  defer { try? FileManager.default.removeItem(atPath: path) }
  var s: Store? = try Store(path: path, deviceId: "mac")
  try s!.upsert(textClip("old clip with hash 9a8b7c6d5e4f"), now: 1)
  try s!.upsert(textClip("old secret q_w_e_r", secret: true), now: 2)
  // in the clear, as before F12
  try s!.run("UPDATE clips SET text='old secret q_w_e_r' WHERE sensitive=1")
  for t in ["TRIGGER clips_st_gone", "TRIGGER clips_tri_ai", "TRIGGER clips_tri_ad"] {
    try s!.run("DROP \(t)")
  }
  try s!.run("DROP TRIGGER clips_tri_au")
  try s!.run("DROP TABLE clips_tri")
  try s!.run("ALTER TABLE clips DROP COLUMN searchText")
  try s!.run("DROP INDEX clips_copied")  // T27's v11 too
  try s!.run("ALTER TABLE clips DROP COLUMN copiedAt")
  try s!.run("DROP TABLE action_usage")  // T44's v12
  try s!.run("DROP TABLE agent_log")  // T45's v13
  try s!.exec(undoPinMigrations)  // T47's v14, v15, F12's v16
  try s!.run("PRAGMA user_version = 9")
  s = nil
  s = try Store(path: path, deviceId: "mac")
  expect(try s!.search("7c6d5e", limit: 9).count == 1, "migrated and backfilled")
  expect(try s!.kv(Store.backfillKey) == nil, "backfill flag cleared")
  // A crash after v10 but before the fill, or between creating clips_tri and filling it: redone.
  try s!.run("UPDATE clips SET searchText=NULL")
  try s!.setKV(Store.backfillKey, "1")
  try s!.run("DROP TRIGGER clips_tri_ai")
  try s!.run("DROP TRIGGER clips_tri_ad")
  try s!.run("DROP TRIGGER clips_tri_au")
  try s!.run("DROP TABLE clips_tri")
  try s!.exec("BEGIN; \(Store.trigramSQL) COMMIT;")  // created, empty, no reindex asked: worst case
  try s!.setKV(Store.reindexPendingKey, "1")  // what setUpSubstring writes with the table
  s = nil
  s = try Store(path: path, deviceId: "mac")
  expect(try s!.search("7c6d5e", limit: 9).count == 1 && triHits(s!, "7c6d5e") == 1, "recovered")
  expect(try triHits(s!, "_w_e_") == 0, "backfill skips secrets")
  try s!.run("INSERT INTO clips_tri(rowid, t) VALUES (987654, 'launch marker')")
  s = nil
  s = try Store(path: path, deviceId: "mac")
  expect(try triHits(s!, "ch mark") == 1, "a normal launch doesn't rebuild clips_tri")
}

/// The preview's highlight.
@MainActor
private func checkMatchText() {
  func bold(_ text: String, _ query: String) -> [String] {
    let (all, match) = MatchText.styled(text, query, mono: false)
    var out: [String] = []
    let whole = NSRange(location: 0, length: all.length)
    all.enumerateAttribute(.backgroundColor, in: whole) { tint, range, _ in
      if tint != nil { out.append((all.string as NSString).substring(with: range)) }
    }
    expect(all.string == text && (match != nil) == !out.isEmpty, "all of the text")
    return out
  }
  expect(
    bold("line one\r\nline two has Ёлка ＡＢ here", "елка") == ["Ёлка"], "only the match is bold")
  expect(bold("x ＡＢ", "ab") == ["ＡＢ"], "full-width match")
  expect(bold("a\nb", "zz").isEmpty, "no match: all, unbolded")
}

/// `--check-migrate <copy>`: opens a copy of a real database (never the live one), migrates it and
/// reports what substring search sees.
func checkMigrateCopy(path: String) throws {
  let live = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appending(path: "Kopumi/kopumi.sqlite").path
  guard FileManager.default.fileExists(atPath: path), !sameFile(path, live) else {
    throw DBError(message: "refusing \(path): missing, or the live database; pass a copy")
  }
  func count(_ s: Store, _ sql: String) throws -> Int {
    var n = 0
    try s.run(sql) { n = Int(sqlite3_column_int64($0, 0)) }
    return n
  }
  let t0 = Date()
  let s = try Store(path: path, deviceId: "migrate-check")
  let ms = Int(Date().timeIntervalSince(t0) * 1000)
  let live1 = try count(s, "SELECT count(*) FROM clips WHERE deleted=0")
  let filled = try count(s, "SELECT count(*) FROM clips WHERE searchText IS NOT NULL")
  let leaked = try count(
    s, "SELECT count(*) FROM clips WHERE searchText IS NOT NULL AND (sensitive=1 OR deleted=1)")
  let tri = try count(s, "SELECT count(*) FROM clips_tri")
  print(
    "user_version \(try count(s, "PRAGMA user_version")), open+migrate \(ms) ms, live \(live1),"
      + " searchText \(filled), on secrets/tombstones \(leaked), clips_tri rows \(tri)")
  let size = try? FileManager.default.attributesOfItem(atPath: path + ".before-upgrade")[.size]
  print("copy before the upgrade (F4): \(size.map { "\($0) bytes" } ?? "none")")
  expect(leaked == 0 && tri == filled, "index matches searchText, no secret indexed")
}

/// Same file whatever the path says (symlink, hard link, other letter case): device + inode of the
/// file the path finally points at. attributesOfItem alone doesn't follow a symlink.
func sameFile(_ a: String, _ b: String) -> Bool {
  func id(_ p: String) -> [Int]? {
    let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
    return (try? FileManager.default.attributesOfItem(atPath: real)).map {
      [($0[.systemNumber] as? Int) ?? -1, ($0[.systemFileNumber] as? Int) ?? -1]
    }
  }
  guard let x = id(a) else { return false }
  return x == id(b)
}

/// sameFile on scratch files only (never the live database).
func checkSameFile() throws {
  let dir = checkTemp + "kopumi-same-\(UUID())/"
  let fm = FileManager.default
  try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
  defer { try? fm.removeItem(atPath: dir) }
  try Data("x".utf8).write(to: URL(fileURLWithPath: dir + "Real.sqlite"))
  try Data("y".utf8).write(to: URL(fileURLWithPath: dir + "other.sqlite"))
  try fm.createSymbolicLink(atPath: dir + "link.sqlite", withDestinationPath: dir + "Real.sqlite")
  try fm.createSymbolicLink(atPath: dir + "link2.sqlite", withDestinationPath: dir + "link.sqlite")
  try fm.linkItem(atPath: dir + "Real.sqlite", toPath: dir + "hard.sqlite")
  for p in ["Real.sqlite", "real.SQLITE", "link.sqlite", "link2.sqlite", "hard.sqlite"] {
    expect(sameFile(dir + p, dir + "Real.sqlite"), "same file: \(p)")
  }
  expect(!sameFile(dir + "other.sqlite", dir + "Real.sqlite"), "another file")
  expect(!sameFile(dir + "missing.sqlite", dir + "Real.sqlite"), "a missing file")
}
