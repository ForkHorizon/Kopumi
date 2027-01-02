// T45: which agents may use Kopumi: consent at the first call, "Always" and "Deny" kept, the
// prompt, and switching the server on and off. The Settings section is in AgentSettings.swift.
import AppKit
import KopumiCore
import SwiftUI

/// An agent as consent knows it: the name it gives, with who signed its program (so an update isn't
/// a new agent) or, unsigned, where the program is.
struct AgentClient: Sendable, Equatable {
  var name: String
  var peer: AgentPeer
  var key: String { name + "\n" + (peer.team.map { "team:" + $0 } ?? peer.agent) }
}

/// Pure: who was asked, what the user said.
struct AgentConsent {
  enum Answer: String, Codable { case always, deny }
  enum Verdict: Equatable { case allowed, denied, waiting }
  struct Known: Codable, Equatable {
    var name: String
    var agent: String
    var proxy: String
    var lastAt: Int64
    var answer: Answer?
  }

  var known: [String: Known] = [:]
  /// "Allow for session": the client's key by connection, until that closes.
  private(set) var sessions: [Int: String] = [:]
  /// The question on screen, one at a time.
  private(set) var asking: (client: AgentClient, conn: Int?)?

  mutating func verdict(_ c: AgentClient, conn: Int, now: Int64) -> Verdict {
    known[c.key] = Known(
      name: c.name, agent: c.peer.agent, proxy: c.peer.proxy, lastAt: now,
      answer: known[c.key]?.answer)
    switch known[c.key]?.answer {
    case .deny?: return .denied
    case .always?: return .allowed
    case nil: return sessions[conn] == c.key ? .allowed : .waiting
    }
  }

  /// True: show the question now. False: one is on screen already.
  mutating func ask(_ c: AgentClient, conn: Int) -> Bool {
    guard asking == nil else { return false }
    asking = (c, conn)
    return true
  }

  /// `forSession` or an answer to keep; neither: the question went away unanswered.
  mutating func answered(_ a: Answer?, forSession: Bool = false) {
    guard let (c, conn) = asking else { return }
    asking = nil
    if forSession, let conn { sessions[conn] = c.key }
    if let a { set(c.key, a) }
  }

  /// From Settings too. Deny (Revoke) also ends the running sessions.
  mutating func set(_ key: String, _ a: Answer) {
    known[key]?.answer = a
    if a == .deny { sessions = sessions.filter { $0.value != key } }
  }

  mutating func forget(_ key: String) {
    known[key] = nil
    sessions = sessions.filter { $0.value != key }
  }

  mutating func closed(_ conn: Int) {
    sessions[conn] = nil
    if asking?.conn == conn { asking?.conn = nil }  // nothing left to allow "for session"
  }
}

@MainActor
final class AgentAccess: ObservableObject {
  static let shared = AgentAccess(defaults: .standard)
  private static let clientsKey = "agentClients"

  @Published private(set) var consent = AgentConsent()
  @Published private(set) var problem: String?
  /// A8: reads by Shortcuts, which has no entry in `consent`: Settings reads its log again.
  @Published private(set) var shortcutReads = 0
  private let defaults: UserDefaults
  private var server: AgentServer?
  private var makeServer: () throws -> AgentServer? = { nil }
  /// Set by the app: the menu-bar dot, and enrichment and sync of an added clip.
  var onServed: @MainActor () -> Void = AgentDot.show
  var onAdded: @MainActor () -> Void = {}
  /// Shows the question or an offer; false: something else is being asked. Checks swap them.
  var showQuestion:
    @MainActor (AgentClient, @escaping (AgentConsent.Answer?, Bool) -> Void) -> Bool = AgentHUD.ask
  var showOffer: @MainActor (Clip, String) -> Bool = AgentHUD.offer

  init(defaults: UserDefaults) {
    self.defaults = defaults
    if let d = defaults.data(forKey: Self.clientsKey),
      let known = try? JSONDecoder().decode([String: AgentConsent.Known].self, from: d)
    {
      consent.known = known
    }
  }

  /// Nothing is opened until the switch is on.
  func attach(_ make: @escaping () throws -> AgentServer?) {
    makeServer = make
    apply()
  }

  /// Follows the Settings switch.
  func apply() {
    guard Prefs.agentAccess else {
      server?.stop()
      server = nil
      return
    }
    do {
      server = try server ?? makeServer()
      try server?.start()
      problem = nil
    } catch {
      problem = error.localizedDescription
    }
  }

  func verdict(_ c: AgentClient, conn: Int, now: Int64) -> AgentConsent.Verdict {
    let v = consent.verdict(c, conn: conn, now: now)
    save()
    if v == .waiting, consent.ask(c, conn: conn) {
      let shown = showQuestion(c) { [weak self] answer, session in
        self?.consent.answered(answer, forSession: session)
        self?.save()
      }
      if !shown { consent.answered(nil) }
    }
    return v
  }

  func shortcutRead() {
    shortcutReads += 1
    onServed()
  }

  func closed(_ conn: Int) { consent.closed(conn) }
  func offer(_ clip: Clip, from client: String) -> Bool { showOffer(clip, client) }

  func set(_ key: String, _ a: AgentConsent.Answer) {
    consent.set(key, a)
    save()
  }

  func forget(_ key: String) {
    consent.forget(key)
    save()
  }

  private func save() {
    defaults.set(try? JSONEncoder().encode(consent.known), forKey: Self.clientsKey)
  }
}

/// The app's own (main.swift): its history, its search models, its sync.
@MainActor func startAgentAccess() {
  AgentAccess.shared.onAdded = {
    enricher.kick()
    sync.kick()
  }
  AgentAccess.shared.attach {
    let desk = try AgentDesk(
      path: store.path, capturer: capturer, embedder: embedder, access: .shared)
    return AgentServer(path: agentSocketPath, desk: desk)
  }
}
