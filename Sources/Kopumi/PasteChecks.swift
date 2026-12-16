// T19 checks: the ↩ label, ⌥↩, the hint filter and what Paster writes all come from one pastePlan.
import AppKit

private func c(_ text: String?, _ kind: ClipKind = .text, secret: Bool = false) -> Clip {
  Clip(
    id: "p", kind: kind, text: text, title: nil, sourceApp: nil, sensitive: secret, lastUsedAt: 0)
}

private let rtf: Set<String> = ["public.rtf"]

/// (clip, blob types, target, ⌥ held, expected style, expected label)
private let planCases: [(Clip, Set<String>, String?, Bool, PasteStyle, String)] = [
  (c("ls\n\n"), [], "com.apple.Terminal", false, .terminal, "plain, 1 line"),
  (c("cd x\nmake\n"), rtf, "com.googlecode.iterm2", false, .terminal, "plain, 2 lines"),
  (c("let a = 1"), rtf, "com.apple.dt.Xcode", false, .plain, "plain text"),
  (c("Hello"), rtf, "com.apple.TextEdit", false, .asCopied, "formatted"),
  (c("Hello"), ["public.html"], "com.tinyspeck.slackmacgap", false, .asCopied, "formatted"),
  (c("Hello"), [], "com.apple.TextEdit", false, .asCopied, ""),
  (c("Hello"), rtf, "com.apple.TextEdit", true, .plain, "plain text"),
  (c("Hello"), rtf, nil, false, .asCopied, "formatted"),
  (c(nil, .image), ["public.png"], "com.apple.Terminal", false, .terminal, "image"),
  (c("/a.txt", .files), [], "com.apple.finder", false, .asCopied, "file"),
  (c("/a.txt\n/b.txt", .files), [], nil, false, .asCopied, "2 files"),
  (c("hunter2", secret: true), [], "com.apple.TextEdit", false, .asCopied, ""),
]

@MainActor
func checkPastePlan() throws {
  precondition(pasteStyle(for: "com.apple.Terminal", forcePlain: false) == .terminal)
  precondition(pasteStyle(for: "com.apple.dt.Xcode", forcePlain: false) == .plain)
  precondition(pasteStyle(for: "com.apple.TextEdit", forcePlain: false) == .asCopied)
  precondition(pasteStyle(for: "com.apple.TextEdit", forcePlain: true) == .plain)
  precondition(pasteText("ls -la\n\n", .terminal) == "ls -la")
  precondition(pasteText("a\n", .plain) == "a\n")
  for (clip, types, target, plain, style, label) in planCases {
    let p = pastePlan(for: clip, blobTypes: types, target: target, forcePlain: plain)
    precondition(
      p == PastePlan(style: style, label: label),
      "pastePlan \(clip.text ?? "-") \(target ?? "nil"): \(p)")
  }
  checkWritesMatchLabels()
  checkPasteHints()
  checkPasterUsesPlan()
  try checkPanelPlan()
}

/// Every label matches what Paster.write puts on the pasteboard for that plan.
@MainActor
private func checkWritesMatchLabels() {
  let wpb = NSPasteboard(name: .init("kopumi-check-write"))
  defer { wpb.releaseGlobally() }
  for (clip, types, target, plain, _, label) in planCases {
    let p = pastePlan(for: clip, blobTypes: types, target: target, forcePlain: plain)
    Paster.write(clip, blobs: types.map { ($0, Data("x".utf8)) }, style: p.style, to: wpb)
    let got = Set((wpb.types ?? []).map(\.rawValue))
    let urls = wpb.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
    let ok =
      switch label {
      case "formatted": !got.isDisjoint(with: richTypes)
      case "image": got.contains("public.png")
      case "file", "2 files":
        urls.count == (label == "file" ? 1 : 2) && urls.allSatisfy(\.isFileURL)
      default:  // "", "plain …": the string only, as pasteText makes it
        got.isDisjoint(with: richTypes) && !got.contains("public.file-url")
          && wpb.string(forType: .string) == pasteText(clip.text ?? "", p.style)
      }
    precondition(ok, "Paster.write vs label \(label.debugDescription): \(got)")
  }
}

