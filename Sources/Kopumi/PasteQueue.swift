// T30: the paste queue. Copy N things (or pick them in the panel), then each quick ⌘V pastes the
// next one. Ends by itself, is never stored or synced, and puts the pre-queue clipboard back.
import AppKit
import KopumiCore
import Synchronization

/// The queue's pure core (no AppKit), so `--check` drives it. Times are system uptime seconds.
struct QueueState<Item> {
  private(set) var items: [Item] = []
  /// The next item to paste; everything before it is pasted.
  private(set) var cursor = 0
  private(set) var reversed = false
  private(set) var lastPop: TimeInterval?
  private(set) var lastActivity: TimeInterval

  /// ⌘Z this soon after a queue paste steps back one item.
  static var stepBackWindow: TimeInterval { 2 }
  /// Apps that read the pasteboard lazily (Electron) need the pops this far apart.
  static var popGap: TimeInterval { 0.1 }

  init(now: TimeInterval = 0) { lastActivity = now }

  var isExhausted: Bool { cursor >= items.count }
  var peek: Item? { items.indices.contains(cursor) ? items[cursor] : nil }
  var remaining: ArraySlice<Item> { items[min(cursor, items.count)...] }

  mutating func append(_ item: Item, now: TimeInterval) {
    items.append(item)
    lastActivity = now
  }

  /// The item to paste now; the cursor moves past it.
  mutating func next(now: TimeInterval) -> Item? {
    guard let item = peek else { return nil }
    cursor += 1
    (lastPop, lastActivity) = (now, now)
    return item
  }

  /// ⌘Z within 2 s of a paste: that item is next again. Once per paste.
  mutating func stepBack(now: TimeInterval) -> Bool {
    guard cursor > 0, let t = lastPop, now - t <= Self.stepBackWindow else { return false }
    cursor -= 1
    (lastPop, lastActivity) = (nil, now)
    return true
  }

  /// Reverse: the items not pasted yet come in the opposite order.
  mutating func reverse() {
    items[min(cursor, items.count)...].reverse()
    reversed.toggle()
  }

  /// ⌥↑/⌥↓ in the panel: moves item `i` by `delta` among the ones not pasted yet. Returns where
  /// it went (unchanged at either end).
  mutating func move(_ i: Int, by delta: Int) -> Int {
    let j = i + delta
    guard i >= cursor, j >= cursor, items.indices.contains(i), items.indices.contains(j) else {
      return i
    }
    items.swapAt(i, j)
    return j
  }

  /// Items `gone` says are out, pasted or not. One pasted already: ⌘Z has nothing to step back to.
  mutating func drop(where gone: (Item) -> Bool) {
    let pasted = items[..<cursor].filter(gone).count
    items.removeAll(where: gone)
    cursor -= pasted
    if pasted > 0 { lastPop = nil }
  }

  mutating func touch(now: TimeInterval) { lastActivity = now }

  /// How long a pop must still wait to stay `popGap` after the last one.
  func popDelay(now: TimeInterval) -> TimeInterval {
    lastPop.map { max(0, Self.popGap - (now - $0)) } ?? 0
  }

  func isIdle(now: TimeInterval, timeout: TimeInterval) -> Bool { now - lastActivity >= timeout }
}

/// The keys the tap observes for the queue (never swallowed: the app gets them too).
enum QueueKey: Equatable {
  case chord, esc, undo

  /// `chord`: 0 off, 1 ⇧⌘C, 2 ⌃⌥⌘C (`Prefs.queueChord`). Esc and ⌘Z count only while a queue
  /// runs and the panel is closed (there they are the panel's own keys).
  static func classify(
    _ key: (code: Int64, flags: CGEventFlags), layout: (c: CGKeyCode, z: UInt16), chord: UInt8,
    active: Bool, panel: Bool
  ) -> QueueKey? {
    let (keyCode, flags, cKey, zKey) = (key.code, key.flags, layout.c, layout.z)
    let mods = flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
    let chordMods: CGEventFlags? =
      switch chord {
      case 1: [.maskCommand, .maskShift]
      case 2: [.maskCommand, .maskControl, .maskAlternate]
      default: nil
      }
    if keyCode == Int64(cKey), let chordMods, mods == chordMods { return .chord }
    guard active, !panel else { return nil }
    if keyCode == 53, mods.isEmpty { return .esc }
    if keyCode == Int64(zKey), mods == .maskCommand { return .undo }
    return nil
  }
}

