// T39: this device's own relay token and X25519 key, one-shot invites, and how account keys are
// sealed to a device. Pure (vectors: invite.json). Protocol: protocol/SYNC.md, "Devices", "Invites".
import CryptoKit
import Foundation

public typealias X25519 = Curve25519.KeyAgreement

/// HKDF-SHA256 with an empty salt, 32 bytes: every derived key of the protocol.
func hkdf(_ ikm: Data, _ info: String) -> SymmetricKey {
  HKDF<SHA256>.deriveKey(
    inputKeyMaterial: SymmetricKey(data: ikm), salt: Data(), info: Data(info.utf8),
    outputByteCount: 32)
}

func hexString(_ bytes: some Sequence<UInt8>) -> String {
  bytes.map { String(format: "%02x", $0) }.joined()
}

public func randomBytes(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }

/// One device in one account: made when it joins (or first runs T39), kept in the Keychain.
public struct DeviceKeys: Equatable, Sendable {
  public let token: String  // 64 hex characters: the bearer token
  public let priv: Data  // X25519, raw 32 bytes

  public static func create() -> DeviceKeys {
    DeviceKeys(token: hexString(randomBytes(32)), priv: X25519.PrivateKey().rawRepresentation)
  }

  /// The relay stores only this.
  public var tokenHash: String { hexString(SHA256.hash(data: Data(token.utf8))) }
  public var pub: Data {
    get throws { try X25519.PrivateKey(rawRepresentation: priv).publicKey.rawRepresentation }
  }

  public var stored: Data { Data("\(token) \(priv.base64EncodedString())".utf8) }
  public init(token: String, priv: Data) { (self.token, self.priv) = (token, priv) }
  public init?(stored: Data) {
    let p = String(decoding: stored, as: UTF8.self).split(separator: " ")
    guard p.count == 2, p[0].count == 64, let k = Data(base64Encoded: String(p[1])), k.count == 32
    else { return nil }
    self.init(token: String(p[0]), priv: k)
  }
}

/// Account keys sealed to one device's public key.
public enum KeyWrap: Sendable {
  /// `prev`: the key of the epoch before, for a rotation: the relay, which hands out the public
  /// keys, can then neither read nor plant a key.
  public static func key(priv: Data, pub: Data, info: String, prev: Data = Data()) throws
    -> SymmetricKey
  {
    let shared = try X25519.PrivateKey(rawRepresentation: priv)
      .sharedSecretFromKeyAgreement(with: X25519.PublicKey(rawRepresentation: pub))
    return hkdf(shared.withUnsafeBytes { Data($0) } + prev, info)
  }

  public static func seal(_ keys: Data, _ key: SymmetricKey, aad: String) throws -> String {
    try AES.GCM.seal(keys, using: key, authenticating: Data(aad.utf8)).combined!
      .base64EncodedString()
  }

  public static func open(_ wrapped: String, _ key: SymmetricKey, aad: String) throws -> Data {
    guard let d = Data(base64Encoded: wrapped) else { throw SyncError("bad base64") }
    return try AES.GCM.open(.init(combined: d), using: key, authenticating: Data(aad.utf8))
  }

  public static let invite = "kopumi-wrap-v1"
  public static let epoch = "kopumi-epoch-v1"
}

/// `kopumi://join`: what the QR code holds. No account key; works once, for 10 minutes.
public struct Invite: Equatable, Sendable {
  public let relay: URL
  public let account: String
  let secret: Data  // 16 bytes, never sent to the relay
  public let inviterPub: Data  // X25519, one-time

  public init(relay: URL, account: String, secret: Data, inviterPub: Data) {
    (self.relay, self.account, self.secret, self.inviterPub) = (relay, account, secret, inviterPub)
  }

  public init?(link: String) {
    guard let q = linkQuery(link, host: "join"), let r = q["r"], let relay = URL(string: r),
      SyncAccount.allowed(relay), let a = q["a"], UUID(uuidString: a) != nil,
      let i = q["i"].flatMap({ base64url($0) as Data? }), i.count == 16,
      let e = q["e"].flatMap({ base64url($0) as Data? }), e.count == 32
    else { return nil }
    self.init(relay: relay, account: a.lowercased(), secret: i, inviterPub: e)
  }

  public var link: String {
    makeLink(
      host: "join",
      [
        ("r", relay.absoluteString), ("a", account), ("i", base64url(secret)),
        ("e", base64url(inviterPub)),
      ])
  }

  /// The relay knows an invite by this.
  public var id: String { hkdf(secret, "kopumi-invite-id").withUnsafeBytes { hexString($0) } }

  /// Proves a join came from someone who has the link; the relay can't make one.
  private func signed(_ pub: Data, _ tokenHash: String, _ devId: String) -> Data {
    pub + Data((tokenHash + devId).utf8)
  }
  public func mac(pub: Data, tokenHash: String, devId: String) -> String {
    hexString(
      HMAC<SHA256>.authenticationCode(
        for: signed(pub, tokenHash, devId), using: hkdf(secret, "kopumi-invite-mac")))
  }
  public func verifies(_ mac: String, pub: Data, tokenHash: String, devId: String) -> Bool {
    guard mac.count == 64, let code = Data(hexString: mac) else { return false }
    return HMAC<SHA256>.isValidAuthenticationCode(
      code, authenticating: signed(pub, tokenHash, devId),
      using: hkdf(secret, "kopumi-invite-mac"))
  }
}

extension Data {
  public init?(hexString s: String) {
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
public struct RelayDevice: Decodable, Equatable, Identifiable, Sendable {
  public let devId, name, platform, pub: String
  let lastSeen: Int64
  public let gone, legacy: Bool

  /// One that is still on the account.
  public init(
    devId: String, name: String, platform: String, lastSeen: Int64 = 0, legacy: Bool = false
  ) {
    (self.devId, self.name, self.platform, self.pub) = (devId, name, platform, "")
    (self.lastSeen, self.gone, self.legacy) = (lastSeen, false, legacy)
  }
  public var id: String { devId }

  /// The relay is not trusted with more than showing a name.
  public var title: String {
    legacy ? "Devices with an older Kopumi" : name.isEmpty ? "Device" : name
  }
  public var symbol: String {
    switch platform {
    case "macOS": "laptopcomputer"
    case "Android": "smartphone"
    case "iOS": "iphone"
    default: legacy ? "clock.arrow.circlepath" : "questionmark.circle"
    }
  }
  /// "macOS · last synced 2 min ago" (the relay notes the time at most once a minute).
  public func detail(now: Date = .now) -> String {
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
public enum SyncDirection: String, CaseIterable, Sendable {
  case both, send, receive
  public var label: String {
    switch self {
    case .both: "Send and receive"
    case .send: "Only send"
    case .receive: "Only receive"
    }
  }
}
