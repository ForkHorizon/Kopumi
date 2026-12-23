// SwiftUI views for the Cmd+V panel: search, clip list, preview, actions.
import SwiftUI

/// Monochrome palette: flat surface, ink, muted ink, hairlines. Inverts in dark mode.
enum Theme {
  static let surface = dynamic(
    NSColor(srgbRed: 0.925, green: 0.93, blue: 0.94, alpha: 1),
    NSColor(srgbRed: 0.085, green: 0.09, blue: 0.1, alpha: 1))
  static let ink = dynamic(NSColor(white: 0.07, alpha: 1), NSColor(white: 0.94, alpha: 1))
  static let muted = dynamic(NSColor(white: 0.46, alpha: 1), NSColor(white: 0.58, alpha: 1))
  static let hairline = dynamic(NSColor(white: 0, alpha: 0.13), NSColor(white: 1, alpha: 0.14))
  /// T20: amber, the one colour outside the monochrome palette (risk badge, T29 custom-CLI warning).
  static let warn = dynamic(
    NSColor(srgbRed: 0.96, green: 0.65, blue: 0.14, alpha: 1),
    NSColor(srgbRed: 0.98, green: 0.72, blue: 0.25, alpha: 1))
  /// T28's diff (always with strikethrough / underline too): darker in light mode for contrast.
  static let removed = dynamic(.systemRed.blended(withFraction: 0.25, of: .black)!, .systemRed)
  static let added = dynamic(.systemGreen.blended(withFraction: 0.4, of: .black)!, .systemGreen)

  private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
    Color(
      nsColor: NSColor(name: nil) {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
      })
  }
}

struct PanelView: View {
  @ObservedObject var model: PanelModel
  @ObservedObject private var trust: TrustCues  // T19: redraws when an app icon or name lands
  @FocusState private var searchFocused: Bool

