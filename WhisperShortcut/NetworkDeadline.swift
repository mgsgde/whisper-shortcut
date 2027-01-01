import Foundation

/// Wall-clock deadline around a single `URLSession` round-trip.
///
/// `URLSession`'s own timers are not a reliable stall detector on this path:
/// `timeoutIntervalForRequest` does not start until the first response byte, and
/// `timeoutIntervalForResource` is not consistently enforced on reused HTTP/2
/// connections (OpenAI's API). Measured GPT-Transcribe hangs sat in `transcribing`
/// for 3.5–12.8 minutes until the user cancelled (improvement-ledger I2). A Task
/// deadline cancels the request regardless of those timers.
enum NetworkDeadline {

  /// Cap for one OpenAI-compatible transcription POST. 60s is well under the I2
  /// falsifier (`gapMs > 120000`) and far above typical GPT-Transcribe latency
  /// (1–5s for a dictation). Matches Gemini's request-timeout copy so the user
  /// sees the same "over 60 seconds" message on either provider. Cloud providers
  /// stay on this value. A self-hosted box uses `selfHostedTranscriptionTimeout`.
  static let transcriptionRequestTimeout: TimeInterval = 60

  /// Ceiling for one self-hosted transcription round-trip. A CPU Whisper box on the
  /// LAN can take about as long as the recording; cloud providers do not use this.
  static let selfHostedTranscriptionTimeoutCap: TimeInterval = 600

  /// `max(60, audioDurationSeconds + 30)`, capped at `selfHostedTranscriptionTimeoutCap`.
  /// A missing or non-finite duration stays on the 60s floor.
  static func selfHostedTranscriptionTimeout(audioDurationSeconds: TimeInterval?) -> TimeInterval {
    let duration = audioDurationSeconds ?? 0
    let scaled = (duration.isFinite ? duration : 0) * 1.0 + 30
    return min(selfHostedTranscriptionTimeoutCap, max(transcriptionRequestTimeout, scaled))
  }

  /// Dictate Prompt: if the first attempt has not answered by then, send the same request once more.
  static let promptHedgeDelay: TimeInterval = 8

