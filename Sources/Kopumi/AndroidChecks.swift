// T37 self-checks (`--check`): what Settings → Android accepts, which adb it picks, and what it runs.
// `--check-adb <ip:port>` runs the real grant on a connected test device or emulator.
import Foundation
import KopumiCore

func checkAdbGrant() {
  for ok in ["192.168.1.5:37123", "10.0.0.1:1", "[fe80::1]:65535", "[2001:db8::10]:5555"] {
    precondition(AdbGrant.isAddress(ok), "address: \(ok)")
  }
  for bad in [
    "", "192.168.1.5", "192.168.1.5:", "192.168.1.5:0", "192.168.1.5:65536", "256.1.1.1:5555",
    "1.2.3:5555", "phone.local:5555", "fe80::1:5555", "[fe80::g]:5555", "[1.2.3.4]:5555",
    "-s:5555", "1.2.3.4:55 55", "1.2.3.4:5555; rm -rf ~", "1.2.3.4:5555\n", "1.2.3.4:٥٥٥٥",
  ] {
    precondition(!AdbGrant.isAddress(bad), "not an address: \(bad)")
  }
  precondition(AdbGrant.isCode("012345"))
  for bad in ["", "12345", "1234567", "12a456", "١٢٣٤٥٦", "123456 "] {
    precondition(!AdbGrant.isCode(bad), "not a code: \(bad)")
  }

  let (pair, connect) = ("1.2.3.4:1000", "1.2.3.4:2000")
  precondition(AdbGrant.problem(pair: pair, code: "123456", connect: connect) == nil)
  precondition(AdbGrant.problem(pair: "", code: "", connect: connect) == nil, "already paired")
  precondition(AdbGrant.problem(pair: pair, code: "", connect: connect) != nil, "half a pairing")
  precondition(AdbGrant.problem(pair: "", code: "123456", connect: connect) != nil)
  precondition(AdbGrant.problem(pair: pair, code: "123456", connect: "") != nil)

  let all = AdbGrant.candidates
  precondition(AdbGrant.first(of: all) { _ in true } == all[0], "the SDK's adb first")
  precondition(AdbGrant.first(of: all) { $0 != all[0] } == "/opt/homebrew/bin/adb")
  precondition(AdbGrant.first(of: all) { $0 == all[2] } == "/usr/local/bin/adb")
  precondition(AdbGrant.first(of: all) { _ in false } == nil, "none: the login shell is asked")

  let steps = AdbGrant.steps(pair: pair, code: "123456", connect: connect)
  precondition(steps.map(\.count) == [3, 2, 7, 8, 8], "pair, connect, one grant, two appops")
  precondition(steps[0] == ["pair", pair, "123456"] && steps[1] == ["connect", connect])
  precondition(steps[2...].allSatisfy { $0[0...2] == ["-s", connect, "shell"] }, "this phone only")
  precondition(AdbGrant.steps(pair: "", code: "", connect: connect)[0][0] == "connect")

  // adb exits 0 for a refused connection
  func failed(_ i: Int, _ status: Int32, _ out: String) -> Bool {
    AdbGrant.failed(steps[i], status: status, output: out)
  }
  precondition(!failed(0, 0, "Successfully paired to 1.2.3.4:1000 [guid=adb-x]"))
  precondition(failed(0, 0, "Failed: Wrong password or connection was dropped."))
  precondition(!failed(1, 0, "connected to \(connect)") && !failed(1, 0, "already connected to x"))
  precondition(failed(1, 0, "failed to connect to '1.2.3.4:2000': Connection refused"))
  precondition(!failed(2, 0, "") && failed(2, 255, "") && failed(3, 0, "Error: No UID for x"))
  print("adb grant passed")
}

/// `--check-adb <ip:port> [<pairing ip:port> <code>]`
@MainActor
func runAdbDeviceCheck() -> Never {
  let args = CommandLine.arguments.drop { $0 != "--check-adb" }.dropFirst()
  Task { exit(await checkAdbDevice(Array(args)) ? 0 : 1) }
  RunLoop.main.run()
  exit(1)  // the run loop never returns
}

/// Dev only: the same runner as the Grant button, on a device that needs no pairing (or give one).
@MainActor
func checkAdbDevice(_ args: [String]) async -> Bool {
  guard let adb = await AdbGrant.find(), let connect = args.first else { return false }
  let (pair, code) = args.count >= 3 ? (args[1], args[2]) : ("", "")
  if let problem = AdbGrant.problem(pair: pair, code: code, connect: connect) {
    print(problem)
    return false
  }
  return await AdbGrant.run(adb, AdbGrant.steps(pair: pair, code: code, connect: connect)) {
    print($0)
  }
}
