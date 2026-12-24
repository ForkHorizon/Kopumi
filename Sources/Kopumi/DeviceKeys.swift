// T39: this device's own relay token and X25519 key, one-shot invites, and how account keys are
// sealed to a device. Pure (vectors: invite.json). Protocol: protocol/SYNC.md, "Devices", "Invites".
import CryptoKit
import Foundation

typealias X25519 = Curve25519.KeyAgreement

/// HKDF-SHA256 with an empty salt, 32 bytes: every derived key of the protocol.
func hkdf(_ ikm: Data, _ info: String) -> SymmetricKey {
  HKDF<SHA256>.deriveKey(
    inputKeyMaterial: SymmetricKey(data: ikm), salt: Data(), info: Data(info.utf8),
    outputByteCount: 32)
}

func hexString(_ bytes: some Sequence<UInt8>) -> String {
  bytes.map { String(format: "%02x", $0) }.joined()
}

func randomBytes(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }

/// One device in one account: made when it joins (or first runs T39), kept in the Keychain.
struct DeviceKeys: Equatable {
  let token: String  // 64 hex characters: the bearer token
  let priv: Data  // X25519, raw 32 bytes

  static func create() -> DeviceKeys {
    DeviceKeys(token: hexString(randomBytes(32)), priv: X25519.PrivateKey().rawRepresentation)
  }

  /// The relay stores only this.
  var tokenHash: String { hexString(SHA256.hash(data: Data(token.utf8))) }
  var pub: Data {
    get throws { try X25519.PrivateKey(rawRepresentation: priv).publicKey.rawRepresentation }
  }

  var stored: Data { Data("\(token) \(priv.base64EncodedString())".utf8) }
  init(token: String, priv: Data) { (self.token, self.priv) = (token, priv) }
  init?(stored: Data) {
    let p = String(decoding: stored, as: UTF8.self).split(separator: " ")
    guard p.count == 2, p[0].count == 64, let k = Data(base64Encoded: String(p[1])), k.count == 32
    else { return nil }
    self.init(token: String(p[0]), priv: k)
  }
}

/// Account keys sealed to one device's public key.
enum KeyWrap {
  /// `prev`: the key of the epoch before, for a rotation: the relay, which hands out the public
  /// keys, can then neither read nor plant a key.
  static func key(priv: Data, pub: Data, info: String, prev: Data = Data()) throws -> SymmetricKey {
    let shared = try X25519.PrivateKey(rawRepresentation: priv)
      .sharedSecretFromKeyAgreement(with: X25519.PublicKey(rawRepresentation: pub))
    return hkdf(shared.withUnsafeBytes { Data($0) } + prev, info)
  }

  static func seal(_ keys: Data, _ key: SymmetricKey, aad: String) throws -> String {
    try AES.GCM.seal(keys, using: key, authenticating: Data(aad.utf8)).combined!
      .base64EncodedString()
  }

  static func open(_ wrapped: String, _ key: SymmetricKey, aad: String) throws -> Data {
    guard let d = Data(base64Encoded: wrapped) else { throw SyncError("bad base64") }
    return try AES.GCM.open(.init(combined: d), using: key, authenticating: Data(aad.utf8))
  }

  static let invite = "kopumi-wrap-v1"
  static let epoch = "kopumi-epoch-v1"
}

/// `kopumi://join`: what the QR code holds. No account key; works once, for 10 minutes.
struct Invite: Equatable {
  let relay: URL
  let account: String
  let secret: Data  // 16 bytes, never sent to the relay
  let inviterPub: Data  // X25519, one-time

  init(relay: URL, account: String, secret: Data, inviterPub: Data) {
    (self.relay, self.account, self.secret, self.inviterPub) = (relay, account, secret, inviterPub)
  }

  init?(link: String) {
    guard let q = linkQuery(link, host: "join"), let r = q["r"], let relay = URL(string: r),
      SyncAccount.allowed(relay), let a = q["a"], UUID(uuidString: a) != nil,
      let i = q["i"].flatMap({ base64url($0) as Data? }), i.count == 16,
      let e = q["e"].flatMap({ base64url($0) as Data? }), e.count == 32
    else { return nil }
    self.init(relay: relay, account: a.lowercased(), secret: i, inviterPub: e)
  }

