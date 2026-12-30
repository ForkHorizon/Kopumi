// T34: the actions that aren't a plain text transform (open, call, QR, pictures, secrets), the new
// local transforms, and the panel opened in Actions mode by a held ⌘C.
import AppKit
import KopumiCore
import SwiftUI

extension ClipAction {
  /// Runs in `PanelModel.runSpecial`; the transform is never called.
  private static func special(
    _ id: String, _ title: String, _ symbol: String, _ kinds: Set<ClipKind>
  )
    -> ClipAction
  {
    .init(id: id, title: title, symbol: symbol, kinds: kinds, engine: .local { _ in nil })
  }

  static let link: [ClipAction] = [
    special("url.open", "Open in browser", "safari", [.url]),
    special(linkId, "Turn into Markdown link", "number.square", [.url]),
    special("url.qr", "Show QR code", "qrcode", [.url]),
    special("mail", "Write an email", "envelope", [.email]),
    special("call", "Call", "phone", [.phone]),
  ]
  /// Needs the clip's page title, so `PanelModel.runAction` makes this result.
  static let linkId = "url.markdown"
  static let local: [ClipAction] = [
    special("json.validate", "Validate JSON", "checkmark.seal", [.json, .code, .text]),
    .init(
      id: "color.hsl", title: "Convert to hsl()", symbol: "paintpalette", kinds: [.color],
      engine: .local(hexToHSL)),
    .init(
      id: "code.dedent", title: "Remove extra indentation", symbol: "decrease.indent",
      kinds: [.code], engine: .local(dedent)),
    .init(
      id: "table.csv", title: "Convert to CSV", symbol: "tablecells", kinds: [.table],
      engine: .local(tsvToCSV)),
    .init(
      id: "case.upper", title: "UPPERCASE", symbol: "textformat.size.larger", kinds: [.text],
      engine: .local { $0.uppercased() }),
    .init(
      id: "case.lower", title: "lowercase", symbol: "textformat.size.smaller", kinds: [.text],
      engine: .local { $0.lowercased() }),
    .init(
      id: "case.title", title: "Title Case", symbol: "textformat", kinds: [.text],
      engine: .local { $0.capitalized }),
  ]
  static let picture: [ClipAction] = [
    special("image.text", "Copy text", "text.viewfinder", [.image]),
    special("image.qr", "Copy QR content", "qrcode", [.image]),
  ]
  /// All a secret ever gets: nothing that reads its text, so none can reach a model or a CLI.
  static let secret: [ClipAction] = [
    special("secret.once", "Paste once", "1.circle", []),
    special("secret.forget", "Forget", "trash", []),
  ]
}

struct NothingFound: LocalizedError { var errorDescription: String? }

/// A panel message in the preview's place: a QR code, or what a check found.
struct ActionNote {
  var title: String
  var text: String
  var image: CGImage?
}

// MARK: - Running them

extension PanelModel {
  /// Checks swap these.
  static var secureInput: () -> Bool = SecureInput.isOn  // checks swap it
  static var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
  static var clearDelay = 1.0  // s until a secret pasted once leaves the clipboard

  /// True when `action` was one of the special ones.
  func runSpecial(_ action: ClipAction, _ clip: Clip) -> Bool {
    let text = clip.text ?? ""
    switch action.id {
    case "fix" where justCopied.fix && justCopied.id == clip.id: fixInPlace(clip)  // T48
    case ClipAction.splitId: splitIntoQueue(clip)  // T30
    case ClipAction.markdownId: copyAsMarkdown(clip)  // T32
    case "url.open": open(webURL(text))
    case "mail": open(mailURL(text))
    case "call": open(telURL(text))
    case "url.qr":
      let url = text.trimmingCharacters(in: .whitespacesAndNewlines)
      resetAction()
      if let image = QR.image(url) {
        note = ActionNote(title: "QR code", text: url, image: image)
      } else {
        error = "This link is too long for a QR code."
      }
    case "json.validate":
      resetAction()
      if let why = jsonProblem(text) {
        error = "Not valid JSON: \(why)"
      } else {
        note = ActionNote(title: "Valid JSON", text: "No errors found.")
      }
    case "image.text": copyFromPicture(clip, codes: false)
    case "image.qr": copyFromPicture(clip, codes: true)
    case "secret.once": pasteOnce(clip)
    case "secret.forget": forgetSecret(clip)
    default:
      guard let phone = action.phone else { return false }
      sendToPhone(clip, phone)  // T41
    }
    return true
  }

  private func open(_ url: URL?) {
    guard let url else {
      resetAction()
      error = "Couldn't open this."
      return
    }
    close()
    Self.openURL(url)
  }

