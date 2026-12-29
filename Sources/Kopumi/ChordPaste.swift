// T31: direct transform chords. ⌥⇧⌘V pastes the live clipboard as plain text in every app; one
// user-bound "Smart paste" chord cleans it first, and converts Markdown where the target wants it
// (T32). Both opt-in. The clipboard is put back after, and nothing is stored or synced. Settings and the recorder are in ChordSettings.swift.
import AppKit
import KopumiCore
import Synchronization

enum ChordAction: Sendable, Equatable { case plain, smart, fix }

/// A global chord. `keyCode` nil = the key that types "v" on the current layout (T06).
struct Chord: Sendable, Equatable {
  var keyCode: Int64?
  var modifiers: CGEventFlags
  var action: ChordAction
  /// Apps that keep this chord for themselves (T48).
  var skip: Set<String> = []

  static let mask: CGEventFlags = [.maskCommand, .maskShift, .maskAlternate, .maskControl]
  static let plainV = Chord(
    keyCode: nil, modifiers: [.maskCommand, .maskShift, .maskAlternate], action: .plain)

  /// Pure: the chord this non-autorepeat key-down is, by key and exact modifier set.
  static func match(
    _ chords: [Chord], keyCode: Int64, flags: CGEventFlags, vKey: CGKeyCode, app: String? = nil
  ) -> ChordAction? {
    let mods = flags.intersection(mask)
    return chords.first {
      ($0.keyCode ?? Int64(vKey)) == keyCode && $0.modifiers == mods && !$0.skip.contains(app ?? "")
    }?.action
  }

  /// The chords in force for these prefs. `smart`, `fix`: keyCode | modifiers, 0 off.
  static func table(plain: Bool, smart: Int, fix: Int = 0, fixSkip: [String] = []) -> [Chord] {
    var out = plain ? [plainV] : []
    for (packed, action) in [(smart, ChordAction.smart), (fix, .fix)] where packed != 0 {
      let mods = CGEventFlags(rawValue: UInt64(packed)).intersection(mask)
      guard !mods.isEmpty else { continue }
      out.append(
        Chord(
          keyCode: Int64(packed & 0xFF), modifiers: mods, action: action,
          skip: action == .fix ? Set(fixSkip) : []))
    }
    return out
  }
}

/// Tap-thread state of the chords: keys whose chord key-down was swallowed, so their autorepeats
/// and key-up are swallowed too (the app never sees half a chord). Pure for checks.
struct ChordKeys {
  var down: Set<Int64> = []

  /// `decide`: the chord a fresh press runs; nil if none, or not now (the panel, a passthrough
  /// app, Secure Input).
  mutating func handle(
    keyDown: Bool, code: Int64, flags: CGEventFlags, autorepeat: Bool,
    decide: (Int64, CGEventFlags) -> ChordAction?
  ) -> (swallow: Bool, run: ChordAction?) {
    if !keyDown { return (down.remove(code) != nil, nil) }
    if autorepeat { return (down.contains(code), nil) }
    down.remove(code)  // a fresh press: a lost key-up never keeps it ours
    guard let action = decide(code, flags) else { return (false, nil) }
    down.insert(code)
    return (true, action)
  }

  /// A key that waited behind the chord's paste: the chord's own repeat or key-up is dropped (the
  /// key-up ends the chord); anything else is replayed to the app.
  mutating func dropHeld(code: Int64, keyUp: Bool, autorepeat: Bool) -> Bool {
    guard down.contains(code) else { return false }
    if keyUp { down.remove(code) }
    return keyUp || autorepeat
  }
}

extension KeyTap {
  /// Set on main (`ChordPaste.track`), read by the tap.
  static let chords = Mutex<[Chord]>([])
  nonisolated(unsafe) private static var chordKeys = ChordKeys()

  static let ownApp = "com.daliys.kopumi"

  /// Pure: whether a matched chord runs now. Not while Kopumi is busy with keys (the panel open, a
  /// ⌘V decision pending, a paste queue running), in Kopumi itself (Settings records chords), in a
  /// passthrough app, or under Secure Input. Otherwise the app gets the key.
  static func chordAllowed(
    busy: Bool, app: String?, passthrough: (String?) -> Bool, secure: () -> Bool
  ) -> Bool {
    !busy && app != ownApp && !passthrough(app) && !secure()
  }

