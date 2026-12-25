// Clips from other devices on this Mac's pasteboard: which one goes there (T11 for a copy made elsewhere,
// T38 for a clip the user sent here on purpose) and the write itself.
import AppKit
import KopumiCore
import UniformTypeIdentifiers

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
