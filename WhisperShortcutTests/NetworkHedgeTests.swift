import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// Pins Dictate Prompt request hedging: one delayed identical backup, first HTTP 200 wins.
/// Closures stand in for the network so these tests never leave the process.
@Suite("Network hedge")
struct NetworkHedgeTests {

  private static let delay: TimeInterval = 0.05

  private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var backupStarts = 0
    private var primaryCancelled = false

    func noteBackup() {
      lock.lock()
      backupStarts += 1
      lock.unlock()
    }

    func notePrimaryCancelled() {
      lock.lock()
      primaryCancelled = true
      lock.unlock()
    }

    var backupStartCount: Int {
      lock.lock()
      defer { lock.unlock() }
      return backupStarts
    }

    var didCancelPrimary: Bool {
      lock.lock()
      defer { lock.unlock() }
      return primaryCancelled
    }
  }

  private struct Answer: Sendable, Equatable {
    let status: Int
    let body: String
  }

  private struct PrimaryError: Error, Equatable {}
  private struct BackupError: Error, Equatable {}

  private func isGood(_ answer: Answer) -> Bool { answer.status == 200 }

  @Test("Production hedge delay stays 8 seconds")
  func productionDelayIsEightSeconds() {
    #expect(NetworkDeadline.promptHedgeDelay == 8)
  }

  @Test("A fast primary never starts the backup")
  func fastPrimarySkipsBackup() async throws {
    let probe = Probe()
    let winner = try await NetworkDeadline.hedged(
      after: Self.delay,
      isGood: isGood,
      primary: { Answer(status: 200, body: "primary") },
      backup: {
        probe.noteBackup()
        return Answer(status: 200, body: "backup")
      })
    try await Task.sleep(nanoseconds: 120_000_000)
    #expect(winner.body == "primary")
    #expect(probe.backupStartCount == 0)
  }

  @Test("A slow primary loses to the backup, and the primary is cancelled")
  func backupWinsAndCancelsPrimary() async throws {
    let probe = Probe()
    let winner = try await NetworkDeadline.hedged(
      after: Self.delay,
      isGood: isGood,
      primary: {
        do {
          try await Task.sleep(nanoseconds: 400_000_000)
          return Answer(status: 200, body: "primary")
        } catch {
          probe.notePrimaryCancelled()
          throw error
        }
      },
      backup: {
        probe.noteBackup()
        return Answer(status: 200, body: "backup")
      })
    try await Task.sleep(nanoseconds: 80_000_000)
    #expect(winner.body == "backup")
    #expect(probe.backupStartCount == 1)
    #expect(probe.didCancelPrimary)
  }

  @Test("A slow primary that still finishes first after the hedge keeps the win")
  func slowPrimaryStillWins() async throws {
    let probe = Probe()
    let winner = try await NetworkDeadline.hedged(
      after: Self.delay,
      isGood: isGood,
      primary: {
        try await Task.sleep(nanoseconds: 120_000_000)
        return Answer(status: 200, body: "primary")
      },
      backup: {
        probe.noteBackup()
        try await Task.sleep(nanoseconds: 400_000_000)
        return Answer(status: 200, body: "backup")
      })
    #expect(winner.body == "primary")
    #expect(probe.backupStartCount == 1)
  }

  @Test("A primary error before the delay is thrown and the backup never starts")
  func primaryThrowBeforeDelaySkipsBackup() async {
    let probe = Probe()
    await #expect(throws: PrimaryError.self) {
      _ = try await NetworkDeadline.hedged(
        after: Self.delay,
        isGood: isGood,
        primary: { throw PrimaryError() },
        backup: {
          probe.noteBackup()
          return Answer(status: 200, body: "backup")
        })
    }
    try? await Task.sleep(nanoseconds: 120_000_000)
    #expect(probe.backupStartCount == 0)
  }

  @Test("A primary error after the hedge started yields the backup's good answer")
  func primaryThrowAfterHedgeUsesBackup() async throws {
    let winner = try await NetworkDeadline.hedged(
      after: Self.delay,
      isGood: isGood,
      primary: {
        try await Task.sleep(nanoseconds: 120_000_000)
        throw PrimaryError()
      },
      backup: { Answer(status: 200, body: "backup") })
    #expect(winner.body == "backup")
  }

  @Test("When both answers are non-200, a non-200 answer is returned")
  func bothNon200ReturnsNon200() async throws {
    let winner = try await NetworkDeadline.hedged(
      after: Self.delay,
      isGood: isGood,
      primary: {
        try await Task.sleep(nanoseconds: 120_000_000)
        return Answer(status: 503, body: "primary")
      },
      backup: { Answer(status: 429, body: "backup") })
    #expect(winner.status != 200)
  }

  @Test("When both sides throw, the primary's error is thrown")
  func bothThrowPrefersPrimaryError() async {
    await #expect(throws: PrimaryError.self) {
      _ = try await NetworkDeadline.hedged(
        after: Self.delay,
        isGood: isGood,
        primary: {
          try await Task.sleep(nanoseconds: 120_000_000)
          throw PrimaryError()
        },
        backup: { throw BackupError() })
    }
  }

  @Test("Cancelling the caller throws CancellationError and does not start a backup afterwards")
  func callerCancelThrowsAndSkipsBackup() async {
    let probe = Probe()
    let work = Task {
      try await NetworkDeadline.hedged(
        after: 0.25,
        isGood: isGood,
        primary: {
          try await Task.sleep(nanoseconds: 500_000_000)
          return Answer(status: 200, body: "primary")
        },
        backup: {
          probe.noteBackup()
          return Answer(status: 200, body: "backup")
        })
    }
    try? await Task.sleep(nanoseconds: 40_000_000)
    work.cancel()
    do {
      _ = try await work.value
      Issue.record("expected CancellationError")
    } catch is CancellationError {
    } catch {
      Issue.record("unexpected error \(error)")
    }
    try? await Task.sleep(nanoseconds: 300_000_000)
    #expect(probe.backupStartCount == 0)
  }

  /// Never delivers a response. Cancellation arrives via `stopLoading`.
  final class HangProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
  }

  @Test("The overall timeout is counted from the primary's start, not restarted by the backup")
  func timeoutCountedFromPrimaryStart() async {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [HangProtocol.self]
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 300
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let hedgeCreated = Probe()
    let request = URLRequest(url: URL(string: "https://hedge.test/v1/prompt")!)
    let started = Date()
    await #expect(throws: TranscriptionError.requestTimeout) {
      _ = try await NetworkDeadline.hedgedData(
        for: request,
        session: session,
        hedgeSession: {
          hedgeCreated.noteBackup()
          let hedgeConfig = URLSessionConfiguration.ephemeral
          hedgeConfig.protocolClasses = [HangProtocol.self]
          hedgeConfig.timeoutIntervalForRequest = 60
          hedgeConfig.timeoutIntervalForResource = 300
          return URLSession(configuration: hedgeConfig)
        },
        hedgeAfter: 0.15,
        timeout: 0.40,
        logPrefix: "TEST-HEDGE")
    }
    let elapsed = Date().timeIntervalSince(started)
    #expect(hedgeCreated.backupStartCount == 1)
    // Restarting the 0.40s cap when the backup starts at 0.15s would finish near 0.55s.
    #expect(elapsed < 0.50, "timeout took \(elapsed)s; the backup must not restart the deadline")
    #expect(elapsed >= 0.30, "timeout returned too quickly (\(elapsed)s)")
  }
}
