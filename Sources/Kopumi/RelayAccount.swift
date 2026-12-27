// T46: what the account uses on its relay (the bar in Settings → Sync), and moving it to another relay.
import Foundation
import KopumiCore
import SwiftUI

/// `GET /usage` (protocol/vectors/usage.json). Sizes only; the relay knows nothing else.
struct RelayUsage: Decodable, Equatable {
  struct Records: Decodable, Equatable { let bytes, limit: Int64 }
  struct Blobs: Decodable, Equatable {
    let bytes, limit: Int64
    let ttlDays: Int
  }
  let records: Records
  let blobs: Blobs

  var fraction: Double {
    records.limit > 0 ? min(1, Double(records.bytes) / Double(records.limit)) : 0
  }
  var line: String {
    "Using \(megabytes(records.bytes)) of \(megabytes(records.limit))"
      + " · pictures kept \(blobs.ttlDays) days"
  }
}

extension Sync {
  static let usageEvery: TimeInterval = 600

  /// Asks the relay what the account uses: after a sync at most every 10 min, or `now`. An older
  /// relay (404) has no answer, and then no bar shows; any other failure keeps the last numbers.
  @discardableResult
  func refreshUsage(now: Bool = false) -> Task<Void, Never>? {
    guard let a = account, now || -(usageAt?.timeIntervalSinceNow ?? -.infinity) >= Self.usageEvery
    else { return nil }
    usageAt = .now
    let req = request(a, "/usage", method: "GET")
    return Task {
      var new: RelayUsage?
      do { new = try await call(req) } catch {
        guard (error as? SyncError)?.code == 404 else { return }
      }
      if account?.device == a.device { usage = new }
    }
  }

