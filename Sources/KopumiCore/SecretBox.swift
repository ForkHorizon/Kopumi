// F12: how a secret's text is kept on disk: sealed with a key that lives in the Keychain.
import CryptoKit
import Foundation

/// Two keys made from the Keychain's 32 bytes: one seals a secret's text, one hashes its content hash.
/// An unkeyed hash of a card number or a short password can be guessed, so it is kept sealed too.
public struct SecretBox: Equatable, Sendable {
  private let sealKey, hashKey: SymmetricKey

  /// Nil unless `key` is 32 bytes.
  public init?(key: Data) {
    guard key.count == 32 else { return nil }
    sealKey = hkdf(key, "kopumi-secret-seal")
    hashKey = hkdf(key, "kopumi-secret-hash")
  }

  private struct Content: Codable {
    let text, hash: String
  }

  /// AES-256-GCM, `nonce || ciphertext || tag`, of `{"text": …, "hash": <the unkeyed contentHash>}`.
  func seal(_ text: String, hash: String) throws -> Data {
    try AES.GCM.seal(JSONEncoder().encode(Content(text: text, hash: hash)), using: sealKey)
      .combined!
  }

  /// Nil for anything this key didn't seal.
  func open(_ sealed: Data) -> (text: String, hash: String)? {
    guard let box = try? AES.GCM.SealedBox(combined: sealed),
      let json = try? AES.GCM.open(box, using: sealKey),
      let c = try? JSONDecoder().decode(Content.self, from: json)
    else { return nil }
    return (c.text, c.hash)
  }

  /// What a secret's row has as `contentHash`.
  func keyedHash(_ hash: String) -> String {
    "secret:" + hexString(HMAC<SHA256>.authenticationCode(for: Data(hash.utf8), using: hashKey))
  }
}

/// A secret can't be stored: never as plain text instead.
public struct NoSecretKey: LocalizedError, Sendable {
  public var errorDescription: String? {
    "Secrets aren't being saved: Kopumi can't read its key in the Keychain."
  }
}
