// The one permission Kopumi needs, which macOS renamed twice: what its page is called, the steps
// there, and whether Kopumi has all of it.
import AppKit

/// The System Settings page that holds the permission.
enum ControlPage: Equatable {
  case accessibility  // macOS 26
  case deviceControl  // 27.0–27.2
  case protectionOverride  // 27.3: "Accessibility" is now a page for assistive tools only

  static let current = on(ProcessInfo.processInfo.operatingSystemVersion)

  static func on(_ v: OperatingSystemVersion) -> Self {
    switch (v.majorVersion, v.minorVersion) {
    case (...26, _): .accessibility
    case (27, ...2): .deviceControl
    default: .protectionOverride
    }
  }

  var title: String {
    switch self {
    case .accessibility: "Accessibility"
    case .deviceControl: "Device Control and Data Access"
    case .protectionOverride: "System & App Protection Override"
    }
  }

  /// From 27.3 an app gets no switch by asking: the user adds it, and macOS offers the smaller
  /// "Choose Apps" first. Button names as in 27.3.1.
  var steps: String {
    guard self == .protectionOverride else {
      return "Switch on Kopumi in Privacy & Security ▸ \(title)."
    }
    return """
      In Privacy & Security ▸ \(title):
      1. Click + and pick Kopumi, under Recently Requested or with Choose App…
      2. Click Override System Protections, not Choose Apps.
      3. Confirm each warning, then enter your password.
      """
  }

  /// The same link on every version. On 27.3+ `Privacy_AccessibilityApps` is the assistive tools'
  /// page, which Kopumi can't be added to.
  static let link = URL(
    string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
}

enum ControlAccess: Equatable {
  case none
  /// 27.3+, "Choose Apps": macOS refuses the key tap and drops ⌘V in every app not chosen.
  case someApps
  case full

  /// `AXIsProcessTrusted()` alone is also true for one chosen app. Never cached: it can change.
  static var current: Self {
    derive(
      trusted: AXIsProcessTrusted(),
      allApps: allAppsOption.map { AXIsProcessTrustedWithOptions($0 as CFDictionary) })
  }

  /// `allApps`: nil before 27.3, where access was always for all apps.
  static func derive(trusted: Bool, allApps: Bool?) -> Self {
    guard trusted else { return .none }
    return allApps == false ? .someApps : .full
  }

  /// Asks about all apps at once. Looked up by name, so Kopumi also builds with an SDK before 27.3.
  static var allAppsOption: [String: Any]? {
    func constant(_ name: String) -> String? {
      dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)  // RTLD_DEFAULT
        .map { $0.load(as: CFString.self) as String }
    }
    guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
      let all = constant("kAXTrustedCheckTargetAllApplications")
    else { return nil }
    return [key: all]
  }

  /// Before 27.3 macOS shows its box and lists Kopumi with a switch. From 27.3 it shows nothing,
  /// but Kopumi can then be under + ▸ Recently Requested.
  static func request() {
    let options = (allAppsOption ?? [:]).merging(["AXTrustedCheckOptionPrompt": true]) { $1 }
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    NSWorkspace.shared.open(ControlPage.link)
  }
}
