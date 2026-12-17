// T23 self-checks: one-time codes from capture to purge (`Kopumi --check`), and over a real relay
// (`--check-sync`): a code never leaves this Mac unless kept.
import AppKit
import SQLite3

@MainActor
func checkOTP() throws {
  checkOTPLabelsAndOrder()
  let pb = NSPasteboard(name: .init("kopumi-check-otp"))
  defer { pb.releaseGlobally() }
  pb.clearContents()
  pb.setString("Your Telegram code: 48291. Don't share it.", forType: .string)
  let c = Watcher.capture(pb, sourceApp: nil)!
  expect(c.kind == .otp && c.sensitive && c.text == "48291", "message → the code alone: \(c)")
  expect(c.contentHash == Watcher.hash("text", Data("48291".utf8)) && c.blobs.isEmpty, "code hash")
  pb.clearContents()
  pb.setString("123-456", forType: .string)
  expect(Watcher.capture(pb, sourceApp: nil)?.kind == .otp, "123-456: a code, not a phone")
  pb.clearContents()
  pb.setString("2024", forType: .string)
  expect(Watcher.capture(pb, sourceApp: nil)?.kind == .text, "a year stays text")

  let path = NSTemporaryDirectory() + "kopumi-otp-\(UUID()).sqlite"
  defer { for x in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + x) } }
  let s = try Store(path: path, deviceId: "mac")
  func count(_ sql: String, _ args: [Any?] = []) throws -> Int {
    var n = -1
    try s.run(sql, args) { n = Int(sqlite3_column_int($0, 0)) }
    return n
  }
  let t: Int64 = 1_000_000_000_000
  let id = try s.upsert(c, now: t)
  var code = try s.clips(ids: [id], now: t).first!
  expect(code.expiresAt == t + Store.otpTTL && code.label == "Code 48291", "TTL, unmasked label")
  expect(code.isLiveCode(now: t) && !code.pasted, "live")
  expect(
    try count("SELECT count(*) FROM clips_fts WHERE clips_fts MATCH '48291'") == 0, "not indexed")
  expect(try !s.pendingSync(limit: 50).contains { $0.id == id }, "never pushed")
  expect(try s.nextToEnrich()?.clip.sensitive == true, "enrichment sees a secret (never embedded)")
  // A normal clip copied after the code: the code still comes first on an empty query.
  try s.upsert(textClip("later copy"), now: t + 1000)
  let list = PanelModel.codeFirst(try s.recent(limit: 50, now: t + 1000), now: t + 1000)
  expect(list.first?.id == id, "live code at row 0")

  try s.expireSoon(id: id, now: t + 2000)
  code = try s.clips(ids: [id], now: t + 2000).first!
  expect(code.expiresAt == t + 2000 + 60_000 && code.pasted, "pasted: 60 s, faded")
  expect(!code.isLiveCode(now: t + 2000), "a pasted code isn't preselected")
  expect(
    PanelModel.codeFirst(try s.recent(limit: 50, now: t + 2000), now: t + 2000).first?.id != id,
    "latest copy first again")
  try s.expireSoon(id: id, now: t + 30_000)
  expect(try s.clips(ids: [id], now: t).first?.expiresAt == t + 62_000, "never extended")
  expect(try s.clips(ids: [id], now: t + 63_000).isEmpty, "hidden once expired")
  try s.prune(maxItems: 100, now: t + 2000 + 61_000)
  expect(try count("SELECT count(*) FROM clips WHERE id=?", [id]) == 0, "purged")

  // A re-copy is a fresh code; ⌘K keeps it as a normal clip, and a later copy stays one.
  let again = try s.upsert(c, now: t + 70_000)
  code = try s.clips(ids: [again], now: t + 70_000).first!
  expect(code.isLiveCode(now: t + 70_000) && code.expiresAt == t + 70_000 + Store.otpTTL, "fresh")
  try s.keep(id: again, now: t + 71_000)
  code = try s.clips(ids: [again], now: t + 71_000).first!
  expect(code.kind == .text && !code.sensitive && code.expiresAt == nil, "kept: a normal clip")
  expect(try s.pendingSync(limit: 50).contains { $0.id == again }, "kept: syncs")
  expect(
    try count("SELECT count(*) FROM clips_fts WHERE clips_fts MATCH '48291'") == 1, "kept: indexed")
  let recopy = s.notSecretApplied(c)
  expect(recopy.kind == .text && !recopy.sensitive, "a kept code copied again stays plain")
  let unmarked = try s.upsert(
    NewClip(kind: .otp, text: "550118", contentHash: "text:550118", sensitive: true), now: t)
  try s.setSecret(id: unmarked, false, now: t + 1)  // ⌘U "Not a secret": the same as ⌘K
  expect(try s.clip(id: unmarked)?.kind == .text, "⌘U on a code: a normal clip")

  // Text stored before codes counted becomes a code when copied as one.
  let old = try s.upsert(textClip("739201"), now: t)
  try s.upsert(NewClip(kind: .otp, text: "739201", contentHash: "text:739201", sensitive: true))
  expect(try s.clip(id: old)?.kind == .otp, "old text row → code")
  try checkCodeTwins(s, t)
  try checkCodePasteboard()
}

