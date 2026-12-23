// T34: the text in a picture without a Screen Recording permission. After a screenshot to the
// clipboard a quiet HUD offers ⌘⇧T for 4 s, and a picture picked for a terminal or an editor
// pastes its text (⌥↩: the picture). Kopumi never captures the screen itself.
import AppKit
import Synchronization

@MainActor
enum PictureText {
  static let offerSeconds = 4.0
  /// The picture ⌘⇧T would read, while it's still what's on the clipboard.
  private static var offered: (data: Data, changeCount: Int)?

  /// Text and codes of a picture: what the enricher stored, else read now. `codes`: they are what's
  /// wanted, and a picture stored before T34 has only its text.
  static func read(_ stored: String?, codes: Bool = false, picture: () async -> Data?) async -> (
    text: String?, payloads: [String]
  ) {
    if let stored {
      let had = QR.split(stored)
      guard codes, had.payloads.isEmpty, let data = await picture() else { return had }
      return (had.text, await QR.payloads(data))
    }
    guard let data = await picture() else { return (nil, []) }
    return (await OCR.text(data), await QR.payloads(data))
  }

  /// A picture landed without a ⌘C (⌃⌘⇧4): its thumbnail, with the offer. Only the thumbnail for a
  /// picture that came with a link or markup (a browser's Copy Image: ⌘⇧T is the browser's there).
  static func offer(_ data: Data, changeCount: Int, on pb: NSPasteboard) {
    guard pb.changeCount == changeCount, isScreenshot(pb.types ?? []) else {
      return Toast.show(picture: data)
    }
    offered = (data, changeCount)
    KeyTap.copyTextKeyCode.store(KeyLayout.tKey, ordering: .relaxed)
    KeyTap.copyTextUntil.store(
      KeyTap.nowNs() + UInt64(offerSeconds * 1e9), ordering: .relaxed)
    Toast.show(picture: data, text: "Copy text? ⌘⇧T", seconds: offerSeconds)
    DispatchQueue.main.asyncAfter(deadline: .now() + offerSeconds + 0.5) {
      // don't hold on to it
      MainActor.assumeIsolated { if offered?.changeCount == changeCount { offered = nil } }
    }
  }

  static func isScreenshot(_ types: [NSPasteboard.PasteboardType]) -> Bool {
    Set(types).isDisjoint(with: [.html, .rtf, .rtfd, .string, .URL, .fileURL])
  }

  /// Something else was copied: ⌘⇧T is the app's again.
  static func withdraw() {
    offered = nil
    KeyTap.copyTextUntil.store(0, ordering: .relaxed)
  }

  /// ⌘⇧T inside the offer.
  static func accept() {
    guard let (data, count) = offered else { return }
    offered = nil
    guard Paster.pasteboard.changeCount == count else { return }  // a newer copy not seen yet
    Task {
      let r = await read(nil) { data }
      let out = ((r.text.map { [$0] } ?? []) + r.payloads).joined(separator: "\n")
      guard !out.isEmpty else { return Toast.show(text: "No text found in the picture") }
      // something copied while it was read wins
      guard Paster.pasteboard.changeCount == count else { return }
      copy(out)
      Toast.show(text: copied(out))
    }
  }

  /// On the clipboard as a new copy: not marked as ours, so the Watcher stores it (and flags it if
  /// it's a secret).
  static func copy(_ text: String) {
    let pb = Paster.pasteboard
    pb.clearContents()
    pb.setString(text, forType: .string)
  }

  static func copied(_ text: String) -> String {
    let n = text.split(whereSeparator: \.isWhitespace).count
    return "Copied \(n) word\(n == 1 ? "" : "s")"
  }
}

extension KeyTap {
  /// Until when (`nowNs`) ⌘⇧T is Kopumi's; 0 = never, apps get it.
  static let copyTextUntil = Atomic<UInt64>(0)
  static let copyTextKeyCode = Atomic<UInt16>(17)

  /// Tap thread: the T of a taken ⌘⇧T is still down.
  nonisolated(unsafe) static var copyTextDown = false

  /// Tap thread: ⌘⇧T while the offer is up, then the rest of that press (its repeats would reopen
  /// closed tabs).
  static func copyTextKey(_ type: CGEventType, _ e: CGEvent) -> Bool {
    guard type == .keyDown || type == .keyUp else { return false }
    if copyTextDown,
      e.getIntegerValueField(.keyboardEventKeycode)
        == Int64(copyTextKeyCode.load(ordering: .relaxed))
    {
      if type == .keyUp {
        copyTextDown = false
        return true
      }
      if e.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return true }
      copyTextDown = false  // a lost key-up: a fresh T passes
    }
    guard type == .keyDown else { return false }
    let until = copyTextUntil.load(ordering: .relaxed)
    guard until > 0, nowNs() <= until,
      isCopyText(
        code: e.getIntegerValueField(.keyboardEventKeycode), flags: e.flags,
        autorepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0,
        key: copyTextKeyCode.load(ordering: .relaxed))
    else { return false }
    copyTextUntil.store(0, ordering: .relaxed)
    copyTextDown = true
    Task { @MainActor in PictureText.accept() }
    return true
  }

  static func isCopyText(code: Int64, flags: CGEventFlags, autorepeat: Bool, key: UInt16) -> Bool {
    code == Int64(key) && !autorepeat
      && flags.intersection(Chord.mask) == [.maskCommand, .maskShift]
  }
}

extension PanelModel {
  /// ↩ on this picture pastes its text: a terminal or an editor is the target.
  func pastesText(_ clip: Clip) -> Bool {
    clip.kind == .image && clip.hasText && !clip.sensitive && targetBundle.map(isCodeApp) == true
  }

  /// The picture's text as a transient clip under its id; nil: paste the picture.
  func textOfPicture(_ clip: Clip) -> Clip? {
    guard pastesText(clip),
      let t = (try? store.ocr(id: clip.id)).flatMap({ $0 }).map(QR.split)?.text
    else { return nil }
    return Clip(
      id: clip.id, kind: .text, text: t, title: nil, sourceApp: clip.sourceApp,
      sensitive: isSensitive(t), lastUsedAt: clip.lastUsedAt)
  }
}
