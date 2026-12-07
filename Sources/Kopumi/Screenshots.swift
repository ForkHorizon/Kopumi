// ⌘⇧3 / ⌘⇧4 screenshots go to a file, never the pasteboard. Kopumi watches the folder macOS saves
// them to and recognizes them by the tag macOS puts on the file (any language's file name works).
// Watching the folder itself also makes macOS ask once for access to it (the Desktop is protected).
import AppKit
import UniformTypeIdentifiers

@MainActor
final class Screenshots {
  let capturer: Capturer
  var onChange: () -> Void = {}
  // periphery:ignore - held only to keep the folder watch alive
  private var source: DispatchSourceFileSystemObject?
  private var known: Set<String> = []
  private var folder = ""

  init(capturer: Capturer) { self.capturer = capturer }

  /// Where ⌘⇧3 saves: the "Save to" folder chosen in ⌘⇧5 → Options, else the Desktop.
  static var folder: String {
    let custom = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
    return
      (custom.map { ($0 as NSString).expandingTildeInPath }
      ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Desktop").path)
  }

  /// Only screenshots taken from now on: files already in the folder are never added.
  func start() {
    folder = Self.folder
    known = Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    let fd = open(folder, O_EVTONLY)
    guard fd >= 0 else { return print("screenshots: can't watch \(folder): errno \(errno)") }
    let src = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: .write, queue: .main)
    src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scan() } }
    src.setCancelHandler { close(fd) }
    src.resume()
    source = src
  }

  private func scan() {
    let names = Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    let new = names.subtracting(known).filter { !$0.hasPrefix(".") }  // .temp files while saving
    known = names
    for name in new {
      let path = (folder as NSString).appendingPathComponent(name)
      if getxattr(path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) > 0 { add(path) }
    }
  }

  /// The file is read and stored on the Capturer, not here on the main thread.
  private func add(_ path: String) {
    guard Prefs.captureScreenshots, !Prefs.isPaused else { return }
    Task(priority: .userInitiated) {
      guard let data = await capturer.screenshot(path) else { return }
      onChange()
      if let img = NSImage(data: data) { Toast.show(img) }
    }
  }
}