/// A pinned or ⌘U-secret twin never turns into a code (deleted in 5 min, unmasked); the SMS a
/// pasted code came from is no echo of it.
private func checkCodeTwins(_ s: Store, _ t: Int64) throws {
  let pin = try s.upsert(textClip("739202"), now: t)
  try s.setPinned(id: pin, true, now: t)
  let twin = s.notSecretApplied(
    NewClip(kind: .otp, text: "739202", contentHash: "text:739202", sensitive: true))
  expect(twin.kind == .text && !twin.sensitive, "pinned twin: plain")
  try s.upsert(twin, now: t + 1)
  let pinned = try s.clip(id: pin)
  expect(pinned?.kind == .text && pinned?.sensitive == false && pinned?.expiresAt == nil, "kept")
  let sec = try s.upsert(textClip("739203", secret: true), now: t)
  try s.upsert(NewClip(kind: .otp, text: "739203", contentHash: "text:739203", sensitive: true))
  expect(try s.clip(id: sec)?.kind == .text, "secret twin stays masked text")
  // The code Kopumi just pasted is its echo; the SMS it came from, copied again, is a fresh copy.
  let ours: Set = [Watcher.hash("text", Data("48291".utf8))]
  let sms = "Your Telegram code: 48291. Don't share it."
  for (text, echo) in [("48291", true), (sms, false)] {
    let snap = PasteSnapshot(
      changeCount: 1, sourceApp: nil, payload: .text(text, rich: []), echoes: ours)
    expect((Watcher.build(snap) == nil) == echo, "echo: \(text)")
  }
}