  /// `text` on the clipboard as a new copy (the Watcher stores it), and the panel closed.
  private func copyOut(_ text: String, _ said: String) {
    PictureText.copy(text)
    if isOpen() { close() }
    if postPaste { Toast.show(text: said) }
  }

  private func copyFromPicture(_ clip: Clip, codes: Bool) {
    let (id, stored) = (clip.id, (try? store.ocr(id: clip.id)) ?? nil)
    let count = Paster.pasteboard.changeCount
    let work: @MainActor () async throws -> String = { [self] in
      let read = await PictureText.read(stored, codes: codes, picture: { await self.picture(id) })
      let out = codes ? read.payloads.joined(separator: "\n") : read.text ?? ""
      try Task.checkCancellation()  // Esc: the clipboard stays as it is
      guard !out.isEmpty else {
        throw NothingFound(errorDescription: codes ? "No QR code found." : "No text found.")
      }
      // the panel was closed and something else copied meanwhile: that copy stays
      guard Paster.pasteboard.changeCount == count else { return out }
      copyOut(out, codes ? "Copied the QR code's content" : PictureText.copied(out))
      return out
    }
    start(
      codes ? "Reading the QR code" : "Reading the text", describe: { $0.localizedDescription },
      work)
  }

  func picture(_ id: String) async -> Data? {
    if let c = Capturer.shared { return await c.picture(id: id) }
    return pictureData((try? store.blobs(id: id)) ?? [])
  }

  /// The secret pasted, then gone: from the history (undoable for 10 s) and from the clipboard.
  private func pasteOnce(_ clip: Clip) {
    guard !Self.secureInput() else {  // the ⌘V may be dropped, and then it would be gone unpasted
      resetAction()
      error = "Secure Input is on, so the paste may not arrive. Use ↩ on the clip instead."
      return
    }
    let app = target?.bundleIdentifier
    let pb = Paster.pasteboard
    close()
    Paster.paste(clip, blobs: [], target: app, post: postPaste)
    let wrote = pb.changeCount
    undoCenter.delete(id: clip.id, store: store)
    // in a VM the user still has to press ⌘V
    guard Paster.shouldPostPaste(target: app, passthrough: KeyTap.isPassthrough) else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.clearDelay) {
      MainActor.assumeIsolated {
        if pb.changeCount == wrote { UndoCenter.clearClipboard(pb) }
      }
    }
  }

  private func forgetSecret(_ clip: Clip) {
    if clip.pinned {
      undoCenter.delete(id: clip.id, store: store)  // a forget keeps pins
    } else {
      undoCenter.commitPending()  // its commit must not see this hide
      undoCenter.forget([clip.id], what: "“\(clip.label)”", store: store, now: nowMs())
    }
    if justCopied.id == clip.id { close() } else { refresh() }
  }
}

// MARK: - Actions mode

extension PanelController {
  /// ⌘C was held: the panel on that copy, with its actions focused.
  func showActions(clipId: String, edit: EditTarget?) {
    guard !model.isOpen() else { return }
    let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    guard let clip = try? model.store.clip(id: clipId),
      PanelModel.canAsk(clip) || !ClipAction.available(for: clip, app: app).isEmpty
    else { return Toast.showAtCaret(text: "No actions for this copy", subtitle: nil) }
    show()
    model.openActions(clipId, edit: edit)
  }
}

extension PanelModel {
  /// After `reset()`. A copy that isn't in the list (it was just deleted) leaves the plain panel.
  func openActions(_ id: String, edit: EditTarget?) {
    // 50 pins fill the list (`Store.recent`): the copy goes on top of it
    if !clips.contains(where: { $0.id == id }), let c = try? store.clip(id: id) {
      clips.insert(c, at: 0)
      relatedStart = relatedStart.map { $0 + 1 }
    }
    guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
    selection = i
    justCopied = JustCopied(id: id, edit: edit)
    prepareFix(clips[i])  // T48
    if canAsk || !actions.isEmpty { enterActions() }
    // the enricher waits while the panel is open: look for a code now
    guard clips[i].kind == .image, !clips[i].hasQR else { return }
    Task {
      guard let data = await picture(id), await !QR.payloads(data).isEmpty else { return }
      markQR(id)
    }
  }

  /// The keys 1–9 above the letters, on any layout.
  static let digitRow: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

  /// 1–9 with the actions focused: runs action N. By the digit row's keys, so on any layout. After
  /// a held ⌘C also with ⌘ still down.
  func actionKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
    guard focus == .actions, running == nil, consent == nil,
      !typesText,  // T44: digits are part of the prompt there
      let n = Self.digitRow.firstIndex(of: code),
      flags.isDisjoint(with: [.option, .control, .shift]),
      !flags.contains(.command) || justCopied.id != nil
    else { return false }
    if actions.indices.contains(n) { runAction(n) }
    return true
  }
}

