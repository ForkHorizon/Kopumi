// Panel state: search results, selection, and running clip actions.
import AppKit
import KopumiCore
import UniformTypeIdentifiers

@MainActor
final class PanelModel: ObservableObject {
  enum Focus { case clips, actions }

  @Published var query = "" {
    didSet { if query != oldValue, !resetting { queryChanged(oldValue) } }
  }
  /// `reset()` clears the query itself: no refresh of its own for that.
  private var resetting = false
  @Published private(set) var clips: [Clip] = []
  /// T17: where the meaning-only hits start, below the "Related" divider (= the keyword count once
  /// they merged; nil before). Keyword rows above it never move.
  @Published private(set) var relatedStart: Int?
  @Published var selection = 0 { didSet { if selection != oldValue { resetAction() } } }
  /// Copies still being stored: one blurred row each, never any text (it may be a secret).
  @Published private(set) var pending = 0
  @Published private(set) var shown = 0  // bumps on every show → refocus search field
  @Published var focus = Focus.clips
  @Published var actionSelection = 0
  /// Id of the clip or action under the mouse (hover feedback only; clicking selects).
  @Published var hovered: String?
  @Published private(set) var running: String?  // title of the action in flight
  @Published private(set) var result: String?
  @Published var error: String?  // set from extensions too (CloudPanel.swift)
  /// T28 (PanelResult.swift): how a result is shown (⇥), its diff and, without one, why. Only the
  /// newest action's result sets them (H5). `diffSource`: the clip's text while an edit runs.
  @Published var resultView = ResultView.result
  @Published var diff: Diff.Result?
  @Published var diffNote: String?
  var diffSource: String?
  var postPaste = true  // checks: false, a paste only writes the pasteboard (never ⌘V)
  var diffDelay = Duration.zero  // checks: holds a diff back while a test acts
  /// Snapshots: stands in for the CLI, so a rendered "running" state never starts a real one.
  var cloudSeam: (@Sendable (String) async throws -> String)?
  /// ⌥ held while the panel is open: the preview shows a secret's value (never the list or menu).
  @Published var peek = false
  @Published var plainTip = false  // T31: the one-time ⌥⇧⌘V tip in the hint bar
  /// Hold-to-cycle (T15): a step was taken with ⌘ held, so releasing ⌘ pastes `armedId`. The list
  /// is frozen meanwhile: late meaning-based results wait for `disarm()`.
  @Published private(set) var armed = false
  private(set) var armedId: String?
  private var deferredMerge: [Clip]?
  /// A copy was stored while armed: the list refreshes once the arm is gone.
  private var refreshOnDisarm = false
  /// A cloud action waiting for "send this text to the CLI?" confirmation. `escalated` = an
  /// on-device action too long for the on-device model: always asked, never remembered.
  @Published var consent: CloudSend?  // T29 (CloudPanel.swift)
  /// T29: the cloud run in flight, for the "leaves this Mac" line (with its newest stderr line).
  @Published var cloudRun: CloudRun?
  var target: NSRunningApplication?
  /// T24 (Suggest.swift): the suggested rows' reasons (empty query only); a password field: none.
  var whyById: [String: Suggestion.Why] = [:]
  var secureField = false
  @Published var filter = FilterState()  // T25: pills, implicit kind, facets (PanelFilters.swift)
  @Published var picked: [String] = []  // T30: multi-select, in pick order (QueuePanel.swift)
  @Published var md = MarkdownState()  // T32: ⌥M (MarkdownPanel.swift)
  @Published var justCopied = JustCopied()  // T34: a held ⌘C (ReplaceSelection.swift)
  @Published var note: ActionNote?  // T34: a QR code, a check's outcome (CopyActions.swift)
  var readEdit: @Sendable (EditTarget) -> EditTarget? = EditTarget.now  // checks swap it
  var demo: [Clip]?  // T35: the practice's clips, shown instead of history (Practice.swift)
  let trust = TrustCues()  // T19: app names/icons, the held modifier (TrustCues.swift)
  var close: () -> Void = {}
  var isOpen: () -> Bool = { false }
  /// A paste waiting for its picture to download (T14): progress 0…1 (nil until known), and
  /// `slow` once it has taken 8 s ("will paste when ready").
  @Published var download: (id: String, progress: Double?, slow: Bool)?  // set: snapshots
  private var downloadTask: Task<Void, Never>?
  /// Pictures from other devices not here yet, so their text isn't searchable (T14's footer).
  @Published private(set) var unread: [String] = []
  /// Decoded `meta.thumb`s of rows whose picture isn't here yet (≤ 256 px each).
  private var cloudThumbs: [String: NSImage] = [:]
  /// Pictures that landed since the panel opened: a thumbnail decoded meanwhile is stale.
  private var landed: Set<String> = []
  var openSettings: () -> Void = {}
  /// Pasteboard access: a banner and ghost rows while macOS blocks reading.
  var access: AccessGuard?
  let store: Store
  /// Deletes and AI pastes go through it (T18); checks swap in their own.
  var undoCenter = UndoCenter.shared
  let embedder: Embedder
  private var semanticTask: Task<Void, Never>?
  /// Own read-only connection. ponytail: a failed open stays nil (the file predates the panel).
  private lazy var index = try? VectorIndex(path: store.path, deviceId: store.deviceId)
  private var actionTask: Task<Void, Never>?
  /// Bumps on every action start: only the newest action may set a result.
  private(set) var actionGen = 0
  /// The clip the current result belongs to.
  private(set) var actionClip: String?
  /// Preview thumbnails by clip id (T13): bounded, decoded off the main thread.
  private let thumbs: NSCache<NSString, NSImage> = {
    let c = NSCache<NSString, NSImage>()
    c.countLimit = 20
    return c
  }()
  /// Loads in flight, and clips with nothing ImageIO can show (their text is shown instead).
  private var loading: Set<String> = []
  private(set) var noPicture: Set<String> = []
  /// Bumped when a thumbnail lands, so the preview redraws.
  @Published private(set) var thumbsLoaded = 0

