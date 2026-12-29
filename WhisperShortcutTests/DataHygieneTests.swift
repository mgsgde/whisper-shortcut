import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// Data the user switched off or deleted must not linger, and stored chat notes stay one line.
/// Every store here is a private instance on temporary storage: none of these touch `shared`.
@Suite("Data hygiene", .serialized)
struct DataHygieneTests {

  private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("data-hygiene-\(UUID().uuidString)")
  }

  private final class Flag { var on = true }

  private func quickActionStore(_ flag: Flag, _ defaults: UserDefaults) -> QuickActionStore {
    let store = QuickActionStore(
      defaults: defaults,
      savingUsageData: { flag.on },
      instructions: { ["Mail an Herrn Beispiel", "Mail an Herrn Beispiel"] })
    store.refresh()
    return store
  }

  @Test("Learned quick prompts disappear as soon as usage data saving is off")
  func learnedPromptsHiddenWhenSavingIsOff() throws {
    let suite = "data-hygiene-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let flag = Flag()
    let store = quickActionStore(flag, defaults)
    #expect(store.current().contains { $0.text == "Mail an Herrn Beispiel" })

    flag.on = false
    #expect(!store.current().contains { $0.text == "Mail an Herrn Beispiel" })
    #expect(!store.usageSummary().contains { $0["text"] as? String == "Mail an Herrn Beispiel" })
  }

  @Test("Clearing forgets learned and recent prompts and keeps the user's own")
  func clearForgetsUsage() throws {
    let suite = "data-hygiene-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["Recent one"], forKey: UserDefaultsKeys.dictatePromptRecentQuickActions)
    defaults.set(["Recent one"], forKey: UserDefaultsKeys.dictatePromptQuickActionSlots)
    let store = quickActionStore(Flag(), defaults)

    store.clear()

    #expect(!store.current().contains { $0.text == "Mail an Herrn Beispiel" })
    #expect(defaults.object(forKey: UserDefaultsKeys.dictatePromptRecentQuickActions) == nil)
    #expect(defaults.object(forKey: UserDefaultsKeys.dictatePromptQuickActionSlots) == nil)

    defaults.set(["My own prompt"], forKey: UserDefaultsKeys.dictatePromptCustomQuickActions)
    store.clear()
    #expect(store.current().map(\.text) == ["My own prompt"])
  }

  @Test("Deleting context data also removes rows still queued for writing")
  func deleteRunsBehindQueuedWrites() {
    ContextLoggingPreference.testOverride = true
    defer { ContextLoggingPreference.testOverride = nil }
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = ContextLogger(directory: directory)

    // Holds the write queue so the row is still pending when deletion is asked for.
    logger.performAfterInteractionWrites { Thread.sleep(forTimeInterval: 0.3) }
    logger.logSignal(.pasted, mode: nil)
    #expect(throws: Never.self) { try logger.deleteAllContextData() }
    // "Reset to Defaults" writes the system prompts back right away, which recreates the folder.
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let drained = DispatchSemaphore(value: 0)
    logger.performAfterInteractionWrites { drained.signal() }
    drained.wait()

    #expect(logger.signalLogFiles(lastDays: 1).isEmpty)
  }

  @Test("Deleting context data forgets the last interaction")
  func deleteForgetsLastInteraction() throws {
    ContextLoggingPreference.testOverride = true
    defer { ContextLoggingPreference.testOverride = nil }
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let logger = ContextLogger(directory: directory)

    logger.logTranscription(result: "text", model: "test")
    try logger.deleteAllContextData()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    logger.noteDictationStart(autoPasteAvailable: true)
    let drained = DispatchSemaphore(value: 0)
    logger.performAfterInteractionWrites { drained.signal() }
    drained.wait()

    // A restart signal here would judge a row that no longer exists.
    #expect(logger.signalLogFiles(lastDays: 1).isEmpty)
  }

  @Test("A forget needle too short to identify an entry removes nothing")
  func forgetRefusesShortNeedle() {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = WorkspaceMapStore(fileURL: directory.appendingPathComponent("map.md"))
    #expect(store.remember(path: "~/Data", note: "database exports"))

    #expect(store.forget(matching: "a") == 0)
    #expect(store.forget(matching: " a b ") == 0)
    #expect(store.entries().count == 1)
    #expect(store.forget(matching: "Data") == 1)
  }

  @Test("Stored notes and facts stay on one line for every kind of line break",
    arguments: ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"])
  func storedTextStaysOnOneLine(_ lineBreak: String) throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let map = WorkspaceMapStore(fileURL: directory.appendingPathComponent("map.md"))
    let memory = ChatMemoryStore(fileURL: directory.appendingPathComponent("memory.md"))

    #expect(map.remember(path: "~/Data", note: "one\(lineBreak)two"))
    #expect(memory.addFact("one\(lineBreak)two"))

    for url in [map.mapFileURL, memory.memoryFileURL] {
      let written = try String(contentsOf: url, encoding: .utf8)
      #expect(written.rangeOfCharacter(from: .newlines) == nil, "\(url.lastPathComponent)")
    }
  }
}
