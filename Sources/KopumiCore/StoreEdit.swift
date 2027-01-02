// A3: an edited text is a new clip that takes over the old one's pin, name and template flag: a clip's
// text never changes (SYNC.md).
import Foundation

extension Clip {
  /// Text that isn't a secret or a one-time code.
  public var isEditable: Bool {
    !sensitive && text != nil && ![.image, .files, .otp].contains(kind)
  }
}

/// An edited text as a clip: what a copy of it would be (also a secret), but a message with a code in
/// it isn't cut down to the code. Whole, it's a secret. Slow for a long text, like `capturedText`.
public func editedText(_ text: String, sourceApp: String?) -> NewClip {
  var new = capturedText(text, sourceApp: sourceApp)
  if new.kind == .otp, new.text != text.trimmingCharacters(in: .whitespacesAndNewlines) {
    new = NewClip(
      kind: .text, text: text,
      contentHash: contentHash(prefix: "text", data: Data(text.utf8)), sensitive: true)
    new.sourceApp = sourceApp
    new.title = secretTitle(kind: "code", app: sourceApp.flatMap(AppNames.name))
  }
  return new
}

extension Store {
  /// Stores `text` as the clip that takes the place of `c`, and returns its id; nil when there is
  /// nothing to do. The caller deletes `c` afterwards: a crash in between leaves both, never neither.
  /// The id may be that of another clip that already had this text. `new`: `editedText(text)`, if the
  /// caller has it already.
  public func edit(_ c: Clip, text: String, new: NewClip? = nil, now: Int64 = nowMs()) throws
    -> String?
  {
    guard c.isEditable, text != c.text, text.contains(where: { !$0.isWhitespace }) else {
      return nil
    }
    var edited = new ?? editedText(text, sourceApp: c.sourceApp)
    // a code is stored without the space around it: that may be what `c` holds already
    guard try record(id: c.id)?.contentHash != edited.contentHash else { return nil }
    edited.copiedAt = c.copiedAt  // used now, but not copied
    let new = try upsert(notSecretApplied(edited), now: now)
    // a secret, also one that was there already, gets no pin and no name
    guard try clips(ids: [new], now: now).first?.sensitive == false else { return new }
    if c.pinned { try setPinned(id: new, true, now: now) }
    if c.template { try setTemplate(id: new, true, now: now) }
    if let name = c.name { try setName(id: new, name, now: now) }
    try copyTemplateValues(from: c.id, to: new)
    return new
  }
}
