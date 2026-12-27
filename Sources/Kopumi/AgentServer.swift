// T45: the app's end of `Kopumi --mcp`: a private unix socket, one connection per agent. Runs only
// while Settings › Agent access is on. What a call may see is in AgentTools.swift.
import Foundation
import KopumiCore
import Security
import Synchronization

/// The few socket calls both ends share.
enum UnixSocket {
  private static func withAddress<T>(
    _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
  ) -> T? {
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    let fits = path.withCString { p in
      withUnsafeMutableBytes(of: &a.sun_path) { strlcpy($0.baseAddress!, p, $0.count) < $0.count }
    }
    guard fits else { return nil }
    return withUnsafePointer(to: &a) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
  }

  static func connect(_ path: String) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    guard withAddress(path, { Darwin.connect(fd, $0, $1) }) == 0 else {
      close(fd)
      return nil
    }
    return fd
  }

  /// Only this user can connect: the mode is set before `listen`, and nobody can before that.
  static func listen(_ path: String) throws -> Int32 {
    unlink(path)  // left by a crash
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, withAddress(path, { bind(fd, $0, $1) }) == 0, chmod(path, 0o600) == 0,
      Darwin.listen(fd, 8) == 0
    else {
      let why = String(cString: strerror(errno))
      if fd >= 0 { close(fd) }
      throw CloudError(message: "Agent access can't start: \(why)")
    }
    return fd
  }

  static func timeout(_ fd: Int32, _ which: Int32, seconds: Int) {
    var t = timeval(tv_sec: seconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, which, &t, socklen_t(MemoryLayout<timeval>.size))
  }

  /// All of it, or false (the other end is gone, or stopped reading).
  static func write(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { p in
      var sent = 0
      while sent < p.count {
        let n = Darwin.write(fd, p.baseAddress! + sent, p.count - sent)
        if n > 0 { sent += n } else if n == 0 || errno != EINTR { return false }
      }
      return true
    }
  }
}

func processInfo(_ pid: pid_t) -> kinfo_proc? {
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.stride
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
  return info
}

/// Who is at the other end: the proxy, and the agent that started it. For consent and the log, not
/// a sandbox: another program of this user can pretend.
struct AgentPeer: Sendable, Equatable {
  var agent = ""  // the agent's executable
  var team: String?  // its Developer ID team, when validly signed
  var proxy = ""  // the Kopumi the agent runs (an old copy after the app moved)

  static func of(_ fd: Int32) -> AgentPeer {
    var pid: pid_t = 0
    var n = socklen_t(MemoryLayout<pid_t>.size)
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &n) == 0 else { return AgentPeer() }
    let parent = processInfo(pid)?.kp_eproc.e_ppid ?? 0
    return AgentPeer(agent: path(parent), team: team(parent), proxy: path(pid))
  }

  private static func path(_ pid: pid_t) -> String {
    var buf = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(decoding: buf[..<Int(n)], as: UTF8.self) : ""
  }

  private static func team(_ pid: pid_t) -> String? {
    var code: SecCode?
    var still: SecStaticCode?
    var info: CFDictionary?
    let who = [kSecGuestAttributePid: pid] as CFDictionary
    guard pid > 0, SecCodeCopyGuestWithAttributes(nil, who, [], &code) == errSecSuccess, let code,
      SecCodeCheckValidity(code, [], nil) == errSecSuccess,
      SecCodeCopyStaticCode(code, [], &still) == errSecSuccess, let still,
      SecCodeCopySigningInformation(
        still, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
    else { return nil }
    return (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
  }
}

/// All state lives on `queue`; the calls run in the connections' own tasks.
final class AgentServer: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.daliys.kopumi.agent")
  private let path: String
  private let desk: AgentDesk
  private var listener: (any DispatchSourceRead)?
  private var open: [Int: any DispatchSourceRead] = [:]
  /// Never reused, also not after switching off and on: a session grant is for one connection.
  private static let ids = Atomic<Int>(0)
  static let maxLine = 4 << 20
  static let maxConnections = 32

  init(path: String, desk: AgentDesk) {
    self.path = path
    self.desk = desk
  }

  func start() throws {
    try queue.sync {
      guard listener == nil else { return }
      let fd = try UnixSocket.listen(path)
      _ = fcntl(fd, F_SETFL, O_NONBLOCK)  // a client that left before accept never blocks it
      let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
      source.setEventHandler { [weak self] in self?.accept(fd) }
      source.setCancelHandler { close(fd) }
      source.resume()
      listener = source
    }
  }

  /// Every agent is disconnected; its next call gets the proxy's own "off" answer.
  func stop() {
    queue.sync {
      guard let listener else { return }
      listener.cancel()
      self.listener = nil
      unlink(path)
      for c in open.values {
        shutdown(Int32(c.handle), SHUT_RDWR)  // calls that are waiting get no answer any more
        c.cancel()
      }
    }
  }

  private func accept(_ fd: Int32) {
    let c = Darwin.accept(fd, nil, nil)
    guard c >= 0 else { return }
    guard open.count < Self.maxConnections else {
      close(c)
      return
    }
    _ = fcntl(c, F_SETFL, 0)  // it inherited O_NONBLOCK
    UnixSocket.timeout(c, SO_SNDTIMEO, seconds: 5)
    let id = Self.ids.add(1, ordering: .relaxed).newValue
    let (lines, feed) = AsyncStream<Data>.makeStream()
    let source = DispatchSource.makeReadSource(fileDescriptor: c, queue: queue)
    let buffer = LineBuffer()
    source.setEventHandler {
      guard let more = buffer.read(c) else { return source.cancel() }
      for line in more { feed.yield(line) }
    }
    source.setCancelHandler { feed.finish() }
    open[id] = source
    source.resume()
    let reader = source
    Task.detached { [desk, weak self] in
      // ponytail: a client that stops reading blocks this pool thread for 5 s at most.
      await desk.serve(lines, peer: AgentPeer.of(c), conn: id) { UnixSocket.write(c, $0) }
      reader.cancel()
      for await _ in lines {}  // until the source is done with the descriptor
      guard let self else {
        _ = close(c)
        return
      }
      queue.async {  // both at once: `stop` must not shut down a reused descriptor
        self.open[id] = nil
        close(c)
      }
    }
  }
}

/// Bytes read so far of one connection's next line. Used on the server's queue only.
private final class LineBuffer: @unchecked Sendable {
  private var data = Data()

  /// The lines that are complete now; nil: the client is gone, or sent a line over the limit.
  func read(_ fd: Int32) -> [Data]? {
    var chunk = [UInt8](repeating: 0, count: 65536)
    let n = Darwin.read(fd, &chunk, chunk.count)
    guard n > 0 else { return n < 0 && errno == EINTR ? [] : nil }
    data.append(contentsOf: chunk[..<n])
    guard chunk[..<n].contains(10) else { return data.count > AgentServer.maxLine ? nil : [] }
    var lines = data.split(separator: 10, omittingEmptySubsequences: false).map { Data($0) }
    data = lines.removeLast()
    return lines.filter { !$0.isEmpty }
  }
}
