// T41: "Send to iPhone": the clip goes to the relay as always, then the relay pushes it to that iPhone
// through Apple. Protocol: protocol/SYNC.md, "Push to iPhones". On the iPhone: KopumiIOS/Notify.
import AppKit
import KopumiCore

/// How it went, as the user is told. Nothing here says that the iPhone showed it: nobody knows.
enum PhoneSend: Equatable {
  case delivered
  /// Apple no longer knows the iPhone's token.
  case reopen
  /// It never sent one, or its notifications are off.
  case silent
  case relayNotSetUp, relayTooOld, tooMany, waiting, unpaired
  /// Not even on the relay yet.
  case offline
  case tooLarge, secret

  /// The relay's reply to `/notify`.
  init(code: Int, body: Data) {
    let reply = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    let why = reply["reason"] as? String ?? reply["error"] as? String
    self =
      switch (code, reply["state"] as? String, why) {
      case (200, "delivered", _): .delivered
      case (200, "token-dead", _): .reopen
      case (200, _, "no push token"): .silent
      case (200, _, "push not configured"): .relayNotSetUp
      case (404, _, "no such device"): .unpaired
      case (404, _, "not found"): .relayTooOld
      case (429, _, _): .tooMany
      default: .waiting
      }
  }

  func text(_ phone: String) -> String {
    switch self {
    case .delivered: "Sent to \(phone) ✓"
    case .reopen: "\(phone) needs to re-open Kopumi"
    case .silent: "Queued: open Kopumi on \(phone) and allow notifications"
    case .relayNotSetUp: "Queued: the relay can't send notifications yet"
    case .relayTooOld: "Queued: the relay needs an update to send notifications"
    case .tooMany: "Queued: too many at once. \(phone) gets it when Kopumi opens"
    case .waiting: "Queued: \(phone) gets it when Kopumi opens"
    case .offline: "Queued: not on the relay yet. \(phone) gets it at the next sync"
    case .unpaired: "\(phone) isn't paired any more"
    case .tooLarge: "Too large to send"
    case .secret: "Secrets stay on this Mac"
    }
  }
}

/// `sealed`: the record exactly as it was pushed; left out when a push can't hold it.
func notifyBody(to: String, seq: Int64, id: String, sealed: String?) -> [String: Any] {
  var body: [String: Any] = ["to": to, "seq": seq, "id": id]
  if let sealed, sealed.utf8.count <= SyncWire.maxInline { body["data"] = sealed }
  return body
}

extension Sync {
  /// What `push` keeps for a clip on its way to an iPhone.
  struct Pushed {
    var seq: Int64 = 0
    var sealed: String?
  }

  /// Where a clip can be sent now.
  var phones: [RelayDevice] {
    guard account != nil, !blocked, direction() != .receive else { return [] }
    return devices.phones
  }