struct ActionNoteView: View {
  let note: ActionNote

  var body: some View {
    section(note.title) {
      if let image = note.image {
        Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
          .padding(10).background(.white)  // the quiet zone a scanner needs, also in dark mode
          .frame(maxWidth: 220, maxHeight: 220, alignment: .leading)
      }
      Text(note.text).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(3)
        .truncationMode(.middle)
    }
  }
}

// MARK: - Local transforms (pure)

/// http(s) only: a copied link never starts another app.
func webURL(_ s: String) -> URL? {
  let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
  guard let u = URL(string: t.contains("://") ? t : "https://" + t), u.host != nil,
    ["http", "https"].contains(u.scheme?.lowercased())
  else { return nil }
  return u
}

func mailURL(_ s: String) -> URL? {
  let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
  // the address alone: a copied mailto: may carry a subject, a body or other recipients
  let bare = t.lowercased().hasPrefix("mailto:") ? String(t.dropFirst(7)) : t
  return bare.prefix { $0 != "?" }.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
    .flatMap { URL(string: "mailto:" + $0) }
}

func telURL(_ s: String) -> URL? {
  let digits = s.filter { $0.isASCII && ($0.isNumber || $0 == "+") }
  return digits.isEmpty ? nil : URL(string: "tel:" + digits)
}

/// `[title](url)`: the page's own title when the link is the page it was copied on, else its
/// address without the scheme. Nothing is fetched.
func markdownLink(_ clip: Clip) -> String {
  let url = (clip.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  let own =
    clip.meta["src"].map { $0 == SourceContext.sanitize(url) } == true ? clip.meta["srcTitle"] : nil
  let bare = url.replacing(/^https?:\/\/(www\.)?/, with: "").prefix { !"?#".contains($0) }
  let title = own ?? clip.title ?? String(bare)
  return "[\(escapeMarkdown(title.isEmpty ? url : title))](\(urlPart(url)))"
}

/// nil when it's valid; else what's wrong and where.
func jsonProblem(_ s: String) -> String? {
  do {
    _ = try JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed)
    return nil
  } catch let e as NSError {
    let why = e.userInfo[NSDebugDescriptionErrorKey] as? String ?? e.localizedDescription
    return why.hasSuffix(".") ? why : why + "."
  }
}

func looksLikeJSON(_ s: String) -> Bool {
  s.first { !$0.isWhitespace }.map { "{[".contains($0) } == true
}

func hexToHSL(_ s: String) -> String? {
  guard let c = hexRGBA(s) else { return nil }
  let (r, g, b) = (Double(c[0]) / 255, Double(c[1]) / 255, Double(c[2]) / 255)
  let (hi, lo) = (max(r, g, b), min(r, g, b))
  let (d, l) = (hi - lo, (hi + lo) / 2)
  var h = 0.0
  if d > 0 {
    h = hi == r ? (g - b) / d + (g < b ? 6 : 0) : hi == g ? (b - r) / d + 2 : (r - g) / d + 4
  }
  let sat = d == 0 ? 0 : d / (1 - abs(2 * l - 1))
  let parts =
    "\(Int((h * 60).rounded()) % 360), \(Int((sat * 100).rounded()))%, "
    + "\(Int((l * 100).rounded()))%"
  return c[3] == 255
    ? "hsl(\(parts))" : "hsla(\(parts), \(String(format: "%.2f", Double(c[3]) / 255)))"
}

/// The indentation every non-blank line shares, removed; nil when there's none.
func dedent(_ s: String) -> String? {
  let lines = s.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
  var shared: Substring?
  for l in lines where !l.allSatisfy(\.isWhitespace) {
    let pad = l.prefix { $0 == " " || $0 == "\t" }
    shared = shared.map { $0.commonPrefix(with: pad)[...] } ?? pad
  }
  guard let n = shared?.count, n > 0 else { return nil }
  return lines.map { $0.allSatisfy(\.isWhitespace) ? "" : String($0.dropFirst(n)) }
    .joined(separator: "\n")
}

/// Tab-separated rows → CSV (RFC 4180 quoting).
func tsvToCSV(_ s: String) -> String? {
  s.split(whereSeparator: \.isNewline).map { row in
    row.split(separator: "\t", omittingEmptySubsequences: false).map { cell in
      cell.contains { ",\"".contains($0) }
        ? "\"" + cell.replacing("\"", with: "\"\"") + "\"" : String(cell)
    }.joined(separator: ",")
  }.joined(separator: "\n")
}
