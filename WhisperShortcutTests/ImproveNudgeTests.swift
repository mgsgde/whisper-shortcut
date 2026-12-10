import Foundation
import Testing

@testable import WhisperShortcut_AppStore

@Suite("Improve nudge")
struct ImproveNudgeTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  /// Everything that would show the dot, so each test turns one gate off.
  private func eligible() -> ImproveNudge.Snapshot {
    ImproveNudge.Snapshot(
      usageDataSavingOn: true,
      interactionCount: ImproveNudge.minimumInteractions,
      lastRunAt: nil,
      nudgeCount: 0,
      nudgeShownAt: nil,
      hasFinding: true,
      retrySignalCount: 0,
      now: now)
  }

  private func daysAgo(_ days: Int) -> Date {
    now.addingTimeInterval(-TimeInterval(days) * 24 * 60 * 60)
  }

  @Test("Usage data off")
  func usageOff() {
    var snapshot = eligible()
    snapshot.usageDataSavingOn = false
    #expect(!ImproveNudge.shouldShow(snapshot))
  }

  @Test("Fewer than 200 interactions")
  func tooFewInteractions() {
    var snapshot = eligible()
    snapshot.interactionCount = ImproveNudge.minimumInteractions - 1
    #expect(!ImproveNudge.shouldShow(snapshot))
  }

  @Test("Improve ran 10 days ago")
  func ranRecently() {
    var snapshot = eligible()
    snapshot.lastRunAt = daysAgo(10)
    #expect(!ImproveNudge.shouldShow(snapshot))
  }

  @Test("Improve ran 50 days ago and a finding is waiting")
  func ranLongAgoWithFinding() {
    var snapshot = eligible()
    snapshot.lastRunAt = daysAgo(50)
    snapshot.hasFinding = true
    #expect(ImproveNudge.shouldShow(snapshot))
  }

  @Test("No finding and two retries")
  func twoRetries() {
    var snapshot = eligible()
    snapshot.hasFinding = false
    snapshot.retrySignalCount = 2
    #expect(!ImproveNudge.shouldShow(snapshot))
  }

  @Test("No finding and three retries")
  func threeRetries() {
    var snapshot = eligible()
    snapshot.hasFinding = false
    snapshot.retrySignalCount = 3
    #expect(ImproveNudge.shouldShow(snapshot))
  }

  @Test("Already counted three times")
  func countExhausted() {
    var snapshot = eligible()
    snapshot.nudgeCount = 3
    #expect(!ImproveNudge.shouldShow(snapshot))
  }

  @Test("Counted 10 days ago")
  func shownRecently() {
    var snapshot = eligible()
    snapshot.nudgeCount = 1
    snapshot.nudgeShownAt = daysAgo(10)
    #expect(!ImproveNudge.shouldShow(snapshot))
  }

  @Test("Counted once, 40 days ago")
  func shownLongAgo() {
    var snapshot = eligible()
    snapshot.nudgeCount = 1
    snapshot.nudgeShownAt = daysAgo(40)
    #expect(ImproveNudge.shouldShow(snapshot))
  }
}
