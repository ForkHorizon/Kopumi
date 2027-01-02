// A4: saved searches. ⌘D in the panel saves what is searched (pills and typed words) under a name; ⌃1–9
// or a click opens it. Only the query is stored, so the list is always what matches now.
import AppKit
import KopumiCore
import SwiftUI

struct SavedSearch: Codable, Equatable {
  static let limit = 9  // one key each
  static let nameLimit = 32

  var name: String
  var query: String

  static func list(_ json: String) -> [SavedSearch] {
    (try? JSONDecoder().decode([SavedSearch].self, from: Data(json.utf8))) ?? []
  }
}

/// On this Mac only, never synced: `app:` names are this Mac's. Clear History leaves them.
@MainActor
extension Prefs {
  static let savedSearchesKey = "savedSearches"  // JSON, in the user's order
  static var savedDefaults = UserDefaults.standard  // checks swap in their own

  static var savedSearches: [SavedSearch] {
    get { SavedSearch.list(savedDefaults.string(forKey: savedSearchesKey) ?? "") }
    set {
      guard let json = try? JSONEncoder().encode(newValue) else { return }
      savedDefaults.set(String(decoding: json, as: UTF8.self), forKey: savedSearchesKey)
    }
  }
}

extension PinState {
  /// The name being typed for the current search, and why it wasn't saved.
  struct NewSearch: Equatable {
    var name = ""
    var note: String?
  }
}

/// A saved query as the panel shows it: one pill per filter, and the other words as typed.
func searchParts(_ saved: String) -> (pills: [FilterSuggestion], words: String) {
  var pills: [FilterSuggestion] = []
  var words: [Substring] = []
  for word in saved.split(whereSeparator: \.isWhitespace) {
    guard let pill = filterPill(String(word)) else {
      words.append(word)
      continue
    }
    pills.removeAll { $0.token == pill.token }  // the last one wins, as in the grammar
    pills.append(pill)
  }
  return (pills, words.joined(separator: " "))
}

/// The pill for one filter word of the grammar; nil: a word to search for (or a `;name`).
private func filterPill(_ word: String) -> FilterSuggestion? {
  let q = SearchQuery(word)
  guard q.text.isEmpty, !q.named else { return nil }
  let app = (q.app ?? q.notApp).map { "App: \(AppNames.name($0) ?? $0)" }
  let kind = (q.kind ?? q.notKinds.first).map { "Type: \($0.label)" }
  let from = (q.from ?? q.notFrom).map { "From: \($0)" }
  let day = (q.day ?? q.notDay)?.rawValue.capitalized
  let label = app ?? kind ?? from ?? day ?? "Pinned"
  let token = word.lowercased()
  guard token.hasPrefix("-") else { return .init(label: label, token: plain(token)) }
  return .init(
    label: "Not " + label.prefix(1).lowercased() + label.dropFirst(),
    token: "-" + plain(String(token.dropFirst())))
}

/// `is:today` is `today`, the token ⌃T looks for.
private func plain(_ token: String) -> String {
  token.hasPrefix("is:") ? String(token.dropFirst(3)) : token
}

extension PanelModel {
  /// What is searched, as one query: the pills, then the typed text.
  var searched: String {
    (filter.pills.map(\.token) + query.split(whereSeparator: \.isWhitespace).map(String.init))
      .joined(separator: " ")
  }

  /// The search field's text: the query, or the name while one is typed.
  var fieldText: String {
    get { pin.naming?.name ?? query }
    set {
      if pin.naming == nil {
        query = newValue
      } else if newValue != pin.naming?.name {
        pin.naming = .init(name: newValue)
      }
    }
  }

  /// The chips under the search field: only while nothing is searched.
  var savedRow: [SavedSearch] {
    demo == nil && query.isEmpty && filter.pills.isEmpty ? filter.saved : []
  }

  var saveHint: [(String, String)] { searched.isEmpty ? [] : [("⌘D", "Save search")] }

