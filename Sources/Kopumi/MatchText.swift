// T26: the preview's text with the searched text bold and tinted, scrolled to its line. An NSTextView, so
// that ⌘I knows what is selected in it (T47); SwiftUI's Text doesn't tell.
import AppKit
import SwiftUI

struct MatchText: NSViewRepresentable {
  let text: String
  /// The search's free text (filters stripped).
  let query: String
  var mono = false
  /// The selection, empty or not, whenever it changes.
  var onSelect: (NSRange) -> Void = { _ in }

  func makeNSView(context: Context) -> NSScrollView {
    let scroll = NSScrollView()
    let tv = PreviewTextView(usingTextLayoutManager: false)
    tv.layoutManager?.allowsNonContiguousLayout = true  // long clips
    (tv.isEditable, tv.drawsBackground, scroll.drawsBackground) = (false, false, false)
    tv.textContainerInset = .zero
    tv.textContainer?.lineFragmentPadding = 0
    tv.textContainer?.widthTracksTextView = true
    tv.isVerticallyResizable = true
    tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
    tv.autoresizingMask = .width
    tv.delegate = context.coordinator
    scroll.documentView = tv
    return scroll
  }

  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let tv = scroll.documentView as? PreviewTextView else { return }
    let c = context.coordinator
    let key = [text, query, mono ? "m" : ""]
    guard c.shown != key else {
      c.onSelect = onSelect
      return
    }
    c.onSelect = { _ in }  // setting the text moves the selection
    c.shown = key
    tv.giveFocusBack()
    let (all, match) = Self.styled(text, query, mono: mono)
    tv.textStorage?.setAttributedString(all)
    tv.setSelectedRange(NSRange(location: 0, length: 0))
    c.onSelect = onSelect
    onSelect(NSRange(location: 0, length: 0))
    tv.show(match)
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
    var shown: [String] = []
    var onSelect: (NSRange) -> Void = { _ in }
    func textViewDidChangeSelection(_ n: Notification) {
      if let tv = n.object as? NSTextView { onSelect(tv.selectedRange()) }
    }
  }

  /// The text with the match bold and tinted (not colour alone), and where that is.
  static func styled(_ text: String, _ query: String, mono: Bool) -> (NSAttributedString, NSRange?)
  {
    let font = { (w: NSFont.Weight) in
      mono
        ? NSFont.monospacedSystemFont(ofSize: 12, weight: w)
        : NSFont.systemFont(ofSize: 13, weight: w)
    }
    let lines = NSMutableParagraphStyle()
    lines.lineSpacing = 3
    let out = NSMutableAttributedString(
      string: text,
      attributes: [
        .font: font(.regular), .foregroundColor: NSColor(Theme.ink), .paragraphStyle: lines,
      ])
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let loose: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
    guard !q.isEmpty, let r = text.range(of: q, options: loose) else { return (out, nil) }
    let range = NSRange(r, in: text)
    out.addAttributes(
      [
        .font: font(.semibold),
        .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.28),
      ], range: range)
    return (out, range)
  }
}

/// Read-only. Typing with it focused goes on in the field that had the keyboard before.
private final class PreviewTextView: NSTextView {
  private weak var before: NSTextField?

  override func becomeFirstResponder() -> Bool {
    before = (window?.firstResponder as? NSTextView)?.delegate as? NSTextField ?? before
    return super.becomeFirstResponder()
  }

  func giveFocusBack() {
    guard let window, window.firstResponder === self, let before, before.window === window else {
      return
    }
    window.makeFirstResponder(before)
    if let e = before.currentEditor() {  // not with all of it selected
      e.selectedRange = NSRange(location: (e.string as NSString).length, length: 0)
    }
  }

  override func keyDown(with e: NSEvent) {
    giveFocusBack()
    guard let r = window?.firstResponder, r !== self else { return super.keyDown(with: e) }
    r.keyDown(with: e)
  }

  private var match: NSRange?
  private var toShow = false

  /// The match's line at the top, or the start of the text; once there is a width to lay it out in.
  func show(_ match: NSRange?) {
    (self.match, toShow) = (match, true)
    needsLayout = true
  }

  override func layout() {
    super.layout()
    guard toShow, bounds.width > 0, enclosingScrollView?.contentView.bounds.height ?? 0 > 0 else {
      return
    }
    toShow = false
    var y: CGFloat = 0
    if let match, let lm = layoutManager {
      // everything above it, or its place is only a guess
      lm.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(match)))
      sizeToFit()
      let g = lm.glyphRange(forCharacterRange: match, actualCharacterRange: nil)
      y = lm.lineFragmentRect(forGlyphAt: g.location, effectiveRange: nil).minY
    }
    scroll(NSPoint(x: 0, y: y))
  }
}
