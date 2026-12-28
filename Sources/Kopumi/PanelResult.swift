// T28: an AI action's result: ↩ result, ⌥↩ plain, ⇧↩ the original, ⇥ through Diff → Result →
// Original, and the word diff (off the main actor, only for the newest action). Kept out of
// PanelModel/PanelView so they stay small.
import KopumiCore
import SwiftUI

extension PanelModel {
  enum ResultView { case diff, result, original }

  /// ⇥ on a result: Diff → Result → Original (Result ↔ Original without a diff).
  func cycleView() {
    let order: [ResultView] = diff != nil ? [.diff, .result, .original] : [.result, .original]
    resultView = order[((order.firstIndex(of: resultView) ?? -1) + 1) % order.count]
  }

  /// ↩: paste the AI result, run the chosen action, or paste the clip. On a result ⇧↩ pastes the
  /// original clip itself (no derived clip, T28).
  func enter(forcePlain: Bool, shift: Bool = false) {
    if pin.rename != nil {
      saveName()  // T47
    } else if pin.form != nil {
      submitForm(forcePlain: forcePlain)
    } else if skill.form != nil {
      confirmSave()  // T44
    } else if consent != nil {
      confirmCloud()  // "Send unmasked" is a button in the sheet only (T29)
    } else if result != nil, shift {
      if selected?.id == actionClip { paste(forcePlain: forcePlain) }
    } else if result != nil {
      acceptResult(forcePlain: forcePlain)  // T34: over the selection, or pasted
    } else if focus == .actions, actionSelection == Self.askRow {
      runAsk(cloud: forcePlain)  // T44
    } else if focus == .actions {
      runAction()
    } else if forcePlain, shift, pasteWithSource() {  // T33: ⌥⇧↩
      return
    } else {
      if forcePlain { ChordPaste.countPlainEnter() }  // T31: the tip after 5
      paste(forcePlain: forcePlain)
    }
  }

  /// Saves the result as a new clip (linked to its source) and pastes it.
  func pasteResult(forcePlain: Bool) {
    guard let clip = saveResult() else { return }
    close()
    undoCenter.pastedAI {
      Paster.paste(
        clip, blobs: [], target: target?.bundleIdentifier, forcePlain: forcePlain, post: postPaste)
    }
  }

  func saveResult() -> Clip? {
    guard let r = result, let source = selected, source.id == actionClip else { return nil }
    // T44: a step may leave nothing but a key; that is a secret like any other copy of it
    var new =
      isSensitive(r)
      ? capturedText(r, sourceApp: source.sourceApp)
      : NewClip(
        kind: classify(r).kind, text: r, sourceApp: source.sourceApp,
        contentHash: Watcher.hash("text", Data(r.utf8)))
    new.derivedFrom = source.id
    return (try? store.upsert(new)).flatMap { try? store.clip(id: $0) }
  }

  func clearResultView() {
    (resultView, diff, diffNote) = (.result, nil, nil)
    note = nil
    (skill.form, skill.saved, pin) = (nil, nil, PinState())
    justCopied.moved = false
  }

  /// T28: diffs off the main actor; lands only while this action's result is still the one shown.
  /// Shown when ≥ 40% of the words are kept, else the plain result with a note.
  func showDiff(_ original: String, _ r: String, _ gen: Int) {
    Task {
      try? await Task.sleep(for: diffDelay)
      let d = await Task.detached(priority: .userInitiated) { Diff.compute(original, r) }.value
      guard gen == actionGen, result == r else { return }
      guard let d else {
        diffNote = "Too long to compare. Diff not shown"
        return
      }
      if d.keptRatio >= Diff.minKept {
        diff = d
        if resultView == .result { resultView = .diff }  // the user may have pressed ⇥ meanwhile
      } else {
        let drift = d.drifted.isEmpty ? "" : " · " + Diff.driftLabel(d.drifted.count)
        diffNote = "Rewritten. Diff not shown" + drift
      }
    }
  }
}

/// The result pane: the diff with its header, or the plain result (with why there's no diff), or
/// the original clip.
struct ResultPane: View {
  @ObservedObject var model: PanelModel
  let result: String

  var body: some View {
    let original = model.selected.flatMap { $0.id == model.actionClip ? $0.text : nil }
    section(model.resultView.title) {
      if model.justCopied.moved {  // T34
        Label(
          "The selection changed, so nothing was pasted. ↩ copies the result.",
          systemImage: "exclamationmark.triangle.fill"
        )
        .font(.system(size: 11)).foregroundStyle(Theme.warn)
      }
      let d = model.resultView == .diff ? model.diff : nil
      if let d {
        diffHeader(d)
      } else if model.resultView == .result, let note = model.diffNote {
        Text(note).font(.system(size: 11)).foregroundStyle(Theme.muted)
      }
      SkillLine(model: model)  // T44
      ScrollView {
        Group {
          if let d {
            Text(diffText(d.segments))
          } else {
            Text(model.resultView == .original ? original ?? "" : result)
          }
        }
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}

extension PanelModel.ResultView {
  var title: String {
    switch self {
    case .diff: "Diff"
    case .result: "Result"
    case .original: "Original"
    }
  }
}

/// T28: "4 changes · 212→118 words", then the facts that may have changed (advisory, amber + icon).
private func diffHeader(_ d: Diff.Result) -> some View {
  HStack(spacing: 6) {
    let n = d.changes
    Text("\(n) change\(n == 1 ? "" : "s") · \(d.words.before)→\(d.words.after) words")
      .foregroundStyle(Theme.muted)
    if !d.drifted.isEmpty {
      Label(
        Diff.driftLabel(d.drifted.count),
        systemImage: "exclamationmark.triangle.fill"
      )
      .foregroundStyle(Theme.warn)
      .help("Check: " + d.drifted.joined(separator: ", "))
    }
  }
  .font(.system(size: 11))
}

/// T28: removed = red strikethrough, added = green underline; a changed fact also gets an amber
/// dotted underline. Never colour alone.
func diffText(_ segments: [Diff.Segment]) -> AttributedString {
  var out = AttributedString()
  for seg in segments {
    var a = AttributedString(seg.text)
    switch seg.kind {
    case .same: break
    case .removed:
      a.foregroundColor = Theme.removed
      a.strikethroughStyle = .single
    case .added:
      a.foregroundColor = Theme.added
      a.underlineStyle = .single
    }
    if seg.flagged { a.underlineStyle = Text.LineStyle(pattern: .dot, color: Theme.warn) }
    out += a
  }
  return out
}