  init(model: PanelModel) {
    self.model = model
    trust = model.trust
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      search
      if let access = model.access { AccessBanner(access: access) }
      // Clips on the left; on the right the preview takes the spare height and the actions sit
      // below it, scrolling once they'd need more than ~45% of the height.
      GeometryReader { geo in
        HStack(alignment: .top, spacing: 0) {
          list.frame(width: min(max(geo.size.width * 0.42, 240), 380))
          Theme.hairline.frame(width: 1).padding(.horizontal, 20)
          VStack(alignment: .leading, spacing: 0) {
            detail.frame(
              maxWidth: .infinity, minHeight: 80, maxHeight: .infinity, alignment: .topLeading)
            if !model.actions.isEmpty {
              Theme.hairline.frame(height: 1).padding(.vertical, 14)
              // ponytail: height from the row count (~27 pt a row + the label); exact enough, and
              // ViewThatFits switches to scrolling whenever the rows don't fit.
              ActionList(model: model).frame(
                height: min(CGFloat(model.actions.count) * 27 + 30, geo.size.height * 0.45),
                alignment: .top)
            }
          }
        }
      }
      hints
    }
    .padding(22)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .foregroundStyle(Theme.ink)
    .background(Theme.surface, in: .rect(cornerRadius: 8))
    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline))
    #if DEBUG
      .overlay(alignment: .bottomTrailing) { latencyOverlay }
    #endif
    .onAppear { searchFocused = true }
    .onChange(of: model.shown) { searchFocused = true }
  }

  #if DEBUG
    /// T16, debug builds only: the last measured intervals in ms. Only after a real show (never in
    /// `--snapshot`), redrawn with the panel.
    @ViewBuilder private var latencyOverlay: some View {
      if Latency.last["show"] != nil {
        Text(Latency.summary).font(.system(size: 9, design: .monospaced))
          .foregroundStyle(Theme.muted).padding(4)
      }
    }
  #endif

  private var search: some View {
    VStack(spacing: 10) {
      HStack(spacing: 10) {
        FilterPills(model: model)  // T25: the magnifier, then the pills
        TextField("Search by words or meaning", text: $model.query)
          .textFieldStyle(.plain).font(.system(size: 17))
          .focused($searchFocused)
        FilterHint(model: model)
        targetIcon
        Button(action: model.openSettings) { Image(systemName: "gearshape") }
          .buttonStyle(.plain).foregroundStyle(Theme.muted).help("Settings (⌘,)")
      }
      GhostRow(model: model)  // T25, and the rule
    }
  }

  /// The armed row's promise (T15): what releasing ⌘ does, and where.
  private var armedLabel: String {
    model.targetName.map { "release ⌘ to paste → \($0)" } ?? "release ⌘ to paste"
  }

  /// T19: where ↩ pastes; greyed out with the reason when the paste may not arrive.
  @ViewBuilder private var targetIcon: some View {
    if let bundle = model.targetBundle {
      let problem = model.targetProblem
      Group {
        if let icon = model.appIcon(bundle) {
          Image(nsImage: icon).resizable()
        } else {
          Image(systemName: "app").fontWeight(.light).foregroundStyle(Theme.muted)
        }
      }
      .frame(width: 16, height: 16)
      .saturation(problem == nil ? 1 : 0).opacity(problem == nil ? 1 : 0.35)
      .help(problem ?? "Pastes into \(model.targetName ?? "the app in front")")
      .accessibilityLabel(problem ?? "Target: \(model.targetName ?? "the app in front")")
    }
  }

  private var hints: some View {
    let pairs: [(String, String)] =
      if model.download != nil {
        [("esc", "Cancel")]
      } else if model.consent != nil {
        [("↩", "Send"), ("esc", "Cancel")]
      } else if model.result != nil {
        [
          ("↩", "Paste result"), ("⌥↩", "Plain"), ("⇧↩", "Original"), ("⇥", "View"),
          ("esc", "Back"),
        ]
      } else if model.running != nil { [("esc", "Cancel")] } else if model.focus == .actions {
        [("↑↓", "Choose"), ("↩", "Run"), ("⇥", "Clips")]
      } else {
        clipHints
      }
    // Drops hints from the end until the bar fits the panel's width.
    return ViewThatFits(in: .horizontal) {
      ForEach((1...max(pairs.count, 1)).reversed(), id: \.self) { n in
        HStack(spacing: 14) {
          ForEach(pairs.prefix(n), id: \.1) { key, label in
            HStack(spacing: 5) {
              Text(key).fontWeight(.medium)
              Text(label).foregroundStyle(Theme.muted)
            }
            .lineLimit(1).fixedSize()
          }
        }
      }
    }
    .font(.system(size: 11))
  }

  /// T19: ↩ says where and how it pastes; ⌥↩ only when it changes that; a held ⌘ or ⌥ filters.
  private var clipHints: [(String, String)] {
    let plans = model.pastePlans
    // T20: on a badged clip ⌥↩ pastes it commented out
    let plain =
      model.risk != nil ? PastePlan(style: .terminal, label: "paste as comment") : plans?.plain
    if !model.armed,
      let held = heldHints(
        model.trust.heldModifier, plain: plain, chips: !model.chips.isEmpty,
        markdown: model.markdownHint, source: model.sourceHints)
    {
      return held
    }
    return [("↩", plans.map { pasteHint(app: model.targetName, $0.main) } ?? "Paste")]
      + (plain.map { [("⌥↩", $0.label.capitalizedFirst)] } ?? [])
      + (model.plainTip ? [ChordPaste.tip] : [])  // T31
      + model.sourceHints  // T33
      + (model.chips.isEmpty ? [] : [("⌥1–3", "Paste part")])
      + (model.markdownHint.map { [("⌥M", $0)] } ?? [])  // T32
      + (model.selected?.kind == .otp ? [("⌘K", "Keep")] : [])  // T23: it then syncs
      + (model.picked.isEmpty ? [] : [("⌘↩", "Queue \(model.picked.count)")])  // T30
      + [
        (Prefs.nativeMode ? "⌥⌘V" : "⌘V ⇧⌘V", "Step"), ("⇥", "Actions"), ("⌘1–9", "Quick"),
        ("⌘P", "Pin"), ("⌘U", "Secret"), ("⌘⌫", "Delete"), ("⌃P ⌃T", "Pinned, Today"),
        ("esc", "Close"),
      ] + (Prefs.nativeMode ? [("hold ⌥⌘V", "Open")] : [])
  }

  @ViewBuilder private var detail: some View {
    if let d = model.download {
      section("Downloading") {
        HStack(spacing: 10) {
          if let p = d.progress {
            ProgressView(value: p).progressViewStyle(.circular).controlSize(.small)
          } else {
            ProgressView().controlSize(.small)
          }
          let pct = d.progress.map { " \(Int($0 * 100))%" } ?? ""
          Text(
            d.slow
              ? "Still downloading\(pct) — will paste when ready · Esc to cancel"
              : "Downloading the picture\(pct)…"
          )
          .foregroundStyle(Theme.muted)
        }
      }
    } else if let c = model.consent {
      section("Send to \(CloudAI.name)?") { ConsentSheet(model: model, send: c) }
    } else if let title = model.running {
      section("Working") { RunningLine(title: title, run: model.cloudRun) }
    } else if let result = model.result {
      ResultPane(model: model, result: result)  // T28 (PanelResult.swift)
    } else if let error = model.error {
      section("Couldn't finish") { Text(error).foregroundStyle(Theme.muted) }
    } else if let c = model.selected {
      Preview(clip: c, model: model)
    } else {
      Text(model.query.isEmpty ? "Nothing copied yet" : "No matches").foregroundStyle(Theme.muted)
    }
  }

  private var list: some View {
    section("Clips") {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 2) {
            QueueSection()  // T30: a running paste queue, pinned on top
            ForEach(0..<model.pending, id: \.self) { _ in SavingRow() }
            if model.query.isEmpty, let access = model.access { GhostRows(access: access) }
            ForEach(Array(model.clips.enumerated()), id: \.element.id) { i, c in
              if i == model.relatedStart { relatedDivider() }  // T17: meaning-only hits below
              Row(
                clip: c, index: i, selected: i == model.selection,
                related: model.isRelated(i),
                appIcon: c.kind == .text && !c.sensitive && !c.cloud
                  ? model.appIcon(c.sourceApp) : nil,
                elsewhere: model.fromElsewhere(c),
                risky: i == model.selection && model.risk != nil,
                outlined: model.focus == .actions, hovered: model.hovered == c.id,
                thumb: model.cloudThumb(c),
                armedLabel: model.armed && c.id == model.armedId
                  ? armedLabel : model.pickLabel(c.id),
                why: model.why(c)
              )
              .hoverTracked(c.id, model)
              .onTapGesture(count: 2) { model.paste(i) }
              .onTapGesture {
                // T30: ⌘-click picks rows for a queue
                if NSEvent.modifierFlags.contains(.command) { return model.togglePick(c.id) }
                model.disarm()  // ⌘ up must paste what's highlighted, never an older step
                // by id: disarm may have re-sorted the list
                model.selection = model.clips.firstIndex { $0.id == c.id } ?? i
                model.focus = .clips
              }
            }
          }
        }
        .scrollIndicators(.never)
        .safeAreaInset(edge: .bottom) { unreadFooter }
        // Rows are identified by clip id only. An extra position-based .id(i) here made the
        // lazy list keep stale "ghost" rows when the history changed between openings.
        .onChange(of: model.selection) {
          if let id = model.selected?.id { proxy.scrollTo(id) }
        }
      }
    }
  }
}

