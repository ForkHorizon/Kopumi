// T29: the panel's cloud flow: secrets masked before the prompt is built, the consent sheet
// (exact command, size, masked count) and the live "leaves this Mac" line. Kept out of
// PanelModel/PanelView so they stay small.
import SwiftUI

extension PanelModel {
  /// T29: secrets are masked before the prompt is built; the unmasked prompt is kept only for a
  /// per-run "Send unmasked" from the consent sheet.
  func askCloud(
    _ action: ClipAction, _ text: PromptText, escalated: String? = nil,
    compose: (String) -> String
  ) {
    guard let masked = text.masked else {
      return finish(
        nil, else: "This action needs the secrets in this clip, and Kopumi never sends them itself."
      )
    }
    let send = CloudSend(
      action: action, masked: compose(masked), plain: compose(text.plain), secrets: text.secrets,
      escalated: escalated)
    if send.masked.count > CloudAI.maxCharacters {  // before asking: it would be refused anyway
      finish(
        nil,
        else: "Too long to send (\(send.masked.count.formatted()) characters, limit "
          + "\(CloudAI.maxCharacters.formatted())).")
    } else if escalated == nil, CloudAI.hasConsent(action.consentId) {
      runCloud(send, unmasked: false)
    } else {
      consent = send
    }
  }

  /// ↩ Send; `unmasked`: the sheet's "Send unmasked" button, this run only.
  func confirmCloud(unmasked: Bool = false) {
    guard let c = consent else { return }
    consent = nil
    if c.escalated == nil { CloudAI.grantConsent(c.action.consentId) }
    runCloud(c, unmasked: unmasked && !c.secrets.isEmpty)
  }

  private func runCloud(_ send: CloudSend, unmasked: Bool) {
    let prompt = unmasked ? send.plain : send.masked
    let secrets = unmasked ? [:] : send.secrets
    let id = UUID()
    // The newest stderr line, for this run only (a later action replaces cloudRun).
    let stderr: @Sendable (String) -> Void = { [weak self] line in
      Task { @MainActor in
        if self?.cloudRun?.id == id { self?.cloudRun?.stderr = line }
      }
    }
    let (command, seam) = (CloudAI.command, cloudSeam)  // the command the sheet showed
    start("\(send.action.title) in \(CloudAI.name)", describe: CloudAI.describe) {
      let out =
        if let seam { try await seam(prompt) } else {
          try await CloudAI.run(prompt, command: command, onStderr: stderr)
        }
      return Redactor.unmask(out, secrets)
    }
    cloudRun = CloudRun(id: id, characters: prompt.count, masked: secrets.count, started: .now)
  }
}

/// T29: a cloud send waiting for consent: the prompt with secrets masked, and without them.
struct CloudSend {
  let action: ClipAction
  let masked: String
  let plain: String
  let secrets: [String: String]  // ⟦SECRET_n⟧ → value
  let escalated: String?
}

struct CloudRun {
  let id: UUID
  let characters: Int
  let masked: Int
  let started: Date
  var stderr: String?
}

/// T29: what leaves this Mac, before it does: the exact command, the size, masked secrets.
struct ConsentSheet: View {
  @ObservedObject var model: PanelModel
  let send: CloudSend

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(
        send.escalated
          ?? "“\(send.action.title)” sends this clip's text to \(CloudAI.name), using your own "
          + "subscription. Kopumi asks once per action."
      )
      .lineSpacing(3)
      Text(CloudAI.command).font(.system(size: 10, design: .monospaced)).lineLimit(2)
        .truncationMode(.tail).foregroundStyle(Theme.muted)
      Text(
        "\(send.masked.count.formatted()) characters leave this Mac"
          + (send.secrets.isEmpty ? "" : " · \(secretsMasked(send.secrets.count))")
      )
      .fontWeight(.medium)
      if CloudAI.isCustom(CloudAI.command) {
        Text("Custom command: Kopumi can't limit what it does").foregroundStyle(Theme.warn)
      }
      if !send.secrets.isEmpty, send.plain.count <= CloudAI.maxCharacters {
        Button("Send unmasked, this time only") { model.confirmCloud(unmasked: true) }
          .buttonStyle(.link).font(.system(size: 11))
      }
    }
  }
}

/// T29: a running action; for the cloud, what is leaving this Mac, the time, and after 10 s the
/// CLI's newest stderr line.
struct RunningLine: View {
  let title: String
  let run: CloudRun?

  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      ProgressView().controlSize(.small)
      if let run {
        TimelineView(.periodic(from: run.started, by: 1)) { context in
          let seconds = max(0, Int(context.date.timeIntervalSince(run.started)))
          VStack(alignment: .leading, spacing: 4) {
            Text("\(title)… \(seconds) s")
            Text(
              "Sending \(run.characters.formatted()) characters to \(CloudAI.name) · leaves this Mac"
                + " · esc to stop"
            )
            .foregroundStyle(Theme.muted)
            if run.masked > 0 {
              Text(secretsMasked(run.masked)).foregroundStyle(Theme.muted)
            }
            if seconds >= 10, let line = run.stderr {
              Text(line).font(.system(size: 10, design: .monospaced)).lineLimit(1)
                .truncationMode(.head).foregroundStyle(Theme.muted)
            }
          }
        }
      } else {
        Text("\(title)…").foregroundStyle(Theme.muted)
      }
    }
  }
}

/// Never "safe": only what the patterns know is masked.
private func secretsMasked(_ n: Int) -> String {
  n == 1 ? "1 secret masked" : "\(n) secrets masked"
}
