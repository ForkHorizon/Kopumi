// T26: the preview's text with the searched text bold and tinted, scrolled to its line.
import KopumiCore
import SwiftUI

struct MatchText: View {
  let text: String
  /// The search's free text (filters stripped).
  let query: String
  let font: Font

  var body: some View {
    let parts = Self.split(text, query)
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 3) {
          if !parts.head.isEmpty { Text(parts.head) }
          Text(parts.line).id("match")
        }
        .font(font).lineSpacing(3).textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .scrollIndicators(.never)
      .onAppear { proxy.scrollTo("match", anchor: .top) }
      .onChange(of: [text, query]) { proxy.scrollTo("match", anchor: .top) }
    }
  }

  /// `head`: the lines before the match's line (empty without a match); `line`: the rest, from the
  /// match's line on, the match bold and tinted (not colour alone).
  nonisolated static func split(
    _ text: String, _ query: String
  ) -> (head: String, line: AttributedString) {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let loose: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
    guard !q.isEmpty, let r = text.range(of: q, options: loose)
    else { return ("", AttributedString(text)) }
    let start = text[..<r.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) }
    var hit = AttributedString(text[r])
    hit.inlinePresentationIntent = .stronglyEmphasized
    hit.backgroundColor = Color.accentColor.opacity(0.28)
    let line =
      AttributedString(text[(start ?? text.startIndex)..<r.lowerBound]) + hit
      + AttributedString(text[r.upperBound...])
    // The head without its last newline: the VStack's spacing stands in for it.
    return (start.map { String(text[..<text.index(before: $0)]) } ?? "", line)
  }
}
