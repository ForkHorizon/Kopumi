// T25: the panel's filter pills, ghost suggestion row, ⌃P/⌃T toggles and implicit kind
// (grammar: Search.swift, protocol/SEARCH.md).
import KopumiCore
import SwiftUI

/// Filters accepted as pills, the implicit kind, and the facets read when the panel opened.
struct FilterState {
  var pills: [FilterSuggestion] = []  // label without the count; token as typed
  /// The whole query is a kind word ("images") with no word hits: that kind is searched instead.
  var auto: ClipKind?
  /// The user removed the auto pill: not again until the query is cleared.
  var autoOff = false
  var facets = Facets()
  var saved: [SavedSearch] = []  // A4, read when the panel opened
  /// `Store.version` when they were last asked for.
  var facetsVersion = -1
}

extension PanelModel {
  /// What is searched: the pills, then the typed text (typed operators work too).
  var typedQuery: SearchQuery {
    SearchQuery(searched)
  }

  /// The keyword search (`prefetched`: the empty query's list, read already), or the implicit kind
  /// (SEARCH.md): only for a whole-query kind word with no word hits, and only when that kind has
  /// rows. Returns the query searched and its rows.
  func keywordHits(_ prefetched: [Clip]?) -> (SearchQuery, [Clip]) {
    let q = typedQuery
    if let demo { return (q, demoHits(demo)) }  // T35
    let keyword =
      prefetched
      ?? Latency.measure("keystrokeToResults") { (try? store.search(q, limit: 50)) ?? [] }
    filter.auto = nil
    if query.allSatisfy(\.isWhitespace) { filter.autoOff = false }
    // never over a type: pill: it would contradict the pill on screen
    guard keyword.isEmpty, q.kind == nil, !filter.autoOff, let k = SearchQuery.implicitKind(query)
    else {
      return (q, keyword)
    }
    var kq = q
    kq.text = ""
    kq.kind = k
    let hits = (try? store.search(kq, limit: 50)) ?? []
    if hits.isEmpty { return (q, keyword) }
    filter.auto = k
    return (kq, hits)
  }

  /// The ghost row: filters for the token being typed (none after a space, or off the list).
  var ghost: [FilterSuggestion] {
    guard demo == nil, focus == .clips, running == nil, result == nil, consent == nil,
      filter.auto == nil, pin.naming == nil, let last = query.last, !last.isWhitespace
    else { return [] }
    let token = query.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
    return filterSuggestions(token, filter.facets)
  }

  /// ⇥ while the ghost row shows: its first filter becomes a pill, replacing the typed token.
  func acceptGhost() -> Bool {
    guard let s = ghost.first else { return false }
    let label = s.label.replacing(/\ \(\d+\)$/, with: "")
    if !filter.pills.contains(where: { $0.token == s.token }) {
      filter.pills.append(FilterSuggestion(label: label, token: s.token))
    }
    query = query.split(whereSeparator: \.isWhitespace).dropLast().joined(separator: " ")
    return true
  }

  /// ⌃P / ⌃T: the Pinned / Today pill on or off, with any query.
  func togglePill(_ token: String) {
    if let i = filter.pills.firstIndex(where: { $0.token == token }) {
      filter.pills.remove(at: i)
    } else {
      filter.pills.append(FilterSuggestion(label: token.capitalized, token: token))
    }
    refresh()
  }

  /// A click on a pill removes it; on the auto pill, the word search comes back.
  func removePill(_ token: String?) {
    if let token { filter.pills.removeAll { $0.token == token } } else { filter.autoOff = true }
    refresh()
  }

  /// ⌫ (no ⌘): drops the auto pill, or the last pill when the field is empty. false: typed.
  func backspace() -> Bool {
    guard filter.auto != nil || (query.isEmpty && !filter.pills.isEmpty) else { return false }
    removePill(filter.auto == nil ? filter.pills.last?.token : nil)
    return true
  }

  func resetFilters() {
    // the old counts until the new ones land
    filter = FilterState(facets: filter.facets, saved: Prefs.savedSearches)
    loadFacets()
  }

  /// The counts follow what changed since (P-18: a copy, a delete, a pin while the panel is open).
  func freshenFacets() {
    if demo == nil, filter.facetsVersion != Store.version.load(ordering: .acquiring) {
      loadFacets()
    }
  }