extension PanelView {
  /// T14: pictures from other devices that aren't here can't be found by their text (OCR) yet.
  @ViewBuilder var unreadFooter: some View {
    let n = model.unread.count
    if n > 0 {
      Button(action: model.downloadUnread) {
        HStack(spacing: 6) {
          Image(systemName: "icloud.and.arrow.down")
          Text("\(n) synced \(n == 1 ? "image" : "images") not yet read").lineLimit(1)
            .foregroundStyle(Theme.muted)
          Text("Download").fontWeight(.medium)
        }
        .font(.system(size: 11)).frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6).background(Theme.surface)
      }
      .buttonStyle(.plain)
    }
  }
}

/// Selected = solid ink block; hovered = a faint tint, quieter than selection.
func rowFill(inverted: Bool, hovered: Bool) -> Color {
  inverted ? Theme.ink : hovered ? Theme.hairline : .clear
}

extension View {
  /// Hover feedback for a list row: remembers it in the model and shows a pointing hand.
  func hoverTracked(_ id: String, _ model: PanelModel) -> some View {
    pointerStyle(.link)
      .onHover { inside in
        if inside {
          model.hovered = id
        } else if model.hovered == id {
          model.hovered = nil
        }
      }
  }
}

/// Small muted label above a block, like a form section.
func section(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
  VStack(alignment: .leading, spacing: 10) {
    Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.muted)
    content()
  }
}

