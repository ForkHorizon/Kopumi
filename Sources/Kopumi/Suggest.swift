// T24 suggested slots: with an empty query, up to two clips you habitually paste into this app (or
// whose kind fits it) go in rows 1–2, each with a "why" caption. Deterministic, local-only, never
// synced (the v9 tables have no dirty column and SyncStore never reads them).
import AppKit
import KopumiCore
import SQLite3
import SwiftUI

/// A predicted clip and the true, simple reason it is shown.
struct Suggestion: Sendable {
  enum Why: Equatable, Sendable {
    case target(Int)  // pasted into this app n times
    case often  // pasted a lot, anywhere
    case kind(ClipKind)  // this kind is what you paste here

    /// "Pasted into Terminal 6×", "Often pasted", "URL · you're in Safari".
    func caption(app: String?) -> String {
      switch self {
      case .target(let n): "Pasted into \(app ?? "this app") \(n)×"
      case .often: "Often pasted"
      case .kind(let k): "\(Suggest.kindName(k)) · you're in \(app ?? "this app")"
      }
    }
  }
  let clip: Clip
  let why: Why
}

enum Suggest {
  static let halfLifeMs = 7.0 * 86_400_000
  /// Evidence a suggestion needs: pastes into this target, or a kind affinity here.
  static let minTargetPastes = 2
  static let minKindAffinity = 3.0
  /// Decayed target score under this is stale (two pastes more than ~2 weeks ago).
  static let minTargetScore = 0.5
  /// "Often pasted" only for a clip pasted at least this many times, anywhere.
  static let minOften = 5
  /// Ignored this many times in an app: not suggested there until pasted there again.
  static let maxSkips = 3
  /// The kind path never suggests these (plain text says nothing; codes are secrets).
  static let noKindPath: Set<ClipKind> = [.text, .otp]

  /// Firefox frecency's single value: `score` as of `at`, halved every `halfLifeMs`.
  static func decayed(score: Double, at: Int64, now: Int64) -> Double {
    score * pow(2, -Double(max(0, now - at)) / halfLifeMs)
  }

  /// One candidate's evidence (decayed values as of now).
  struct Evidence: Equatable {
    var targetPastes = 0
    var targetScore = 0.0
    var pastesAnywhere = 0
    var kindScore = 0.0  // kindAffinity(clip.kind | target); 0 when the kind path doesn't apply
    var skips = 0
  }

  /// `2^(-age/halfLife) + 1.5·ln(1+affinity) + 0.5·ln(1+pastes anywhere) + kindAffinity`, and why;
  /// nil without enough evidence.
  static func rank(ageMs: Int64, kind: ClipKind, _ e: Evidence) -> (
    score: Double, why: Suggestion.Why
  )? {
    // ponytail: 3 skips take it out (the brief's ×0.25 damp alone would still pass the 2-paste
    // threshold, and "ignored 3 times stops it appearing" is the promise).
    // The pastes count never decays, so stale evidence (score under minTargetScore) doesn't count.
    let byTarget = e.targetPastes >= minTargetPastes && e.targetScore >= minTargetScore
    let byKind = e.kindScore >= minKindAffinity
    guard e.skips < maxSkips, byTarget || byKind else { return nil }
    let recency = pow(2, -Double(max(0, ageMs)) / halfLifeMs)
    let a = 1.5 * log(1 + e.targetScore)
    let g = 0.5 * log(1 + Double(e.pastesAnywhere))
    let k = byKind ? e.kindScore : 0
    let why: Suggestion.Why =
      e.pastesAnywhere >= minOften && g > max(a, k)
      ? .often : byTarget && (a >= k || !byKind) ? .target(e.targetPastes) : .kind(kind)
    return (recency + a + g + k, why)
  }

  static func kindName(_ k: ClipKind) -> String {
    switch k {
    case .url: "URL"
    case .json: "JSON"
    default: k.rawValue.capitalized
    }
  }
}

extension Store {
  /// A paste from the panel into `target`: bumps usage, affinity(target, clip) (skips back to 0)
  /// and kindAffinity(target, kind). Never for a secret, a code or a deleted clip.
  func recordPaste(id: String, target: String, now: Int64 = nowMs()) throws {
    try run("BEGIN IMMEDIATE")
    do {
      var kind: String?
      try run(
        "SELECT kind FROM clips WHERE id=? AND deleted=0 AND sensitive=0 AND kind<>'otp'", [id]
      ) {
        kind = self.text($0, 0)
      }
      guard let kind else { return try run("COMMIT") }
      try run(
        """
        INSERT INTO usage(clipId, pastes, lastPastedAt) VALUES(?1, 1, ?2)
          ON CONFLICT(clipId) DO UPDATE SET pastes=pastes+1, lastPastedAt=?2
        """, [id, now])
      let a = try decayedRow(
        "SELECT score, at FROM affinity WHERE target=? AND clipId=?", [target, id], now)
      try run(
        """
        INSERT INTO affinity(target, clipId, score, at, pastes, skips) VALUES(?1, ?2, ?3, ?4, 1, 0)
          ON CONFLICT(target, clipId) DO UPDATE SET score=?3, at=?4, pastes=pastes+1, skips=0
        """, [target, id, a + 1, now])
      let k = try decayedRow(
        "SELECT score, at FROM kindAffinity WHERE target=? AND kind=?", [target, kind], now)
      try run(
        "INSERT OR REPLACE INTO kindAffinity(target, kind, score, at) VALUES(?,?,?,?)",
        [target, kind, k + 1, now])
      try run("COMMIT")
    } catch {
      try? run("ROLLBACK")
      throw error
    }
  }

