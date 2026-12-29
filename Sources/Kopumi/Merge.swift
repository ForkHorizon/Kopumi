// Double ⌘C: append the new selection to the clip before it, guarded, undoable (T00 H1, T18).
import AppKit
import KopumiCore

extension Watcher {
  /// The copy the second press of a double Cmd+C at `pressAt` stored, or nil when unsure: it stored
  /// nothing (no selection, password manager, ignored app, pause: H1), the pasteboard moved on, the
  /// copy is a secret, or its app isn't the frontmost one any more (T18).
  static func doubleCopyNew(
    _ log: [Captured], pressAt: TimeInterval, changeCount: Int, frontmost: String?
  ) -> Captured? {
    guard let new = log.last, new.storedAt >= pressAt, new.changeCount == changeCount,
      !new.sensitive, new.sourceApp != nil, new.sourceApp == frontmost, !isIgnored(new.sourceApp)
    else { return nil }
    return new
  }

  /// Double Cmd+C: append the text just copied to the clip before it (the newest other one) and
  /// put the result on the pasteboard, with an Undo HUD. Does nothing at all when unsure, and never
  /// touches the pasteboard then. Queued behind every capture before it, so it sees both stored.
  func mergeLatest(
    pressAt: TimeInterval, pb: NSPasteboard = .general,
    frontmost: String? = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
    undo: UndoCenter = .shared, saved: @escaping () -> Void = {}
  ) async {
    await enqueue {
      let count = pb.changeCount
      // T30: while a queue collects, each copy is an item of its own
      guard !Prefs.isPaused, !PasteQueue.shared.collecting,
        Self.skipTypes.isDisjoint(with: pb.types ?? []),
        let new = Self.doubleCopyNew(
          self.captures, pressAt: pressAt, changeCount: count, frontmost: frontmost),
        let newClip = try? self.store.clip(id: new.id),
        let previous = try? self.store.previousClip(before: new.id),
        let merged = await self.capturer.merge(previous, into: newClip)
      else { return }
      saved()
      // nil when too big to keep or unreadable: undo then only removes the merge
      let before = ChordPaste.Held.ifAllowed(pb)
      // Something copied during the save (or the read) wins: the merge then stays in history only,
      // with nothing to undo, so it may sync.
      guard pb.changeCount == count else {
        Store.updateHidden { $0.held.remove(merged.id) }
        _ = Sync.shared?.kick()
        return self.onChange()
      }
      pb.clearContents()
      pb.setString(merged.text, forType: .string)
      pb.setString(Paster.bundleId, forType: Paster.sourceType)
      Paster.remember(pb, id: nil)
      Paster.lastUseMs = nowMs()
      let written = pb.changeCount
      self.lastCount = written
      self.onChange()
      let id = merged.id
      undo.push(
        label: Self.mergeLabel(previousUsedAt: previous.lastUsedAt, now: nowMs()),
        subtitle: before == nil ? "Undo can't put this clipboard back" : nil,
        commit: {
          Store.updateHidden { $0.held.remove(id) }
          _ = Sync.shared?.kick()
        },
        revert: {
          // Never pushed (held), so a local-only tombstone is enough.
          if merged.fresh {
            try? self.store.tombstone(where: "id=? AND deleted=0", [id], now: nowMs(), sync: false)
          }
          Store.updateHidden { $0.held.remove(id) }
          // A copy made since wins: only our own write is put back.
          if let before, pb.changeCount == written {
            before.putBack(pb)
            self.lastCount = pb.changeCount
          }
          self.onChange()
        })
    }.value
  }

  /// `previous` + joiner + `new`; nil for secrets, pinned clips, images, files, or a repeat of
  /// the same text.
  nonisolated static func appended(_ previous: Clip, to new: Clip) -> NewClip? {
    let nonText: Set<ClipKind> = [.image, .files]
    guard !previous.sensitive, !new.sensitive, !previous.pinned, !new.pinned,
      !nonText.contains(previous.kind),
      !nonText.contains(new.kind), let a = previous.text, let b = new.text, a != b
    else { return nil }
    let text = a + joiner(a, b) + b
    var merged = NewClip(
      kind: classify(text).kind, text: text, sourceApp: new.sourceApp,
      contentHash: hash("text", Data(text.utf8)))
    if new.meta["src"] != nil, new.meta["src"] == previous.meta["src"] {  // T33: one page
      merged.meta = new.meta.filter { SourceContext.keys.contains($0.key) }
    }
    merged.derivedFrom = previous.id
    return merged
  }
}
