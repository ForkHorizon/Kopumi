// T49 phase 2 checks: which files are offered on this Wi-Fi, who may ask, and the frames on the wire.
import CryptoKit
import Foundation
import KopumiCore
import Network

private struct FileVector: Decodable {
  struct Frame: Decodable {
    let index: Int
    let nonceHex, plain, sealed: String
  }
  struct File: Decodable {
    let id, path, nonce, mac: String
    let ts: Int64
    let bytes: Int
    let frames: [Frame]
  }
  let accountKeyHex: String
  let file: File
}

/// A frame as the phone opens it.
private func openFrame(_ sealed: Data, _ a: SyncAccount, id: String, bytes: Int, _ i: Int) throws
  -> Data
{
  try AES.GCM.open(
    AES.GCM.SealedBox(combined: sealed), using: a.encKey,
    authenticating: Data("file:\(id):\(bytes):\(i)".utf8))
}

@MainActor
func checkLanFiles() async throws {
  let v = try vector("lan.json", FileVector.self)
  let account = SyncAccount(
    relay: URL(string: "https://relay.example.com")!, id: UUID().uuidString.lowercased(),
    key: Data(hexString: v.accountKeyHex)!)
  let raw = LanWire.fileRequest(
    v.file.id, key: account.lanKey, device: "dev-b", now: v.file.ts, nonce: v.file.nonce)!
  let r = LanWire.parse(LanWire.head(raw)!)!
  precondition(r.file && r.id == v.file.id && r.mac == v.file.mac, "request: \(r)")
  let other = LanWire.request(
    v.file.id, key: account.lanKey, device: "dev-b", now: v.file.ts, nonce: v.file.nonce)!
  precondition(LanWire.parse(LanWire.head(other)!)?.mac != r.mac, "good for a file only")
  for f in v.file.frames {
    let nonce = try AES.GCM.Nonce(data: Data(hexString: f.nonceHex)!)
    let sealed = try account.sealFrame(
      Data(f.plain.utf8), id: v.file.id, bytes: v.file.bytes, index: f.index, nonce: nonce)
    precondition(sealed.base64EncodedString() == f.sealed, "frame \(f.index)")
  }

  let dir = FileManager.default.temporaryDirectory.appending(path: "kopumi-lan-\(UUID())")
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let store = try Store(path: ":memory:", deviceId: "dev-a")
  let sync = Sync(store: store, account: account)
  let server = try await lanCheckServer(sync)
  defer { server.stop() }
  let url = dir.appending(path: "big film.mov")
  let bytes = 3 * LanFile.frame + 8_000_001
  let data = randomBytes(bytes)
  try data.write(to: url)
  let id = try copied(url, in: store)
  try await checkWhatIsOffered(id, url, dir: dir, store: store)

  let peer = NWEndpoint.hostPort(host: "127.0.0.1", port: server.listener!.port!)
  func ask(_ id: String) async throws -> (status: Int, body: Data) {
    let req = LanWire.fileRequest(id, key: account.lanKey, device: "dev-b", now: nowMs())!
    return try await wholeReply(peer, req)
  }
  let (status, body) = try await ask(id)
  precondition(status == 200, "\(status)")
  var got = Data()
  let step = LanFile.frame + SyncWire.sealOverhead
  for (i, at) in stride(from: 0, to: body.count, by: step).enumerated() {
    let frame = Data(body[at..<min(at + step, body.count)])
    got += try openFrame(frame, account, id: id, bytes: bytes, i)
    precondition(
      (try? openFrame(frame, account, id: id, bytes: bytes, i + 1)) == nil, "in its place only")
  }
  expect(got == data, "same bytes")
  for _ in 0..<500 where server.sendingFile { try await Task.sleep(for: .milliseconds(10)) }
  precondition(!server.sendingFile, "the slot is given back")
  server.sendingFile = true
  let busy = try await ask(id).status
  precondition(busy == 429, "one at a time: \(busy)")
  server.sendingFile = false
  try Data(repeating: 1, count: bytes).write(to: url)  // same size, another time
  let changed = try await ask(id).status
  precondition(changed == 404, "not the file that was copied: \(changed)")
  try await checkDeletedMidway(dir, store, peer, account)
  sync.direction = { .receive }
  let quiet = try await ask(id).status
  precondition(quiet == 404, "only receive: nothing leaves")
  print("lan files passed")
}

