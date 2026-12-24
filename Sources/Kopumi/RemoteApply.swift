// Clips from other devices on this Mac's pasteboard: which one goes there (T11 for a copy made elsewhere,
// T38 for a clip the user sent here on purpose) and the write itself.
import AppKit
import UniformTypeIdentifiers

/// T11: may this pulled record replace the pasteboard? A copy last used on another device (`lastUsedBy`,
/// T10: never one only pinned or retitled elsewhere, but also a clip made here and copied again on the
/// phone, QA #12), after `after` (this Mac's own last copy, or the last one we put there), between 10 min
/// ahead and 2 min ago, pulled `live` (a WS hint, not a wake or periodic catch-up). Text or a copied
/// image; never files, nor images that only appeared (screenshots, downloads: `appearedSources`, H9).
func shouldApply(_ r: SyncRecord, me: String, after: Int64, now: Int64, live: Bool) -> Bool {
  let age = now - r.lastUsedAt
  return live && !r.deleted && (r.lastUsedBy ?? r.deviceId) != me
    && (r.text != nil || r.kind == "image") && r.kind != "files"
    && !(r.kind == "image" && appearedSources.contains(r.sourceApp ?? ""))
    && r.lastUsedAt > after && age >= -Freshness.futureMs && age <= Freshness.freshMs
}

/// The clip to put on the pasteboard after a pull: the newest one `shouldApply` takes. `records` are the
/// merged results of a pull (not the store's newest rows). Like Android's clipboardPick.
func remotePick(_ records: [SyncRecord], me: String, after: Int64, now: Int64, live: Bool)
  -> SyncRecord?
{
  records.filter { shouldApply($0, me: me, after: after, now: now, live: live) }
    .max { $0.lastUsedAt < $1.lastUsedAt }
}

/// Image sources that mean "appeared on the device", not "copied" (same set as Android's SyncCore.kt).
let appearedSources: Set<String> = ["Screenshot", "Saved image", "com.apple.screenshot.launcher"]

/// A copy made on this Mac less than this ago is never replaced by a sent clip.
let explicitLocalMs: Int64 = 10_000

/// T38: the clip sent to this Mac on purpose that goes on the pasteboard, or nil. The latest
/// `explicitAt` after the last one applied (one-shot: an edit, pin or re-pull never applies it again),
/// between 10 min ahead and 2 min ago, meant for this Mac or any; text or a picture, never files. Nil too
/// when something was copied here in the last 10 s. Unlike `remotePick` it needs no live pull. Secrets
/// are filtered out before (`explicitSend`).
func explicitPick(
  _ records: [SyncRecord], me: String, lastExplicitApplied: Int64, localCopyAt: Int64, now: Int64
) -> SyncRecord? {
  guard now - localCopyAt >= explicitLocalMs else { return nil }
  return records.filter { r in
    guard let at = r.explicitAt, at > lastExplicitApplied else { return false }
    return !r.deleted && (r.sendTo ?? me) == me && (r.text != nil || r.kind == "image")
      && r.kind != "files" && now - at >= -Freshness.futureMs && now - at <= Freshness.freshMs
  }
  .max { ($0.explicitAt ?? 0) < ($1.explicitAt ?? 0) }
}

/// What to do with a clip sent here on purpose.
enum ExplicitSend: Equatable {
  case apply(SyncRecord)
  /// Only say that it's in history: a fresh local copy, or "Only show in Kopumi".
  case show(SyncRecord)

  var record: SyncRecord {
    switch self {
    case .apply(let r), .show(let r): r
    }
  }
}

extension Store {
  /// Two clips with the same content, one stays (applyRemote): that one takes over the other's send if it
  /// is the later one, and goes out again. Returns our own clip if it took `r`'s; `r` changes if it stays.
  func takeSend(_ r: inout SyncRecord, push: inout Bool, twin id: String, now: Int64) throws
    -> SyncRecord?
  {
    guard var ours = try record(id: id) else { return nil }
    if id > r.id {
      guard SyncRules.sentLater(ours, r) else { return nil }
      (r.explicitAt, r.sendTo, push) = (ours.explicitAt, ours.sendTo, true)
      return nil
    }
    guard SyncRules.sentLater(r, ours) else { return nil }
    let t = hlc.next(now)
    (ours.explicitAt, ours.sendTo) = (r.explicitAt, r.sendTo)
    ours.updatedAt = max(t, ours.updatedAt + 1)
    try run(
      "UPDATE clips SET extra=?, updatedAt=?, dirty=1 WHERE id=?",
      [ours.extraColumn, ours.updatedAt, id])
    try used(t)
    return ours
  }

