// T44: the Actions folder: read, watched, written to (⌘S, duplicate, import), and which built-in
// actions are hidden.
import AppKit
import CoreServices
import KopumiCore

/// What the panel's action list is made of besides the built-ins.
struct ActionCatalog {
  var user: [ClipAction] = []
  var hidden: Set<String> = []
  var usage = ActionUsage()
}

/// Files picked for import, shown before anything is copied into the folder.
struct ImportReview: Identifiable {
  let id = UUID()
  var files: [ActionFile] = []
  var errors: [String] = []
}

@MainActor
final class UserActions: ObservableObject {
  static let shared = UserActions()
  static let hiddenKey = "hiddenActions"
  nonisolated static let maxFileBytes = 256_000

  @Published private(set) var files: [ActionFile] = []
  @Published private(set) var errors: [String] = []
  @Published var importing: ImportReview?
  @Published var problem: String?  // a save or import that failed, for Settings
  @Published private(set) var hidden = Set(
    UserDefaults.standard.stringArray(forKey: hiddenKey) ?? [])
  /// nil in checks and snapshots: nothing is read or written.
  private(set) var dir: URL?
  private var stream: FSEventStreamRef?
  private var loads = 0

  var catalog: ActionCatalog {
    ActionCatalog(
      user: files.filter { $0.hidden != true }.map { ClipAction($0) }, hidden: hidden)
  }

  func start(_ folder: URL) {
    var dir = folder
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    } catch {
      problem = error.localizedDescription
    }
    dir.resolveSymlinksInPath()  // the folder may be a link into a dotfiles repo
    self.dir = dir
    watch(dir)
    reload()
  }

  /// Checks: back to no folder.
  func stop() {
    unwatch()
    loads += 1
    (dir, files, errors, problem) = (nil, [], [], nil)
  }

  private func unwatch() {
    guard let stream else { return }
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
    self.stream = nil
  }

  func hide(_ id: String, _ on: Bool) {
    if on { hidden.insert(id) } else { hidden.remove(id) }
    UserDefaults.standard.set(hidden.sorted(), forKey: Self.hiddenKey)
  }

  // MARK: Reading

  /// Off the main thread; only the newest load lands.
  func reload() {
    guard let dir else { return }
    loads += 1
    let mine = loads
    Task {
      let found = await Task.detached(priority: .utility) { Self.load(dir) }.value
      if mine == loads { (files, errors) = found }
    }
  }

  private func reloadNow() {
    guard let dir else { return }
    loads += 1  // an older load still running is out of date
    (files, errors) = Self.load(dir)
  }

  /// Every `*.json` in `dir`, by file name. A file that can't be used is skipped and named.
  nonisolated static func load(_ dir: URL) -> (files: [ActionFile], errors: [String]) {
    let all: [URL]
    do {
      all = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    } catch { return ([], ["the folder: \(error.localizedDescription)"]) }
    var (files, errors) = ([ActionFile](), [String]())
    for url in all.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    where url.pathExtension.lowercased() == "json" {
      do {
        let file = try read(url)
        guard !files.contains(where: { $0.id == file.id }) else {
          throw StepError(message: "another file has the id “\(file.id)”")
        }
        files.append(file)
      } catch {
        errors.append("\(url.lastPathComponent): \(error.localizedDescription.prefix(200))")
      }
    }
    return (files, errors)
  }

  nonisolated static func read(_ url: URL) throws -> ActionFile {
    let real = url.resolvingSymlinksInPath()
    let v = try real.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard v.isRegularFile == true, v.fileSize ?? 0 <= maxFileBytes else {
      throw StepError(message: "not a small text file")  // a pipe would block, too
    }
    return try ActionFile.parse(Data(contentsOf: real))
  }

  /// FSEvents with file events: a watch on the folder alone misses an editor that writes in place.
  /// Its latency is the debounce, and any event reads the whole folder again.
  private func watch(_ dir: URL) {
    unwatch()
    var context = FSEventStreamContext()
    context.info = Unmanaged.passUnretained(self).toOpaque()  // `shared`: never goes away
    let changed: FSEventStreamCallback = {
      guard let info = $1 else { return }
      _ = $5  // the last of the C callback's arguments
      let me = Unmanaged<UserActions>.fromOpaque(info).takeUnretainedValue()
      MainActor.assumeIsolated { me.reload() }  // the stream's queue is main
    }
    let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)
    let since = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    stream = FSEventStreamCreate(
      nil, changed, &context, [dir.path] as CFArray, since, 0.3, flags)
    guard let stream else { return }
    FSEventStreamSetDispatchQueue(stream, .main)
    FSEventStreamStart(stream)
  }

  // MARK: Writing

  /// Writes a new file and never over another one: a taken id gets "-2", "-3", …
  @discardableResult
  func add(_ new: ActionFile) throws -> ActionFile {
    guard let dir else { throw StepError(message: "The Actions folder isn't open.") }
    var file = new
    let base = Self.slug(new.id)
    let taken = Set(Self.load(dir).files.map(\.id))
    let url = { dir.appendingPathComponent(file.id + ".json") }
    file.id = base
    var n = 2
    while taken.contains(file.id) || FileManager.default.fileExists(atPath: url().path) {
      file.id = "\(base)-\(n)"
      n += 1
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(file).write(to: url(), options: .withoutOverwriting)
    reloadNow()
    return file
  }

  /// A file name from any text: no path, no dots, never empty.
  static func slug(_ s: String) -> String {
    let latin =
      s.applyingTransform(.init("Any-Latin; Latin-ASCII; Lower"), reverse: false) ?? s.lowercased()
    let words = latin.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
    let out = words.joined(separator: "-").prefix(40)
    return out.isEmpty ? "action" : String(out)
  }

  func review(_ urls: [URL]) {
    var r = ImportReview()
    for url in urls {
      do { r.files.append(try Self.read(url)) } catch {
        r.errors.append("\(url.lastPathComponent): \(error.localizedDescription.prefix(200))")
      }
    }
    importing = r
  }

  /// Copies the reviewed files in. A cloud one asks before its first run, even if the same prompt
  /// was allowed before.
  func confirmImport() {
    guard let r = importing else { return }
    importing = nil
    problem = nil
    do {
      for var file in r.files {
        file.hidden = nil
        CloudAI.revokeConsent(ClipAction(try add(file)).consentId)
      }
    } catch {
      problem = "Import failed: " + error.localizedDescription
    }
  }

  func duplicate(_ action: ClipAction) {
    guard let file = action.duplicate else { return }
    problem = nil
    do { try add(file) } catch { problem = error.localizedDescription }
  }
}