  /// Deletes `a` on its relay. False: it may still be there (also when only this device was removed).
  @discardableResult
  func wipe(_ a: SyncAccount, token: String? = nil) async -> Bool {
    var req = request(a, "", method: "DELETE", token: token)
    req.timeoutInterval = 15
    guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return false }
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    return code == 204 || code == 404
      || (code == 410 && RelayError(code, body: String(decoding: data, as: UTF8.self)) == .unpaired)
  }

  /// "Unpair all devices": wipe the old account on the relay, move this Mac to a fresh one.
  func rotate() async {
    guard let old = account, !moving else { return }
    await wipe(old)
    guard account?.device == old.device else { return }  // turned off or moved meanwhile
    try? store.markAllDirty()
    create(relay: old.relay)
  }

  /// "Move to Another Relay": a new account there gets everything here, then an invite opens for the
  /// other devices. Nothing changes until the new relay has said yes. The old account is deleted
  /// only when all it held is here and all that is here has arrived; otherwise it stays, and the
  /// returned text says why. Returns nil when there's nothing to tell.
  /// ponytail: a deletion that fails isn't retried later (its keys are gone by then): the user is told.
  func move(to relay: URL) async -> String? {
    guard let old = account, !moving else { return nil }
    moving = true
    defer { moving = false }
    let host = relay.host() ?? relay.absoluteString
    guard relay != old.relay else { return "This Mac already syncs through \(host)." }
    guard direction() == .both else {
      return "To move, first set “Sync on this Mac” to “\(SyncDirection.both.label)”."
    }
    let new = SyncAccount.create(relay: relay)
    do { try await devices.claim(new) } catch {
      Task { await wipe(new, token: new.device.token) }  // it may have been taken all the same
      return (error as? SyncError)?.code == 404 || error is DecodingError
        ? "\(host) isn't a Kopumi relay, or it needs an update. Nothing was moved."
        : "Couldn't move to \(host): \(error.localizedDescription) Nothing was moved."
    }
    let (synced, unsaved) = await takeEverything()
    // No run may be left: it would mark clips as sent that only went to the old relay.
    while running { try? await Task.sleep(for: .milliseconds(50)) }
    guard let last = account, last.device == old.device, (try? store.markAllDirty()) != nil else {
      await wipe(new, token: new.device.token)
      return "Sync changed on this Mac meanwhile. Nothing was moved."
    }
    blobRetryAt = [:]  // a picture the old relay didn't take now goes to the new one
    let left = last.relay.host() ?? last.relay.absoluteString
    try? store.setKV(Self.moveKey, left)  // Kopumi may quit before the end: [unfinishedMove]
    use(new, persist: self === Sync.shared)
    let arrived = await sendEverything(new)
    let rest = await rest(of: last)
    var kept: String?
    if rest == .gone {
    } else if !Self.pulled(synced) || rest == .unknown {
      kept = "Kopumi couldn't sync with it first"
    } else if unsaved > 0 {
      kept = "\(unsaved) of its pictures or files couldn't be downloaded first"
    } else if !arrived {
      kept = "not everything has reached \(host)"
    } else if rest == .more {
      kept = "another device sent it something new meanwhile"
    } else if await !wipe(last) {
      kept = "it didn't confirm the deletion"
    }
    if account?.device == new.device { await devices.invite() }
    try? store.setKV(Self.moveKey, nil)
    return kept.map {
      "This Mac moved to \(host), but your account on \(left) was not deleted: \($0). It holds only "
        + "encrypted clips. Your other devices sync there until you add them here."
    }
  }

  static let moveKey = "movedFrom"

  /// Kopumi quit during a move: the clips go up by themselves, but nothing deleted the old account.
  /// Told once.
  func unfinishedMove() -> String? {
    guard !moving, let left = (try? store.kv(Self.moveKey)) ?? nil else { return nil }
    try? store.setKV(Self.moveKey, nil)
    return "Kopumi quit while moving from \(left), so your account there was not deleted. It holds "
      + "only encrypted clips. Your other devices sync there until you add them here."
  }

  private enum Rest { case nothing, more, gone, unknown }
  private struct Rows: Decodable {
    struct Row: Decodable { let dev: String }
    let records: [Row]
    let more: Bool
  }

  /// What `a`'s relay holds that this Mac hasn't read, asked last: a move takes minutes, and other
  /// devices go on sending. This Mac's own rows don't count.
  private func rest(of a: SyncAccount) async -> Rest {
    do {
      let since = try cursor(a)
      let reply: Rows = try await call(
        request(a, "/records?since=\(since)&limit=500", method: "GET"))
      return reply.more || reply.records.contains { $0.dev != store.deviceId } ? .more : .nothing
    } catch {
      return (error as? SyncError)?.kind == .unpaired && (error as? SyncError)?.code == 410
        ? .gone : .unknown
    }
  }

  /// What the other devices sent last, pictures and files too. Returns how the sync ended, and how
  /// many pictures and files are still only on the relay.
  private func takeEverything() async -> (SyncState, unsaved: Int) {
    if blocked { kick(.user) }  // "account full" is a good reason to move, and a pull still works
    await runToEnd()
    let end = state
    guard Self.pulled(end) else { return (end, 0) }
    // However old: the relay's 7 days start when a picture goes up, not when it was copied.
    guard let missing = try? store.missingBlobs(since: 0, limit: 100_000, files: true) else {
      return (.syncing, 0)
    }
    fetcher.prefetch(missing.map(\.id))
    var unsaved = 0
    for m in missing {
      do { try await fetcher.fetchNow(m.id) } catch BlobError.notFound {
      } catch BlobError.deleted {
      } catch { unsaved += 1 }
    }
    // The downloads took a while; this also reads our own rows.
    if end != .accountFull { await runToEnd() }
    return (end, unsaved)
  }

  /// A full account can still be read: the pull comes before the push that fails.
  private static func pulled(_ s: SyncState) -> Bool {
    if case .healthy = s { true } else { s == .accountFull }
  }

  /// Everything here is on `a`'s relay. A busy or flaky one gets three tries.
  private func sendEverything(_ a: SyncAccount) async -> Bool {
    for i in 0..<3 {
      if i > 0 { try? await Task.sleep(for: .seconds(2)) }
      await runToEnd()
      guard account?.device == a.device, !blocked else { return false }
      // Only receive, chosen meanwhile, is healthy too, with everything still waiting.
      if case .healthy = state, (try? store.pendingCount()) == 0 { return blobRetryAt.isEmpty }
    }
    return false
  }

  /// A run in flight ends, and one more goes from start to end.
  private func runToEnd() async {
    while running { try? await Task.sleep(for: .milliseconds(50)) }
    await syncNow()
    while running { try? await Task.sleep(for: .milliseconds(50)) }
  }
}

/// A relay's address as typed, or nil if Kopumi can't use it.
func relayAddress(_ text: String) -> URL? {
  let t = text.trimmingCharacters(in: .whitespaces)
  guard let url = URL(string: t.hasSuffix("/") ? String(t.dropLast()) : t),
    SyncAccount.allowed(url)
  else { return nil }
  return url
}

struct RelayUsageBar: View {
  let usage: RelayUsage
  var body: some View {
    ProgressView(value: usage.fraction) { Text(usage.line) }
  }
}

/// The button, and one dialog that asks where to and says what happens.
struct MoveRelayRow: View {
  @ObservedObject var sync: Sync
  @ObservedObject var form: SyncForm

  var body: some View {
    HStack {
      Button("Move to Another Relay…") { form.askMove = true }.disabled(sync.moving)
      if sync.moving { ProgressView().controlSize(.small) }
      Spacer()
    }
    .alert("Move to another relay?", isPresented: $form.askMove) {
      TextField("https://relay.example.com", text: $form.moveTo)
      Button("Move") { move() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(
        "This Mac uploads its history to the new relay, then deletes your account on the old one. "
          + "Your other devices stop syncing until you add them again with the code that appears "
          + "next. Clips already on each device stay there.")
    }
  }

  private func move() {
    guard let url = relayAddress(form.moveTo) else {
      form.error = "Enter the new relay's https:// address."
      return
    }
    form.error = nil
    Task {
      form.error = await sync.move(to: url)
      if sync.account?.relay == url { form.moveTo = "" }
    }
  }
}