  /// What the passive rule may look at: not a fresh send this Mac refused (a secret here, or for another device).
  func passive(_ records: [SyncRecord], now: Int64 = nowMs()) -> [SyncRecord] {
    records.filter { r in
      guard let at = r.explicitAt, now - at <= Freshness.freshMs else { return true }
      return (r.sendTo ?? deviceId) == deviceId && (try? clip(id: r.id))??.sensitive == false
    }
  }

  func explicitSend(
    _ records: [SyncRecord], lastApplied: Int64, localCopyAt: Int64, replaces: Bool, now: Int64
  ) throws -> ExplicitSend? {
    // What this Mac stores as a secret (its classifier or ⌘U) never goes out by itself.
    let open = try records.filter {
      try $0.explicitAt != nil && clip(id: $0.id)?.sensitive == false
    }
    func pick(_ localCopyAt: Int64) -> SyncRecord? {
      explicitPick(
        open, me: deviceId, lastExplicitApplied: lastApplied, localCopyAt: localCopyAt, now: now)
    }
    if replaces, let r = pick(localCopyAt) { return .apply(r) }
    return pick(0).map { .show($0) }
  }
}

/// The clip sent on purpose among `records`, taken once: the stamp is remembered whether it is applied
/// or only announced, and `remoteCopied` keeps the passive rule off it.
// ponytail: one stamp for all senders: after a send from a phone with a fast clock, another phone's sends
// wait (up to 10 min) until its own clock passes it. Remember a stamp per device if that ever matters.
@MainActor
func takeExplicit(
  _ records: [SyncRecord], store: Store, localCopyAt: Int64, defaults: UserDefaults = .standard
) -> ExplicitSend? {
  let sent = try? store.explicitSend(
    records, lastApplied: Int64(defaults.integer(forKey: "explicitApplied")),
    localCopyAt: localCopyAt, replaces: Prefs.remoteReplaces, now: nowMs())
  guard let r = sent?.record, let at = r.explicitAt else { return nil }
  defaults.set(Int(at), forKey: "explicitApplied")
  noteRemoteCopied(r.lastUsedAt, defaults)
  return sent
}

/// The newest remote clip handled here; `remotePick` takes only later ones. Never moves back.
private func noteRemoteCopied(_ at: Int64, _ defaults: UserDefaults = .standard) {
  defaults.set(max(Int(at), defaults.integer(forKey: "remoteCopied")), forKey: "remoteCopied")
}

/// Puts a remote record on the pasteboard (T11). False when it's a picture that isn't here yet.
@MainActor
func applyToPasteboard(_ pick: SyncRecord, store: Store) -> Bool {
  let item = NSPasteboardItem()
  var imageHash: String?
  if let text = pick.text {
    item.setString(text, forType: .string)
  } else {
    let pics = ((try? store.blobs(id: pick.id)) ?? []).filter {
      UTType($0.uti)?.conforms(to: .image) == true
    }
    guard !pics.isEmpty else { return false }
    for b in pics { item.setData(b.data, forType: .init(b.uti)) }
    addImageTypes(item, pics)
    imageHash = pictureData(pics).map { Watcher.hash("image", $0) }
  }
  // A good pasteboard citizen: who wrote it, and which record (T11). Never com.apple.is-remote-clipboard.
  item.setString(Paster.bundleId, forType: Paster.sourceType)
  item.setString(pick.id, forType: Paster.remoteType)
  noteRemoteCopied(pick.lastUsedAt)
  let pb = NSPasteboard.general
  pb.clearContents()
  pb.writeObjects([item])
  // Already in history: the Watcher must not capture it again.
  Paster.remember(pb, id: pick.id, imageHash: imageHash)
  return true
}
