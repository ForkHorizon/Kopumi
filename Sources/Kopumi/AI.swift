// Clip actions: Apple's on-device model, the action catalog, and local text transforms.
import Foundation
import FoundationModels
import KopumiCore

/// Apple's on-device model (Foundation Models). Free, private, offline; small context window.
enum OnDeviceAI {
  // ponytail: ~4k-token window ≈ 6k characters; longer text may go to the cloud CLI, after asking.
  static let maxCharacters = 6_000
  static let actionInstructions = """
    You transform text the user copied. Reply with only the transformed text: no preamble, \
    no explanation, no surrounding quotes, no code fences unless the output is code. \
    Keep the original language unless the task says otherwise.
    """
  static let titleInstructions = """
    You write short titles for clipboard items. Reply with only the title: at most 8 words, \
    no quotes, no trailing period, in the same language as the content.
    """

  /// nil when the model can be used, else a human-readable reason.
  static var unavailableReason: String? {
    let availability = SystemLanguageModel.default.availability
    guard case .unavailable(let reason) = availability else { return nil }
    switch reason {
    case .appleIntelligenceNotEnabled:
      return "Turn on Apple Intelligence in System Settings to use AI actions."
    case .deviceNotEligible: return "This Mac doesn't support Apple Intelligence."
    case .modelNotReady: return "Apple Intelligence model is still downloading — try again soon."
    @unknown default: return "On-device model unavailable (\(reason))."
    }
  }

  @concurrent
  static func respond(instructions: String, prompt: String) async throws -> String {
    let session = LanguageModelSession(instructions: instructions)
    return try await session.respond(to: prompt).content.trimmingCharacters(
      in: .whitespacesAndNewlines)
  }

  /// Short title for long clips; nil if the model is unavailable or declines.
  static func title(for text: String) async -> String? {
    guard unavailableReason == nil else { return nil }
    let t = try? await respond(
      instructions: titleInstructions, prompt: "Content:\n" + text.prefix(2500))
    return t.map { String($0.prefix(80)) }.flatMap { $0.isEmpty ? nil : $0 }
  }

  static func describe(_ error: Error) -> String {
    if let e = error as? LanguageModelSession.GenerationError {
      switch e {
      case .exceededContextWindowSize:
        return "Too long for the on-device model. Turn on a cloud CLI in the Kopumi menu."
      case .guardrailViolation: return "Apple's on-device model declined this text."
      default: break
      }
    }
    return error.localizedDescription
  }
}

/// Something you can do to a clip from the panel. Actions are data, not classes.
struct ClipAction: Identifiable {
  enum Engine {
    case local(@Sendable (String) -> String?)  // instant, deterministic
    case onDevice(String)  // prompt for the on-device model
    case cloud(String)  // task for the user's AI CLI (heavier, slower, leaves the Mac)
    case chain([Step], ActionFile.AI?)  // T44: local steps, then maybe a prompt (UserActions.swift)

    /// Where the model runs, if there is one, and whether it gets the clip's whole text.
    var ai: (place: ActionFile.Engine, whole: Bool)? {
      switch self {
      case .local, .chain(_, nil): nil
      case .onDevice: (.onDevice, true)
      case .cloud: (.cloud, true)
      case .chain(let steps, let ai?): (ai.engine, steps.isEmpty)
      }
    }
  }
  let id: String
  var title: String
  let symbol: String
  let kinds: Set<ClipKind>
  let engine: Engine
  /// T28: an edit of the clip (fix, shorter, formal, friendly): its result is shown as a diff.
  var diffable = false
  /// T44: what ↩ does with its result, and the apps it shows for (nil: all).
  var output = ActionFile.Output.paste
  var apps: Set<String>?

  /// T29: where it runs for this clip, shown next to the action: nothing for instant local
  /// transforms; "<CLI> ↗" whenever the text would leave this Mac (always after asking).
  @MainActor func badge(for clip: Clip) -> String? {
    guard let ai = engine.ai else { return nil }
    if ai.place == .cloud { return "\(CloudAI.name) ↗" }
    // T44: a chain's steps may shorten a long text; if they don't, it asks
    if !ai.whole || (clip.text?.count ?? 0) <= OnDeviceAI.maxCharacters { return "On-device" }
    return CloudAI.isReady ? "\(CloudAI.name) ↗" : "Too long for on-device. Enable a CLI or trim"
  }