  /// Read on a read-only connection off the main thread, once per open or change (not per keystroke).
  /// Also resolves every source app's name, so a typed `app:` finds `AppNames` warm.
  func loadFacets() {
    let (path, device) = (store.path, store.deviceId)
    let version = Store.version.load(ordering: .acquiring)
    filter.facetsVersion = version
    Task.detached(priority: .utility) { [weak self] in
      guard let r = try? Store(path: path, deviceId: device, readOnly: true),
        let f = try? r.facets()
      else { return }
      _ = try? r.appIds(named: "")
      await MainActor.run {
        // a newer read is on its way: its counts win
        if let self, self.filter.facetsVersion == version { self.filter.facets = f }
      }
    }
  }
}

/// The search field with its pills and hint. While a search is being named (A4) the same field
/// holds the name, so the keyboard stays in it.
struct SearchField: View {
  @ObservedObject var model: PanelModel
  let field: FocusState<PanelField?>.Binding

  var body: some View {
    let naming = model.pin.naming != nil
    if naming {
      Image(systemName: "bookmark").fontWeight(.light)
    } else {
      FilterPills(model: model)
    }
    TextField(
      naming ? "Name this search" : "Search by words or meaning", text: $model.fieldText
    )
    .textFieldStyle(.plain).font(.system(size: 17))
    .focused(field, equals: .search)
    // not when it's set: the field would go on showing the rest
    .onChange(of: model.pin.naming?.name) { _, name in
      guard let name, name.count > SavedSearch.nameLimit else { return }
      model.fieldText = String(name.prefix(SavedSearch.nameLimit))
    }
    if !naming { FilterHint(model: model) }
  }
}

/// The magnifier and the accepted pills, before the search field.
struct FilterPills: View {
  @ObservedObject var model: PanelModel

  var body: some View {
    Image(systemName: "magnifyingglass").fontWeight(.light)
    ForEach(model.filter.pills, id: \.token) { p in pill(p.label, token: p.token) }
    if let k = model.filter.auto { pill("\(k.label) · auto", token: nil) }
  }

  private func pill(_ label: String, token: String?) -> some View {
    Button {
      model.removePill(token)
    } label: {
      HStack(spacing: 4) {
        Text(label)
        Image(systemName: "xmark").font(.system(size: 8, weight: .semibold))
      }
      .font(.system(size: 12)).lineLimit(1).fixedSize()
      .padding(.horizontal, 8).padding(.vertical, 3)
      .background(Theme.hairline, in: .capsule)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Remove filter \(label)")
    .help(
      token == nil ? "Searched by kind: no clip has these words. Click or ⌫ to undo." : "Remove")
  }
}

/// The short grammar hint, only while no filter is on.
struct FilterHint: View {
  @ObservedObject var model: PanelModel

  var body: some View {
    if model.demo == nil, model.filter.pills.isEmpty, model.filter.auto == nil {
      Text("type:  app:  from:  today  week  pinned  ;name").font(.system(size: 11))
        .foregroundStyle(Theme.muted)
    }
  }
}

/// One line under the search field: "⇥ App: Safari (42)", then the other matches, muted; without
/// any, the saved searches (A4); then the field's rule.
struct GhostRow: View {
  @ObservedObject var model: PanelModel

  var body: some View {
    let g = model.ghost
    if let first = g.first {
      HStack(spacing: 10) {
        Text("⇥").fontWeight(.medium)
        Text(first.label)
        Text(g.dropFirst().map(\.label).joined(separator: "   ")).foregroundStyle(Theme.muted)
      }
      .font(.system(size: 12)).lineLimit(1)
      .frame(maxWidth: .infinity, alignment: .leading)
    } else if let naming = model.pin.naming {
      Text(naming.note ?? model.searched).font(.system(size: 12)).lineLimit(1)
        .foregroundStyle(naming.note == nil ? Theme.muted : Theme.warn)
        .frame(maxWidth: .infinity, alignment: .leading)
    } else if !model.savedRow.isEmpty {
      SavedRow(model: model)
    }
    Theme.hairline.frame(height: 1)
  }
}
