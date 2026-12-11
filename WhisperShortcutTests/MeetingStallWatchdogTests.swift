import XCTest

@testable import WhisperShortcut_AppStore

final class MeetingStallWatchdogTests: XCTestCase {
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  func testNoStallBeforeThreeMinutes() {
    var watchdog = MeetingStallWatchdog()
    let decision = watchdog.evaluate(
      now: start.addingTimeInterval(MeetingStallWatchdog.noTextThreshold - 1),
      lastTextAt: start,
      speechSecondsSinceText: 60)
    XCTAssertEqual(decision, .ok)
  }

  func testNoStallWhenSilent() {
    var watchdog = MeetingStallWatchdog()
    let decision = watchdog.evaluate(
      now: start.addingTimeInterval(MeetingStallWatchdog.noTextThreshold),
      lastTextAt: start,
      speechSecondsSinceText: MeetingStallWatchdog.minimumSpeechSeconds - 0.1)
    XCTAssertEqual(decision, .ok)
  }

  func testStallAtThreeMinutesWithSpeech() {
    var watchdog = MeetingStallWatchdog()
    let decision = watchdog.evaluate(
      now: start.addingTimeInterval(MeetingStallWatchdog.noTextThreshold),
      lastTextAt: start,
      speechSecondsSinceText: MeetingStallWatchdog.minimumSpeechSeconds)
    XCTAssertEqual(decision, .stalled)
  }

  func testStallIsShownOnce() {
    var watchdog = MeetingStallWatchdog()
    let first = watchdog.evaluate(
      now: start.addingTimeInterval(180),
      lastTextAt: start,
      speechSecondsSinceText: 10)
    let second = watchdog.evaluate(
      now: start.addingTimeInterval(240),
      lastTextAt: start,
      speechSecondsSinceText: 40)
    XCTAssertEqual(first, .stalled)
    XCTAssertEqual(second, .ok)
  }

  func testRecoveryWhenTextArrives() {
    var watchdog = MeetingStallWatchdog()
    _ = watchdog.evaluate(
      now: start.addingTimeInterval(180),
      lastTextAt: start,
      speechSecondsSinceText: 12)
    let textAt = start.addingTimeInterval(200)
    let decision = watchdog.evaluate(
      now: textAt, lastTextAt: textAt, speechSecondsSinceText: 0)
    XCTAssertEqual(decision, .recovered)
  }

  func testSecondStallAfterRecovery() {
    var watchdog = MeetingStallWatchdog()
    _ = watchdog.evaluate(
      now: start.addingTimeInterval(180),
      lastTextAt: start,
      speechSecondsSinceText: 10)
    let textAt = start.addingTimeInterval(200)
    XCTAssertEqual(
      watchdog.evaluate(now: textAt, lastTextAt: textAt, speechSecondsSinceText: 0),
      .recovered)
    XCTAssertEqual(
      watchdog.evaluate(
        now: textAt.addingTimeInterval(180),
        lastTextAt: textAt,
        speechSecondsSinceText: 10),
      .stalled)
  }
}
