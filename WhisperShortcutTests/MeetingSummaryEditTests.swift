import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// A hand edit of a meeting summary belongs to the meeting it was started in, whichever meeting the
/// chat window shows by the time it is saved.
@MainActor
@Suite("Meeting summary hand edit")
struct MeetingSummaryEditTests {

  /// Runs `body` with a view model showing meeting `shown`, next to a second meeting `other`; both
  /// have a summary on disk. Everything written is removed afterwards.
  private func withTwoMeetings(
    _ body: (_ viewModel: ChatViewModel, _ shown: String, _ other: String) throws -> Void
  ) throws {
    let id = UUID().uuidString
    let shown = "summary-edit-shown-\(id)"
    let other = "summary-edit-other-\(id)"
    let scope = "summaryedit-\(id)"
    let store = ChatSessionStore(scope: scope)
    let storeURL = AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent("gemini-sessions-\(scope).json")
    let summaries = [shown, other].map(Self.summaryURL)
    defer {
      store.flushToDisk()
      for url in summaries + [storeURL] { try? FileManager.default.removeItem(at: url) }
    }

    try FileManager.default.createDirectory(
      at: summaries[0].deletingLastPathComponent(), withIntermediateDirectories: true)
    try "Shown summary".write(to: summaries[0], atomically: true, encoding: .utf8)
    try "Other summary".write(to: summaries[1], atomically: true, encoding: .utf8)

    let meeting = ChatSession(title: "Shown", isMeeting: true, meetingStem: shown)
    store.save(meeting)
    let viewModel = ChatViewModel(store: store)
    viewModel.switchToSession(id: meeting.id)
    try #require(viewModel.currentMeetingStem == shown)
    try body(viewModel, shown, other)
  }

  private static func summaryURL(_ stem: String) -> URL {
    MeetingListService.summaryURL(transcriptFileURL: MeetingListService.transcriptURL(forStem: stem))
  }

  private func summary(_ stem: String) throws -> String {
    try String(contentsOf: Self.summaryURL(stem), encoding: .utf8)
  }

  @Test("An edit is saved to the meeting it was started in, not the one on screen")
  func savesToTheEditedMeeting() throws {
    try withTwoMeetings { viewModel, shown, other in
      viewModel.saveSummaryEdit("Edited other", forStem: other)
      let otherText = try summary(other)
      #expect(otherText == "Edited other")
      let shownText = try summary(shown)
      #expect(shownText == "Shown summary")
    }
  }

  @Test("Saving trims the text and makes the view re-read the file")
  func trimsAndBumpsRevision() throws {
    try withTwoMeetings { viewModel, shown, _ in
      let before = viewModel.summaryRevision
      viewModel.saveSummaryEdit("\n## Decisions\n- Ship it\n\n", forStem: shown)
      let shownText = try summary(shown)
      #expect(shownText == "## Decisions\n- Ship it")
      #expect(viewModel.summaryRevision == before + 1)
    }
  }

  @Test("An empty draft keeps the existing summary")
  func emptyDraftKeepsSummary() throws {
    try withTwoMeetings { viewModel, shown, _ in
      viewModel.saveSummaryEdit("  \n", forStem: shown)
      let shownText = try summary(shown)
      #expect(shownText == "Shown summary")
    }
  }
}