  /// Fresh session for a hedge backup. Ephemeral so a stalled HTTP/2 connection on the primary
  /// session is not reused. Timeouts are copied from `session`.
  static func makeHedgeSession(copyingTimeoutsFrom session: URLSession) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = session.configuration.timeoutIntervalForRequest
    configuration.timeoutIntervalForResource = session.configuration.timeoutIntervalForResource
    OfflineModeURLProtocol.install(on: configuration)
    return URLSession(
      configuration: configuration,
      delegate: HedgeSessionRedirectGuard.shared,
      delegateQueue: nil)
  }

  /// Same stall detector as `data(for:session:timeout:)`, plus one identical backup request if
  /// the primary has not produced a good answer after `hedgeAfter`. The backup session is created
  /// only when the hedge fires and is invalidated afterwards.
  static func hedgedData(
    for request: URLRequest,
    session: URLSession,
    hedgeSession: @escaping () -> URLSession,
    hedgeAfter: TimeInterval,
    timeout: TimeInterval,
    logPrefix: String
  ) async throws -> (Data, URLResponse) {
    let started = Date()
    let backupStarted = HedgeFlag()
    let tagged = try await hedged(
      after: hedgeAfter,
      isGood: { tagged in
        (tagged.result.response as? HTTPURLResponse)?.statusCode == 200
      },
      primary: {
        let (data, response) = try await data(
          for: request, session: session, timeout: timeout)
        return HedgeTaggedResult(
          side: "primary", result: HedgeHTTPResult(data: data, response: response))
      },
      backup: {
        backupStarted.value = true
        DebugLogger.log(
          "\(logPrefix): HEDGE no answer after \(Self.hedgeDelayLogSeconds(hedgeAfter)) s, sending the request again")
        let remaining = timeout - Date().timeIntervalSince(started)
        guard remaining > 0 else { throw TranscriptionError.requestTimeout }
        let hedge = hedgeSession()
        defer { hedge.finishTasksAndInvalidate() }
        let (data, response) = try await data(
          for: request, session: hedge, timeout: remaining)
        return HedgeTaggedResult(
          side: "backup", result: HedgeHTTPResult(data: data, response: response))
      })
    let good = (tagged.result.response as? HTTPURLResponse)?.statusCode == 200
    if backupStarted.value, good {
      let totalMs = Int(round(Date().timeIntervalSince(started) * 1000))
      DebugLogger.log("\(logPrefix): HEDGE winner=\(tagged.side) totalMs=\(totalMs)")
    }
    return (tagged.result.data, tagged.result.response)
  }

  /// Race `primary` against a delayed `backup`. Tests inject slow/failing closures; production
  /// wraps `URLSession` round-trips. At most two attempts. The first `isGood` value wins and the
  /// loser is cancelled. A bad result from one side does not decide while the other is still
  /// running. If both are bad, a non-throwing bad value is preferred over a throw; if both threw,
  /// the primary's error is thrown. The overall wait is whatever the closures themselves enforce.
  static func hedged<T: Sendable>(
    after delay: TimeInterval,
    isGood: @escaping @Sendable (T) -> Bool,
    primary: @escaping @Sendable () async throws -> T,
    backup: @escaping @Sendable () async throws -> T
  ) async throws -> T {
    try Task.checkCancellation()

    return try await withThrowingTaskGroup(of: HedgeEvent<T>.self) { group in
      group.addTask {
        do {
          return .finished(.primary, .success(try await primary()))
        } catch {
          return .finished(.primary, .failure(HedgeFailure(error)))
        }
      }
      group.addTask {
        do {
          try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
          try Task.checkCancellation()
          return .delayElapsed
        } catch {
          return .ignored
        }
      }

      var backupStarted = false
      var primaryOutcome: HedgeOutcome<T>?
      var backupOutcome: HedgeOutcome<T>?

      while let event = try await group.next() {
        if Task.isCancelled {
          group.cancelAll()
          throw CancellationError()
        }
        switch event {
        case .ignored:
          continue

        case .delayElapsed:
          if primaryOutcome == nil, !backupStarted {
            backupStarted = true
            group.addTask {
              do {
                return .finished(.backup, .success(try await backup()))
              } catch {
                return .finished(.backup, .failure(HedgeFailure(error)))
              }
            }
          }

        case .finished(let side, let outcome):
          if !backupStarted {
            group.cancelAll()
            return try outcome.unwrap()
          }
          switch side {
          case .primary: primaryOutcome = outcome
          case .backup: backupOutcome = outcome
          }
          if case .success(let value) = outcome, isGood(value) {
            group.cancelAll()
            return value
          }
          if let primaryOutcome, let backupOutcome {
            group.cancelAll()
            return try pickBad(primary: primaryOutcome, backup: backupOutcome)
          }
        }
      }

      if Task.isCancelled { throw CancellationError() }
      if let primaryOutcome, backupOutcome == nil, !backupStarted {
        return try primaryOutcome.unwrap()
      }
      if let primaryOutcome, let backupOutcome {
        return try pickBad(primary: primaryOutcome, backup: backupOutcome)
      }
      throw CancellationError()
    }
  }

  private static func hedgeDelayLogSeconds(_ delay: TimeInterval) -> String {
    if delay == delay.rounded() {
      return String(Int(delay))
    }
    return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), delay)
  }

  private static func pickBad<T>(
    primary: HedgeOutcome<T>,
    backup: HedgeOutcome<T>
  ) throws -> T {
    switch (primary, backup) {
    case (.success(let value), _):
      return value
    case (_, .success(let value)):
      return value
    case (.failure(let failure), _):
      throw failure.error
    }
  }

  private enum Race {
    case completed(Data, URLResponse)
    case timedOut
  }

  /// Returns `session.data(for:)` or throws `TranscriptionError.requestTimeout`
  /// if `timeout` elapses first. A URLSession-native `.timedOut` is mapped to
  /// the same error; a user cancel stays a `CancellationError`.
  static func data(
    for request: URLRequest,
    session: URLSession,
    timeout: TimeInterval
  ) async throws -> (Data, URLResponse) {
    try await withThrowingTaskGroup(of: Race.self) { group in
      group.addTask {
        let start = Date()
        do {
          let (data, response) = try await session.data(for: request)
          return .completed(data, response)
        } catch let error as URLError where error.code == .timedOut {
          throw TranscriptionError.requestTimeout
        } catch let error as URLError where error.code == .cancelled {
          throw CancellationError()
        } catch let error as URLError {
          // Connection loss, DNS, TLS, etc. — same retryable `.networkError` Gemini already
          // maps, so the popup keeps Retry and the audio is retained (ledger I7).
          // Host only: the query string can carry an API key.
          let elapsed = String(
            format: "%.1f", locale: Locale(identifier: "en_US_POSIX"),
            Date().timeIntervalSince(start))
          let info = (error as NSError).userInfo
          let underlying: String
          if let wrapped = info[NSUnderlyingErrorKey] as? NSError {
            underlying = "\(wrapped.domain) \(wrapped.code)"
          } else {
            underlying = "none"
          }
          let stream: String
          if let domain = info["_kCFStreamErrorDomainKey"],
             let code = info["_kCFStreamErrorCodeKey"] {
            let domainText = (domain as? NSNumber)?.stringValue ?? String(describing: domain)
            let codeText = (code as? NSNumber)?.stringValue ?? String(describing: code)
            stream = "\(domainText)/\(codeText)"
          } else {
            stream = "none"
          }
          let host = request.url?.host ?? "?"
          let bodyBytes = request.httpBody?.count ?? 0
          DebugLogger.logError(
            "NETWORK-DEADLINE: URLError \(error.code.rawValue) after \(elapsed)s host=\(host) bodyBytes=\(bodyBytes) underlying=\(underlying) stream=\(stream)")
          throw TranscriptionError.networkError(error.localizedDescription)
        }
      }
      group.addTask {
        try await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
        return .timedOut
      }
      defer { group.cancelAll() }
      guard let first = try await group.next() else {
        throw TranscriptionError.requestTimeout
      }
      switch first {
      case .completed(let data, let response):
        return (data, response)
      case .timedOut:
        throw TranscriptionError.requestTimeout
      }
    }
  }

  /// One extra attempt on a transient `URLError` (mapped to `.networkError`) before the
  /// caller surfaces the popup. Mirrors the 429 budget: the user already retries by hand.
  static func dataWithOneNetworkRetry(
    for request: URLRequest,
    session: URLSession,
    timeout: TimeInterval,
    logPrefix: String
  ) async throws -> (Data, URLResponse) {
    do {
      return try await data(for: request, session: session, timeout: timeout)
    } catch TranscriptionError.networkError(let message) {
      DebugLogger.log("RETRY: \(logPrefix) transient network error, retrying once: \(message)")
      return try await data(for: request, session: session, timeout: timeout)
    }
  }
}