/// Who a device id is. ponytail: names arrive with the device registry (T39); until then one label.
func deviceLabel(_: String?) -> String { "another device" }

/// T11: "New from another device · Screenshot · 12 s" on a clip last used elsewhere in the last 10 min
/// (whether it replaced the clipboard or only landed in history). Nil otherwise.
func remoteBadge(_ clip: Clip, now: Int64) -> String? {
  let age = now - clip.lastUsedAt
  guard clip.lastUsedElsewhere, age < 10 * 60_000 else { return nil }
  let secs = max(0, age / 1000)
  let ago = secs < 60 ? "\(secs) s" : "\(secs / 60) min"
  let src = clip.sourceApp ?? ""
  let what =
    clip.kind == .image && appearedSources.contains(src)
    ? (src == "Saved image" ? "Saved image · " : "Screenshot · ") : ""
  return "New from \(deviceLabel(nil)) · \(what)\(ago)"
}

/// A colour clip's swatch colour (hex only, like the preview's).
func swatchColor(_ text: String?) -> Color? {
  guard let c = hexRGBA(text ?? "") else { return nil }
  return Color(
    .sRGB, red: Double(c[0]) / 255, green: Double(c[1]) / 255, blue: Double(c[2]) / 255,
    opacity: Double(c[3]) / 255)
}

/// T17: a hairline and a quiet label above the meaning-only hits.
func relatedDivider() -> some View {
  HStack(spacing: 8) {
    Text("Related ✦").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.muted)
      .fixedSize()
    Theme.hairline.frame(height: 1)
  }
  .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 2)
}

/// Selected = solid inverted block; outlined when focus moved to the actions.
private struct Row: View {
  let clip: Clip
  let index: Int
  let selected: Bool
  /// A meaning-only hit (T17): a small ✦ after its label.
  var related = false
  /// T19: a plain text clip's source app (else the kind symbol), and a glyph if it came from
  /// another device.
  var appIcon: NSImage?
  var elsewhere = false
  /// T20: the selected clip carries a terminal risk badge (shown in full in the preview).
  var risky = false
  let outlined: Bool
  let hovered: Bool
  /// A picture not here yet (T14): its sealed thumbnail, with a cloud badge.
  var thumb: NSImage?
  /// Hold-to-cycle armed on this row: shown instead of its ⌘N badge.
  var armedLabel: String?
  var why: String?  // T24: a suggested row's reason (Suggest.swift)