  init(store: Store, embedder: Embedder) {
    self.store = store
    self.embedder = embedder
  }

  var selected: Clip? { clips.indices.contains(selection) ? clips[selection] : nil }
  var actions: [ClipAction] { demo == nil ? selected.map(ClipAction.available) ?? [] : [] }

  /// Reopens with an empty search. With a fresh `prewarmed` (T16) it only applies what the hold
  /// computed off the main thread: no database read here.
  func reset(prewarmed p: Prewarmed? = nil) {
    disarm()
    hovered = nil
    noPicture = []  // a picture still downloading then may be here at the next open
    cloudThumbs = [:]
    landed = []
    cancelDownload()  // reopened: the old paste is off (its download goes on in the background)
    if let p {
      unread = p.unread
      for (id, img) in p.thumbs where thumbs.object(forKey: id as NSString) == nil {
        thumbs.setObject(NSImage(cgImage: img, size: .zero), forKey: id as NSString)  // on main
      }
    } else {
      let missing = (try? store.missingBlobs(since: nowMs() - 7 * 86_400_000, limit: 100)) ?? []
      unread = missing.map(\.id)
    }
    resetFilters()  // T25: no pill survives a reopen
    picked = []
    md = MarkdownState()
    justCopied = JustCopied()
    resetting = true
    query = ""
    resetting = false
    refresh(prefetched: p?.clips, suggested: p?.suggested)
    shown += 1
    readWebHost()
    if let index {  // T17: load the vectors and the embedding models off the main thread
      Task.detached(priority: .userInitiated) { [embedder] in await index.warm(embedder) }
    }
  }

  /// ⌘⌫: deletes the selected clip here and, after the undo window, on other devices (T18).
  func deleteSelected() {
    guard demo == nil, let c = selected else { return }
    undoCenter.delete(id: c.id, store: store)
    refresh()
  }

  /// ⌘U: "Mark as secret" / "Not a secret" for the selected clip. Marking re-keys it (the old id
  /// is deleted on other devices), so the selection follows the new id.
  func toggleSecret() {
    guard demo == nil, let c = selected, let id = try? store.setSecret(id: c.id, !c.sensitive)
    else { return }
    Sync.shared?.kick()
    refresh()
    selection = clips.firstIndex { $0.id == id } ?? 0
  }

  /// ⌘P: pins (keeps at the top, never pruned) or unpins the selected clip; syncs.
  func togglePin() {
    guard demo == nil, let c = selected else { return }
    try? store.setPinned(id: c.id, !c.pinned)
    Sync.shared?.kick()
    refresh()
  }

