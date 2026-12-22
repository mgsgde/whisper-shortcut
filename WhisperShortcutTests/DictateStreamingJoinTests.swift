import Testing
@testable import WhisperShortcut_AppStore

/// How `DictateStreamingSession` puts chunk transcripts back together. A cloud model marks audio
/// that stops mid-sentence with " …"; at a chunk seam that mark is an artifact of our cut.
@Suite("Streaming Dictate chunk join")
struct DictateStreamingJoinTests {

  @Test("A detached ellipsis at a seam is removed", arguments: ["…", "...", ".."])
  func seamEllipsisIsRemoved(mark: String) {
    #expect(
      DictateStreamingSession.joinChunkTranscripts(["we should meet \(mark)", "Tomorrow at ten."])
        == "we should meet Tomorrow at ten.")
    #expect(
      DictateStreamingSession.joinChunkTranscripts(["we should meet", "\(mark) tomorrow at ten."])
        == "we should meet tomorrow at ten.")
    #expect(
      DictateStreamingSession.joinChunkTranscripts(["one \(mark)", "\(mark) two \(mark)", "three"])
        == "one two three")
  }

  @Test("A chunk that is only an ellipsis is dropped")
  func ellipsisOnlyChunkIsDropped() {
    #expect(DictateStreamingSession.joinChunkTranscripts(["First.", " … ", "Second."]) == "First. Second.")
    #expect(DictateStreamingSession.joinChunkTranscripts(["First …", "...", ""]) == "First …")
    #expect(DictateStreamingSession.joinChunkTranscripts(["…", "...", ""]).isEmpty)
  }

  @Test("The start and end of the dictation keep their ellipsis")
  func outerEllipsisStays() {
    #expect(
      DictateStreamingSession.joinChunkTranscripts(["… and then", "we left …"])
        == "… and then we left …")
  }

  @Test("An ellipsis attached to its word, or inside a chunk, stays")
  func dictatedEllipsisStays() {
    #expect(
      DictateStreamingSession.joinChunkTranscripts(["Well…", "let me think … about it.", "Done."])
        == "Well… let me think … about it. Done.")
  }

  @Test("Ordinary chunks join with one space, empty ones vanish")
  func ordinaryJoin() {
    #expect(
      DictateStreamingSession.joinChunkTranscripts([" First sentence.\n", "", "Version 2.", "End."])
        == "First sentence. Version 2. End.")
    #expect(DictateStreamingSession.joinChunkTranscripts([]).isEmpty)
  }
}
