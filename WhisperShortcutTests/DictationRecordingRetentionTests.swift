import Foundation
import Testing
@testable import WhisperShortcut_AppStore

@Suite("Kept dictation recordings")
struct DictationRecordingRetentionTests {
  private let first = URL(fileURLWithPath: "/tmp/first.wav")
  private let second = URL(fileURLWithPath: "/tmp/second.wav")

  @Test("A second failure or cancel does not delete the recording behind an open Retry popup")
  func openPopupProtects() {
    var kept = RetainedRecordings()
    #expect(kept.retain(first) == nil)
    kept.retryPopupOpened(for: first)
    #expect(kept.retain(second) == nil)
    #expect(kept.contains(first))
    #expect(kept.latest == second)
    #expect(kept.all == [first, second])
    let firstIsFree = kept.retryPopupClosed(for: first)
    #expect(firstIsFree)
    #expect(!kept.contains(first))
  }

  @Test("Closing the popup of the newest recording keeps it for the menu")
  func closedPopupKeepsLatest() {
    var kept = RetainedRecordings()
    _ = kept.retain(first)
    kept.retryPopupOpened(for: first)
    let isFree = kept.retryPopupClosed(for: first)
    #expect(!isFree)
    #expect(kept.latest == first)
    #expect(kept.retain(second) == first)
  }

  @Test("A recording with two open popups survives closing one of them")
  func twoPopups() {
    var kept = RetainedRecordings()
    _ = kept.retain(first)
    kept.retryPopupOpened(for: first)
    kept.release(first)
    _ = kept.retain(first)
    kept.retryPopupOpened(for: first)
    _ = kept.retain(second)
    let afterOne = kept.retryPopupClosed(for: first)
    let afterBoth = kept.retryPopupClosed(for: first)
    #expect(!afterOne)
    #expect(afterBoth)
  }

  @Test("The sweep deletes old dictation files only")
  func sweep() throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString)")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let own = [
      "recording_1790000000.12.wav", "recording_1790000000.12_chunk3.wav",
      "recording_1790000000.12_merged.wav",
    ]
    let others = [
      "live_meeting_1790000000.12_a.wav", "recording_1790000900.5_chunk0.wav", "recording_1.wav",
      "recording_1790000000.12 copy.wav", "recording_1790000000.12.m4a", "Interview.wav",
    ]
    for name in own + others { try Data([1]).write(to: directory.appendingPathComponent(name)) }
    let removed = LeftoverDictationRecordings.remove(
      in: directory, startedBefore: Date(timeIntervalSince1970: 1_790_000_500))
    #expect(removed == own.count)
    #expect(Set(try fm.contentsOfDirectory(atPath: directory.path)) == Set(others))
  }

  @Test("A double click on Retry starts one run, and a new popup can be clicked again")
  @MainActor
  func doubleClickOnRetry() {
    var runs = 0
    let popup = PopupNotificationWindow(title: "Error", text: "Text", kind: .error, retryAction: { runs += 1 })
    popup.retryButtonClicked()
    popup.retryButtonClicked()
    #expect(runs == 1)
    let again = PopupNotificationWindow(title: "Error", text: "Text", kind: .error, retryAction: { runs += 1 })
    again.retryButtonClicked()
    #expect(runs == 2)
  }
}