  /// A slow copy started (+1) or got stored (-1). The stored clip replaces its placeholder, unless
  /// the user is in the middle of an action.
  func pendingChanged(_ delta: Int) {
    pending = max(0, pending + delta)
    guard delta < 0, focus == .clips, running == nil, result == nil, consent == nil else { return }
    if armed { refreshOnDisarm = true } else { refresh() }
  }

  /// Only whitespace changed: the same list. A trailing space fires a pending meaning search now.
  private func queryChanged(_ old: String) {
    guard SearchQuery(query) == SearchQuery(old) else { return refresh() }
    if semanticTask != nil { searchMeaning(typedQuery) }
  }

  /// Keyword hits show instantly; meaning-only hits append below them a moment later (T17).
  /// `prefetched`/`suggested`: the empty query's list and suggestions, already read (T16's prewarm).
  func refresh(prefetched: [Clip]? = nil, suggested: [Suggestion]? = nil) {
    deferredMerge = nil  // stale: this query's own merge follows
    refreshOnDisarm = false
    disarm()  // a new list (typing, delete, pin): the armed row may be gone
    let (q, keyword) = keywordHits(prefetched)  // T25: with the pills, or the implicit kind
    clips = arrange(keyword, q, suggested: suggested)  // T23 live code first, T24 suggestions
    relatedStart = nil
    selection = 0
    focus = .clips
    resetAction()
    searchMeaning(q)
  }

