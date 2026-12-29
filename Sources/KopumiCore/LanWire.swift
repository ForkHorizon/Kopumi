// LAN blob transfers (T49), the parts without a network: key, service name, request, and what a
// server lets through. Protocol: protocol/SYNC.md, "LAN".
import CryptoKit
import Foundation

public enum LanWire {
  public static let service = "_kopumi._tcp"
  static let path = "/v1/lan/blob/"
  /// A file too big for the relay, in frames (`meta.lanOnly`).
  static let filePath = "/v1/lan/file/"
  public static let maxHead = 8192
  /// The relay's own limit for a sealed blob.
  public static let maxBody = 12_000_000

  /// The service name of the UTC day `now` falls on: says nothing about the device or its owner.
  public static func name(_ key: SymmetricKey, now: Int64) -> String {
    let day = Date(timeIntervalSince1970: Double(now) / 1000)
      .formatted(.iso8601.year().month().day())
    return String(hexString(hmac(key, "name:" + day)).prefix(16))
  }

  /// Is `found` a device of this account? Yesterday's and tomorrow's names count (clocks differ), and
  /// so does "<name> (2)", which mDNS makes when two devices of the account share the network.
  public static func matches(_ found: String, _ key: SymmetricKey, now: Int64) -> Bool {
    [Int64(-86_400_000), 0, 86_400_000].contains { off in
      let name = name(key, now: now + off)
      return found == name || found.hasPrefix(name + " (")
    }
  }

  static func hmac(_ key: SymmetricKey, _ s: String) -> HMAC<SHA256>.MAC {
    HMAC<SHA256>.authenticationCode(for: Data(s.utf8), using: key)
  }

  static func signed(_ target: String, ts: Int64, nonce: String) -> String {
    "GET\n\(target)\n\(ts)\n\(nonce)"
  }

  static func validId(_ id: String) -> Bool {
    (1...64).contains(id.utf8.count)
      && id.utf8.allSatisfy { UInt8(ascii: "a")...UInt8(ascii: "z") ~= $0 || isHexDigit($0) }
  }
  /// 0-9, A-F and "-": with a-z above, every character of a UUID.
  private static func isHexDigit(_ b: UInt8) -> Bool {
    UInt8(ascii: "0")...UInt8(ascii: "9") ~= b || UInt8(ascii: "A")...UInt8(ascii: "F") ~= b
      || b == UInt8(ascii: "-")
  }

  /// The whole request for a blob, or nil for an id that can't go in a path.
  public static func request(
    _ id: String, key: SymmetricKey, device: String, now: Int64,
    nonce: String? = nil
  ) -> Data? {
    validId(id) ? get(path + id, key: key, device: device, now: now, nonce: nonce) : nil
  }

  /// The same for a file too big for the relay.
  public static func fileRequest(
    _ id: String, key: SymmetricKey, device: String, now: Int64, nonce: String? = nil
  ) -> Data? {
    validId(id) ? get(filePath + id, key: key, device: device, now: now, nonce: nonce) : nil
  }

  private static func get(
    _ target: String, key: SymmetricKey, device: String, now: Int64, nonce: String?
  ) -> Data? {
    guard validId(device) else { return nil }
    let nonce = nonce ?? hexString(randomBytes(16))
    let mac = hexString(hmac(key, signed(target, ts: now, nonce: nonce)))
    return Data(
      """
      GET \(target) HTTP/1.1\r
      Host: kopumi\r
      X-Kopumi-Dev: \(device)\r
      X-Kopumi-Ts: \(now)\r
      X-Kopumi-Nonce: \(nonce)\r
      X-Kopumi-Mac: \(mac)\r
      Connection: close\r
      \r

      """.utf8)
  }

  public struct Request: Equatable, Sendable {
    public let id: String
    public let ts: Int64
    public let nonce: String
    public let mac: String
    public let file: Bool
    var target: String { (file ? filePath : path) + id }
  }

  /// The bytes up to the blank line; nil while it hasn't come.
  public static func head(_ data: Data) -> Data? {
    data.range(of: Data("\r\n\r\n".utf8)).map { data[..<$0.lowerBound] }
  }