  /// `onPurpose`: marked as sent there (T38), so the other Macs leave their clipboards alone.
  func send(_ id: String, to phone: RelayDevice, onPurpose: Bool = true) async -> PhoneSend {
    guard let a = account else { return .unpaired }
    if onPurpose, ((try? store.markSent(id: id, to: phone.devId)) ?? nil) == nil { return .secret }
    pushed[id] = Pushed()
    defer { pushed[id] = nil }
    kick(.fresh)
    // A picture goes up before its record, so this may take a while.
    let deadline = ContinuousClock.now + .seconds(60)
    while (try? store.isPushed(id: id)) != true {
      guard account?.device == a.device, !blocked, (status.retryAt ?? .distantPast) <= .now,
        ContinuousClock.now < deadline
      else { return .offline }
      try? await Task.sleep(for: .milliseconds(50))
    }
    if ((try? store.kv("toolarge:" + id)) ?? nil) != nil { return .tooLarge }
    let p = pushed[id] ?? Pushed()
    var req = request(a, "/notify", method: "POST")
    req.httpBody = try? JSONSerialization.data(
      withJSONObject: notifyBody(to: phone.devId, seq: p.seq, id: id, sealed: p.sealed))
    guard let (data, resp) = try? await URLSession.shared.data(for: req) else { return .waiting }
    let sent = PhoneSend(code: (resp as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    if sent == .unpaired { await devices.refresh() }  // removed on another device
    return sent
  }

  /// With a word about it on screen.
  func sendAndTell(_ id: String, to phone: RelayDevice) {
    Toast.show(text: "Sending to \(phone.title)…", seconds: 60)
    Task { Toast.show(text: await send(id, to: phone).text(phone.title)) }
  }

  /// "Notify iPhone for every copy": the clip just copied here.
  // ponytail: one that comes within 20 s of the last isn't announced, only synced. The relay takes 6 a
  // minute, and what is sent on purpose needs room there.
  func notifyCopy(now: Int64 = nowMs()) {
    guard Prefs.notifyEveryCopy, let phone = phones.first, let clip = copyToNotify(now: now)
    else { return }
    lastCopyNotice = now
    Task { await send(clip.id, to: phone, onPurpose: false) }
  }

  func copyToNotify(now: Int64) -> Clip? {
    guard now - lastCopyNotice >= 20_000, let clip = store.latestToSend(),
      !clip.lastUsedElsewhere, now - clip.lastUsedAt < 5_000
    else { return nil }
    return clip
  }
}

extension Clip {
  /// Never a secret or a code. Files have nothing to paste on an iPhone.
  var canGoToPhone: Bool { !sensitive && kind != .files && kind != .otp }
}

extension Store {
  /// Nil if the latest is a secret or files: an older clip isn't what "latest" says.
  func latestToSend() -> Clip? {
    let latest = ((try? recent(limit: 50)) ?? []).max { $0.lastUsedAt < $1.lastUsedAt }
    return latest?.canGoToPhone == true ? latest : nil
  }
}

extension Prefs {
  static let notifyEveryCopyKey = "notifyEveryCopy"
  static var notifyEveryCopy: Bool { UserDefaults.standard.bool(forKey: notifyEveryCopyKey) }
}

// MARK: - Panel and menu

extension ClipAction {
  private static let phoneId = "phone.send:"

  /// One for each iPhone on the account.
  @MainActor static func phones(for clip: Clip) -> [ClipAction] {
    guard clip.canGoToPhone else { return [] }
    return (Sync.shared?.phones ?? []).map {
      .init(
        id: phoneId + $0.devId, title: "Send to \($0.title)", symbol: "iphone", kinds: [],
        engine: .local { _ in nil })
    }
  }

  @MainActor var phone: RelayDevice? {
    guard id.hasPrefix(Self.phoneId) else { return nil }
    return Sync.shared?.phones.first { Self.phoneId + $0.devId == id }
  }
}

extension PanelModel {
  /// ⇧⌘↩: the selected clip to the first iPhone. False without one, or with an action, its result or a
  /// question open: the key keeps its old meaning.
  func sendToPhone() -> Bool {
    guard picked.isEmpty, focus != .actions, result == nil, consent == nil, let clip = selected,
      let phone = Sync.shared?.phones.first
    else {
      return false
    }
    sendToPhone(clip, phone)
    return true
  }

  func sendToPhone(_ clip: Clip, _ phone: RelayDevice) {
    close()
    guard clip.canGoToPhone else {
      return Toast.show(
        text: clip.kind == .files
          ? "Files can't go to \(phone.title) yet" : PhoneSend.secret.text(phone.title))
    }
    Sync.shared?.sendAndTell(clip.id, to: phone)
  }

  var phoneHint: [(String, String)] {
    guard picked.isEmpty, selected?.canGoToPhone == true, let p = Sync.shared?.phones.first else {
      return []
    }
    return [("⇧⌘↩", "Send to \(p.title)")]
  }
}

extension MenuController {
  /// "Send Latest to iPhone", or a submenu when there are several.
  func addPhoneRows() {
    let phones = Sync.shared?.phones ?? []
    guard let clip = store.latestToSend(), let first = phones.first else { return }
    func row(_ title: String, _ phone: RelayDevice) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: #selector(sendLatest(_:)), keyEquivalent: "")
      (item.target, item.representedObject) = (self, [clip.id, phone.devId])
      return item
    }
    if phones.count == 1 {
      menu.addItem(row("Send Latest to \(first.title)", first))
    } else {
      let item = menu.addItem(withTitle: "Send Latest to", action: nil, keyEquivalent: "")
      item.submenu = NSMenu()
      for p in phones { item.submenu?.addItem(row(p.title, p)) }
    }
    menu.addItem(.separator())
  }

  @objc func sendLatest(_ sender: NSMenuItem) {
    guard let ids = sender.representedObject as? [String], let sync = Sync.shared,
      let phone = sync.phones.first(where: { $0.devId == ids[1] })
    else { return }
    sync.sendAndTell(ids[0], to: phone)
  }
}