  var body: some View {
    let inverted = selected && !outlined
    HStack(spacing: 10) {
      if clip.cloud {
        ZStack(alignment: .bottomTrailing) {
          if let thumb {
            Image(nsImage: thumb).resizable().scaledToFill().frame(width: 16, height: 16).clipped()
          } else {
            Image(systemName: clip.kind.symbol).fontWeight(.light).frame(width: 16)
          }
          Image(systemName: "icloud.and.arrow.down").font(.system(size: 7, weight: .bold))
            .padding(1).background(inverted ? Theme.ink : Theme.surface, in: .circle)
            .offset(x: 4, y: 4)
        }
        .frame(width: 16, height: 16)
        .help("Not downloaded yet: ↩ downloads and pastes it")
      } else if let appIcon {
        Image(nsImage: appIcon).resizable().frame(width: 16, height: 16)
      } else if clip.kind == .otp {
        CodeRing(clip: clip)  // T23: the only row that ticks
      } else {
        Image(systemName: clip.sensitive ? "lock" : clip.kind.symbol)
          .fontWeight(.light).frame(width: 16)
      }
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 4) {
          if clip.kind == .color, !clip.sensitive, let swatch = swatchColor(clip.text) {
            Circle().fill(swatch).frame(width: 10, height: 10)
              .overlay(Circle().strokeBorder(Theme.hairline))
          }
          if risky {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
              .foregroundStyle(Theme.warn).accessibilityLabel("risky command")
          }
          Text(clip.label).lineLimit(1).fontWeight(inverted ? .semibold : .regular)
          if related {
            Text("✦").font(.system(size: 9)).foregroundStyle(inverted ? Theme.surface : Theme.muted)
              .accessibilityLabel("related by meaning")
          }
          if elsewhere {
            // ponytail: one neutral glyph; phone vs Mac comes with the device registry (T39)
            Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 9))
              .foregroundStyle(inverted ? Theme.surface : Theme.muted)
              .help("From another device").accessibilityLabel("from another device")
          }
          if let why { whyCaption(why, inverted: inverted) }
        }
        if let badge = remoteBadge(clip, now: nowMs()) {
          Text(badge).font(.system(size: 10)).lineLimit(1)
            .foregroundStyle(inverted ? Theme.surface : Theme.muted)
        }
      }
      Spacer(minLength: 4)
      if let armedLabel {
        Text(armedLabel).font(.system(size: 10, weight: .semibold)).lineLimit(1)
          .fixedSize()  // the clip's label truncates, never the promise
          .foregroundStyle(inverted ? Theme.surface : Theme.ink)
      } else if index < 9 {
        Text("⌘\(index + 1)").font(.system(size: 10)).monospacedDigit().fixedSize()
          .foregroundStyle(inverted ? Theme.surface : Theme.muted)
      }
    }
    .font(.system(size: 13))
    .foregroundStyle(inverted ? Theme.surface : Theme.ink)
    .padding(.horizontal, 10).padding(.vertical, 7)
    .opacity(clip.pasted ? 0.5 : 1)  // T23: a pasted code, gone within 60 s
    .background(rowFill(inverted: inverted, hovered: hovered), in: .rect(cornerRadius: 2))
    .overlay {
      if selected && outlined { RoundedRectangle(cornerRadius: 2).strokeBorder(Theme.ink) }
    }
    .contentShape(.rect)
  }
}

private struct ActionList: View {
  @ObservedObject var model: PanelModel

  var body: some View {
    section("Actions") {
      // Full list when it fits; otherwise a scroll view that follows the keyboard selection.
      ViewThatFits(in: .vertical) {
        rows
        ScrollViewReader { proxy in
          ScrollView { rows }
            .onChange(of: model.actionSelection) {
              if model.actions.indices.contains(model.actionSelection) {
                proxy.scrollTo(model.actions[model.actionSelection].id)
              }
            }
        }
      }
    }
  }

  private var rows: some View {
    VStack(alignment: .leading, spacing: 2) {
      ForEach(Array(model.actions.enumerated()), id: \.element.id) { i, a in
        let on = model.focus == .actions && i == model.actionSelection
        HStack(spacing: 10) {
          Image(systemName: a.symbol).fontWeight(.light).frame(width: 16)
          let disabled = model.selected.map(a.isDisabled) == true
          VStack(alignment: .leading, spacing: 1) {
            Text(a.title).fontWeight(on ? .semibold : .regular)
            if disabled, let clip = model.selected, let note = a.badge(for: clip) {
              Text(note).font(.system(size: 10)).foregroundStyle(on ? Theme.surface : Theme.muted)
            }
          }
          Spacer()
          if !disabled, let clip = model.selected, let badge = a.badge(for: clip) {
            Text(badge).font(.system(size: 9, weight: .medium)).lineLimit(1)
              .foregroundStyle(on ? Theme.surface : Theme.muted)
          }
        }
        .opacity(model.selected.map(a.isDisabled) == true ? 0.5 : 1)
        .font(.system(size: 12))
        .foregroundStyle(on ? Theme.surface : Theme.ink)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(
          rowFill(inverted: on, hovered: model.hovered == a.id), in: .rect(cornerRadius: 2)
        )
        .contentShape(.rect)
        .hoverTracked(a.id, model)
        .onTapGesture { model.runAction(i) }
        .id(a.id)
      }
    }
  }
}

private struct Preview: View {
  let clip: Clip
  let model: PanelModel