  /// "name: value" lines, names in lowercase; nil if one is malformed or comes twice.
  private static func fields(_ lines: some Sequence<String>) -> [String: String]? {
    var out: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { return nil }
      let name = line[..<colon].lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      guard out.updateValue(value, forKey: name) == nil else { return nil }
    }
    return out
  }

  private static func lines(_ head: Data) -> [String]? {
    guard head.count <= maxHead else { return nil }
    return String(data: head, encoding: .utf8)?.components(separatedBy: "\r\n")
  }

  /// A request's head, or nil if it isn't exactly one of ours.
  public static func parse(_ head: Data) -> Request? {
    guard let lines = lines(head), let f = fields(lines.dropFirst()) else { return nil }
    let start = lines[0].components(separatedBy: " ")
    guard start.count == 3, start[0] == "GET", start[2] == "HTTP/1.1",
      let prefix = [path, filePath].first(where: start[1].hasPrefix),
      let ts = f["x-kopumi-ts"].flatMap(Int64.init), let nonce = f["x-kopumi-nonce"],
      let mac = f["x-kopumi-mac"], bytes(hex: nonce)?.count == 16
    else { return nil }
    let id = String(start[1].dropFirst(prefix.count))
    return validId(id)
      ? Request(id: id, ts: ts, nonce: nonce, mac: mac, file: prefix == filePath) : nil
  }

  public static func reply(_ status: Int, body: Data = Data()) -> Data {
    head(status, type: "text/plain", length: body.count) + body
  }

  public static func head(_ status: Int, type: String, length: Int) -> Data {
    Data(
      ("HTTP/1.1 \(status) \(status == 200 ? "OK" : "No")\r\nContent-Type: \(type)\r\n"
        + "Content-Length: \(length)\r\nConnection: close\r\n\r\n").utf8)
  }

  /// A reply's status and body length, or nil if it isn't a reply we take.
  public static func parseReply(_ head: Data) -> (status: Int, length: Int)? {
    guard let lines = lines(head), let f = fields(lines.dropFirst()) else { return nil }
    let start = lines[0].components(separatedBy: " ")
    guard start.count >= 2, start[0] == "HTTP/1.1", let status = Int(start[1]),
      let length = f["content-length"].flatMap(Int.init), (0...maxBody).contains(length)
    else { return nil }
    return (status, length)
  }

  static func bytes(hex: String) -> Data? {
    let u = Array(hex.utf8)
    guard u.count % 2 == 0 else { return nil }
    var out = Data()
    for i in stride(from: 0, to: u.count, by: 2) {
      guard let hi = Character(UnicodeScalar(u[i])).hexDigitValue,
        let lo = Character(UnicodeScalar(u[i + 1])).hexDigitValue
      else { return nil }
      out.append(UInt8(hi << 4 | lo))
    }
    return out
  }
}

/// Who may ask: at most 30 requests a minute per address, a right MAC, a fresh time, a new nonce.
public struct LanGuard: Sendable {
  public static let perMinute = 30
  static let skewMs: Int64 = 30_000
  /// `ts` may be 30 s ahead and stays valid 30 s after, so a nonce is kept for both.
  static let nonceMs: Int64 = 2 * skewMs
  private var asked: [String: [Int64]] = [:]
  private var nonces: [String: Int64] = [:]

  public init() {}

  /// Counts one request from `address`; false over the limit. Before anything is parsed.
  public mutating func admit(_ address: String, now: Int64) -> Bool {
    asked = asked.compactMapValues { times in
      let recent = times.filter { now - $0 < 60_000 }
      return recent.isEmpty ? nil : recent
    }
    guard asked[address, default: []].count < Self.perMinute else { return false }
    asked[address, default: []].append(now)
    return true
  }

  /// The nonce is remembered only after the MAC: strangers can't fill the list.
  public mutating func verify(_ r: LanWire.Request, key: SymmetricKey, now: Int64) -> Bool {
    // min and max first: a hostile ts must not overflow the subtraction
    guard r.ts >= now - Self.skewMs, r.ts <= now + Self.skewMs,
      let mac = LanWire.bytes(hex: r.mac),
      HMAC<SHA256>.isValidAuthenticationCode(
        mac, authenticating: Data(LanWire.signed(r.target, ts: r.ts, nonce: r.nonce).utf8),
        using: key)
    else { return false }
    nonces = nonces.filter { now - $0.value <= Self.nonceMs }
    return nonces.updateValue(now, forKey: r.nonce) == nil
  }
}

extension SyncAccount {
  public var lanKey: SymmetricKey { hkdf(newestKey, "kopumi-lan-v1") }

  /// Frame `index` of the `bytes` long file of clip `id`: nonce ‖ ciphertext ‖ tag. Its place and the
  /// file's length are in the AAD, so frames can't be swapped, dropped or cut off unseen.
  public func sealFrame(
    _ data: Data, id: String, bytes: Int, index: Int, nonce: AES.GCM.Nonce = .init()
  ) throws -> Data {
    try AES.GCM.seal(
      data, using: encKey, nonce: nonce,
      authenticating: Data("file:\(id):\(bytes):\(index)".utf8)
    ).combined!
  }
}