  /// Tap thread, before the ⌘V machine: whether to swallow this event as a transform chord. Keys
  /// typed while main prepares the paste wait behind it (the ⌘V path's replay queue); if main
  /// stalls 500 ms, they go out and the chord does nothing (never a late paste).
  static func chordKey(_ type: CGEventType, _ e: CGEvent, busy: Bool) -> Bool {
    guard type == .keyDown || type == .keyUp else { return false }
    let table = chords.withLock { $0 }
    guard !table.isEmpty || !chordKeys.down.isEmpty else { return false }
    let app = frontmost.withLock { $0.bundle }
    let (swallow, action) = chordKeys.handle(
      keyDown: type == .keyDown, code: e.getIntegerValueField(.keyboardEventKeycode),
      flags: e.flags, autorepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0,
      decide: {
        Chord.match(table, keyCode: $0, flags: $1, vKey: vKeyCode, app: app)
          .flatMap {
            chordAllowed(
              busy: busy || PasteQueue.isRunning.load(ordering: .relaxed), app: app,
              passthrough: isPassthrough, secure: SecureInput.isOn) ? $0 : nil
          }
      })
    if let action { runChord(action, target: app) }
    return swallow
  }

  nonisolated(unsafe) private static var undoKeys = ChordKeys()

  /// Tap thread: whether this event is the global ⌘⌥Z (T18), and whether it runs the undo. The
  /// chord's repeats and key-up are swallowed too: the undo is no longer pending by then, and the
  /// app would get a ⌘⌥Z of its own.
  static func undoKey(
    _ type: CGEventType, _ e: CGEvent, pending: @autoclosure () -> Bool,
    zKey: @autoclosure () -> UInt16
  ) -> (swallow: Bool, run: Bool) {
    guard type == .keyDown || type == .keyUp else { return (false, false) }
    let r = undoKeys.handle(
      keyDown: type == .keyDown, code: e.getIntegerValueField(.keyboardEventKeycode),
      flags: e.flags, autorepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0,
      decide: {
        isGlobalUndo(keyCode: $0, flags: $1, autorepeat: false, zKey: zKey(), pending: pending())
          ? .plain : nil  // any action: only whether there is one counts
      })
    return (r.swallow, r.run != nil)
  }

  private static func runChord(_ action: ChordAction, target: String?) {
    let gate = CleanGate()
    (cleanGate, queuedGate) = (gate, true)  // queued: a fallback never posts a ⌘V of its own
    replay.armEmpty()
    Task { @MainActor in
      if gate.take() { ChordPaste.run(action, target: target) }
      onTapThread { flushChord(gate) }
    }
    let fallback = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.5, 0, 0, 0) {
      _ in if gate.take() { flushChord(gate) }
    }
    CFRunLoopAddTimer(CFRunLoopGetCurrent(), fallback, .commonModes)
  }

  /// Tap thread: the keys typed behind the chord, after its paste, minus its own repeats and up.
  /// Nothing once a newer paste holds the queue (`gate` isn't the one in force): a late chord must
  /// not send that paste's keys early, nor swallow its ⌘V.
  static func flushChord(_ gate: CleanGate) {
    guard cleanGate === gate else { return }
    replay.drop {
      chordKeys.dropHeld(
        code: $0.getIntegerValueField(.keyboardEventKeycode), keyUp: $0.type == .keyUp,
        autorepeat: $0.getIntegerValueField(.keyboardEventAutorepeat) != 0)
    }
    flushReplay(paste: false)
  }
}

@MainActor
enum ChordPaste {
  /// main.swift: the Watcher's tick, so a copy still in its poll window is stored as usual first.
  static var beforeWrite: () -> Void = {}
  /// Checks swap these: never a real ⌘V, no wait.
  static var post: () -> Void = { KeyTap.postPaste() }
  static var secureInput: () -> Bool = SecureInput.isOn
  static var showReceipt: (String) -> Void = { Toast.show(text: $0, seconds: 1.5) }  // T18 HUD
  static var restoreDelay: (String?) -> Double = { electron($0) ? 0.4 : 0.25 }
  /// Whether history has this text as code: its HTML is an editor's (Panel.swift sets it).
  static var storedAsCode: (String) -> Bool = { _ in false }
  /// The page in front in a browser, ≤ 0.2 s (T32).
  static var host: () -> String? = { webHost(pid: KeyTap.frontmost.withLock { $0.pid }) }

