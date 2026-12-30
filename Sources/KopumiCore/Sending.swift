// The sending side of T38, for the iPhone (T40): text as a clip, and a clip sent on purpose. The
// receiving side is RemotePick.swift. Protocol: protocol/SYNC.md, "Explicit send".
import Foundation

/// Copied or handed-over text as a clip: a one-time code, a secret, or typed text.
public func capturedText(_ text: String, sourceApp: String? = nil, rich: [Blob] = []) -> NewClip {
  // T23: before the secret and type checks (`123-456` isn't a phone number). The code alone is
  // stored, never the message around it; no rich text, no title (nothing of it is indexed).
  if Store.otpDetect, let code = otpCode(text, sourceApp: sourceApp) {
    return NewClip(
      kind: .otp, text: code, sourceApp: sourceApp,
      contentHash: contentHash(prefix: "text", data: Data(code.utf8)), sensitive: true)
  }
  let kind = secretKind(text, sourceApp: sourceApp)
  let secret = kind != nil
  let c = classify(text, sourceApp: sourceApp)
  return NewClip(
    kind: c.kind, text: text, sourceApp: sourceApp, meta: c.meta,
    contentHash: contentHash(prefix: "text", data: Data(text.utf8)), sensitive: secret,
    blobs: secret ? [] : rich,
    title: secret ? secretTitle(kind: kind, app: sourceApp.flatMap(AppNames.name)) : nil)
}

extension Store {
  /// Marks a clip as sent on purpose, to `to` (a device id) or any. Returns its stamp, always later
  /// than its last send; nil for a secret or a deleted clip, which stay as they are.
  public func markSent(id: String, to: String? = nil, now: Int64 = nowMs()) throws -> Int64? {
    guard var r = try record(id: id), !r.deleted, try clip(id: id)?.sensitive == false else {
      return nil
    }
    let at = max(now, (r.explicitAt ?? 0) + 1)
    (r.explicitAt, r.sendTo) = (at, to)
    try stamped(
      """
      UPDATE clips SET extra=?2, updatedAt=max(?1, updatedAt + 1), dirty=1
        WHERE id=?3 AND deleted=0 AND sensitive=0
      """, [r.extraColumn, id], now: now)
    return at
  }

  /// The relay has this version of the clip.
  public func isPushed(id: String) throws -> Bool {
    try int("SELECT count(*) FROM clips WHERE dirty=0 AND id='\(id)'") > 0
  }

  /// `applyRemote` for a device that sends: a deletion made elsewhere doesn't take a send that hasn't
  /// gone out yet. The content stays under a new id, as if copied after the deletion.
  // ponytail: two transactions; a crash between them loses that one send.
  @discardableResult
  public func applyKeepingSend(_ remote: SyncRecord, now: Int64 = nowMs()) throws -> SyncRecord? {
    guard remote.deleted, let ours = try record(id: remote.id), !ours.deleted,
      SyncRules.sentLater(ours, remote), try !isPushed(id: ours.id),
      try clip(id: ours.id)?.sensitive == false
    else { return try applyRemote(remote, now: now) }
    let pictures = try blobs(id: ours.id)
    let applied = try applyRemote(remote, now: now)
    var again = ours
    again.id = uuidv7(now: now)
    try applyRemote(again, now: now)
    for b in pictures { try saveBlob(id: again.id, uti: b.uti, data: b.data) }
    try stamped(
      "UPDATE clips SET updatedAt=max(?1, updatedAt + 1), dirty=1 WHERE id=?2", [again.id], now: now
    )
    return applied
  }
}