// MARK: - Hedge internals

private struct HedgeHTTPResult: @unchecked Sendable {
  let data: Data
  let response: URLResponse
}

private struct HedgeTaggedResult: Sendable {
  let side: String
  let result: HedgeHTTPResult
}

private final class HedgeFlag: @unchecked Sendable {
  var value = false
}

private final class HedgeFailure: @unchecked Sendable {
  let error: Error
  init(_ error: Error) { self.error = error }
}

private enum HedgeSide: Sendable {
  case primary
  case backup
}

private enum HedgeOutcome<T: Sendable>: Sendable {
  case success(T)
  case failure(HedgeFailure)

  func unwrap() throws -> T {
    switch self {
    case .success(let value): return value
    case .failure(let failure): throw failure.error
    }
  }
}

private enum HedgeEvent<T: Sendable>: Sendable {
  case delayElapsed
  case ignored
  case finished(HedgeSide, HedgeOutcome<T>)
}

/// Same cross-host credential strip as `LLMHTTPSession`, on the short-lived hedge session.
private final class HedgeSessionRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  static let shared = HedgeSessionRedirectGuard()

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let original = task.originalRequest ?? request
    completionHandler(
      LLMHTTPRedirectPolicy.follow(
        original: original,
        proposed: request,
        extraSecretHeaderNames: CustomEndpointPreferences.extraHeaderNamesSnapshot))
  }
}
