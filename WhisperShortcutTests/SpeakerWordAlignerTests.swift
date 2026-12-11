import Foundation
import Testing

@testable import WhisperShortcut_AppStore

@Suite("Speaker word aligner")
struct SpeakerWordAlignerTests {
  @Test("Identical words take the speaker at each word's midpoint")
  func identicalWords() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "one two",
      parakeetWords: [word("one", 0, 1), word("two", 1, 2)],
      segments: [seg("Speaker 1", 0, 1.5), seg("Speaker 2", 1.5, 3)])
    #expect(labeled.text == "Speaker 1: one\nSpeaker 2: two")
  }

  @Test("A cloud word the local transcript lacks stays between its neighbours")
  func cloudHasAnExtraWord() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "one extra two",
      parakeetWords: [word("one", 0, 1), word("two", 1, 2)],
      segments: [seg("Speaker 1", 0, 1.5), seg("Speaker 2", 1.5, 3)])
    #expect(labeled.text == "Speaker 1: one extra\nSpeaker 2: two")
  }

  @Test("A local word the cloud transcript lacks is skipped")
  func cloudIsMissingAWord() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "one two",
      parakeetWords: [word("one", 0, 1), word("gone", 1, 2), word("two", 2, 3)],
      segments: [seg("Speaker 1", 0, 1.5), seg("Speaker 2", 1.5, 4)])
    #expect(labeled.text == "Speaker 1: one\nSpeaker 2: two")
  }

  @Test("An unmatched run between two speakers is split by time")
  func unmatchedRunIsInterpolated() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "alpha extra words omega",
      parakeetWords: [word("alpha", 0, 1), word("omega", 4, 5)],
      segments: [seg("Speaker 1", 0, 2.5), seg("Speaker 2", 2.5, 6)])
    #expect(labeled.text == "Speaker 1: alpha extra\nSpeaker 2: words omega")
  }

  @Test("A speaker change snaps to a sentence end within three words")
  func snapsToSentenceEnd() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "Hello world. Next bit",
      parakeetWords: [
        word("Hello", 0, 0.4), word("world.", 0.4, 0.9),
        word("Next", 0.9, 1.4), word("bit", 1.4, 2),
      ],
      segments: [seg("Speaker 1", 0, 0.5), seg("Speaker 2", 0.5, 2)])
    #expect(labeled.text == "Speaker 1: Hello world.\nSpeaker 2: Next bit")
  }

  @Test("One meeting speaker labels the whole chunk")
  func singleSpeaker() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "Hello\nthere",
      parakeetWords: [word("ignored", 0, 1)],
      segments: [seg("Speaker 1", 0, 5)])
    #expect(labeled.text == "Speaker 1: Hello there")
    #expect(labeled.words == nil)
  }

  @Test("No Parakeet words gives the whole text to whoever spoke longest")
  func emptyParakeetUsesMajority() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "hello there",
      parakeetWords: [],
      segments: [seg("Speaker 1", 0, 1), seg("Speaker 2", 1, 4)])
    #expect(labeled.text == "Speaker 2: hello there")
    #expect(labeled.words == nil)
  }

  @Test("A space or ▁ starts a word; the rest of the pieces join it")
  func joinsSubwordTokens() {
    let words = SpeakerWordAligner.words(fromTokens: [
      (token: "▁Hel", start: 0, end: 0.2),
      (token: "lo", start: 0.2, end: 0.4),
      (token: " world", start: 0.4, end: 0.9),
    ])
    #expect(words.map(\.text) == ["Hello", "world"])
    #expect(words[0].start == 0)
    #expect(words[0].end == 0.4)
    #expect(words[1].start == 0.4)
    #expect(words[1].end == 0.9)
  }

  @Test("Labeled lines match the transcript's speaker pattern")
  func linesMatchTheTranscriptPattern() {
    let labeled = SpeakerWordAligner.label(
      cloudText: "one two",
      parakeetWords: [word("one", 0, 1), word("two", 1, 2)],
      segments: [seg("Speaker 1", 0, 1.5), seg("Speaker 2", 1.5, 3)])
    for line in labeled.text.split(separator: "\n") {
      let text = String(line)
      let range = NSRange(text.startIndex..., in: text)
      #expect(TextProcessingUtility.speakerLabelPrefixRegex.firstMatch(in: text, range: range) != nil)
    }
    #expect(MeetingListService.distinctSpeakerCount(in: labeled.text) == 2)
  }

  @Test("Prose that mentions a speaker is not a speaker label")
  func speakerOfTheHouseIsNotALabel() {
    #expect(MeetingListService.distinctSpeakerCount(in: "Speaker of the House") == 0)
    #expect(MeetingListService.distinctSpeakerCount(in: "The Speaker of the House: the bill") == 0)
    #expect(MeetingListService.distinctSpeakerCount(in: "Speaker A said hello") == 0)
    #expect(MeetingListService.distinctSpeakerCount(in: "Speaker A: one\nSpeaker 2: two") == 2)
    #expect(MeetingListService.distinctSpeakerCount(in: "Speaker 1: one\nSpeaker 1: two") == 1)
  }
}

private func word(
  _ text: String, _ start: Double, _ end: Double
) -> (text: String, start: TimeInterval, end: TimeInterval) {
  (text, start, end)
}

private func seg(_ label: String, _ start: Double, _ end: Double) -> MeetingSpeakerSegment {
  MeetingSpeakerSegment(start: start, end: end, label: label)
}