extension KeyTap {
  /// The queue chord in force (`QueueKey.classify`), published by `refreshTapPrefs`.
  static let queueChord = Atomic<UInt8>(1)
  /// Tap thread: whether a quick ⌘V pastes the next queued item instead of the clipboard.
  static var queueOn: Bool { PasteQueue.isActive.load(ordering: .relaxed) }

  /// Tap thread, every key-down: the queue chord, Esc, ⌘Z. Observe only, hop to main.
  static func observeQueueKey(_ e: CGEvent, panel: Bool) {
    guard e.getIntegerValueField(.keyboardEventAutorepeat) == 0,
      let key = QueueKey.classify(
        (e.getIntegerValueField(.keyboardEventKeycode), e.flags),
        layout: (cKeyCode, zKeyCode.load(ordering: .relaxed)),
        chord: queueChord.load(ordering: .relaxed),
        active: PasteQueue.isRunning.load(ordering: .relaxed), panel: panel)
    else { return }
    DispatchQueue.main.async { MainActor.assumeIsolated { PasteQueue.shared.key(key) } }
  }

  /// Form-fill: a marked Tab after a queued paste (the tap lets it through untouched).
  static func postTab() {
    let source = pasteSource()
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: source, virtualKey: 48, keyDown: down)
      e?.flags = []  // ⌘ may still be held from the ⌘V
      e?.setIntegerValueField(.eventSourceUserData, value: marker)
      e?.post(tap: .cgSessionEventTap)
    }
  }
}

@MainActor
final class PasteQueue: ObservableObject {
  static let shared = PasteQueue()
  /// Read by the tap: a quick ⌘V pastes the next item (only while there are items).
  nonisolated static let isActive = Atomic<Bool>(false)
  /// Read by the tap: a queue runs (collecting with nothing yet counts), so Esc and ⌘Z matter.
  nonisolated static let isRunning = Atomic<Bool>(false)

  struct Item: Identifiable {
    let id: Int
    let clip: Clip
    let blobs: [Blob]
  }
  enum EndReason { case exhausted, idle, esc, chord, pasteAll }
  enum Separator: String, CaseIterable, Identifiable {
    case newline = "Lines"
    case comma = "Commas"
    case tab = "Tabs"
    case list = "List"
    var id: String { rawValue }
  }

  @Published private(set) var state = QueueState<Item>()
  @Published private(set) var running = false
  /// Started by the chord: every copy stored meanwhile joins the queue.
  @Published private(set) var collecting = false
  /// The queue row ⌥↑/⌥↓ moves in the panel.
  @Published var selected = 0
  @Published var separator = Separator.newline
  /// The last HUD line (checks read it); `showHUD` false: none on screen.
  private(set) var lastHUD: String?
  var showHUD = true
  var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  /// The menu-bar badge: items left, nil when no queue runs.
  var onBadge: (String?) -> Void = { _ in }

  /// The clipboard to put back: as it was when the queue started, or the user's newer copy (nil:
  /// too big to keep, unreadable, or a password manager's).
  private var saved: ChordPaste.Held?
  /// The changeCount `saved` was taken at (also when it's nil).
  private var savedAt = 0
  /// The changeCount of the queue's own last write, and when it was made.
  private var wrote: Int?
  private var wroteAt: TimeInterval = 0
  private var nextId = 0
  private var idle: DispatchWorkItem?
  private var finish: DispatchWorkItem?
  private var pendingRestore: (() -> Void)?

