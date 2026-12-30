// Clips from other devices on this Mac's pasteboard: which one goes there (T11 for a copy made elsewhere,
// T38 for a clip the user sent here on purpose) and the write itself.
import AppKit
import KopumiCore
import UniformTypeIdentifiers

/// The last time something was copied or pasted on this Mac (or Kopumi put a remote clip there).
@MainActor private func lastLocalUse(_ watcher: Watcher) -> Int64 {
  max(
    Int64(UserDefaults.standard.integer(forKey: "remoteCopied")), watcher.lastChangeMs,
    Paster.lastUseMs)
}

extension Watcher {
  /// The clip among `records`, which just came, that goes on the pasteboard, if any. `since`: what its
  /// 2 minutes count from, if not its last use.
  func remoteClip(_ records: [SyncRecord], live: Bool) -> (clip: SyncRecord, since: Int64?)? {
    // A copy made just now counts, though the timer hasn't seen it yet: it would be lost, and replaced.
    tick()
    // T38: a clip sent here on purpose goes first, by its own rule.
    // So does a clip picked here that is about to be pasted.
    let lastCopy = max(lastChangeMs, Paster.lastUseMs)
    switch takeExplicit(records, store: store, localCopyAt: lastCopy) {
    case .apply(let sent)?: return (sent, sent.explicitAt)
    case .show?: Toast.show(text: "From phone: ⌘V-ready in history")
    case nil: break
    }
    // A clip just copied on the phone goes on the pasteboard, so Cmd+V pastes it (not the Mac's older copy).
    // Never over something copied here later (what Kopumi didn't store too: passwords, ignored apps), never
    // from a wake or periodic catch-up (T11: only `live`), and not at all with "Only show in Kopumi".
    // (Not the store's newest row: the record just applied may be this Mac's own clip that the phone
    // copied again, which must win, QA #12.)
    guard Prefs.remoteReplaces,
      let pick = remotePick(
        store.passive(records), me: store.deviceId, after: lastLocalUse(self), now: nowMs(),
        live: live)
    else { return nil }
    return (pick, nil)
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