  /// The panel pasted something other than the suggestions it showed: each one was ignored once.
  func recordSkip(target: String, suggestedIds: [String], pastedId: String, now: Int64 = nowMs())
    throws
  {
    guard !suggestedIds.contains(pastedId) else { return }
    for id in suggestedIds {
      try run(
        """
        INSERT INTO affinity(target, clipId, score, at, pastes, skips)
          SELECT ?1, ?2, 0, ?3, 0, 1 WHERE EXISTS (SELECT 1 FROM clips WHERE id=?2 AND deleted=0 AND sensitive=0)
          ON CONFLICT(target, clipId) DO UPDATE SET skips=skips+1
        """, [target, id, now])
    }
  }

  /// Up to `limit` predicted clips for `target`, best first. Never the row-0 clip, a pin or a secret;
  /// `[]` without evidence.
  func suggestions(target: String, latestId: String?, limit: Int = 2, now: Int64 = nowMs()) throws
    -> [Suggestion]
  {
    var ev: [String: Suggest.Evidence] = [:]
    try run(
      "SELECT clipId, score, at, pastes, skips FROM affinity WHERE target=? ORDER BY score DESC LIMIT 50",
      [target]
    ) {
      ev[self.text($0, 0)!] = Suggest.Evidence(
        targetPastes: Int(sqlite3_column_int64($0, 3)),
        targetScore: Suggest.decayed(
          score: sqlite3_column_double($0, 1), at: sqlite3_column_int64($0, 2), now: now),
        skips: Int(sqlite3_column_int64($0, 4)))
    }
    var kinds: [String: Double] = [:]
    try run("SELECT kind, score, at FROM kindAffinity WHERE target=?", [target]) {
      kinds[self.text($0, 0)!] = Suggest.decayed(
        score: sqlite3_column_double($0, 1), at: sqlite3_column_int64($0, 2), now: now)
    }
    // The top kind here brings its newest clips in, if its affinity is evidence enough.
    let top = kinds.filter { !Suggest.noKindPath.contains(ClipKind(rawValue: $0.key) ?? .text) }
      .max { ($0.value, $1.key) < ($1.value, $0.key) }
    if let top, top.value >= Suggest.minKindAffinity {
      try run(
        "SELECT id FROM clips WHERE kind=? AND deleted=0 AND sensitive=0 AND pinned=0\(Self.notHidden)"
          + " ORDER BY lastUsedAt DESC LIMIT 10", [top.key]
      ) {
        let id = self.text($0, 0)!
        if ev[id] == nil { ev[id] = Suggest.Evidence() }
      }
    }
    ev[latestId ?? ""] = nil
    guard !ev.isEmpty else { return [] }
    let ids = ev.keys.sorted()
    let inIds = Self.literals(Set(ids))
    try run("SELECT clipId, pastes FROM usage WHERE clipId IN (\(inIds))") {
      ev[self.text($0, 0)!]?.pastesAnywhere = Int(sqlite3_column_int64($0, 1))
    }
    // Kind-path clips past the LIMIT 50 above still carry their skips here.
    try run("SELECT clipId, skips FROM affinity WHERE target=? AND clipId IN (\(inIds))", [target])
    {
      ev[self.text($0, 0)!]?.skips = Int(sqlite3_column_int64($0, 1))
    }
    var ranked: [(score: Double, s: Suggestion)] = []
    for c in try clips(ids: ids, now: now) where !c.sensitive && !c.pinned && c.kind != .otp {
      guard var e = ev[c.id] else { continue }
      e.kindScore = Suggest.noKindPath.contains(c.kind) ? 0 : kinds[c.kind.rawValue] ?? 0
      guard let r = Suggest.rank(ageMs: now - c.lastUsedAt, kind: c.kind, e) else { continue }
      ranked.append((r.score, Suggestion(clip: c, why: r.why)))
    }
    // Deterministic: score, then the newer clip, then the id.
    ranked.sort {
      ($0.score, $0.s.clip.lastUsedAt, $1.s.clip.id) > (
        $1.score, $1.s.clip.lastUsedAt, $0.s.clip.id
      )
    }
    return ranked.prefix(limit).map(\.s)
  }