  var body: some View {
    section(meta) {
      content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    .task(id: "\(clip.id) \(model.shown)") { model.prepareMarkdown() }  // T32
  }

  private var meta: String {
    let when = Date(timeIntervalSince1970: Double(clip.lastUsedAt) / 1000)
      .formatted(.relative(presentation: .named))
    let kind =
      [.url, .json, .otp].contains(clip.kind)
      ? clip.kind.rawValue.uppercased() : clip.kind.rawValue.capitalized
    // A picture that only fit as lossy HEIC says so (T13).
    let lossy = clip.lossy ? "compressed" : nil
    let elsewhere = model.fromElsewhere(clip) ? "from \(deviceLabel(clip.deviceId))" : nil
    // A window title can be 200 characters: the header stays at two or three lines.
    let from = clip.sourceLabel.map { $0.count > 60 ? $0.prefix(59) + "…" : $0 }
    let parts: [String?] = [
      kind, lossy, model.appName(clip.sourceApp), from, elsewhere, when,
      model.matchReason,
    ]
    return parts.compactMap { $0 }.joined(separator: "  —  ")
  }

  /// On a picture not downloaded yet (T14).
  private var cloudNote: some View {
    Label("Not downloaded yet · ↩ downloads and pastes", systemImage: "icloud.and.arrow.down")
      .font(.system(size: 11)).padding(.horizontal, 8).padding(.vertical, 4)
      .background(Theme.surface.opacity(0.9), in: .rect(cornerRadius: 3)).padding(6)
  }

  @ViewBuilder private var content: some View {
    if clip.kind == .otp {
      CodePreview(clip: clip)
    } else if clip.sensitive && !model.peek {
      Text(
        "\((clip.title ?? "secret").capitalizedFirst), hidden. Hold ⌥ to peek. ⌘U if it isn't a secret. "
          + "It stays on this Mac and deletes itself."
      )
      .foregroundStyle(Theme.muted).lineSpacing(3)
    } else if model.hasPicture(clip) {
      VStack(alignment: .leading, spacing: 8) {
        if let img = model.image(for: clip) {
          Image(nsImage: img).resizable().scaledToFit()
            .overlay(Rectangle().strokeBorder(Theme.hairline))
            .overlay(alignment: .bottomLeading) { if clip.cloud { cloudNote } }
        } else if clip.cloud, clip.thumb == nil {
          Rectangle().fill(Theme.hairline.opacity(0.5)).frame(maxWidth: .infinity, minHeight: 160)
            .overlay(alignment: .bottomLeading) { cloudNote }
        } else {  // decoding off the main thread: a neutral box meanwhile
          Rectangle().fill(Theme.hairline.opacity(0.5)).frame(maxWidth: .infinity, minHeight: 160)
        }
        if clip.kind == .files, let paths = clip.text {  // which file(s) a paste brings
          Text(paths).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(3)
            .truncationMode(.middle)
        }
      }
    } else if let risk = model.risk {
      riskPreview(clip.text ?? "", risk)
    } else {
      VStack(alignment: .leading, spacing: 12) {
        if case let chips = model.chips, !chips.isEmpty {  // T22
          ChipRow(chips: chips) { model.pasteSub($0) }
        }
        if case let n = model.trackers(clip), n > 0 {  // T21
          Label("\(trackersLabel(n)) · ⌥↩ original", systemImage: "link")
            .font(.system(size: 11)).foregroundStyle(Theme.muted)
        }
        if clip.kind == .color, let swatch = swatchColor(clip.text) {
          Rectangle().fill(swatch)
            .frame(width: 72, height: 72)
            .overlay(Rectangle().strokeBorder(Theme.hairline))
        }
        let md = model.markdown.flatMap { $0.on ? $0.result : nil }  // T32: exactly what lands
        if let md {
          Label(md.note, systemImage: "number").font(.system(size: 11)).foregroundStyle(Theme.muted)
        }
        MatchText(  // T26: the match bold and in view
          text: md?.preview ?? clip.text ?? "", query: SearchQuery(model.query).text,
          font: md?.preview != nil || [.code, .json, .table].contains(clip.kind)
            ? .system(size: 12, design: .monospaced) : .system(size: 13))
      }
    }
  }
}

extension String {
  var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
