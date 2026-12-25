// T41 checks: "Send to iPhone" (SendToPhone.swift). `checkPhones` is part of --check,
// `checkPhonesRelay` of --check-sync.
import CryptoKit
import Foundation
import KopumiCore

private struct PadVector: Decodable {
  struct Pad: Decodable { let plain, padded, sealed: Int }
  struct Record: Decodable { let id, text, sealed: String }
  let pad: [Pad]
  let paddedRecord: Record
}
private struct KeyVector: Decodable { let accountKeyHex: String }

/// `body` with an iPhone on the account (no network).
@MainActor
func withPhone(_ body: () throws -> Void) throws {
  let before = Sync.shared
  defer { Sync.shared = before }
  let account = SyncAccount.create(relay: URL(string: "https://relay.example.com")!)
  let sync = Sync(store: try Store(path: ":memory:", deviceId: "mac"), account: account)
  sync.direction = { .both }
  sync.devices.force([
    RelayDevice(devId: "mac", name: "Mac", platform: "macOS"),
    RelayDevice(devId: "phone", name: "iPhone", platform: "iOS"),
  ])
  Sync.shared = sync
  try body()
}

@MainActor
private func checkPhoneAction() throws {
  func titles(_ c: Clip) -> [String] {
    ClipAction.available(for: c).filter { $0.phone != nil }.map(\.title)
  }
  let text = Clip(id: "t", kind: .text, text: "x", sensitive: false)
  precondition(titles(text).isEmpty, "no iPhone, no action")
  try withPhone {
    precondition(titles(text) == ["Send to iPhone"], "\(titles(text))")
    precondition(
      titles(Clip(id: "i", kind: .image, text: nil, sensitive: false)).count == 1, "picture")
    precondition(titles(Clip(id: "s", kind: .text, text: "x", sensitive: true)).isEmpty, "secret")
    let sync = Sync.shared!
    sync.direction = { .receive }
    precondition(titles(text).isEmpty, "this Mac only receives")
  }
}

@MainActor
private func checkLatest() throws {
  let store = try Store(path: ":memory:", deviceId: "mac")
  let sync = Sync(store: store, account: nil)
  let now = nowMs()
  let id = try store.upsert(capturedText("first"), now: now - 1000)
  precondition(store.latestToSend()?.id == id && sync.copyToNotify(now: now)?.id == id, "a copy")
  precondition(sync.copyToNotify(now: now + 60_000) == nil, "long ago")
  sync.lastCopyNotice = now - 5000
  precondition(sync.copyToNotify(now: now) == nil, "one every 20 s")
  sync.lastCopyNotice = 0
  try store.upsert(capturedText("AKIAIOSFODNN7EXAMPLE"), now: now)
  precondition(store.latestToSend() == nil, "the latest is a secret: not the one before it")
  precondition(sync.copyToNotify(now: now) == nil, "nor is that one announced")
}