  // MARK: Starting

  /// The chord: starts collecting, or ends the queue when one runs.
  func startCollecting() {
    if running { return end(.chord) }
    begin(collecting: true)
    changed(hud: false)
    hud(
      "Queue: copy the items",
      "then each \(Prefs.nativeMode ? "⌥⌘V" : "⌘V") pastes the next · Esc ends")
  }

  /// Panel picks or a split clip: a queue of these, in this order (`reversed`: last first).
  func start(items: [(Clip, [Blob])], reversed: Bool = false) {
    guard !items.isEmpty else { return }
    begin(collecting: false)
    for (c, b) in items { add(c, b) }
    if reversed { state.reverse() }
    changed(hud: true)
  }

  /// A copy stored while collecting. The second copy of a double ⌘C (same clip) is not a new item.
  func append(_ clip: Clip, blobs: [Blob]) {
    guard running, collecting, state.items.last?.clip.id != clip.id else { return }
    add(clip, blobs)
    changed(hud: true)
  }

  /// "Split into queue": one item per line, or per cell of a single tab-separated row. At most
  /// `maxItems` (a huge clip isn't a form).
  func split(_ clip: Clip) {
    let parts = Self.split(clip.text ?? "").prefix(Self.maxItems)
    start(
      items: parts.map {
        (
          clip.carrying($0, kind: .text, sensitive: clip.sensitive), []
        )
      })
  }

  /// T31: a chord runs a waiting restore first (the pre-queue clipboard is the one to keep).
  func flushRestore() { pendingRestore?() }

  private func begin(collecting: Bool) {
    if !running {
      pendingRestore?()  // a restore still waiting goes first: that's the clipboard to keep
      ChordPaste.flushRestore()  // T31: likewise a chord's
      keep()
      wrote = nil
    }
    state = QueueState(now: now())
    selected = 0
    running = true
    self.collecting = collecting
  }

  private func keep() {
    let pb = Paster.pasteboard
    savedAt = pb.changeCount
    // a password manager's secret is never put back (its own auto-clear would be undone)
    let concealed = !Watcher.skipTypes.isDisjoint(with: pb.types ?? [])
    saved = concealed ? nil : ChordPaste.Held.ifAllowed(pb)
  }

  /// Before the queue writes: a copy the user made since is what comes back at the end. Not while
  /// collecting: there each copy is an item.
  private func keepNewer() {
    let count = Paster.pasteboard.changeCount
    if !collecting, count != wrote, count != savedAt { keep() }
  }

  private func add(_ c: Clip, _ b: [Blob]) {
    state.append(Item(id: nextId, clip: c, blobs: b), now: now())
    nextId += 1
  }

  // MARK: Pasting

