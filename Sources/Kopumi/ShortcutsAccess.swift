// A8: what the Shortcuts actions (Shortcuts.swift) may read, save and log.
import Foundation
import KopumiCore

enum ShortcutsError: Error, CustomLocalizedStringResourceConvertible {
  case off, tooSlow, notSaved, notRunning

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .off: "Turn on Shortcuts access in Kopumi's Settings."
    case .tooSlow: "This took too long. Ask for fewer clips."
    case .notSaved: "Kopumi couldn't save this text."
    case .notRunning: "Kopumi is still starting. Try again in a few seconds."
    }
  }
}

/// What the actions do, without the Shortcuts app. Off the main thread, on its own read-only
/// connection, opened at the first read.
actor ShortcutsAccess {
  static let client = "Shortcuts"
  static let sourceApp = "shortcuts"
  /// An action must answer within 30 s.
  private static let seconds = 20.0

  @MainActor private static var shared: ShortcutsAccess?
  private static let notRunning: @MainActor @Sendable () throws -> ShortcutsAccess = {
    throw ShortcutsError.notRunning
  }
  /// Makes `shared` at the first action, for a copy that is about to leave (HandOver.swift).
  @MainActor static var open = notRunning
  @MainActor static var wait = HandOverWait(now: 0)

  private let capturer: Capturer
  private let allowed: @Sendable () -> Bool
  private let scope: @Sendable () -> AgentScope
  private let onRead, onSaved: @MainActor @Sendable () -> Void
  private var opened: Store?

  init(
    capturer: Capturer, allowed: @escaping @Sendable () -> Bool = { Prefs.shortcutsAccess },
    scope: @escaping @Sendable () -> AgentScope = { .current },
    onRead: @escaping @MainActor @Sendable () -> Void,
    onSaved: @escaping @MainActor @Sendable () -> Void
  ) {
    (self.capturer, self.allowed, self.scope) = (capturer, allowed, scope)
    (self.onRead, self.onSaved) = (onRead, onSaved)
  }

  /// The app's own (main.swift).
  @MainActor static func start(
    capturer: Capturer, onSaved: @escaping @MainActor @Sendable () -> Void
  ) {
    AppNames.cache.withLock { $0[sourceApp] = client }  // no app has this id
    shared = ShortcutsAccess(
      capturer: capturer, onRead: { AgentAccess.shared.shortcutRead() }, onSaved: onSaved)
  }

  /// Every action goes through here.
  @MainActor static func run<T: Sendable>(
    _ action: @Sendable (ShortcutsAccess) async throws -> T
  ) async throws -> T {
    wait.began()
    defer { wait.ended(now: ProcessInfo.processInfo.systemUptime) }
    let access = try shared ?? open()
    shared = access
    return try await action(access)
  }

  @MainActor static func close() {
    shared = nil
    open = notRunning
  }

  func recent(n: Int) async throws -> [String] {
    try await read("recent", AgentDesk.summary(["n": n]), nil, limit: min(max(n, 1), 50))
  }

  func find(_ query: String, n: Int) async throws -> [String] {
    let args = AgentDesk.summary(["query": query, "limit": n])
    return try await read("search", args, SearchQuery(query), limit: min(max(n, 1), 30))
  }

  /// Like a copy, but the clipboard stays as it is. Works while Kopumi is paused: that is for what
  /// Kopumi does by itself.
  func save(_ text: String) async throws {
    let copy = PasteSnapshot(
      changeCount: 0, sourceApp: Self.sourceApp, payload: .text(text, rich: []))
    guard !text.allSatisfy(\.isWhitespace), await capturer.ingest(copy) != nil else {
      throw ShortcutsError.notSaved
    }
    await onSaved()
  }

  /// `q`: nil for the newest.
  private func read(_ tool: String, _ args: String, _ q: SearchQuery?, limit: Int) async throws
    -> [String]
  {
    let scope = scope()
    let result: Result<[String], Error>
    if !allowed() {
      result = .failure(ShortcutsError.off)
    } else if scope.paused {
      result = .success([])
    } else {
      result = Result { try texts(q, scope, limit: limit) }
    }
    let served = scope.paused ? nil : try? result.get().count  // nil: nothing was read
    await capturer.logAgent(client: Self.client, tool: tool, args: args, count: served)
    if served != nil { await onRead() }
    return try result.get()
  }

  private func texts(_ query: SearchQuery?, _ scope: AgentScope, limit: Int) throws -> [String] {
    let store = try connection()
    let q = query ?? SearchQuery("")
    var clips = try store.search(q, limit: AgentDesk.readAhead).filter {
      // ponytail: a text over 1 MB is left out; cleaning it of secrets takes seconds per megabyte
      $0.kind != .image && $0.kind != .files && ($0.text?.utf8.count ?? 0) <= AgentDesk.searchChars
    }
    if query == nil { clips.sort { $0.lastUsedAt > $1.lastUsedAt } }  // pins come first
    let reader = ScopedReader(store: store, scope: scope, seconds: Self.seconds)
    let (items, late) = try reader.items(clips, q, limit: limit)
    if late { throw ShortcutsError.tooSlow }
    return items.map(\.text)
  }

  private func connection() throws -> Store {
    if let opened { return opened }
    let store = try Store(
      path: capturer.store.path, deviceId: capturer.store.deviceId, readOnly: true)
    store.forbidMain = true
    opened = store
    return store
  }
}