  /// Vector scoring runs in the `VectorIndex` actor; only the final live-row read is on main.
  private func searchMeaning(_ q: SearchQuery) {
    semanticTask?.cancel()
    semanticTask = nil
    guard demo == nil, q.text.count >= 3, let index else { return }
    let delay = Self.semanticDelay(query)
    let embedder = embedder
    semanticTask = Task {
      if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }  // debounce typing
      guard !Task.isCancelled else { return }
      let ids = await index.search(q.text, embedder: embedder, limit: 30)
      guard !Task.isCancelled else { return }
      semanticTask = nil
      mergeIn(Self.liveMeaning(ids: ids, store: store, q))
    }
  }

  /// Late meaning-only hits append below the rows on screen; nothing above moves, so ↩ pastes what
  /// is highlighted. While armed the list is frozen: the merge waits for `disarm()`.
  func mergeIn(_ meaning: [Clip]) {
    guard !armed else {
      deferredMerge = meaning
      return
    }
    guard relatedStart == nil else { return }  // one merge per list
    let keep = selected?.id
    (clips, relatedStart) = Self.mergeStable(keyword: clips, meaning: meaning)
    selection = keep.flatMap { id in clips.firstIndex { $0.id == id } } ?? 0
  }

  /// ⌘V / ⇧⌘V with ⌘ held: arm and move by `delta` (0 = arm on the current row). Stops at the
  /// ends with a haptic bump.
  func step(_ delta: Int) {
    guard !clips.isEmpty else { return }
    resetAction()  // ⌘ up pastes the clip, so no AI result or prompt may stay on screen
    focus = .clips
    let to = max(0, min(clips.count - 1, selection + delta))
    if delta != 0, to == selection {
      NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
    selection = to
    armedId = selected?.id
    armed = true
  }

  /// ⌘ released after a step: paste the armed clip by id, through the same path as ↩.
  func commit(forcePlain: Bool) {
    let id = armedId
    let wasArmed = armed && isOpen()
    // the panel closes: no refresh or merge may rebuild the list before the lookup
    (refreshOnDisarm, deferredMerge) = (false, nil)
    disarm()
    guard wasArmed, let i = clips.firstIndex(where: { $0.id == id }) else { return }
    paste(i, forcePlain: forcePlain)
  }

  /// Esc or any other key: releasing ⌘ no longer pastes. A merge that waited lands now.
  func disarm() {
    armed = false
    armedId = nil
    if refreshOnDisarm {
      refreshOnDisarm = false
      refresh()  // newer than any deferred merge
      return
    }
    if let m = deferredMerge {
      deferredMerge = nil
      mergeIn(m)
    }
  }

  func move(_ delta: Int) {
    if focus == .actions {
      actionSelection = max(0, min(actions.count - 1, actionSelection + delta))
    } else if !clips.isEmpty {
      selection = max(0, min(clips.count - 1, selection + delta))
    }
  }

  func toggleActions() {
    guard result == nil, running == nil, consent == nil else { return }
    focus = focus == .clips && !actions.isEmpty ? .actions : .clips
    actionSelection = 0
  }

  /// Esc: step back one level. Returns false when there's nothing to step back from (→ close).
  func back() -> Bool {
    if download != nil {  // the paste is off; the download itself goes on in the background
      cancelDownload()
      return true
    }
    if running != nil || result != nil || error != nil || consent != nil || note != nil {
      resetAction()
      return true
    }
    if focus == .actions, justCopied.id == nil {  // T34: opened on the actions, so Esc closes
      focus = .clips
      return true
    }
    return false
  }

  /// `quick`: ⌘1–9 / ⌥⌘1–9, never commented out (⌥⌘N is the original, T21).
  func paste(_ index: Int? = nil, forcePlain: Bool = false, quick: Bool = false) {
    let i = index ?? selection
    guard clips.indices.contains(i) else { return }
    if demo != nil { return pasteDemo(clips[i]) }
    let clip = (quick ? nil : commented(i, forcePlain: forcePlain)) ?? clips[i]  // T20: ⌥↩ badged
    cancelDownload()
    let blobs = (try? store.blobs(id: clip.id)) ?? []
    if clip.kind == .image, pictureData(blobs) == nil {
      fetchThenPaste(clip, forcePlain: forcePlain)
      return
    }
    let (out, outBlobs) =
      forcePlain
      ? (clip, blobs)
      : textOfPicture(clip).map { ($0, []) }  // T34: into a terminal
        ?? markdownPaste(clip, blobs)  // T32: ⌥M
    close()
    used(clip)  // T23: a code also goes within 60 s
    Paster.paste(
      out, blobs: outBlobs, target: target?.bundleIdentifier, forcePlain: forcePlain,
      post: postPaste)
    learn(clip, skips: true)  // T24, off the ⌘V path
  }

  /// Fetch-on-paste (T14): the panel stays open with a progress ring and pastes when the picture is
  /// here. After 8 s it says so; Esc gives up. Closed meanwhile, it still pastes, but only into the
  /// same app if it's still in front; otherwise the picture just goes on the pasteboard. Never a
  /// pasteboard promise: nothing blocks the target app while the picture downloads.
  private func fetchThenPaste(_ clip: Clip, forcePlain: Bool) {
    guard let fetcher = Sync.shared?.fetcher, Sync.shared?.account != nil else {
      error = "This picture hasn't downloaded, and sync is off."
      return
    }
    let id = clip.id
    let target = target
    // The sealed body is base64: ~4/3 of the picture (used when the relay sends no length).
    let estimate = clip.bytes.map { Int64($0) * 4 / 3 } ?? -1
    download = (id, nil, false)
    let started = Date()
    downloadTask = Task {
      let slow = Task {
        try? await Task.sleep(for: .seconds(Self.pasteDeadline))
        if !Task.isCancelled, download?.id == id { download?.slow = true }
      }
      defer { slow.cancel() }
      do {
        try await fetcher.fetchNow(id) { got, of in  // the Task holds self until it ends anyway
          let total = of > 0 ? of : estimate
          guard self.download?.id == id, total > 0 else { return }
          self.download?.progress = min(1, Double(got) / Double(total))
        }
      } catch {
        guard !Task.isCancelled, download?.id == id else { return }
        download = nil
        let why =
          (error as? BlobError) == .notFound
          ? "The other device hasn't uploaded it yet (or it expired)." : "Check the connection."
        if isOpen() {
          self.error = "Couldn't download this picture. " + why
        } else {
          Toast.show(text: "Couldn't download the picture")
        }
        return
      }
      guard !Task.isCancelled, download?.id == id else { return }
      download = nil
      let blobs = (try? store.blobs(id: id)) ?? []
      guard pictureData(blobs) != nil else {  // never an empty paste
        if isOpen() { self.error = "This picture is gone (deleted meanwhile)." }
        return
      }
      try? store.touch(id: id)
      // ⌘V only into the same app, and not after a minute: by then the user has moved on.
      let inFront =
        NSWorkspace.shared.frontmostApplication?.processIdentifier == target?.processIdentifier
        && Date().timeIntervalSince(started) < 60
      if isOpen() { close() }
      Paster.paste(
        clip, blobs: blobs, target: target?.bundleIdentifier, forcePlain: forcePlain, post: inFront)
      if !inFront { Toast.show(text: "Picture copied — paste with ⌘V") }
      if inFront { learn(clip, skips: false) }  // T24: a real paste; the list may have changed
    }
  }

  static let pasteDeadline = 8.0  // s before a paste says it will paste when ready

  func cancelDownload() {
    downloadTask?.cancel()
    downloadTask = nil
    download = nil
  }

  /// A row's thumbnail for a picture not here yet (`meta.thumb`), decoded off the main thread.
  func cloudThumb(_ clip: Clip) -> NSImage? {
    guard clip.cloud, let b64 = clip.thumb else { return nil }
    if let img = cloudThumbs[clip.id] { return img }
    guard !loading.contains("t:" + clip.id) else { return nil }
    loading.insert("t:" + clip.id)
    Task {
      let img = await Task.detached(priority: .userInitiated) { () -> NSImage? in
        Data(base64Encoded: b64).flatMap { ImagePipeline.thumbnail($0, maxPixel: 256) }
          .map { NSImage(cgImage: $0, size: .zero) }
      }.value
      loading.remove("t:" + clip.id)
      if let img { cloudThumbs[clip.id] = img }
      thumbsLoaded += 1
    }
    return nil
  }

  func runAction(_ index: Int? = nil) {
    if let index {
      actionSelection = index
      focus = .actions
    }
    guard let clip = selected, actions.indices.contains(actionSelection) else { return }
    let action = actions[actionSelection]
    if runSpecial(action, clip) { return }  // T30, T32, T34 (CopyActions.swift)
    guard let text = clip.text else { return }
    actionClip = clip.id
    diffSource = action.diffable ? text : nil
    switch action.engine {
    case .local(let transform):
      actionTask?.cancel()  // an earlier action's result (or diff) can't land over this one
      actionGen += 1
      (running, error) = (nil, nil)  // its task never clears them once cancelled
      clearResultView()
      if let r = action.id == ClipAction.linkId ? markdownLink(clip) : transform(text) {
        result = r
      } else {
        error = "Couldn't apply “\(action.title)” to this clip."
      }
    case .onDevice(let task):
      // Longer text may go to the cloud CLI, but only after asking every time (consent for this
      // action was given for on-device, not for the cloud). Never silently (T00 H6, T29).
      if text.count > OnDeviceAI.maxCharacters {
        guard CloudAI.isReady else {
          error = "Too long for on-device AI (\(text.count) characters). Enable a CLI or trim."
          return
        }
        askCloud(
          action, task: task, text: text,
          escalated:
            "Too long for on-device AI (\(text.count) characters). Send to \(CloudAI.name)?")
      } else {
        runOnDevice(action.title, task: task, text: text)
      }
    case .cloud(let task):
      askCloud(action, task: task, text: text)
    }
  }

  private func runOnDevice(_ title: String, task: String, text: String) {
    if let why = OnDeviceAI.unavailableReason {
      error = why
      return
    }
    start(title, describe: OnDeviceAI.describe) {
      try await OnDeviceAI.respond(
        instructions: OnDeviceAI.actionInstructions, prompt: task + "\n\nText:\n" + text)
    }
  }

  /// One cancellable action at a time; esc, a new selection or a new action cancels it (and kills
  /// a running CLI). A stale action's result never lands.
  func start(
    _ label: String, describe: @escaping (Error) -> String,
    _ work: @escaping @MainActor () async throws -> String
  ) {
    actionTask?.cancel()
    actionGen += 1
    let gen = actionGen
    actionClip = selected?.id
    let original = diffSource
    (running, result, error, cloudRun) = (label, nil, nil, nil)
    clearResultView()
    actionTask = Task {
      do {
        let r = try await work()
        guard gen == actionGen, !Task.isCancelled else { return }
        result = r
        if let original { showDiff(original, r, gen) }
      } catch {
        guard gen == actionGen, !Task.isCancelled else { return }
        self.error = describe(error)
      }
      running = nil
    }
  }

  func resetAction() {
    actionTask?.cancel()
    actionTask = nil
    running = nil
    result = nil
    error = nil
    consent = nil
    cloudRun = nil
    diffSource = nil
    clearResultView()
  }

  /// The preview picture if it's ready, else nil (and a load starts). Never decodes on the main
  /// thread: an ImageIO thumbnail at preview size, made in a detached task (T13). The neighbours of
  /// the selection are prefetched.
  func image(for clip: Clip) -> NSImage? {
    defer {
      for i in [selection - 1, selection + 1] where clips.indices.contains(i) { load(clips[i]) }
    }
    if let img = thumbs.object(forKey: clip.id as NSString) { return img }
    load(clip)
    return nil
  }

  /// Whether the preview shows a picture (or its placeholder) rather than the text.
  func hasPicture(_ clip: Clip) -> Bool {
    !noPicture.contains(clip.id)
      && (clip.kind == .image || (clip.kind == .files && Self.pictureFile(clip) != nil))
  }

  /// A files clip's first image or PDF.
  nonisolated static func pictureFile(_ clip: Clip) -> String? {
    (clip.text ?? "").split(separator: "\n").lazy.map(String.init).first {
      let t = UTType(filenameExtension: ($0 as NSString).pathExtension)
      return t?.conforms(to: .image) == true || t?.conforms(to: .pdf) == true
    }
  }

  /// Long side of a preview thumbnail in pixels: the preview pane at the screen's scale.
  static var thumbPixels: Int { Int(640 * (NSScreen.main?.backingScaleFactor ?? 2)) }

  private func load(_ clip: Clip) {
    let id = clip.id
    guard hasPicture(clip), !loading.contains(id), thumbs.object(forKey: id as NSString) == nil,
      !(clip.cloud && clip.thumb == nil)  // nothing to show until it downloads (T14)
    else { return }
    loading.insert(id)
    let file = clip.kind == .files ? Self.pictureFile(clip) : nil
    let px = Self.thumbPixels
    let capturer = Capturer.shared
    let store = store
    Task {
      // The blob is read on the Capturer's connection; checks and snapshots have none: main store.
      var data: Data?
      if clip.kind == .image, let capturer {
        data = await capturer.picture(id: id)
      } else if clip.kind == .image {
        data = pictureData((try? store.blobs(id: id)) ?? [])
      }
      // Not downloaded yet: the sealed thumbnail until it lands (blobLanded reloads it, T14).
      var fromThumb = false
      if data == nil, clip.cloud {
        data = clip.thumb.flatMap { Data(base64Encoded: $0) }
        fromThumb = data != nil
      }
      let ext = file.map { ($0 as NSString).pathExtension } ?? ""
      let isPDF = UTType(filenameExtension: ext)?.conforms(to: .pdf) == true
      let img = await Task.detached(priority: .userInitiated) { [data] () -> NSImage? in
        if let file, isPDF { return NSImage(contentsOfFile: file) }  // first page, as vectors
        var thumb: CGImage?
        if let data {
          thumb = ImagePipeline.thumbnail(data, maxPixel: px)
        } else if let file {
          thumb = ImagePipeline.thumbnail(URL(fileURLWithPath: file), maxPixel: px)
        }
        return thumb.map { NSImage(cgImage: $0, size: .zero) }
      }.value
      loading.remove(id)
      // The picture landed while its thumbnail was decoding: don't keep the small one.
      let stale = fromThumb && landed.contains(id)
      if let img, !stale {
        thumbs.setObject(img, forKey: id as NSString)
      } else if img == nil {
        noPicture.insert(id)
      }
      thumbsLoaded += 1
    }
  }

  /// A picture downloaded (T14): its preview loads again, in full.
  func blobLanded(_ id: String) {
    thumbs.removeObject(forKey: id as NSString)
    noPicture.remove(id)
    unread.removeAll { $0 == id }
    landed.insert(id)
    if let i = clips.firstIndex(where: { $0.id == id }) { clips[i].cloud = false }
    thumbsLoaded += 1
  }

  /// T34: a code found in a picture the enricher hasn't read yet.
  func markQR(_ id: String) {
    if let i = clips.firstIndex(where: { $0.id == id }) { clips[i].hasQR = true }
  }

  /// Preview loads in flight (snapshots render once they're in).
  var thumbsLoading: Bool { !loading.isEmpty }
}