  /// Settings toggle off: forget everything learned. Clear History: the kind affinities too (the
  /// per-clip rows go with their clips, by trigger).
  func wipeSuggestions(all: Bool = true) throws {
    try run("DELETE FROM kindAffinity")
    try wipeActionUsage()  // T44: it also tells which apps you use
    guard all else { return }
    try run("DELETE FROM affinity")
    try run("DELETE FROM usage")
  }

  private func decayedRow(_ sql: String, _ args: [Any?], _ now: Int64) throws -> Double {
    var v = 0.0
    try run(sql, args) {
      v = Suggest.decayed(
        score: sqlite3_column_double($0, 0), at: sqlite3_column_int64($0, 1), now: now)
    }
    return v
  }
}

extension PanelModel {
  /// The empty-query list: the suggestions go right after the `latest` copy (and any pins below
  /// it: T23 can put a live code above the pins), then the rest in recency order without them.
  /// No suggestions: the list as it came.
  static func splice(_ list: [Clip], _ suggested: [Clip], latest: String?) -> [Clip] {
    guard !suggested.isEmpty else { return list }
    var at =
      list.firstIndex { $0.id == latest }.map { $0 + 1 } ?? list.prefix(while: \.pinned).count
    while at < list.count, list[at].pinned { at += 1 }
    let ids = Set(suggested.map(\.id))
    let rest = list.dropFirst(at).filter { !ids.contains($0.id) }
    return Array(list.prefix(at)) + suggested + rest
  }

  /// The row-0 clip suggestions must skip: the first unpinned one (pins are never suggested).
  nonisolated static func latestId(_ keyword: [Clip]) -> String? {
    keyword.first { !$0.pinned }?.id
  }

  /// The list for `q`: an empty query gets the live code first (T23) and the suggestions (T24).
  /// `suggested`: computed during the hold (T16); nil reads them now.
  func arrange(_ keyword: [Clip], _ q: SearchQuery, suggested: [Suggestion]?) -> [Clip] {
    var s: [Suggestion] = []
    if demo == nil, q == SearchQuery(""), !secureField, Prefs.suggestions, let t = targetBundle,
      t != Bundle.main.bundleIdentifier
    {
      s = suggested ?? (try? store.suggestions(target: t, latestId: Self.latestId(keyword))) ?? []
    }
    whyById = Dictionary(uniqueKeysWithValues: s.map { ($0.clip.id, $0.why) })
    guard q == SearchQuery("") else { return keyword }
    // The code first (its 10-row window untouched by the splice), then these after the latest.
    return Self.splice(Self.codeFirst(keyword), s.map(\.clip), latest: Self.latestId(keyword))
  }

  /// A paste from the panel teaches the suggestions; `skips`: ignoring the shown ones counts.
  func learn(_ clip: Clip, skips: Bool) {
    guard Prefs.suggestions, !secureField, let t = targetBundle, t != Bundle.main.bundleIdentifier
    else { return }
    if skips, !whyById.isEmpty {
      try? store.recordSkip(
        target: t, suggestedIds: Array(whyById.keys).sorted(), pastedId: clip.id)
    }
    try? store.recordPaste(id: clip.id, target: t)
  }

  /// A suggested row's caption, nil for the others.
  func why(_ clip: Clip) -> String? { whyById[clip.id]?.caption(app: targetName) }
}

extension Caret {
  /// The focused field is a password field (`AXSecureTextField`): no suggestions there. Any thread;
  /// one AX call of 50 ms at most; none at all with suggestions off (nothing to hide then).
  static func isSecure(pid: pid_t) -> Bool {
    guard pid > 0, Prefs.suggestions else { return false }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.05)
    var focused: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
    else { return false }
    let element = unsafeDowncast(focused, to: AXUIElement.self)  // type id checked above
    AXUIElementSetMessagingTimeout(element, 0.05)
    var subrole: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success
    else { return false }
    return (subrole as? String) == (kAXSecureTextFieldSubrole as String)
  }
}

extension Capturer {
  /// The Settings toggle went off: wipe the learned tables, on this actor's connection.
  func wipeSuggestions() { try? store.wipeSuggestions() }
}

/// A suggested row's dim caption after its label: one line, never taller, always whole (a long
/// label truncates instead; the reason is the promise).
func whyCaption(_ why: String, inverted: Bool) -> some View {
  // ponytail: a character cap, not a width (a flexible frame would pad short captions out).
  Text(why.count > 32 ? why.prefix(31) + "…" : why).font(.system(size: 10.5)).lineLimit(1)
    .fixedSize()
    .foregroundStyle(inverted ? Theme.surface : Theme.muted)
}