  /// T29: an on-device action on a clip too long for it, with no CLI to send it to.
  @MainActor func isDisabled(for clip: Clip) -> Bool {
    guard let ai = engine.ai, ai.place == .onDevice, ai.whole else { return false }
    return (clip.text?.count ?? 0) > OnDeviceAI.maxCharacters && !CloudAI.isReady
  }

  static let all: [ClipAction] = [
    .init(
      id: "json.pretty", title: "Pretty-print JSON", symbol: "text.alignleft", kinds: [.json],
      engine: .local { formatJSON($0, pretty: true) }),
    .init(
      id: "json.minify", title: "Minify JSON", symbol: "arrow.down.right.and.arrow.up.left",
      kinds: [.json],
      engine: .local { formatJSON($0, pretty: false) }),
    .init(
      id: "url.clean", title: "Remove tracking parameters", symbol: "link", kinds: [.url],
      engine: .local { LinkCleaner.clean($0.trimmingCharacters(in: .whitespacesAndNewlines))?.url }),
    .init(
      id: "color.rgb", title: "Convert to rgb()", symbol: "paintpalette", kinds: [.color],
      engine: .local(hexToRGB)),
    .init(
      id: "fix", title: "Fix grammar & spelling", symbol: "checkmark.circle", kinds: [.text],
      engine: .onDevice("Fix grammar, spelling and punctuation. Change nothing else."),
      diffable: true),
    .init(
      id: "shorter", title: "Make shorter", symbol: "scissors", kinds: [.text],
      engine: .onDevice("Rewrite this to be about half as long, keeping every key fact."),
      diffable: true),
    .init(
      id: "bullets", title: "Turn into bullet list", symbol: "list.bullet", kinds: [.text],
      engine: .onDevice("Turn this into a concise Markdown bullet list.")),
    .init(
      id: "formal", title: "More formal", symbol: "briefcase", kinds: [.text],
      engine: .onDevice("Rephrase in a more formal, professional tone."), diffable: true),
    .init(
      id: "friendly", title: "Friendlier", symbol: "face.smiling", kinds: [.text],
      engine: .onDevice("Rephrase in a warmer, friendlier tone."), diffable: true),
    .init(
      id: "extract", title: "Extract todos, dates & contacts", symbol: "checklist",
      kinds: [.text, .table],
      engine: .onDevice(
        """
        List every action item, date or deadline, person, email address and phone number in this text \
        as a Markdown list grouped by type. Omit empty groups.
        """)),
    .init(
      id: "swift", title: "JSON → Swift Codable", symbol: "swift", kinds: [.json],
      engine: .onDevice(
        "Write Swift Codable structs that decode this JSON. Output only Swift code.")),
    // T30: runs no transform; PanelModel.runAction starts a paste queue of the lines instead
    .init(
      id: splitId, title: "Split into queue", symbol: "list.number", kinds: [.text, .table],
      engine: .local { _ in nil }),
    // T32: reads the clip's HTML/RTF, so PanelModel.runAction runs it (copyAsMarkdown)
    .init(
      id: markdownId, title: "Copy as Markdown", symbol: "number.square", kinds: [.text, .table],
      engine: .local { _ in nil }),
  ]
  static let splitId = "queue.split"
  static let markdownId = "markdown.copy"

  static let cloud: [ClipAction] = [
    .init(
      id: "cloud.translate", title: "Translate", symbol: "character.bubble",
      kinds: [.text, .table],
      engine: .cloud(
        "Translate the text. If it is in \(preferredLanguage), translate it to English; "
          + "otherwise translate it to \(preferredLanguage). Keep formatting.")),
    .init(
      id: "cloud.summarize", title: "Summarize", symbol: "text.append", kinds: [.text, .table],
      engine: .cloud("Summarize the key points as a short Markdown list.")),
    .init(
      id: "cloud.reply", title: "Draft a reply", symbol: "arrowshape.turn.up.left",
      kinds: [.text, .email],
      engine: .cloud("Write a short, friendly reply to this message, in its language.")),
    .init(
      id: "cloud.explain", title: "Explain code", symbol: "questionmark.circle",
      kinds: [.code, .json],
      engine: .cloud("Explain what this code does, concisely, as Markdown.")),
  ]

