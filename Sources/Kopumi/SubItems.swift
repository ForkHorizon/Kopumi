// T22: sub-item chips. The selected clip's link, email and phone, pasted alone (⌥1–3) or copied as
// their own clip (⇧⌥1–3). Computed for one clip at a time, never stored or synced.
import AppKit
import KopumiCore
import SwiftUI

/// Up to 3 links, emails and phone numbers in `text`, links first (KopumiCore's `textParts`). Links
/// come without trackers when `clean` (T21's LinkCleaner).
func subItems(
  _ text: String, clean: Bool = Prefs.cleanLinksOnPaste, sourceApp: String? = nil
) -> [SubItem] {
  let link = { (url: String) in clean ? LinkCleaner.clean(url)?.url ?? url : url }
  return Array(textParts(text, sourceApp: sourceApp, link: link).prefix(3))
}

/// Chips only for a clip shown as text: never a secret, a picture or files, nor a part that is a
/// secret on its own (a clip marked "Not a secret" may still hold `user:pass@` in a link).
/// T23: plus the one-time code in a message used in the last 10 minutes (never the whole clip).
func subItems(
  of clip: Clip, clean: Bool = Prefs.cleanLinksOnPaste, now: Int64 = nowMs()
) -> [SubItem] {
  guard !clip.sensitive, clip.kind != .image, clip.kind != .files, let t = clip.text else {
    return []
  }
  let items = subItems(t, clean: clean, sourceApp: clip.sourceApp)
  guard now - clip.lastUsedAt < 10 * 60_000, items.count < 3,
    let code = otpCode(t, sourceApp: nil, maxLength: LinkCleaner.scanLimit),
    code != t.trimmingCharacters(in: .whitespacesAndNewlines)
  else { return items }
  return items + [SubItem(kind: .code, value: code)]
}

/// ⌥1–3 → chip 0–2, ⇧⌥1–3 → copy it; by the top-row key, so on any layout. Nil for any other
/// chord: ⌘ (quick paste), ⌃, or no ⌥ (the digit is typed).
func chipKey(code: UInt16, flags: NSEvent.ModifierFlags) -> (n: Int, copy: Bool)? {
  let mods = flags.intersection([.command, .option, .shift, .control])
  guard (18...20).contains(code), mods == .option || mods == [.option, .shift] else { return nil }
  return (Int(code) - 18, mods.contains(.shift))
}

extension PanelModel {
  /// The selected clip's chips, while its preview shows (no AI result, prompt or download over it).
  /// Computed once per clip id: moving the selection back and forth costs nothing.
  var chips: [SubItem] {
    guard demo == nil, let c = selected, focus == .clips, download == nil, consent == nil,
      running == nil, result == nil, error == nil, risk == nil
    else { return [] }
    let clean = Prefs.cleanLinksOnPaste
    let key = "\(c.id) \(c.sensitive) \(clean)"
    if trust.chips?.key != key { trust.chips = (key, subItems(of: c, clean: clean)) }
    return trust.chips?.items ?? []
  }

  /// Chip `n` as a transient plain-text clip under its source's id: never stored.
  /// A code chip is pasted as a secret (Concealed + Transient, T23).
  func subClip(_ n: Int) -> Clip? {
    guard let c = selected, chips.indices.contains(n) else { return nil }
    let code = chips[n].kind == .code
    return c.carrying(chips[n].value, kind: code ? .otp : .text, sensitive: code)
  }

  /// ⌥1–3: pastes chip `n` alone, as plain text. Nothing new is stored: the source clip moves to the
  /// top. False when there's no such chip (the key then goes on to the search field). `post`: false
  /// only in checks (no ⌘V).
  @discardableResult
  func pasteSub(_ n: Int, post: Bool = true) -> Bool {
    guard let part = subClip(n) else { return false }
    close()
    try? store.touch(id: part.id)
    // already cleaned; forcePlain also keeps the source's rich blobs out
    Paster.paste(part, blobs: [], target: target?.bundleIdentifier, forcePlain: true, post: post)
    return true
  }

  /// ⇧⌥1–3: chip `n` becomes its own clip, on the pasteboard, without pasting.
  @discardableResult
  func copySub(_ n: Int) -> Bool {
    guard keepSub(n) != nil else { return false }
    close()
    Toast.show(text: "Copied")
    return true
  }

  /// Stores chip `n` as a new clip and puts it on the pasteboard (as Kopumi's own write). Its id.
  func keepSub(_ n: Int) -> String? {
    // never a secret (subItems(of:)), and a code chip is never stored (T23)
    guard let part = subClip(n), !part.sensitive, let v = part.text else { return nil }
    let c = classify(v)
    let new = NewClip(
      kind: c.kind, text: v, sourceApp: selected?.sourceApp,
      contentHash: Watcher.hash("text", Data(v.utf8))
    ).with(meta: c.meta)
    guard let id = try? store.upsert(new) else { return nil }
    let pb = Paster.pasteboard
    pb.clearContents()
    pb.setString(v, forType: .string)
    Paster.remember(pb, id: id)  // ours: never captured again
    Sync.shared?.kick()
    return id
  }
}

/// Above the preview text: one capsule per chip; a click pastes it. One line when it fits, else the
/// links on their own line (truncated in the middle) and the shorter chips below.
struct ChipRow: View {
  let chips: [SubItem]
  let paste: (Int) -> Void
  /// T23: the code chip shows its digits only while hovered.
  @State private var revealed = false

  var body: some View {
    let links = chips.indices.filter { chips[$0].kind == .link }
    let rest = chips.indices.filter { chips[$0].kind != .link }
    ViewThatFits(in: .horizontal) {
      row(Array(chips.indices))
      VStack(alignment: .leading, spacing: 6) {
        if !links.isEmpty { row(links) }
        if !rest.isEmpty { row(rest) }
      }
    }
  }

  private func row(_ indices: [Int]) -> some View {
    HStack(spacing: 6) { ForEach(indices, id: \.self) { chip($0) } }
  }

  private func chip(_ i: Int) -> some View {
    let chip = chips[i]
    return Button {
      paste(i)
    } label: {
      HStack(spacing: 4) {
        Image(systemName: chip.kind.symbol).foregroundStyle(Theme.muted)
        // the scheme is pasted, not shown: the room goes to the link itself
        Text(chip.value.replacing(/^https?:\/\//, with: "")).lineLimit(1).truncationMode(.middle)
          .blur(radius: chip.kind == .code && !revealed ? 4 : 0)
        Text("⌥\(i + 1)").fontWeight(.medium).foregroundStyle(Theme.muted).fixedSize()
      }
      .font(.system(size: 11))
      .padding(.horizontal, 7).padding(.vertical, 3)
      .overlay(Capsule().strokeBorder(Theme.hairline))
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .onHover { if chip.kind == .code { revealed = $0 } }
    .help("Paste just this (⌥\(i + 1)) · ⇧⌥\(i + 1) copies it")
    .accessibilityLabel("Paste \(chip.value)")
  }
}
