// Which clip from another device goes on this one's pasteboard: a copy made elsewhere (T11) or one sent
// here on purpose (T38). The write itself is the app's.
import Foundation

/// T11 constants, the same in Kotlin and in protocol/vectors/freshness.json (checked there).
public enum Freshness: Sendable {
  /// A remote copy older than this never takes over the pasteboard.
  public static let freshMs: Int64 = 2 * 60_000
  /// Nor one stamped further ahead than the clock-skew cap (T10).
  public static let futureMs: Int64 = Hlc.maxAhead
  /// A pull is live when a WS hint started it less than this before.
  public static let liveMs: Int64 = 10_000
  /// Our own pasteboard write coming back within this is skipped.
  public static let echoMs: Int64 = 10_000
  public static let echoRing = 8
}

/// The last few Kopumi pasteboard writes (T11; same rules as Kotlin's echoAdd/isEcho and
/// protocol/vectors/freshness.json). A hash or record id written less than 10 s ago is our own echo.
public struct EchoRing: Equatable, Sendable {
  public init() {}

  struct Entry: Equatable {
    var hash: String?
    public var id: String?
    var at: Int64
  }
  private(set) var entries: [Entry] = []

  public mutating func add(hash: String?, id: String?, at: Int64) {
    entries = Array((entries + [Entry(hash: hash, id: id, at: at)]).suffix(Freshness.echoRing))
  }

  public func isEcho(hash: String?, id: String?, now: Int64) -> Bool {
    entries.contains {
      ((hash != nil && $0.hash == hash) || (id != nil && $0.id == id))
        && abs(now - $0.at) < Freshness.echoMs
    }
  }

  /// The hashes still inside the window, handed to the off-main build with a snapshot.
  public func hashes(now: Int64) -> Set<String> {
    Set(entries.filter { abs(now - $0.at) < Freshness.echoMs }.compactMap(\.hash))
  }
}

/// T11: may this pulled record replace the pasteboard? A copy last used on another device (`lastUsedBy`,
/// T10: never one only pinned or retitled elsewhere, but also a clip made here and copied again on the
/// phone, QA #12), after `after` (this Mac's own last copy, or the last one we put there), between 10 min
/// ahead and 2 min ago, pulled `live` (a WS hint, not a wake or periodic catch-up). Text or a copied
/// image; never files, nor images that only appeared (screenshots, downloads: `appearedSources`, H9),
/// nor templates: they're filled in first (T47).
public func shouldApply(_ r: SyncRecord, me: String, after: Int64, now: Int64, live: Bool) -> Bool {
  let age = now - r.lastUsedAt
  return live && !r.deleted && !r.template && (r.lastUsedBy ?? r.deviceId) != me
    && (r.text != nil || r.kind == "image") && r.kind != "files"
    && !(r.kind == "image" && appearedSources.contains(r.sourceApp ?? ""))
    && r.lastUsedAt > after && age >= -Freshness.futureMs && age <= Freshness.freshMs
}

/// The clip to put on the pasteboard after a pull: the newest one `shouldApply` takes. `records` are the
/// merged results of a pull (not the store's newest rows). Like Android's clipboardPick.
public func remotePick(_ records: [SyncRecord], me: String, after: Int64, now: Int64, live: Bool)
  -> SyncRecord?
{
  records.filter { shouldApply($0, me: me, after: after, now: now, live: live) }
    .max { $0.lastUsedAt < $1.lastUsedAt }
}

/// Image sources that mean "appeared on the device", not "copied" (same set as Android's SyncCore.kt).
public let appearedSources: Set<String> = [
  "Screenshot", "Saved image", "com.apple.screenshot.launcher",
]

/// A copy made on this Mac less than this ago is never replaced by a sent clip.
let explicitLocalMs: Int64 = 10_000

/// T38: the clip sent to this Mac on purpose that goes on the pasteboard, or nil. The latest
/// `explicitAt` after the last one applied (one-shot: an edit, pin or re-pull never applies it again),
/// between 10 min ahead and 2 min ago, meant for this Mac or any; text or a picture, never files. Nil too
/// when something was copied here in the last 10 s. Unlike `remotePick` it needs no live pull. Secrets
/// are filtered out before (`explicitSend`).
public func explicitPick(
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
public enum ExplicitSend: Equatable, Sendable {
  case apply(SyncRecord)
  /// Only say that it's in history: a fresh local copy, or "Only show in Kopumi".
  case show(SyncRecord)

  public var record: SyncRecord {
    switch self {
    case .apply(let r), .show(let r): r
    }
  }
}

extension Store {
  /// Two clips with the same content, one stays (applyRemote): that one takes over what the other
  /// was given later (`SyncRules.takeOver`), and goes out again. Returns our own clip if it took anything of
  /// `r`'s; `r` changes if it stays.
  func takeOver(_ r: inout SyncRecord, push: inout Bool, twin id: String, now: Int64) throws
    -> SyncRecord?
  {
    guard var ours = try record(id: id) else { return nil }
    if id > r.id {
      if SyncRules.takeOver(&r, from: ours) { push = true }
      return nil
    }
    guard SyncRules.takeOver(&ours, from: r) else { return nil }
    let t = hlc.next(now)
    ours.updatedAt = max(t, ours.updatedAt + 1)
    try run(
      """
      UPDATE clips SET extra=?, pinned=?, pinnedAt=?, name=?, nameAt=?, template=?, templateAt=?,
        updatedAt=?, dirty=1 WHERE id=?
      """,
      [
        ours.extraColumn, ours.pinned, ours.pinnedAt, ours.name, ours.nameAt, ours.template,
        ours.templateAt, ours.updatedAt, id,
      ])
    try used(t)
    return ours
  }

  /// What the passive rule may look at: never a secret here (this Mac's rules may know more than the
  /// device that sent it), nor a fresh send meant for another device.
  public func passive(_ records: [SyncRecord], now: Int64 = nowMs()) -> [SyncRecord] {
    records.filter { r in
      guard !r.deleted, (try? clip(id: r.id))??.sensitive == false else { return false }
      guard let at = r.explicitAt, now - at <= Freshness.freshMs else { return true }
      return (r.sendTo ?? deviceId) == deviceId
    }
  }

  public func explicitSend(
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
    // T47: a template is filled in first
    if replaces, let r = pick(localCopyAt), !r.template { return .apply(r) }
    return pick(0).map { .show($0) }
  }
}
