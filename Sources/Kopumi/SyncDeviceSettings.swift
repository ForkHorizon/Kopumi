// T39: Settings → Sync → the device list, Add Device (one-shot invite), Remove, direction.
import AppKit
import KopumiCore
import SwiftUI

struct DeviceRows: View {
  @ObservedObject var sync: Sync
  @ObservedObject var devices: SyncDevices
  @AppStorage(Prefs.syncDirectionKey) private var direction = SyncDirection.both

  var body: some View {
    Group {
      ForEach(devices.list) { row($0) }
      if let ask = devices.asking {
        question(ask)
      } else if let open = devices.open {
        code(open)
      } else {
        HStack {
          Button("Add Device…") { Task { await devices.invite() } }
          Spacer()
        }
      }
      if let n = devices.note { note(n) }
      Picker("Sync on this Mac", selection: $direction) {
        ForEach(SyncDirection.allCases, id: \.self) { Text($0.label).tag($0) }
      }
      .onChange(of: direction) { sync.kick(.fresh) }  // catch up on what was held back
    }
    .task {
      await devices.refresh()
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(15))
        if Windows.isVisible("settings") { await devices.refresh() }
      }
    }
    // A closed window keeps its views (Windows.show), so they may never disappear.
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
      if Windows.isWindow("settings", $0.object) { Task { await devices.refresh() } }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) {
      if Windows.isWindow("settings", $0.object) { hide() }
    }
    .onDisappear { hide() }
  }

  /// The code only works while someone looks at it, or is asked about a device.
  private func hide() {
    if devices.asking == nil { Task { await devices.closeInvite() } }
  }

  private func row(_ d: RelayDevice) -> some View {
    LabeledContent {
      if devices.isMe(d) {
        Text("This Mac")
      } else {
        Button("Remove…") { confirmRemove(d) }.accessibilityLabel("Remove \(d.title)")
      }
    } label: {
      Label {
        Text(d.title)
        Text(d.detail())
      } icon: {
        Image(systemName: d.symbol)
      }
    }
  }

  private func question(_ ask: JoinRequest) -> some View {
    LabeledContent {
      Button("Don't Add") { Task { await devices.answer(false) } }
      Button("Add") { Task { await devices.answer(true) } }.buttonStyle(.borderedProminent)
    } label: {
      Text(joinQuestion(name: ask.name, platform: ask.platform))
      Text("It will read everything you sync.")
    }
  }

  private func code(_ open: OpenInvite) -> some View {
    HStack(alignment: .top, spacing: 16) {
      if let qr = qrImage(open.invite.link, size: 140) {
        Image(qr, scale: 2, label: Text("Pairing code")).interpolation(.none)
          .frame(width: 140, height: 140)
          .background(PrivateWindow())
      }
      VStack(alignment: .leading, spacing: 8) {
        Text("Add a device").fontWeight(.medium)
        Text(
          "On an iPhone: scan the code in Kopumi, or paste the link there. On Android: Settings → "
            + "Scan Pairing Code. On another Mac: copy the link and paste it in Settings → Sync. "
            + "All need the latest Kopumi. This Mac then asks you before anything is shared."
        )
        .font(.caption).foregroundStyle(.secondary)
        Text("Works once, for \(Text(timerInterval: Date.now...max(.now, open.until)))")
          .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        HStack {
          Button("Copy Link") { copySecret(open.invite.link) }
          Button("Cancel") { Task { await devices.closeInvite() } }
        }
      }
    }
  }

  private func confirmRemove(_ d: RelayDevice) {
    let (alert, lost) = removeAlert(d, legacyLive: devices.legacyLive)
    guard alert.runModal() == .alertSecondButtonReturn else { return }
    Task { await devices.remove(d, lost: lost.state == .on) }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }
}

func joinQuestion(name: String?, platform: String?) -> String {
  let n = name ?? ""
  let p = platform ?? ""
  return "Add \(n.isEmpty ? "this device" : "“\(n)”")\(p.isEmpty ? "" : " (\(p))")?"
}

/// Cancel is the default; the checkbox also changes the sync key.
@MainActor
func removeAlert(_ d: RelayDevice, legacyLive: Bool) -> (NSAlert, lost: NSButton) {
  let a = NSAlert()
  a.messageText =
    d.legacy ? "Stop syncing with devices on an older Kopumi?" : "Remove “\(d.title)” from sync?"
  var text =
    d.legacy
    ? "Devices that haven't updated Kopumi stop syncing until you update and add them again."
    : "It stops syncing right away. Clips it already received stay on it."
  if legacyLive, !d.legacy {
    text +=
      " A device on an older Kopumi still uses the shared key this one knows, so if you don't "
      + "trust whoever has it, also change the sync key."
  }
  a.informativeText = text
  a.addButton(withTitle: "Cancel").keyEquivalent = "\r"
  a.addButton(withTitle: "Remove").hasDestructiveAction = true
  let lost = NSButton(
    checkboxWithTitle: "Lost or stolen: also change the sync key", target: nil, action: nil)
  lost.toolTip =
    "Your other devices get the new key by themselves. Devices on an older Kopumi stop syncing."
  lost.sizeToFit()
  if !d.legacy { a.accessoryView = lost }
  return (a, lost)
}

/// An old link holds the sync key itself: worth a question. Cancel is the default.
@MainActor
func confirmOldLink() -> Bool {
  let a = NSAlert()
  a.messageText = "Join with an old kind of link?"
  a.informativeText =
    "This link contains your sync key and never expires: anyone who sees it can read your clips. "
    + "Add Device on an updated Kopumi makes a link that works once."
  a.addButton(withTitle: "Cancel").keyEquivalent = "\r"
  a.addButton(withTitle: "Join Anyway")
  return a.runModal() == .alertSecondButtonReturn
}

/// While sync is off: `start` (turn on, join), or waiting for the other device's yes.
struct JoinRows<Start: View>: View {
  @ObservedObject var devices: SyncDevices
  @ViewBuilder let start: Start
  var body: some View {
    if devices.joining {
      LabeledContent {
        Button("Cancel") { devices.cancelJoin() }
      } label: {
        HStack(spacing: 8) {
          ProgressView().controlSize(.small)
          Text("Waiting for your other device to approve…")
        }
        Text("On that device, click Add in Settings → Sync.")
      }
    } else {
      start
      if let n = devices.note { Text(n).font(.caption).foregroundStyle(.secondary) }
    }
  }
}

/// Keeps the window out of screenshots and screen sharing while the code shows.
private struct PrivateWindow: NSViewRepresentable {
  final class Marker: NSView {
    private weak var covered: NSWindow?
    override func viewWillMove(toWindow new: NSWindow?) {
      super.viewWillMove(toWindow: new)
      covered?.sharingType = .readOnly
      new?.sharingType = .none
      covered = new
    }
  }
  func makeNSView(context: Context) -> Marker { Marker() }
  func updateNSView(_ view: Marker, context: Context) {}
}