@MainActor
private func copied(_ url: URL, in store: Store, lan: Bool = true) throws -> String {
  let was = UserDefaults.standard.object(forKey: Prefs.lanKey)
  UserDefaults.standard.set(lan, forKey: Prefs.lanKey)
  defer { UserDefaults.standard.set(was, forKey: Prefs.lanKey) }  // nil removes it
  let snap = PasteSnapshot(
    changeCount: 1, sourceApp: nil, payload: .files([url], single: .init(url)))
  return try store.upsert(Watcher.build(snap)!)
}

/// The record of a big file, and that only a file copied here is ever found.
@MainActor
private func checkWhatIsOffered(_ id: String, _ url: URL, dir: URL, store: Store) async throws {
  let r = try store.record(id: id)!
  let meta = try JSONDecoder().decode([String: String].self, from: Data(r.meta!.utf8))
  precondition(meta["lanOnly"] == "true" && meta["file"] == nil, "\(meta)")
  precondition(meta["bytes"] == "\(3 * LanFile.frame + 8_000_001)", "its exact size")
  expect(filePayload(try store.blobs(id: id)) == nil, "nothing for the relay")
  expect(await LanFile.find(id, in: store)?.path == url.path, "found")
  // A record from another device that names a file here, even as if this Mac had copied it.
  var forged = r
  (forged.id, forged.contentHash) = (uuidv7(), "files:forged")
  _ = try store.applyRemote(forged)
  expect(await LanFile.find(forged.id, in: store) == nil, "never for another device's record")
  let small = dir.appending(path: "small.pdf")
  try Data([1, 2]).write(to: small)
  expect(await LanFile.find(try copied(small, in: store), in: store) == nil, "the relay has it")
  // fast transfers off: nothing is offered that nobody could fetch
  let film = dir.appending(path: "other film.mov")
  try Data(count: 8_000_001).write(to: film)
  let off = try copied(film, in: store, lan: false)
  let said = try store.record(id: off)!.meta ?? ""
  precondition(!said.contains("lanOnly") && !said.contains("bytes"), said)
  expect(await LanFile.find(off, in: store) == nil, "and nothing is served")
  let size = { PasteSnapshot.FileInfo(isRegular: $0, size: $1, mtime: 0) }
  precondition(
    LanFile.fits(size(true, 8_000_001)) && LanFile.fits(size(true, LanFile.maxBytes)), "fits")
  precondition(
    !LanFile.fits(size(true, 8_000_000)) && !LanFile.fits(size(true, LanFile.maxBytes + 1))
      && !LanFile.fits(size(false, 9_000_000)), "doesn't")
}

/// Deleted while a slow reader is still getting it: the rest never leaves.
@MainActor
private func checkDeletedMidway(
  _ dir: URL, _ store: Store, _ peer: NWEndpoint, _ account: SyncAccount
) async throws {
  let url = dir.appending(path: "long.mov")
  try Data().write(to: url)
  let file = try FileHandle(forWritingTo: url)
  try file.truncate(atOffset: 100_000_000)  // more than the sockets hold
  try file.close()
  let id = try copied(url, in: store)
  let req = LanWire.fileRequest(id, key: account.lanKey, device: "dev-b", now: nowMs())!
  let c = NWConnection(to: peer, using: LanPeer.parameters())
  defer { c.cancel() }
  c.start(queue: .global())
  try await c.sendAll(req)
  var got = try await c.receiveSome().0.count
  try store.delete(id: id)
  while let (chunk, ended) = try? await c.receiveSome() {
    got += chunk.count
    if ended { break }
  }
  precondition(got > 0 && got < 100_000_000, "\(got)")
}

private func wholeReply(_ peer: NWEndpoint, _ request: Data) async throws -> (Int, Data) {
  let c = NWConnection(to: peer, using: LanPeer.parameters())
  defer { c.cancel() }
  c.start(queue: .global())
  try await c.sendAll(request)
  var data = Data()
  while true {
    let (chunk, ended) = try await c.receiveSome()
    data += chunk
    if ended { break }
  }
  let head = LanWire.head(data)!
  let status = Int(String(decoding: head, as: UTF8.self).split(separator: " ")[1])!
  return (status, Data(data.dropFirst(head.count + 4)))
}

/// A big file on this Mac whose record is on the relay, for the pair check: byte n is n * 31 + 7.
@MainActor
func shareBigFile(_ s: Sync) async throws -> URL {
  let url = FileManager.default.temporaryDirectory.appending(path: "kopumi big \(UUID()).bin")
  try Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: url)
  _ = try copied(url, in: s.store)
  await s.syncNow()
  return url
}