/// The ↩ text, ⌥↩ only when it changes what lands, and the held-modifier filter.
private func checkPasteHints() {
  precondition(
    pasteHint(app: "Terminal", .init(style: .terminal, label: "plain, 1 line"))
      == "Paste to Terminal · plain, 1 line")
  precondition(
    pasteHint(app: "TextEdit", .init(style: .asCopied, label: "")) == "Paste to TextEdit")
  precondition(
    pasteHint(app: nil, .init(style: .asCopied, label: "formatted")) == "Paste",
    "unknown target: no promise")
  precondition(
    plainAlternative(for: c("Hello"), blobTypes: rtf, target: "com.apple.TextEdit")?.label
      == "plain text")
  precondition(
    plainAlternative(for: c("Hello"), blobTypes: rtf, target: nil)?.label == "plain text")
  precondition(plainAlternative(for: c("/a\n/b", .files), blobTypes: [], target: nil) != nil)
  for (clip, types, target) in [
    (c("Hello"), Set<String>(), "com.apple.TextEdit"), (c("Hello"), rtf, "com.apple.dt.Xcode"),
    (c("ls\n"), rtf, "com.apple.Terminal"), (c(nil, .image), ["public.png"], nil),
    (c("pw", secret: true), Set<String>(), "com.apple.TextEdit"),
  ] as [(Clip, Set<String>, String?)] {
    precondition(
      plainAlternative(for: clip, blobTypes: types, target: target) == nil,
      "no ⌥↩ for \(clip.text ?? "-")")
  }
  precondition(heldHints(.command, plain: nil)?.map(\.0) == ["⌘1–9", "⌘P", "⌘U", "⌘⌫", "⌘,"])
  precondition(
    heldHints(.option, plain: .init(style: .plain, label: "plain text"))?.map(\.1) == ["Plain text"]
  )
  precondition(heldHints(.option, plain: nil) == nil && heldHints(nil, plain: nil) == nil)
  precondition(heldHints([.command, .option], plain: nil) == nil)
}

/// Paster.paste writes what the plan says (a private pasteboard, nothing posted).
@MainActor
private func checkPasterUsesPlan() {
  let pb = NSPasteboard(name: .init("kopumi-check-plan"))
  let saved = Paster.pasteboard
  Paster.pasteboard = pb
  defer {
    Paster.pasteboard = saved
    pb.releaseGlobally()
  }
  let rich = c("ls -la\n\n")
  let blobs: [Blob] = [("public.rtf", Data("{\\rtf1 ls}".utf8))]
  Paster.paste(rich, blobs: blobs, target: "com.apple.TextEdit", post: false)
  precondition(
    pb.data(forType: .rtf) != nil && pb.string(forType: .string) == "ls -la\n\n", "formatted")
  Paster.paste(rich, blobs: blobs, target: "com.apple.TextEdit", forcePlain: true, post: false)
  precondition(
    pb.data(forType: .rtf) == nil && pb.string(forType: .string) == "ls -la\n\n", "⌥ plain")
  Paster.paste(rich, blobs: blobs, target: "com.apple.Terminal", post: false)
  precondition(
    pb.data(forType: .rtf) == nil && pb.string(forType: .string) == "ls -la", "terminal, 1 line")
}

/// The store hands the panel blob types and the origin device.
@MainActor
private func checkPanelPlan() throws {
  try withTempStore { store in
    let id = try store.upsert(textClip("rich words"), now: 1)
    let mine = try store.clip(id: id)
    precondition(mine?.deviceId == "check" && mine?.blobTypes == ["public.rtf"], "cols 11, 12")
    let t = store.hlc.lastSeen + 1
    _ = try store.applyRemote(
      SyncRecord(
        id: uuidv7(now: t), createdAt: t, updatedAt: t, lastUsedAt: t, deviceId: "phone",
        kind: "text", text: "from the phone", contentHash: "phone", pinned: false, deleted: false,
        lastUsedBy: "phone"))
    let model = PanelModel(store: store, embedder: Embedder())
    model.reset()
    let remote = model.clips.first { $0.text == "from the phone" }
    let local = model.clips.first { $0.id == id }
    precondition(remote?.deviceId == "phone" && model.fromElsewhere(remote!), "remote glyph")
    precondition(local.map(model.fromElsewhere) == false, "local: no glyph")
    model.selection = model.clips.firstIndex { $0.id == id } ?? 0
    model.target = NSWorkspace.shared.runningApplications.first {
      $0.bundleIdentifier == "com.apple.dock"
    }
    precondition(
      model.pastePlans?.main.label == "formatted" && model.pastePlans?.plain != nil, "panel plan")
  }
}