  /// Main, for the tap's quick ⌘V: the next item goes on the pasteboard, then `done` posts ⌘V
  /// (and, `tab` true, a Tab after it: form-fill). Past the last item the queue ends and the
  /// pre-queue clipboard is back, so ⌘V pastes that. `take`: the tap's gate, taken after the pop
  /// gap; false = the tap gave up waiting and dropped that ⌘V, so nothing is popped.
  func tapPaste(take: @escaping () -> Bool = { true }, _ done: @escaping (_ tab: Bool) -> Void) {
    let wait = running ? state.popDelay(now: now()) : 0
    guard wait <= 0 else {  // lazy-reading apps: pops (and the restore) at least `popGap` apart
      DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
        MainActor.assumeIsolated { self.tapPaste(take: take, done) }
      }
      return
    }
    guard take() else { return }
    guard running else { return done(false) }
    guard !state.isExhausted else {
      end(.exhausted, restoreNow: true)
      return done(false)
    }
    pasteNext()
    done(Prefs.queueTab)
  }

  /// Writes the next item exactly as a paste from history would (marked as Kopumi's own write,
  /// so it's never captured). The caller posts ⌘V.
  @discardableResult
  func pasteNext() -> Bool {
    guard running, let item = state.next(now: now()) else { return false }
    keepNewer()
    Paster.paste(
      item.clip, blobs: item.blobs,
      target: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, post: false)
    if item.clip.kind == .otp { Paster.onCodePaste(item.clip.id) }  // T23: a pasted code goes soon
    noteWrite()
    if state.isExhausted { finishSoon() }
    changed(hud: true)
    return true
  }

  /// ⌥⌘↩ in the panel: the items left as one text (never stored), then the queue ends.
  func pasteAll(target: String?, post: Bool) {
    let rest = state.remaining.map(\.clip).filter { $0.kind != .image && $0.kind != .files }
    guard running, !rest.isEmpty else { return }
    let text = Self.joined(rest.compactMap(\.text), separator)
    var all = Clip(
      id: "queue", kind: .text, text: text, sensitive: rest.contains(where: \.sensitive))
    all.template = rest.contains(where: \.template)  // T47: a filled one stays on this Mac
    keepNewer()
    Paster.paste(all, blobs: [], target: target, post: post)
    for c in rest where c.kind == .otp { Paster.onCodePaste(c.id) }  // T23
    noteWrite()
    end(.pasteAll)
  }

  func stepBack() {
    guard running, state.stepBack(now: now()) else { return }
    finish?.cancel()
    changed(hud: true)
  }

  func reverse() {
    guard running else { return }
    state.reverse()
    changed(hud: true)
  }

  /// ⌥↑/⌥↓: moves the selected row among the items not pasted yet.
  func moveSelected(by delta: Int) {
    guard running else { return }
    selected = state.move(max(selected, state.cursor), by: delta)
    state.touch(now: now())
    changed(hud: false)
  }

  /// Clips the user forgot or deleted leave the queue too. An undo brings them back to history only.
  func drop(_ ids: Set<String>) {
    guard running, state.items.contains(where: { ids.contains($0.clip.id) }) else { return }
    state.drop { ids.contains($0.clip.id) }
    selected = min(selected, max(0, state.items.count - 1))
    if state.isExhausted, !collecting { finishSoon() }
    changed(hud: true)
  }

  private func noteWrite() {
    wrote = Paster.pasteboard.changeCount
    wroteAt = now()
  }

  /// The last item is out: the queue ends once ⌘Z can no longer step back to it.
  private func finishSoon() {
    finish?.cancel()
    let work = DispatchWorkItem { [weak self] in
      MainActor.assumeIsolated {
        if self?.state.isExhausted == true { self?.end(.exhausted) }
      }
    }
    finish = work
    DispatchQueue.main.asyncAfter(
      deadline: .now() + QueueState<Item>.stepBackWindow, execute: work)
  }

  // MARK: Keys and ending

  func key(_ k: QueueKey) {
    switch k {
    case .chord: startCollecting()
    case .esc: end(.esc)
    case .undo: stepBack()
    }
  }

  /// Ends the queue. The pre-queue clipboard comes back only if the queue's own write is still
  /// on it (nothing new was copied since); after a fresh paste, a moment later, so the app has
  /// read it first. `restoreNow`: the tap posts ⌘V right after, and it must paste the old one.
  func end(_ why: EndReason, restoreNow: Bool = false) {
    guard running else { return }
    idle?.cancel()
    finish?.cancel()
    let (items, wrote) = (saved, self.wrote)
    let willRestore =
      items != nil && Self.shouldRestore(current: Paster.pasteboard.changeCount, lastWrite: wrote)
    (running, collecting, saved, self.wrote, selected) = (false, false, nil, nil, 0)
    state = QueueState()
    changed(hud: false)
    if why != .exhausted && why != .pasteAll {
      hud("Queue done", willRestore ? "Clipboard put back" : nil)
    }
    guard willRestore, let items else { return }
    let pb = Paster.pasteboard  // the one the queue wrote, even if it's swapped meanwhile
    pendingRestore = { [weak self] in
      self?.pendingRestore = nil
      guard Self.shouldRestore(current: pb.changeCount, lastWrite: wrote) else { return }
      items.putBack(pb)  // marked as Kopumi's own: never captured
    }
    let wait = restoreNow ? 0 : max(0, 0.6 - (now() - wroteAt))
    if wait <= 0 { return pendingRestore?() ?? () }
    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
      MainActor.assumeIsolated { self.pendingRestore?() }
    }
  }

  /// The idle timer fired: ends the queue if nothing happened for the whole timeout.
  func checkIdle() {
    guard running,
      state.isIdle(now: now(), timeout: TimeInterval(Prefs.queueIdleSeconds))
    else { return }
    end(.idle)
  }

  /// After every change: the tap's flags, the badge, the idle timer, and the HUD.
  private func changed(hud show: Bool) {
    Self.isActive.store(running && !state.items.isEmpty, ordering: .relaxed)
    Self.isRunning.store(running, ordering: .relaxed)
    onBadge(running ? "\(state.remaining.count)" : nil)
    idle?.cancel()
    if running {
      let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.checkIdle() } }
      idle = work
      DispatchQueue.main.asyncAfter(
        deadline: .now() + TimeInterval(Prefs.queueIdleSeconds), execute: work)
    }
    if show {
      hud(Self.hud(pasted: state.cursor, total: state.items.count, next: state.peek?.clip), nil)
    }
  }

  private func hud(_ text: String, _ subtitle: String?) {
    lastHUD = subtitle.map { text + " · " + $0 } ?? text
    guard showHUD else { return }
    // an Undo still pending keeps its button: the queue line goes to the corner toast then
    if UndoCenter.shared.pending != nil {
      Toast.show(text: lastHUD ?? text, seconds: 2)
    } else {
      Toast.showAtCaret(text: text, subtitle: subtitle)
    }
  }

  // MARK: Pure helpers

  static let maxItems = 500

  /// Whether "Split into queue" makes 2+ items. Looks at the first 10k characters only: it runs on
  /// every panel render. ponytail: a first line over 10k with more lines after isn't offered.
  nonisolated static func canSplit(_ text: String) -> Bool {
    split(String(text.prefix(10_000))).count > 1
  }

  /// Restore only over the queue's own last write: a copy made since wins.
  nonisolated static func shouldRestore(current: Int, lastWrite: Int?) -> Bool {
    lastWrite == current
  }

  /// "Queue 2/5 · next: ‘Acme Corp…’"; a secret is never shown.
  static func hud(pasted: Int, total: Int, next: Clip?) -> String {
    guard let next else { return "Queue \(pasted)/\(total) · done" }
    return "Queue \(pasted)/\(total) · next: " + preview(next)
  }

  static func preview(_ clip: Clip) -> String {
    if clip.sensitive { return "•••• secret" }
    let label = clip.label
    return "‘" + (label.count > 24 ? label.prefix(24) + "…" : label) + "’"
  }

  /// Several lines (TSV/CSV rows): one item each. One tab-separated row: one item per cell.
  /// Blank lines are skipped.
  nonisolated static func split(_ text: String) -> [String] {
    let lines = text.split(whereSeparator: \.isNewline).map(String.init)
      .filter { !$0.allSatisfy(\.isWhitespace) }
    guard lines.count == 1, lines[0].contains("\t") else { return lines }
    return lines[0].split(separator: "\t").map(String.init)
      .filter { !$0.allSatisfy(\.isWhitespace) }
  }

  nonisolated static func joined(_ texts: [String], _ s: Separator) -> String {
    switch s {
    case .newline: texts.joined(separator: "\n")
    case .comma: texts.joined(separator: ", ")
    case .tab: texts.joined(separator: "\t")
    case .list: texts.map { "- " + $0 }.joined(separator: "\n")
    }
  }
}
