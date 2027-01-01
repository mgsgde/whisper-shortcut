import Foundation
import Testing

@testable import WhisperShortcut_AppStore

struct RecordingSpeechWatchTests {
  private func url(_ n: Int) -> URL { URL(fileURLWithPath: "/tmp/piece-\(n).wav") }

  /// One piece every 11 s with these texts; nil stays without a result.
  private func watch(_ texts: [String?]) -> RecordingSpeechWatch {
    var watch = RecordingSpeechWatch()
    for (n, text) in texts.enumerated() {
      watch.pieceEnded(url(n), at: Double(n + 1) * 11, isSilent: false)
      if let text { watch.pieceHeard(url(n), text: text) }
    }
    return watch
  }

  @Test func staysQuietBeforeTheWindowHasPassed() {
    #expect(!watch(["", "", "", ""]).showsHint)  // 44 s
    #expect(watch(["", "", "", "", ""]).showsHint)  // 55 s
  }

  @Test func backgroundNoiseWithAWordOrTwoStillCounts() {
    #expect(watch(["", "Mhm.", "", "", "Okay."]).showsHint)
  }

  @Test func speechInTheWindowPreventsTheHint() {
    #expect(!watch(["", "", "Der Befund ist unauffällig.", "", ""]).showsHint)
  }

  @Test func speechThatLeftTheWindowNoLongerCounts() {
    #expect(watch(["Der Befund ist unauffällig.", "", "", "", "", ""]).showsHint)
  }

  @Test func speakingAgainClearsTheHint() {
    var watch = watch(["", "", "", "", ""])
    #expect(watch.showsHint)
    watch.pieceEnded(url(9), at: 70, isSilent: false)
    #expect(watch.showsHint)  // not transcribed yet
    watch.pieceHeard(url(9), text: "Und jetzt geht es weiter")
    #expect(!watch.showsHint)
  }

  @Test func anUnknownPieceInTheWindowPreventsTheHint() {
    #expect(!watch(["", "", nil, "", ""]).showsHint)
    #expect(!watch([nil, nil, nil, nil, nil, nil]).showsHint)
  }

  @Test func silentPiecesNeedNoTranscript() {
    var watch = RecordingSpeechWatch()
    for n in 0..<5 { watch.pieceEnded(url(n), at: Double(n + 1) * 11, isSilent: true) }
    #expect(watch.showsHint)
  }

  @Test func resultsOfAnEarlierRecordingAreIgnored() {
    var watch = RecordingSpeechWatch()
    watch.pieceHeard(url(1), text: "")
    #expect(!watch.showsHint)
  }

  @MainActor @Test func pillGrowsForTheHint() {
    let normal = RecordingIndicatorView.pillSize(for: .recording)
    let hint = RecordingIndicatorView.pillSize(for: .recording, showsStillRecording: true)
    #expect(hint.width > normal.width)
    #expect(hint.height == normal.height)
    #expect(RecordingIndicatorView.pillSize(for: .processing, showsStillRecording: true)
      == RecordingIndicatorView.pillSize(for: .processing))
  }
}
