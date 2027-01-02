// Sync account: keys and pairing link, base64url, Keychain storage. Protocol: protocol/SYNC.md
import CryptoKit
import Foundation
import Security

/// One device's membership of an account: the account's keys and the device's own.
public struct SyncAccount: Equatable, Sendable {
  public let relay: URL
  public let id: String
  public let key: Data  // 32 bytes, never sent to the relay
  /// Keys of epochs 1, 2, … (T39: "also change the sync key"); `key` is epoch 0.
  public var later: [Data] = []
  /// This device's own token and key pair (T39).
  public var device = DeviceKeys.create()

  public static func create(relay: URL) -> SyncAccount {
    SyncAccount(relay: relay, id: UUID().uuidString.lowercased(), key: randomBytes(32))
  }

  public init(relay: URL, id: String, key: Data) {
    self.relay = relay
    self.id = id
    self.key = key
  }

  /// The keys of every epoch, oldest first, as an invite hands them over and the Keychain keeps them.
  public init?(relay: URL, id: String, keys: Data) {
    guard !keys.isEmpty, keys.count % 32 == 0 else { return nil }
    let all = stride(from: 0, to: keys.count, by: 32).map { Data(keys.dropFirst($0).prefix(32)) }
    self.init(relay: relay, id: id, key: all[0])
    later = Array(all.dropFirst())
  }

  /// A `kopumi://pair` link: how this Mac stores the account, and what devices showed before T39.
  public init?(link: String) {
    guard let q = linkQuery(link, host: "pair"), let r = q["r"], let relay = URL(string: r),
      Self.allowed(relay), let a = q["a"], UUID(uuidString: a) != nil,
      let k = q["k"], let keys: Data = base64url(k)
    else { return nil }
    self.init(relay: relay, id: a.lowercased(), keys: keys)
  }

  /// https; plain http only to this machine, in debug builds (test relays).
  public static func allowed(_ relay: URL) -> Bool {
    if relay.scheme == "https" { return relay.host() != nil }
    #if DEBUG
      return relay.scheme == "http" && ["localhost", "127.0.0.1"].contains(relay.host() ?? "")
    #else
      return false
    #endif
  }

  /// Holds the account's keys: for the Keychain, never shown (T39: devices are added by `Invite`).
  public var link: String {
    makeLink(host: "pair", [("r", relay.absoluteString), ("a", id), ("k", base64url(keys))])
  }

  public var keys: Data { later.reduce(key, +) }
  public var epoch: Int { later.count }
  public var newestKey: Data { later.last ?? key }
  public var encKey: SymmetricKey { hkdf(newestKey, "kopumi-enc-v1") }
  /// The token all devices shared before T39; now it only registers this one.
  public var authToken: String {
    hkdf(newestKey, "kopumi-auth-v1").withUnsafeBytes { hexString($0) }
  }
  public var base: URL { relay.appending(path: "v1/a/\(id)") }

  public func seal(_ plaintext: Data, id: String) throws -> String {
    try AES.GCM.seal(plaintext, using: encKey, authenticating: Data(id.utf8)).combined!
      .base64EncodedString()
  }

  public func open(_ sealed: String, id: String) throws -> Data {
    guard let data = Data(base64Encoded: sealed) else { throw SyncError("bad base64") }
    let box = try AES.GCM.SealedBox(combined: data)
    // The newest key first; older records (and pictures, which don't name their epoch) fall back.
    for k in later.reversed() {
      if let plain = try? AES.GCM.open(
        box, using: hkdf(k, "kopumi-enc-v1"), authenticating: Data(id.utf8))
      {
        return plain
      }
    }
    return try AES.GCM.open(
      box, using: hkdf(key, "kopumi-enc-v1"), authenticating: Data(id.utf8))
  }
}

public func base64url(_ d: Data) -> String {
  d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

func base64url(_ s: String) -> Data? {
  var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
  b += String(repeating: "=", count: (4 - b.count % 4) % 4)
  return Data(base64Encoded: b)
}

public struct SyncError: LocalizedError, Sendable {
  let message: String
  /// The relay's HTTP status, if it replied.
  public var code: Int?
  /// What the reply means for the sync loop (T12); from `code` unless the caller knows more.
  public var kind: RelayError
  /// A relay reply that wasn't a success; the body tells "removed" from "unpaired".
  public init(code: Int, body: Data) {
    let kind = RelayError(code, body: String(decoding: body, as: UTF8.self))
    self.init(kind.text, code: code, kind: kind)
  }
  public init(_ message: String, code: Int? = nil, kind: RelayError? = nil) {
    self.message = message
    self.code = code
    self.kind = kind ?? RelayError(code)
  }
  public var errorDescription: String? { message }
}

/// The account (as its link) and this device's own keys, in the Keychain: the login one on the Mac;
/// on iOS an access group the app shares with its extensions, readable after the first unlock.
public struct SyncKeychain: Sendable {
  let service: String
  var accessGroup: String?

  public init(service: String, accessGroup: String? = nil) {
    self.service = service
    self.accessGroup = accessGroup
  }

  private func query(_ item: String) -> [String: Any] {
    var q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service, kSecAttrAccount as String: item,
    ]
    if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
    return q
  }

  private func read(_ item: String) -> (Data?, OSStatus) {
    var q = query(item)
    q[kSecReturnData as String] = true
    var out: AnyObject?
    let status = SecItemCopyMatching(q as CFDictionary, &out)
    return (out as? Data, status)
  }

  private func attributes(_ value: Data) -> [String: Any] {
    var new: [String: Any] = [kSecValueData as String: value]
    if accessGroup != nil {
      new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    }
    return new
  }

  private func write(_ item: String, _ value: Data?) {
    guard let value else {
      SecItemDelete(query(item) as CFDictionary)
      return
    }
    // In place: a write that fails leaves the old value, not nothing.
    let new = attributes(value)
    var status = SecItemUpdate(query(item) as CFDictionary, new as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(query(item).merging(new) { $1 } as CFDictionary, nil)
    }
    if status != errSecSuccess { print("keychain: \(item) not saved, status \(status)") }
  }

  /// F12: the key secrets are sealed with (`Store.secrets`), made if there is none. Only added, never
  /// replaced: two processes that both make one end with the same. Nil when the Keychain is locked or
  /// denied, which is not "there is none".
  public func historyKey() -> SecretBox? {
    var (key, status) = read("historyKey")
    if status == errSecItemNotFound {
      SecItemAdd(
        query("historyKey").merging(attributes(randomBytes(32))) { $1 } as CFDictionary, nil)
      (key, status) = read("historyKey")
    }
    if status != errSecSuccess { print("keychain: no history key, status \(status)") }
    return key.flatMap(SecretBox.init)
  }

  public func load() -> SyncAccount? {
    guard let d = read("account").0, var a = SyncAccount(link: String(decoding: d, as: UTF8.self))
    else { return nil }
    let (stored, status) = read("deviceToken")
    if let keys = stored.flatMap(DeviceKeys.init(stored:)) {
      a.device = keys
    } else if status != errSecSuccess, status != errSecItemNotFound {
      return nil  // locked or denied, like the account's own item: never replace what's there
    } else {
      write("deviceToken", a.device.stored)  // paired before T39: Sync registers it at the relay
    }
    return a
  }

  public func save(_ a: SyncAccount?) {
    write("deviceToken", a?.device.stored)
    write("account", a.map { Data($0.link.utf8) })
  }
}