  var link: String {
    makeLink(
      host: "join",
      [
        ("r", relay.absoluteString), ("a", account), ("i", base64url(secret)),
        ("e", base64url(inviterPub)),
      ])
  }

  /// The relay knows an invite by this.
  var id: String { hkdf(secret, "kopumi-invite-id").withUnsafeBytes { hexString($0) } }

  /// Proves a join came from someone who has the link; the relay can't make one.
  private func signed(_ pub: Data, _ tokenHash: String, _ devId: String) -> Data {
    pub + Data((tokenHash + devId).utf8)
  }
  func mac(pub: Data, tokenHash: String, devId: String) -> String {
    hexString(
      HMAC<SHA256>.authenticationCode(
        for: signed(pub, tokenHash, devId), using: hkdf(secret, "kopumi-invite-mac")))
  }
  func verifies(_ mac: String, pub: Data, tokenHash: String, devId: String) -> Bool {
    guard mac.count == 64, let code = Data(hexString: mac) else { return false }
    return HMAC<SHA256>.isValidAuthenticationCode(
      code, authenticating: signed(pub, tokenHash, devId),
      using: hkdf(secret, "kopumi-invite-mac"))
  }
}

extension Data {
  init?(hexString s: String) {
    guard s.count % 2 == 0 else { return nil }
    var d = Data()
    var i = s.startIndex
    while i < s.endIndex {
      let j = s.index(i, offsetBy: 2)
      guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
      d.append(b)
      i = j
    }
    self = d
  }
}

/// The query of a `kopumi://<host>?…` link, or nil if it isn't one.
func linkQuery(_ link: String, host: String) -> [String: String]? {
  guard let c = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
    c.scheme == "kopumi", c.host == host
  else { return nil }
  return Dictionary((c.queryItems ?? []).map { ($0.name, $0.value ?? "") }) { a, _ in a }
}

func makeLink(host: String, _ items: [(String, String)]) -> String {
  var c = URLComponents()
  c.scheme = "kopumi"
  c.host = host
  c.queryItems = items.map { .init(name: $0.0, value: $0.1) }
  // URLComponents leaves ":" and "/" unescaped in queries; escape them like encodeURIComponent.
  c.percentEncodedQuery = c.percentEncodedQuery?
    .replacingOccurrences(of: ":", with: "%3A").replacingOccurrences(of: "/", with: "%2F")
  return c.string!
}

/// A row of the relay's device list.
struct RelayDevice: Decodable, Equatable, Identifiable {
  let devId, name, platform, pub: String
  let lastSeen: Int64
  let gone, legacy: Bool
  var id: String { devId }

  /// The relay is not trusted with more than showing a name.
  var title: String { legacy ? "Devices with an older Kopumi" : name.isEmpty ? "Device" : name }
  var symbol: String {
    switch platform {
    case "macOS": "laptopcomputer"
    case "Android": "smartphone"
    case "iOS": "iphone"
    default: legacy ? "clock.arrow.circlepath" : "questionmark.circle"
    }
  }
  /// "macOS · last synced 2 min ago" (the relay notes the time at most once a minute).
  func detail(now: Date = .now) -> String {
    let at = Date(timeIntervalSince1970: Double(lastSeen) / 1000)
    let seen =
      lastSeen == 0
      ? "hasn't synced yet"
      : now.timeIntervalSince(at) < 90
        ? "last synced just now"
        : "last synced " + RelativeDateTimeFormatter().localizedString(for: at, relativeTo: now)
    return platform.isEmpty ? seen : "\(platform) · \(seen)"
  }
}

/// This Mac only; the relay never knows.
enum SyncDirection: String, CaseIterable {
  case both, send, receive
  var label: String {
    switch self {
    case .both: "Send and receive"
    case .send: "Only send"
    case .receive: "Only receive"
    }
  }
}

extension Prefs {
  static let syncDirectionKey = "syncDirection"
  static var syncDirection: SyncDirection {
    SyncDirection(rawValue: UserDefaults.standard.string(forKey: syncDirectionKey) ?? "") ?? .both
  }
}
