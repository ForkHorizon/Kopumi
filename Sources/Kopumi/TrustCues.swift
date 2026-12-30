// T19 trust cues: where ↩ pastes and how, app names and icons looked up off the render path.
import AppKit
import KopumiCore

/// App names and icons by bundle id, and the held-modifier hint filter. The panel observes it.
@MainActor
final class TrustCues: ObservableObject {
  /// ⌘ or ⌥ held alone for 500 ms: the hint bar shows only that modifier's chords.
  @Published var heldModifier: NSEvent.ModifierFlags?
  /// Bumped when a lookup lands, so rows and the header redraw.
  @Published private(set) var loaded = 0
  /// `--snapshot` only: a target that needn't be running (Terminal).
  var snapshotTarget: String?
  private var icons: [String: NSImage] = [:]  // ponytail: a few dozen apps, never evicted
  private var names: [String: String] = [:]
  private var lookups: Set<String> = []
  private var missing: Set<String> = []
  /// T20 badge state (TerminalSafety.swift): clips badged in an earlier opening (never again this
  /// app session), those badged in this one, and the selected clip's risk for the current target.
  var warned: Set<String> = []
  var badged: Set<String> = []
  var riskCache: (key: String, value: TerminalRisk?)?
  /// T21: trackers a paste of each clip removes, by "id sensitive" (the selected clip only).
  var trackers: [String: Int] = [:]
  /// T22: the selected clip's sub-item chips (SubItems.swift), one entry by id, secret flag and
  /// link-cleaning pref (⌘U "Not a secret" keeps the id).
  var chips: (key: String, items: [SubItem])?

  /// T47: what is selected in the preview's text, for ⌘I.
  var previewSelection: (id: String, range: NSRange)?

  var loading: Bool { lookups.contains { names[$0] == nil && !missing.contains($0) } }

  /// Panel closed: no held modifier; an app installed since may be found at the next open.
  func reset() {
    heldModifier = nil
    riskOpeningEnded()
    lookups.subtract(missing)
    missing = []
  }

  /// Cached display name; nil until the background lookup lands (or if the app isn't installed).
  func name(_ bundle: String?) -> String? {
    guard let bundle else { return nil }
    lookUp(bundle)
    return names[bundle]
  }

  func icon(_ bundle: String?) -> NSImage? {
    guard let bundle else { return nil }
    lookUp(bundle)
    return icons[bundle]
  }

  /// LaunchServices can block: resolved in a detached task, published when it lands.
  private func lookUp(_ bundle: String) {
    guard !lookups.contains(bundle) else { return }
    lookups.insert(bundle)
    Task {
      let found = await Task.detached(priority: .userInitiated) { () -> (String, NSImage)? in
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
          return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return (appDisplayName(url: url), icon)
      }.value
      if let (name, icon) = found {
        names[bundle] = name
        icons[bundle] = icon
      } else {
        missing.insert(bundle)
      }
      loaded += 1
    }
  }
}

extension PanelModel {
  func appName(_ bundle: String?) -> String? { trust.name(bundle) }
  func appIcon(_ bundle: String?) -> NSImage? { trust.icon(bundle) }
  var appsLoading: Bool { trust.loading }

  var targetBundle: String? { trust.snapshotTarget ?? target?.bundleIdentifier }

  /// The app ↩ pastes into, by name (nil = unknown, so the hint promises nothing).
  var targetName: String? {
    guard target != nil || trust.snapshotTarget != nil else { return nil }
    return appName(targetBundle) ?? target?.localizedName
  }

  /// Why the target icon is greyed out, or nil when the paste should arrive.
  var targetProblem: String? {
    guard let t = target else { return nil }
    if t.isTerminated { return "\(targetName ?? "The app") quit — the paste has nowhere to go" }
    if SecureInput.isOn() { return "Secure Input is on — paste may not arrive" }
    return nil
  }