  /// ⌃1–9, by the digit row's keys, so on any layout. Nothing while another field has the keyboard.
  func savedKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
    guard let n = Self.digitRow.firstIndex(of: code),
      flags.intersection([.command, .option, .shift, .control]) == .control
    else { return false }
    if field == .search { applySaved(n) }
    return true
  }

  /// Opens saved search `n`; the one that is open already is cleared.
  func applySaved(_ n: Int) {
    guard demo == nil, !typesText, filter.saved.indices.contains(n) else { return }
    var (pills, words) = searchParts(filter.saved[n].query)
    if filter.pills.map(\.token) == pills.map(\.token), query == words { (pills, words) = ([], "") }
    (filter.pills, filter.autoOff) = (pills, false)
    resetting = true  // one refresh, for both
    query = words
    resetting = false
    refresh()
  }

  /// ⌘D: the search field asks for a name. Nothing searched, or something else is on screen: nothing.
  func startSaveSearch() {
    guard demo == nil, focus == .clips, !typesText, running == nil, result == nil, consent == nil,
      !searched.isEmpty
    else { return }
    disarm()
    resetAction()
    pin.naming = .init()
  }

  /// ↩: saves the search. The same name replaces; without a name, or when full, the field stays.
  func saveSearch() {
    guard let typed = pin.naming?.name.prefix(SavedSearch.nameLimit) else { return }
    let new = SavedSearch(
      name: typed.trimmingCharacters(in: .whitespacesAndNewlines), query: searched)
    guard !new.name.isEmpty else { return }
    var all = Prefs.savedSearches
    if let i = all.firstIndex(where: { $0.name == new.name }) {
      all[i] = new
    } else if all.count < SavedSearch.limit {
      all.append(new)
    } else {
      pin.naming?.note =
        "\(SavedSearch.limit) searches are saved already. Delete one, or type its name to replace it."
      return
    }
    (Prefs.savedSearches, filter.saved) = (all, all)
    pin.naming = nil
  }

  func deleteSaved(_ name: String) {
    Prefs.savedSearches.removeAll { $0.name == name }
    filter.saved = Prefs.savedSearches
  }

  /// Keys while a search is named: true: done here; false: typed; nil: not naming, or Esc.
  func namingKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool? {
    guard pin.naming != nil, code != 53 else { return nil }
    switch code {
    case 36, 76: saveSearch()
    case 48: break  // ⇥ would take the keyboard out of the field
    default: return false
    }
    return true
  }
}

/// "⌃1 Safari links  ⌃2 Work": one quiet line; more than fit scroll sideways.
struct SavedRow: View {
  @ObservedObject var model: PanelModel

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 16) {
        ForEach(Array(model.savedRow.enumerated()), id: \.element.name) { i, s in
          Button {
            model.applySaved(i)
          } label: {
            HStack(spacing: 5) {
              Text("⌃\(i + 1)").fontWeight(.medium)
              Text(s.name).foregroundStyle(Theme.muted)
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .help(s.query)
          .accessibilityLabel("Saved search \(s.name)")
          .contextMenu { Button("Delete") { model.deleteSaved(s.name) } }
        }
      }
      .font(.system(size: 12)).lineLimit(1).fixedSize()
    }
    .scrollIndicators(.never)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// Settings → General. Follows what the panel saves meanwhile.
struct SavedSearchRows: View {
  @AppStorage(Prefs.savedSearchesKey, store: Prefs.savedDefaults) private var json = ""

  var body: some View {
    LabeledContent("Saved searches", value: "⌘D in the panel saves one, ⌃1–9 opens it")
    ForEach(SavedSearch.list(json), id: \.name) { s in
      LabeledContent {
        Button("Remove") { Prefs.savedSearches.removeAll { $0.name == s.name } }
          .accessibilityLabel("Remove \(s.name)")
      } label: {
        Text(s.name)
        Text(s.query)
      }
    }
  }
}