  /// Publishes the chord table now and whenever defaults change.
  static func track() {
    let update: @Sendable () -> Void = {
      let table = Chord.table(
        plain: Prefs.chordPlain, smart: Prefs.chordSmart, fix: Prefs.chordFix,
        fixSkip: Prefs.fixSkipApps)
      KeyTap.chords.withLock { $0 = table }
    }
    update()
    ChordRecorder.trackLastApp()
    NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: nil, queue: nil
    ) { _ in DispatchQueue.main.async(execute: update) }
  }

  /// The last chord's restore while it waits, and its generation (a newer chord replaces it).
  private static var pendingRestore: (() -> Void)?
  private static var restoreGen = 0
  /// Past this the clipboard isn't snapshotted (`snapshotItems`); checks lower it.
  static var snapshotMax = 20_000_000
  /// Types a string-only clipboard can have; anything else goes on a plain paste.
  nonisolated static let plainTypes: Set<NSPasteboard.PasteboardType> = [
    .string, .init("public.utf16-plain-text"), .init("public.utf16-external-plain-text"),
    .init("NSStringPboardType"), .init("org.nspasteboard.source"),
  ]

  /// A restore still waiting runs now: a chord right after a chord, or a paste queue starting,
  /// must see the user's clipboard, not the chord's.
  static func flushRestore() { pendingRestore?() }

  /// Write the transformed string, ⌘V, then put the clipboard back exactly if it still holds our
  /// write. What isn't transformed goes as the app's own ⌘V of the clipboard as it is.
  static func run(_ action: ChordAction, target: String?, pb: NSPasteboard = Paster.pasteboard) {
    if action == .fix { return FixInPlace.chord(pb: pb) }  // T48
    guard !secureInput() else { return }  // synthetic keys are dropped: write nothing
    flushRestore()
    PasteQueue.shared.flushRestore()  // a queue that just ended puts its clipboard back first
    beforeWrite()
    let types = Set(pb.types ?? [])
    // a password manager's item goes as is: writing over it would undo its own auto-clear
    guard types.isDisjoint(with: Watcher.skipTypes), let text = pb.string(forType: .string),
      !text.isEmpty
    else { return post() }
    let secret = isSensitive(text)
    let out: Output? =
      switch action {
      case .plain: plainTransform(text, target: target)
      case .smart: secret ? nil : smart(text, target: target, pb: pb)
      case .fix: nil
      }
    guard let out,
      out.text != text || !out.rich.isEmpty
        || (action == .plain && !types.isSubset(of: plainTypes))
    else { return post() }
    guard
      swap(
        out.text, rich: out.rich, as: secret ? .secret : .own, delay: restoreDelay(target), pb: pb)
    else {
      return showReceipt("The clipboard is too large to paste this way")
    }
    if let line = receipt(action, out.notes) { showReceipt(line) }
  }

  /// The user's clipboard, to put back exactly after Kopumi borrowed it.
  struct Held {
    let items: PasteboardItems
    let changeCount: Int
    let clean: Paster.CleanPending?

    /// Nil when it's too large to keep, or an item can't be read (macOS denies it): putting that
    /// back would empty it.
    @MainActor init?(_ pb: NSPasteboard) {
      guard let items = pb.snapshotItems(maxBytes: snapshotMax),
        !items.contains(where: \.isEmpty), pb.types?.isEmpty != false || !items.isEmpty
      else { return nil }
      (self.items, changeCount) = (items, pb.changeCount)
      clean = Paster.cleanPending.withLock { $0 }
    }

    /// For a restore nobody asked for by itself (queue, undo): not read at all while macOS blocks
    /// or asks about reading (T04).
    @MainActor static func ifAllowed(_ pb: NSPasteboard) -> Held? {
      (AccessGuard.shared?.state ?? .ok) == .ok ? Held(pb) : nil
    }

    @MainActor func putBack(_ pb: NSPasteboard) {
      pb.restore(items)
      Paster.onCleanWrite(pb.changeCount)  // not a new copy for the Watcher
      // T27: a forgotten clip put back stays forgotten (no capture at the next launch)
      if Prefs.forgottenChangeCount == changeCount { Prefs.forgottenChangeCount = pb.changeCount }
      // T21/T23: a quick ⌘V on the restored copy still pastes it cleaned
      if var p = clean, p.changeCount == changeCount {
        p.changeCount = pb.changeCount
        Paster.cleanPending.withLock { $0 = p }
      }
    }
  }

  /// `text` on the clipboard, ⌘V, and `delay` s later the clipboard back as it was, if it still
  /// holds our write. False (nothing written) when it's too large to put back.
  static func swap(
    _ text: String, rich: [String: Data] = [:], as mark: Mark, delay: Double, pb: NSPasteboard
  ) -> Bool {
    guard let mine = Held(pb) else { return false }
    write(text, rich, mark, to: pb)
    let wrote = pb.changeCount
    post()
    restoreGen += 1
    let gen = restoreGen
    pendingRestore = {
      pendingRestore = nil
      guard PasteQueue.shouldRestore(current: pb.changeCount, lastWrite: wrote) else { return }
      mine.putBack(pb)
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
      MainActor.assumeIsolated { if gen == restoreGen { pendingRestore?() } }
    }
    return true
  }

  /// How a borrowed clipboard is marked. `.passing` (T48): no clipboard manager keeps it.
  enum Mark { case own, secret, passing }

  /// This Mac only (no Universal Clipboard), and ours: never captured. Not in the echo ring, so a
  /// real copy of the same text later is still stored.
  private static func write(
    _ text: String, _ rich: [String: Data], _ mark: Mark, to pb: NSPasteboard
  ) {
    if mark == .secret {
      copySecret(text, to: pb)
    } else {
      pb.prepareForNewContents(with: .currentHostOnly)
      for (type, data) in rich { pb.setData(data, forType: .init(type)) }
      pb.setString(text, forType: .string)
      pb.setString(Paster.bundleId, forType: Paster.sourceType)
      if mark == .passing {
        pb.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        pb.setData(Data(), forType: .init("org.nspasteboard.AutoGeneratedType"))
      }
    }
    Paster.lastWrite = pb.changeCount
    Paster.onCleanWrite(pb.changeCount)
  }

  struct Output: Equatable {
    var text: String
    var notes: [String]
    /// HTML and RTF next to the text, by type (Markdown source into Mail).
    var rich: [String: Data] = [:]
  }

  /// ⌥⇧⌘V: the string only; terminals get their usual safe text (T20). Its notes are only what a
  /// receipt is worth (plain itself is the point, never said).
  nonisolated static func plainTransform(
    _ text: String, target: String?, clean: Bool = Prefs.terminalClean
  ) -> Output {
    guard let target, terminalApps.contains(target) else { return Output(text: text, notes: []) }
    let safe = clean ? terminalSafe(text) : (dropTrailingNewlines(text), 0)
    return Output(text: safe.0, notes: safe.1 > 0 ? [hiddenLabel(safe.1)] : [])
  }

  /// Smart paste, deterministic only (no LLM on this path): links lose their trackers (not in code
  /// or JSON), outer whitespace goes, and a terminal gets JSON minified and its safe text.
  nonisolated static func smartTransform(
    _ text: String, target: String?, clean: Bool = Prefs.terminalClean
  ) -> Output {
    var t = text
    var notes: [String] = []
    if !LinkCleaner.skipKinds.contains(classify(text).kind), let c = LinkCleaner.cleanText(t) {
      t = c.text
      notes.append(trackersLabel(c.removed))
    }
    let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let target, terminalApps.contains(target) else {
      return Output(text: trimmed, notes: notes)
    }
    t = trimmed
    if let j = minifyJSON(t), j != t {
      t = j
      notes.append("JSON minified")
    }
    let safe = clean ? terminalSafe(t) : (dropTrailingNewlines(t), 0)
    if safe.1 > 0 { notes.append(hiddenLabel(safe.1)) }
    return Output(text: safe.0, notes: notes)
  }

  /// Smart paste of `pb` into `target`; nil = the app's own ⌘V of the clipboard as it is.
  /// `markdownOffer` decides (T32): formatted text becomes Markdown in an editor and on a site
  /// where the user picked it twice, Markdown source becomes formatted text in Mail. A terminal
  /// takes text only. Any other app gets formatted text untouched, or as cleaned plain text when a
  /// link in it has trackers, like ↩ in the panel (T21).
  static func smart(_ text: String, target: String?, pb: NSPasteboard) -> Output? {
    let plain = smartTransform(text, target: target)
    guard let target, !isTerminal(target) else { return plain }
    let blobs = richTypes.compactMap { t in pb.data(forType: .init(t)).map { (uti: t, data: $0) } }
    var clip = Clip(
      id: "chord", kind: storedAsCode(text) ? .code : classify(text).kind, text: text,
      sensitive: false)
    clip.blobTypes = Set(blobs.map(\.uti))
    let known = MarkdownSites.known(target) && MarkdownSites.remembered(target, host())
    // on main: up to 100 KB, like a quick ↩ (`markdownPaste`)
    if text.utf8.count <= 100_000, blobs.allSatisfy({ $0.data.count <= 100_000 }),
      let o = markdownOffer(for: clip, target: target, remembered: known),
      o.on || isCodeApp(target),
      let r = convertForPaste(
        o.offer, text: text, kind: clip.kind, blobs: blobs, cleanLinks: Prefs.cleanLinksOnPaste)
    {
      let (c, rich) = markdownVariant(clip, r)
      return Output(
        text: (c.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
        notes: [o.offer == .toMarkdown ? "Markdown" : "formatted from Markdown"],
        rich: Dictionary(uniqueKeysWithValues: rich.map { ($0.uti, $0.data) }))
    }
    let formatted = !Set(pb.types ?? []).isDisjoint(with: [.rtf, .rtfd, .html])
    return formatted && !isCodeApp(target) && LinkCleaner.forPaste(clip) == nil ? nil : plain
  }

  /// Whitespace outside strings removed; keys, numbers and escapes stay exactly as written
  /// (JSONSerialization would sort keys and reformat numbers). Nil unless it's a JSON object/array.
  nonisolated static func minifyJSON(_ s: String) -> String? {
    guard let f = s.first, f == "{" || f == "[",
      (try? JSONSerialization.jsonObject(with: Data(s.utf8))) != nil
    else { return nil }
    var out = ""
    var (inString, escaped) = (false, false)
    for c in s {
      if inString {
        out.append(c)
        if escaped {
          escaped = false
        } else if c == "\\" {
          escaped = true
        } else if c == "\"" {
          inString = false
        }
      } else if c == "\"" {
        inString = true
        out.append(c)
      } else if !c.isWhitespace {
        out.append(c)
      }
    }
    return out
  }

  /// "Plain text · formatting removed"; nil when nothing changed (silent).
  nonisolated static func receipt(_ action: ChordAction, _ notes: [String]) -> String? {
    notes.isEmpty
      ? nil : ([action == .plain ? "Plain text" : "Smart paste"] + notes).joined(separator: " · ")
  }

  nonisolated static func hiddenLabel(_ n: Int) -> String {
    "\(n) hidden character\(n == 1 ? "" : "s") removed"
  }

  nonisolated static func isTerminal(_ bundle: String?) -> Bool {
    bundle.map(terminalApps.contains) ?? false
  }

  /// Electron apps can read the pasteboard late: the restore waits a little longer there.
  nonisolated static func electron(_ bundle: String?) -> Bool {
    guard let bundle,
      let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
    else { return false }
    return FileManager.default.fileExists(
      atPath: url.appending(path: "Contents/Frameworks/Electron Framework.framework").path)
  }

  // MARK: One-time panel tip (⌥↩ used 5 times, chord still off)

  static let plainEntersKey = "plainEnterCount"
  static let tipShownKey = "plainChordTipShown"

  static func countPlainEnter(_ d: UserDefaults = .standard) {
    d.set(d.integer(forKey: plainEntersKey) + 1, forKey: plainEntersKey)
  }

  /// True once ever: from the 5th ⌥↩ on, while ⌥⇧⌘V is off. Records that it was shown.
  static func takeTip(_ d: UserDefaults = .standard, chordOn: Bool = Prefs.chordPlain) -> Bool {
    guard !chordOn, !d.bool(forKey: tipShownKey), d.integer(forKey: plainEntersKey) >= 5 else {
      return false
    }
    d.set(true, forKey: tipShownKey)
    return true
  }
  static let tip = ("Tip", "turn on ⌥⇧⌘V plain paste in Settings")
}