@MainActor
func checkPhones() throws {
  let v = try vector("pack.json", PadVector.self)
  let account = SyncAccount(
    relay: URL(string: "https://relay.example.com")!, id: "a",
    key: Data(hexString: try vector("crypto.json", KeyVector.self).accountKeyHex)!)
  for p in v.pad {
    let padded = SyncWire.padded(Data(repeating: 0x7B, count: p.plain))
    precondition(padded.count == p.padded, "padding of \(p.plain)")
    let sealed = try account.seal(padded, id: "x").utf8.count
    precondition(sealed == p.sealed, "sealed size of \(p.plain): \(sealed)")
  }
  let r = try JSONDecoder().decode(
    SyncRecord.self, from: account.open(v.paddedRecord.sealed, id: v.paddedRecord.id))
  precondition(r.text == v.paddedRecord.text, "a padded record reads like any other")

  // Inline up to 3 KB, else only which record it is.
  let fits = String(repeating: "A", count: 3072)
  let body = notifyBody(to: "p", seq: 7, id: "x", sealed: fits)
  precondition(
    body["to"] as? String == "p" && body["seq"] as? Int64 == 7 && body["id"] as? String == "x"
      && body["data"] as? String == fits, "inline")
  precondition(notifyBody(to: "p", seq: 7, id: "x", sealed: fits + "AAAA")["data"] == nil, "long")
  precondition(notifyBody(to: "p", seq: 0, id: "x", sealed: nil)["data"] == nil, "unknown")

  func said(_ code: Int, _ json: String) -> PhoneSend { .init(code: code, body: Data(json.utf8)) }
  precondition(said(200, #"{"state":"delivered"}"#) == .delivered, "delivered")
  precondition(said(200, #"{"state":"token-dead"}"#) == .reopen, "token-dead")
  let queued: [(String, PhoneSend)] = [
    ("push not configured", .relayNotSetUp), ("no push token", .silent), ("timeout", .waiting),
  ]
  for (why, want) in queued {
    precondition(said(200, #"{"state":"queued","reason":"\#(why)"}"#) == want, why)
  }
  precondition(said(404, #"{"error":"not found"}"#) == .relayTooOld, "a relay from before T41")
  precondition(said(404, #"{"error":"no such device"}"#) == .unpaired, "removed")
  precondition(said(429, "{}") == .tooMany && said(502, "<html>") == .waiting, "busy")
  precondition(PhoneSend.delivered.text("iPhone") == "Sent to iPhone ✓", "toast")
  precondition(PhoneSend.reopen.text("iPhone") == "iPhone needs to re-open Kopumi", "toast")
  precondition(PhoneSend.waiting.text("iPhone").hasPrefix("Queued: "), "toast")

  try checkPhoneAction()
  try checkLatest()
  let secret = Clip(id: "s", kind: .text, text: "x", sensitive: true)
  precondition(!secret.canGoToPhone, "never a secret")
  precondition(!Clip(id: "f", kind: .files, text: "/a", sensitive: false).canGoToPhone, "files")
}

/// Through a real relay without an Apple key: the clip arrives there, sealed to one of three sizes, and
/// the answer is honest. (The relay's own test has a fake Apple.)
@MainActor
func checkPhonesRelay(_ relay: URL) async throws {
  let account = SyncAccount.create(relay: relay)
  let mac = Sync(store: try Store(path: ":memory:", deviceId: "mac"), account: account)
  mac.direction = { .both }
  var second = account
  second.device = .create()
  let phone = Sync(store: try Store(path: ":memory:", deviceId: "phone"), account: second)
  phone.direction = { .both }
  await mac.syncNow()
  await phone.syncNow()
  await mac.devices.refresh()
  precondition(mac.phones.isEmpty, "a Mac isn't an iPhone")

  let to = RelayDevice(devId: "phone", name: "iPhone", platform: "iOS")
  let id = try mac.store.upsert(capturedText("to the phone"))
  let sent = await mac.send(id, to: to)
  precondition(sent == .relayNotSetUp, "\(sent)")
  expect(try mac.store.record(id: id)?.sendTo == "phone", "marked as sent there")
  let reply: PullReply = try await mac.call(
    mac.request(account, "/records?since=0", method: "GET"))
  precondition(reply.records.first?.data.utf8.count == 1024, "padded")
  await phone.syncNow()
  expect(try phone.store.clip(id: id)?.text == "to the phone", "and it is there")

  // What goes to the iPhone is what the relay stores, or the relay leaves it out of the push.
  let other = try mac.store.upsert(capturedText("the same bytes"))
  mac.pushed[other] = .init()
  await mac.syncNow()
  let all: PullReply = try await mac.call(mac.request(account, "/records?since=0", method: "GET"))
  let stored = all.records.first { $0.id == other }
  precondition(stored != nil && mac.pushed[other]?.sealed == stored?.data, "the bytes pushed")
  precondition(mac.pushed[other]?.seq == all.seq, "and their seq")
  mac.pushed[other] = nil

  let gone = await mac.send(id, to: RelayDevice(devId: "nobody", name: "", platform: "iOS"))
  precondition(gone == .unpaired, "\(gone)")
  let key = try mac.store.upsert(capturedText("AKIAIOSFODNN7EXAMPLE"))
  let secret = await mac.send(key, to: to)
  precondition(secret == .secret, "\(secret)")
  let huge = try mac.store.upsert(capturedText(String(repeating: "log line ", count: 60_000)))
  let large = await mac.send(huge, to: to)
  precondition(large == .tooLarge, "\(large)")
  await deleteAccount(mac)
}

/// `--check-sync-pair` with an iPhone: each line typed goes there as "Send to iPhone" would; "long"
/// is 10 KB, "end" ends it.
@MainActor
func sendTypedLines(_ mac: Sync) async throws {
  print("type a line to send it, or: end")
  fflush(stdout)
  for try await line in FileHandle.standardInput.bytes.lines {
    if line == "end" { break }
    let text = line == "long" ? String(repeating: "long clip ", count: 1000) : line
    await mac.devices.refresh()
    guard let phone = mac.phones.first else { continue }
    let id = try mac.store.upsert(capturedText(text))
    print(line, "->", await mac.send(id, to: phone).text(phone.title))
    fflush(stdout)
  }
  await deleteAccount(mac)
}
