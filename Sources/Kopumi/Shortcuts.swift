// A8: Kopumi's actions in Apple's Shortcuts app. They read what agents may read (AgentScope), and only
// with their own switch in Settings on; saving needs no switch.
// Shortcuts finds them through Metadata.appintents in the app bundle: run.sh makes it.
import AppIntents

// The names of the three types are what a user's shortcuts refer to: renaming one breaks them.

struct RecentClipsIntent: AppIntent {
  static let title: LocalizedStringResource = "Get Recent Clips"
  static let description: IntentDescription? = IntentDescription(
    "Gets the text of your latest clips, newest first. Passwords and one-time codes are left out.")

  @Parameter(title: "How many", default: 1, inclusiveRange: (1, 50)) var count: Int

  func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
    .result(value: try await ShortcutsAccess.run { [count] in try await $0.recent(n: count) })
  }
}

struct FindClipsIntent: AppIntent {
  static let title: LocalizedStringResource = "Find Clips"
  static let description: IntentDescription? = IntentDescription(
    "Finds clips by their words. Filters such as type:url, app:safari and today work too.")

  @Parameter(title: "Search") var query: String
  @Parameter(title: "How many", default: 10, inclusiveRange: (1, 30)) var count: Int

  func perform() async throws -> some IntentResult & ReturnsValue<[String]> {
    .result(
      value: try await ShortcutsAccess.run { [query, count] in try await $0.find(query, n: count) })
  }
}

struct SaveTextIntent: AppIntent {
  static let title: LocalizedStringResource = "Save Text to Kopumi"
  static let description: IntentDescription? = IntentDescription(
    "Saves text to the clipboard history, as if you had copied it. The clipboard doesn't change.")

  @Parameter(title: "Text") var text: String

  func perform() async throws -> some IntentResult {
    try await ShortcutsAccess.run { [text] in try await $0.save(text) }
    return .result()
  }
}

struct KopumiShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: RecentClipsIntent(), phrases: ["Get recent clips from \(.applicationName)"],
      shortTitle: "Get Recent Clips", systemImageName: "doc.on.clipboard")
    AppShortcut(
      intent: FindClipsIntent(), phrases: ["Find clips in \(.applicationName)"],
      shortTitle: "Find Clips", systemImageName: "magnifyingglass")
    AppShortcut(
      intent: SaveTextIntent(), phrases: ["Save text to \(.applicationName)"],
      shortTitle: "Save Text", systemImageName: "square.and.arrow.down")
  }
}