@MainActor
private func checkOTPLabelsAndOrder() {
  expect(otpLabel("482913") == "Code 482 913" && otpLabel("48291209") == "Code 4829 1209", "groups")
  expect(otpLabel("482-913") == "Code 482-913", "as typed")
  expect(otpLabel("G-482913") == "Code G-482913", "a prefix stays")
  expect(codeCountdown(252_000) == "4:12" && codeCountdown(-5) == "0:00", "countdown")
  let mk = { (id: String, kind: ClipKind, exp: Int64?, pasted: Bool) in
    Clip(
      id: id, kind: kind, text: "1", title: nil, sourceApp: nil, sensitive: kind == .otp,
      lastUsedAt: 0, expiresAt: exp, pasted: pasted)
  }
  let rows = (0..<12).map { mk("t\($0)", .text, nil, false) }
  let live = mk("code", .otp, 10, false)
  expect(PanelModel.codeFirst(rows[0..<3] + [live] + rows[3...], now: 5)[0].id == "code", "moved")
  expect(PanelModel.codeFirst(rows + [live], now: 5)[0].id == "t0", "only within the first 10")
  var pins = rows
  for i in pins.indices { pins[i].pinned = true }
  expect(PanelModel.codeFirst(pins + rows[0..<3] + [live], now: 5)[0].id == "code", "after pins")
  expect(PanelModel.codeFirst(rows[0..<3] + [live], now: 11)[0].id == "t0", "expired: stays")
  let pasted = [mk("t", .text, nil, false), mk("p", .otp, 10, true)]
  expect(PanelModel.codeFirst(pasted, now: 5)[0].id == "t", "a pasted code stays put")
  // T22's chip: a code in a recent long message (never the whole clip, never an old one).
  let long = "Your verification code is 482913. " + String(repeating: "Terms apply. ", count: 30)
  let msg = Clip(
    id: "m", kind: .text, text: long, title: nil, sourceApp: nil, sensitive: false, lastUsedAt: 0)
  expect(subItems(of: msg, now: 1000).last == SubItem(kind: .code, value: "482913"), "code chip")
  expect(!subItems(of: msg, now: 11 * 60_000).contains { $0.kind == .code }, "old: no chip")
}

/// A pasted code carries Concealed + Transient (other managers skip it); a quick ⌘V after copying a
/// whole message pastes the code alone (T21's tap hook) and expires it.
@MainActor
private func checkCodePasteboard() throws {
  let pb = NSPasteboard(name: .init("kopumi-check-otp-paste"))
  defer { pb.releaseGlobally() }
  let code = Clip(
    id: "c", kind: .otp, text: "482913", title: nil, sourceApp: nil, sensitive: true, lastUsedAt: 0)
  Paster.write(code, blobs: [], style: .asCopied, to: pb)
  let types = Set(pb.types ?? [])
  expect(
    pb.string(forType: .string) == "482913"
      && types.isSuperset(of: [
        .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
      ]), "concealed + transient")
  pb.clearContents()
  pb.setString("Your code is 482913", forType: .string)
  var expired: String?
  let saved = (Paster.onCodePaste, Paster.lastWrite)
  defer { (Paster.onCodePaste, Paster.lastWrite) = saved }
  Paster.onCodePaste = { expired = $0 }
  Paster.cleanPending.withLock {
    $0 = .init(changeCount: pb.changeCount, text: "482913", removed: 0, code: "c")
  }
  Paster.writeCleanPending(to: pb)
  expect(pb.string(forType: .string) == "482913" && expired == "c", "quick ⌘V: the code alone")
  expect(pb.types?.contains(.init("org.nspasteboard.ConcealedType")) == true, "as a secret")
  expect(Paster.lastWrite == pb.changeCount, "ours: never captured again")
  // A bare code copied: the pasteboard already holds it, and the paste still expires it.
  pb.clearContents()
  pb.setString("482913", forType: .string)
  expired = nil
  Paster.cleanPending.withLock {
    $0 = .init(changeCount: pb.changeCount, text: "482913", removed: 0, code: "c")
  }
  Paster.writeCleanPending(to: pb)
  expect(pb.string(forType: .string) == "482913" && expired == "c", "bare code: expired too")
}

/// `--check-sync`: a code on A never reaches B; kept with ⌘K it does.
func checkCodeNeverSyncs(_ a: Sync, _ b: Sync) async throws {
  let code = NewClip(
    kind: .otp, text: "915372", contentHash: Watcher.hash("text", Data("915372".utf8)),
    sensitive: true)
  let id = try a.store.upsert(code)
  await a.syncNow()
  await b.syncNow()
  let leaked = try b.store.record(id: id)
  precondition(leaked == nil, "B never got the code")
  try a.store.keep(id: id)
  await a.syncNow()
  await b.syncNow()
  let kept = try b.store.clip(id: id)?.text
  precondition(kept == "915372", "B got the kept clip")
}