  /// The user's first preferred language, in English ("Russian", "German", …).
  static let preferredLanguage: String = {
    let code = Locale.preferredLanguages.first.map {
      Locale(identifier: $0).language.languageCode?.identifier
    }
    return code.flatMap { $0 }.flatMap {
      Locale(identifier: "en").localizedString(forLanguageCode: $0)
    }
      ?? "English"
  }()

  /// Secrets get only "Paste once" and "Forget" (T34), so their text can't reach a model or a CLI.
  /// Cloud actions only when the chosen CLI is installed (T29: no exit 127 on the first click).
  /// T44: the built-ins that aren't hidden, then the user's own; the ones used most for this kind of
  /// clip in `app` come first. `catalog` nil: as the files are now.
  @MainActor static func available(
    for clip: Clip, app: String? = nil, catalog: ActionCatalog? = nil
  ) -> [ClipAction] {
    guard !clip.sensitive else { return clip.text == nil ? [] : secret }
    guard clip.kind == .image || clip.text != nil else { return [] }
    let catalog = catalog ?? UserActions.shared.catalog
    var pool = picture.filter { $0.id != "image.qr" || clip.hasQR }
    if clip.kind != .image {
      pool = (link + all + local + cloud).filter { $0.fits(clip) }
    } else if clip.cloud {  // a picture not downloaded yet can't be read
      pool = []
    }
    pool.removeAll { catalog.hidden.contains($0.id) }
    if clip.kind != .image {
      pool += catalog.user.filter {
        $0.fits(clip) && ($0.apps.map { $0.contains(app ?? "") } ?? true)
      }
    }
    pool += phones(for: clip)  // T41
    let now = nowMs()
    let scored = pool.enumerated().map { i, a in
      (a, i, catalog.usage.score(a.id, kind: clip.kind, app: app ?? "", now: now))
    }
    return scored.sorted { ($0.2, $1.1) > ($1.2, $0.1) }.map(\.0)
  }

  @MainActor private func fits(_ clip: Clip) -> Bool {
    kinds.contains(clip.kind)
      && (engine.ai?.place != .cloud || CloudAI.isReady)
      && (id != Self.splitId || PasteQueue.canSplit(clip.text ?? ""))
      && (id != Self.markdownId || canCopyAsMarkdown(clip))
      && (id != "json.validate" || looksLikeJSON(clip.text ?? ""))
  }
}

// MARK: - Local transforms (pure)

// ponytail: JSONSerialization sorts keys (it can't keep the original order). Fine for pretty/minify.
func formatJSON(_ s: String, pretty: Bool) -> String? {
  guard let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed),
    let out = try? JSONSerialization.data(
      withJSONObject: obj,
      options: [
        .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed, pretty ? .prettyPrinted : [],
      ])
  else { return nil }
  return String(data: out, encoding: .utf8)
}

func hexToRGB(_ s: String) -> String? {
  guard let c = hexRGBA(s) else { return nil }
  if c[3] == 255 { return "rgb(\(c[0]), \(c[1]), \(c[2]))" }
  return "rgba(\(c[0]), \(c[1]), \(c[2]), \(String(format: "%.2f", Double(c[3]) / 255)))"
}

/// "#rgb" / "#rrggbb" / "#rrggbbaa" → [r, g, b, a] in 0…255.
func hexRGBA(_ s: String) -> [Int]? {
  var h = s.trimmingCharacters(in: .whitespacesAndNewlines)
  guard h.hasPrefix("#") else { return nil }
  h.removeFirst()
  if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
  guard h.count == 6 || h.count == 8, let v = UInt64(h, radix: 16) else { return nil }
  let parts = h.count == 6 ? [v >> 16, v >> 8, v, 255] : [v >> 24, v >> 16, v >> 8, v]
  return parts.map { Int($0 & 255) }
}
