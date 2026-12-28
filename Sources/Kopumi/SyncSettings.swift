// Settings → Sync: turn on or join, status, options, unpair. Devices: SyncDeviceSettings.swift.
import AppKit
import KopumiCore
import SwiftUI

/// Text field state (ObservableObject: @State is a macro the Command Line Tools can't expand).
@MainActor
final class SyncForm: ObservableObject {
  @Published var link = ""
  @Published var error: String?
  @Published var confirmRotate = false
  @Published var skew: String?
  @Published var askMove = false
  @Published var moveTo = ""
}

/// T10: a record stamped more than 10 min ahead of this Mac's clock (Store.clockSkewKey). Shown once.
func clockSkewNote(_ aheadMs: Int64) -> String {
  let min = aheadMs / 60_000
  let amount =
    min >= 48 * 60
    ? "\((min + 720) / 1440) days" : min >= 60 ? "\((min + 30) / 60) h" : "\(min) min"
  return
    "Another device's clock is about \(amount) ahead. Its changes win sync conflicts until it is "
    + "corrected: check its date and time settings."
}

/// Puts a secret on `pb` for this Mac only (no Universal Clipboard), marked concealed and
/// transient so Kopumi and other clipboard managers don't keep it (nspasteboard.org).
@MainActor
func copySecret(_ text: String, to pb: NSPasteboard = .general) {
  pb.prepareForNewContents(with: .currentHostOnly)
  pb.setString(text, forType: .string)
  for t in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
    pb.setData(Data(), forType: .init(t))
  }
}

struct SyncSection: View {
  @ObservedObject var sync: Sync
  @AppStorage("syncRelay") private var relay = "https://kopumi.forkhorizon.com"
  @StateObject private var form = SyncForm()
  @AppStorage(Prefs.remoteReplacesKey) private var remoteReplaces = true
  @AppStorage(Prefs.syncSourceTitlesKey) private var sourceTitles = false
  @AppStorage(Prefs.notifyEveryCopyKey) private var notifyEveryCopy = false

  var body: some View {
    Section("Sync") {
      if let a = sync.account {
        paired(a)
      } else {
        JoinRows(devices: sync.devices) { start }
      }
      if let e = form.error { note(e) }
    }
  }

  private var start: some View {
    Group {
      TextField("Relay", text: $relay, prompt: Text("https://relay.example.com"))
      HStack {
        Button("Turn On Sync") {
          guard let url = relayAddress(relay) else {
            form.error = "Enter your relay's https:// address."
            return
          }
          form.error = nil
          sync.create(relay: url)
        }
        Spacer()
      }
      TextField("Or join with a link", text: $form.link, prompt: Text("kopumi://join?…"))
      HStack {
        Button("Join") {
          form.error = nil
          if let invite = Invite(link: form.link) {
            form.link = ""
            sync.devices.join(invite)
          } else if let a = SyncAccount(link: form.link), a.later.isEmpty {
            guard confirmOldLink() else { return }
            form.link = ""
            try? sync.store.markAllDirty()
            sync.use(a)
          } else {
            form.error =
              form.link.hasPrefix("http")
              ? "That's a relay address: put it in Relay above and click Turn On Sync."
              : "That isn't a Kopumi link. On a device that already syncs, click Add Device and "
                + "copy the link."
          }
        }
        .disabled(form.link.isEmpty)
        Spacer()
      }
      note(
        "Clips are encrypted on this Mac before they leave it. The relay only stores data it "
          + "can't read. Secrets are never synced.")
    }
  }

  private func paired(_ a: SyncAccount) -> some View {
    Group {
      let host = a.relay.host() ?? a.relay.absoluteString
      LabeledContent("Status", value: sync.status.text(host: host))
      health
      LabeledContent("Relay", value: host)
      if let u = sync.usage { RelayUsageBar(usage: u) }
      LabeledContent("Diagnostics") {
        Button("Copy") {  // no key, token, link or clip text (diagnosticsReport)
          let pb = NSPasteboard.general
          pb.clearContents()
          pb.setString(sync.diagnostics(), forType: .string)
          Paster.remember(pb, id: nil)  // Kopumi's own write: never captured
        }
      }
      if !sync.blocked { DeviceRows(sync: sync, devices: sync.devices) }
      Picker("When a clip arrives from another device", selection: $remoteReplaces) {
        Text("Replace clipboard").tag(true)
        Text("Only show in Kopumi").tag(false)
      }
      note(
        "Only a copy made in the last 2 minutes that arrives live replaces the clipboard. Anything "
          + "older, or caught up after sleep, waits in Kopumi's list.")
      if !sync.phones.isEmpty {
        Toggle("Notify iPhone for every copy", isOn: $notifyEveryCopy)
        note(
          "Off, only what you send with Send to iPhone (⇧⌘↩ in the panel) shows a notification there. "
            + "On, new copies do too, at most one every 20 seconds.")
      }
      Toggle("Sync source window titles", isOn: $sourceTitles)
      note(
        "Where a clip was copied (a web page) syncs encrypted with it. Window titles and file "
          + "locations can name people and documents, so they stay on this Mac unless this is on.")
      LanRows(sync: sync)
      if let skew = form.skew { note(skew) }
      RelayLimitRows(sync: sync)
      MoveRelayRow(sync: sync, form: form)
      HStack {
        Button("Sync Now") { sync.kick(.user) }  // also clears "unpaired" / "account full"
        Button("Turn Off on This Mac") { Task { await sync.devices.leave() } }
        Spacer()
        Button("Unpair All Devices…") { form.confirmRotate = true }.disabled(sync.moving)
      }
      .confirmationDialog(
        "Unpair all devices?", isPresented: $form.confirmRotate
      ) {
        Button("Unpair All", role: .destructive) { Task { await sync.rotate() } }
      } message: {
        Text(
          "Clips on the relay are deleted and this Mac moves to a new sync key. Other devices "
            + "stop syncing until you pair them again. Clips already on each device stay there.")
      }
    }
    .onAppear {
      if let note = sync.unfinishedMove() { form.error = note }
      // One time: shown while this section is open, then forgotten until it happens again.
      guard let ms = (try? sync.store.kv(Store.clockSkewKey)).flatMap({ $0.flatMap(Int64.init) })
      else { return }
      form.skew = clockSkewNote(ms)
      try? sync.store.setKV(Store.clockSkewKey, nil)
    }
  }

  /// T12: last success, what waits, the hint with its one action, and info-only notes.
  @ViewBuilder private var health: some View {
    if let last = sync.status.lastSuccess {
      LabeledContent("Last successful sync", value: last.formatted(.relative(presentation: .named)))
    }
    if Prefs.syncDirection != .receive, let n = try? sync.store.pendingCount(), n > 0 {
      LabeledContent("Waiting to sync", value: "\(n) clip\(n == 1 ? "" : "s")")
    }
    if let hint = sync.hint {
      note(hint.text)
      switch hint.action {
      // the account is gone (or the relay has no room): pair again, or on another relay
      case .repair?: Button("Re-pair…") { sync.use(nil) }
      case .otherRelay?: Button("Use Another Relay…") { sync.use(nil) }
      default: EmptyView()
      }
    }
    if let n = sync.status.tooLargeNote(device: "Mac") { note(n) }
    if sync.store.sawUniversalClipboard() {
      note(
        "Universal Clipboard is also on: copies may arrive twice. Turn Handoff off to avoid doubles."
      )
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }
}