  /// ↩ and ⌥↩ for the selected clip, from the same `pastePlan` Paster uses.
  var pastePlans: (main: PastePlan, plain: PastePlan?)? {
    guard let c = selected else { return nil }
    let bundle = targetBundle
    if c.template, let t = c.text {  // T47: filled in, only the text
      let c = c.carrying(t, kind: .text, sensitive: false)
      return (
        pastePlan(for: c, blobTypes: [], target: bundle, forcePlain: false),
        plainAlternative(for: c, blobTypes: [], target: bundle)
      )
    }
    if pastesText(c) {  // T34: a picture into a terminal or an editor
      return (
        PastePlan(style: .plain, label: "text in the picture"),
        PastePlan(style: .asCopied, label: "picture")
      )
    }
    // T32: ⌥M's paste (its links already cleaned); ⌥↩ stays the plain original
    if let m = markdown, m.on {
      let (v, blobs) = markdownVariant(c, m.result)
      var main = pastePlan(
        for: v, blobTypes: Set(blobs.map(\.uti)), target: bundle, forcePlain: false)
      if m.offer == .toMarkdown {
        main.label =
          main.style == .terminal ? main.label.replacing("plain", with: "Markdown") : "Markdown"
      }
      return (main, pastePlan(for: c, blobTypes: [], target: bundle, forcePlain: true))
    }
    // T21: a cleaned paste is the string alone (the rich copy holds the dirty link); ⌥↩ = original
    if trackers(c) > 0 {
      var main = pastePlan(for: c, blobTypes: [], target: bundle, forcePlain: false)
      main.label += main.label.isEmpty ? "links cleaned" : " · links cleaned"
      let raw = pastePlan(for: c, blobTypes: [], target: bundle, forcePlain: true)
      return (main, PastePlan(style: raw.style, label: "original"))
    }
    return (
      pastePlan(for: c, blobTypes: c.blobTypes, target: bundle, forcePlain: false),
      plainAlternative(for: c, blobTypes: c.blobTypes, target: bundle)
    )
  }

  /// T21: trackers ↩ would remove from `clip` (0: none, a secret, or the pref is off). Cached by id
  /// and secret flag (a clip's text never changes; ⌘U does).
  func trackers(_ clip: Clip) -> Int {
    guard Prefs.cleanLinksOnPaste else { return 0 }
    let key = "\(clip.id) \(clip.sensitive)"
    if let n = trust.trackers[key] { return n }
    let n = LinkCleaner.forPaste(clip, enabled: true)?.removed ?? 0
    trust.trackers[key] = n
    return n
  }

  /// A clip first stored on another device.
  func fromElsewhere(_ clip: Clip) -> Bool { clip.deviceId.map { $0 != store.deviceId } ?? false }
}

/// A device of this account by id, once the registry has been read (T39) and if it has a name.
@MainActor func knownDevice(_ id: String?) -> RelayDevice? {
  Sync.shared?.devices.list.first { $0.devId == id && !$0.legacy && !$0.name.isEmpty }
}

/// "Pixel 9", or "another device".
@MainActor func deviceLabel(_ id: String?) -> String {
  knownDevice(id).map { $0.name.count > 40 ? $0.name.prefix(39) + "…" : $0.name }
    ?? "another device"
}

/// T19: while ⌘ or ⌥ is held alone, only its chords (nil: the full bar, also when ⌥ has none).
func heldHints(
  _ held: NSEvent.ModifierFlags?, plain: PastePlan?, chips: Bool = false, markdown: String? = nil,
  source: [(String, String)] = []  // T33: `sourceHints`
) -> [(String, String)]? {
  if held == .command {
    return [
      ("⌘1–9", "Quick"), ("⌘P", "Pin"), ("⌘R", "Name"), ("⌘U", "Secret"), ("⌘⌫", "Delete"),
      ("⌘,", "Settings"),
    ] + source.filter { $0.0.hasPrefix("⌘") }
  }
  guard held == .option else { return nil }
  let parts =
    (chips ? [("⌥1–3", "Paste part")] : []) + (markdown.map { [("⌥M", $0)] } ?? [])  // T32
    + source.filter { $0.0.hasPrefix("⌥") }
  if let plain { return [("⌥↩", plain.label.capitalizedFirst)] + parts }
  return parts.isEmpty ? nil : parts
}
