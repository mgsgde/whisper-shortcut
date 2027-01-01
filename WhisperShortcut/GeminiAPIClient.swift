import Foundation

// MARK: - Gemini Credential
/// Authentication for Gemini: API key (direct to Gemini API) or Bearer ID token (proxy only; SSO).
/// When using SSO, the app only talks to the backend proxy; direct Gemini API is not used.
enum GeminiCredential {
  case apiKey(String)
  /// Bearer ID token for backend proxy (whisper-api). Used when signed in with Google; backend verifies JWT.
  case bearer(String)

  /// True when credential is for proxy (SSO path). Requests must go to backend, not direct Gemini API.
  var isOAuth: Bool {
    if case .bearer = self { return true }
    return false
  }
}

// MARK: - Gemini Error Response Models
/// Structured error response from Gemini API
struct GeminiErrorResponse: Codable {
    let error: GeminiErrorDetail

    struct GeminiErrorDetail: Codable {
        let code: Int
        let message: String
        let status: String?
    }

    /// Parses "Please retry in X.Xs" from an error message string
    static func parseRetryDelayFromMessage(_ message: String) -> TimeInterval? {
        // Pattern: "Please retry in 55.764008118s." or "retry in 30s"
        // Use regex to find the pattern
        let pattern = #"[Rr]etry in\s+(\d+(?:\.\d+)?)\s*s"#

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(
                  in: message,
                  options: [],
                  range: NSRange(message.startIndex..., in: message)
              ),
              let numberRange = Range(match.range(at: 1), in: message) else {
            return nil
        }

        let numberString = String(message[numberRange])
        return Double(numberString)
    }
}

// MARK: - Stream progress clock

/// "When did the stream last make progress?" — shared between the byte loop (which touches it)
/// and the stall watchdog task (which reads it), hence the lock. Used by the chat stream here and
/// by the Gemini TTS stream in `SpeechService`.
final class StreamProgressClock: @unchecked Sendable {
  private let lock = NSLock()
  private var last = Date()
  private var sawChunkFlag = false
  private var stalledFlag = false

  /// Records progress. `chunk: false` restarts the clock without counting as a received chunk
  /// (used when the HTTP response headers arrive).
  func touch(chunk: Bool = true) {
    lock.lock()
    last = Date()
    if chunk { sawChunkFlag = true }
    lock.unlock()
  }

  /// Idle seconds since the last progress, and whether any chunk has arrived yet.
  var state: (idle: TimeInterval, sawChunk: Bool) {
    lock.lock()
    defer { lock.unlock() }
    return (Date().timeIntervalSince(last), sawChunkFlag)
  }

  var sawChunk: Bool {
    lock.lock()
    defer { lock.unlock() }
    return sawChunkFlag
  }

  func markStalled() {
    lock.lock()
    stalledFlag = true
    lock.unlock()
  }

  var isStalled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return stalledFlag
  }

  /// Polls this clock and calls `cancel` once idle time exceeds the budget. The chat stream and
  /// the Gemini TTS stream pass different budgets; `noun` / `firstLabel` / `midLabel` are the only
  /// words their log lines differ by ("progress" vs "audio", "before first chunk" vs "before first
  /// audio", both use "mid-stream").
  func startWatchdog(
    pollInterval: TimeInterval,
    firstChunkTimeout: TimeInterval,
    stallTimeout: TimeInterval,
    logPrefix: String,
    noun: String,
    firstLabel: String,
    midLabel: String,
    cancel: @escaping () -> Void
  ) -> Task<Void, Never> {
    Task {
      while !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        } catch {
          return
        }
        if Task.isCancelled { return }
        let (idle, sawChunk) = self.state
        let budget = sawChunk ? stallTimeout : firstChunkTimeout
        if idle > budget {
          self.markStalled()
          DebugLogger.logWarning(
            "\(logPrefix): no \(noun) for \(Int(idle))s (\(sawChunk ? midLabel : firstLabel)) — aborting the stalled stream")
          cancel()
          return
        }
      }
    }
  }
}

// MARK: - Stream object splitter

/// Byte-level splitter for `streamGenerateContent` bodies. Gemini may answer either with SSE
/// (`data: {…}\n\n`) or with a pretty-printed JSON array (`[ {…}, {…} ]`) depending on whether
/// `?alt=sse` is honored. Tracking brace depth (outside strings, honouring escapes) emits each
/// complete top-level `{…}` as soon as its closing brace arrives, in either format. Bytes outside
/// a top-level object (`data:` prefixes, array brackets, commas, whitespace) are dropped.
struct GeminiStreamObjectSplitter {
  private var objectBytes = Data()
  private var depth = 0
  private var inString = false
  private var escape = false

  init() {}

  /// Feeds one byte; returns a complete top-level JSON object when this byte closed one.
  mutating func feed(_ byte: UInt8) -> Data? {
    let ch = Character(UnicodeScalar(byte))
    if depth == 0 {
      if ch == "{" {
        objectBytes.removeAll(keepingCapacity: true)
        objectBytes.append(byte)
        depth = 1
        inString = false
        escape = false
      }
      return nil
    }
    objectBytes.append(byte)
    if inString {
      if escape {
        escape = false
      } else if ch == "\\" {
        escape = true
      } else if ch == "\"" {
        inString = false
      }
      return nil
    }
    if ch == "\"" {
      inString = true
      return nil
    }
    if ch == "{" {
      depth += 1
    } else if ch == "}" {
      depth -= 1
      if depth == 0 {
        let object = objectBytes
        objectBytes.removeAll(keepingCapacity: true)
        return object
      }
    }
    return nil
  }
}

// MARK: - Gemini API Client
/// Centralized client for all Gemini API interactions
/// Eliminates code duplication and improves maintainability
class GeminiAPIClient {
  
  // MARK: - Constants
  private enum Constants {
    static let resourceTimeout: TimeInterval = 300.0
    // Stall watchdog for the chat stream. `resourceTimeout` only fires when the socket goes
    // silent; a grounded reply can keep the connection alive with content-free chunks for
    // minutes (2026-09-16: three Google-Search rounds on a screenshot question, then 71s of
    // identical usage chunks and zero text until the user hit Stop). Progress = a text delta, a
    // function-call part, or a growing token total (thinking/search results). Before the first
    // chunk the budget is larger: prompt processing plus thinking on a large multimodal prompt.
    static let streamStallTimeout: TimeInterval = 45.0
    static let streamFirstChunkTimeout: TimeInterval = 90.0
    static let streamWatchdogPollInterval: TimeInterval = 5.0
    static let maxRetryAttempts = 5  // Handle rate limiting and transient 503s
    static let maxServerErrorRetryAttempts = 6  // Extra attempts for 503/500 server errors
    static let retryDelaySeconds: TimeInterval = 1.5
    static let filesAPIBaseURL = "https://generativelanguage.googleapis.com/upload/v1beta/files"
    static let safetySettings: [[String: String]] = [
      ["category": "HARM_CATEGORY_HARASSMENT", "threshold": "BLOCK_ONLY_HIGH"],
      ["category": "HARM_CATEGORY_HATE_SPEECH", "threshold": "BLOCK_ONLY_HIGH"],
      ["category": "HARM_CATEGORY_SEXUALLY_EXPLICIT", "threshold": "BLOCK_ONLY_HIGH"],
      ["category": "HARM_CATEGORY_DANGEROUS_CONTENT", "threshold": "BLOCK_ONLY_HIGH"]
    ]
  }

  /// `:generateContent` URL shared by title generation, structured output, and image generation.
  static func generateContentEndpoint(model: String) -> String {
    "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent"
  }
  
  // MARK: - Properties
  private let session: URLSession
  
  // MARK: - Initialization
  /// Defaults to `LLMHTTPSession.shared` (same 60s/300s timeouts) so the many GeminiAPIClient
  /// instances across the app share one connection pool instead of each spawning their own.
  init(session: URLSession? = nil) {
    self.session = session ?? LLMHTTPSession.shared
  }

  /// Opens a Gemini SSE stream (`Accept: text/event-stream`, resource timeout as the socket
  /// deadline) and returns the body once the status is 2xx. A non-2xx status is drained, logged,
  /// mapped through `parseErrorResponse`, and thrown.
  ///
  /// `logDetail` is appended to the POST line so TTS can keep its chars/voice suffix while chat
  /// logs the endpoint alone. `non2xxErrorBodyLimit` truncates the body embedded in the fallback
  /// network error (TTS keeps 200 characters; chat passes nil and keeps the full body).
  /// `onNon2xx` runs before that drain, so a caller can record the status even if the drain throws.
  func openSSEStream(
    endpoint: String,
    credential: GeminiCredential,
    body: Data,
    logPrefix: String,
    logDetail: String = "",
    non2xxErrorBodyLimit: Int? = nil,
    onNon2xx: ((Int) -> Void)? = nil
  ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
    var request = try createRequest(endpoint: endpoint, credential: credential)
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    // The stall watchdog is the real deadline, exactly as both callers used to set it.
    request.timeoutInterval = Constants.resourceTimeout
    request.httpBody = body

    DebugLogger.logNetwork("\(logPrefix): POST \(endpoint)\(logDetail)")
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw TranscriptionError.networkError(String(localized: "Invalid response"))
    }
    if http.statusCode < 200 || http.statusCode >= 300 {
      onNon2xx?(http.statusCode)
      var errData = Data()
      for try await b in bytes { errData.append(b) }
      let text = String(data: errData, encoding: .utf8) ?? ""
      DebugLogger.logError("\(logPrefix): HTTP \(http.statusCode) body=\(text.prefix(500))")
      // Map the body to a specific TranscriptionError (e.g. an expired/invalid key
      // becomes .invalidAPIKey/.incorrectAPIKey) so the user sees an actionable
      // message instead of a raw "HTTP 400: {…}" network error. Fall back to the
      // generic network error only if mapping fails.
      let mapped = try? parseErrorResponse(data: errData, statusCode: http.statusCode)
      let errorBody = non2xxErrorBodyLimit.map { String(text.prefix($0)) } ?? text
      throw mapped ?? TranscriptionError.networkError("HTTP \(http.statusCode): \(errorBody)")
    }
    return (bytes, http)
  }
  
  // MARK: - Request Creation
  /// Creates a URLRequest for Gemini API with optional credential (API key). When credential is nil (e.g. proxy mode), no key is added.
  func createRequest(endpoint: String, credential: GeminiCredential?) throws -> URLRequest {
    guard let baseURL = URL(string: endpoint),
          var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw TranscriptionError.invalidRequest
    }

    if let credential = credential {
      switch credential {
      case .apiKey(let key):
        // Append, don't replace: streaming endpoints carry `?alt=sse`, and overwriting the query
        // silently downgraded them to the pretty-printed JSON-array format.
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "key", value: key)]
      case .bearer:
        break
      }
    }

    guard let url = components.url else {
      throw TranscriptionError.invalidRequest
    }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // 60s, not the 300s resource timeout: that override plus HTTP/2 reuse is the I2 stall,
    // and Gemini Dictate never went through NetworkDeadline. The Task deadline in
    // `performRequest` is the real backstop.
    request.timeoutInterval = NetworkDeadline.transcriptionRequestTimeout
    if let credential = credential {
      switch credential {
      case .bearer(let token):
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
      case .apiKey:
        break
      }
    }
    return request
  }

  /// Creates a URLRequest using API key (convenience for callers that only have a key).
  func createRequest(endpoint: String, apiKey: String) throws -> URLRequest {
    try createRequest(endpoint: endpoint, credential: .apiKey(apiKey))
  }

  // MARK: - Request Execution
  /// Generic helper to perform Gemini API requests with error handling and retry logic
  func performRequest<T: Decodable>(
    _ request: URLRequest,
    responseType: T.Type,
    mode: String = "GEMINI",
    origin: RequestOrigin? = nil,
    withRetry: Bool = false,
    hedgeAfter: TimeInterval? = nil
  ) async throws -> T {
    var lastError: Error?
    var maxAttempts = withRetry ? Constants.maxRetryAttempts : 1

    // While-loop (not `for attempt in 1...maxAttempts`): the range form snapshots the bound at
    // entry, so the server-error bump of `maxAttempts` below would never actually add attempts.
    var attempt = 0
    while attempt < maxAttempts {
      attempt += 1
      do {
        if attempt > 1 {
          DebugLogger.log("\(mode)-RETRY: Attempt \(attempt)/\(maxAttempts)")
        }
        
        DebugLogger.log("\(mode): Sending request (attempt \(attempt)/\(maxAttempts))")
        let requestStart = CFAbsoluteTimeGetCurrent()
        let (data, response): (Data, URLResponse)
        if attempt == 1, let hedgeAfter {
          let primarySession = session
          (data, response) = try await NetworkDeadline.hedgedData(
            for: request,
            session: primarySession,
            hedgeSession: {
              NetworkDeadline.makeHedgeSession(copyingTimeoutsFrom: primarySession)
            },
            hedgeAfter: hedgeAfter,
            timeout: NetworkDeadline.transcriptionRequestTimeout,
            logPrefix: mode)
        } else {
          (data, response) = try await NetworkDeadline.data(
            for: request,
            session: session,
            timeout: NetworkDeadline.transcriptionRequestTimeout)
        }
        let roundTripMs = Int(round((CFAbsoluteTimeGetCurrent() - requestStart) * 1000))
        DebugLogger.logNetwork("\(mode): Round-trip \(roundTripMs) ms")
        DebugLogger.log("\(mode): Received response")
        
        guard let httpResponse = response as? HTTPURLResponse else {
          throw TranscriptionError.networkError(String(localized: "Invalid response"))
        }
        
        if httpResponse.statusCode != 200 {
          // Log detailed error information
          let errorBody = String(data: data, encoding: .utf8) ?? "Unable to decode error response"
          DebugLogger.log("\(mode)-ERROR: HTTP \(httpResponse.statusCode)")
          DebugLogger.log("\(mode)-ERROR: Response body: \(errorBody.prefix(500))")
          
          // Check for rate limiting or quota issues
          if httpResponse.statusCode == 429 {
            DebugLogger.log("\(mode)-ERROR: Rate limit exceeded - API may be throttling requests")
          } else if httpResponse.statusCode == 403 {
            DebugLogger.log("\(mode)-ERROR: Forbidden - Check API key permissions and quota")
          } else if httpResponse.statusCode == 401 {
            DebugLogger.log("\(mode)-ERROR: Unauthorized - Invalid API key")
          }
          
          let error = try parseErrorResponse(data: data, statusCode: httpResponse.statusCode)
          throw error
        }
        
        // Parse response
        DebugLogger.log("\(mode): Parsing response (data size: \(data.count) bytes)")
        
        // Log raw response parts for GEMINI-CHAT to verify code execution tool usage
        if mode == "GEMINI-CHAT" {
          if let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
             let candidates = jsonObject["candidates"] as? [[String: Any]],
             let firstCandidate = candidates.first,
             let content = firstCandidate["content"] as? [String: Any],
             let parts = content["parts"] as? [[String: Any]] {
            let partTypes = parts.map { part -> String in
              return part.keys.sorted().joined(separator: "+")
            }
            DebugLogger.logNetwork("GEMINI-CHAT: Response has \(parts.count) part(s), raw keys: [\(partTypes.joined(separator: ", "))]")
          }
        }

        // Now try to decode
        do {
          DebugLogger.log("\(mode): Attempting to decode response...")
          let result = try JSONDecoder().decode(T.self, from: data)
          DebugLogger.log("\(mode): ✅ Decoding successful")
          
          if attempt > 1 {
            DebugLogger.log("\(mode)-RETRY: Success on attempt \(attempt)")
          }
          
          return result
        } catch let decodingError as DecodingError {
          DebugLogger.logError("\(mode): ❌ Decoding error: \(decodingError)")
          switch decodingError {
          case .keyNotFound(let key, let context):
            DebugLogger.logError("\(mode): Missing key '\(key.stringValue)' at path: \(context.codingPath.map { $0.stringValue }.joined(separator: "."))")
          case .typeMismatch(let type, let context):
            DebugLogger.logError("\(mode): Type mismatch for type '\(type)' at path: \(context.codingPath.map { $0.stringValue }.joined(separator: "."))")
          case .valueNotFound(let type, let context):
            DebugLogger.logError("\(mode): Value not found for type '\(type)' at path: \(context.codingPath.map { $0.stringValue }.joined(separator: "."))")
          case .dataCorrupted(let context):
            DebugLogger.logError("\(mode): Data corrupted at path: \(context.codingPath.map { $0.stringValue }.joined(separator: ".")), error: \(context.debugDescription)")
          @unknown default:
            DebugLogger.logError("\(mode): Unknown decoding error: \(decodingError)")
          }
          throw decodingError
        } catch {
          DebugLogger.logError("\(mode): Unexpected parsing error: \(error.logDescription)")
          throw error
        }
        
      } catch is CancellationError {
        DebugLogger.log("\(mode)-RETRY: Cancelled on attempt \(attempt)")
        throw CancellationError()
      } catch TranscriptionError.requestTimeout {
        // Do not chew the retry budget: five × 60s is the I2 stall again.
        DebugLogger.logError(
          "\(mode): stalled round-trip aborted after \(Int(NetworkDeadline.transcriptionRequestTimeout))s (NetworkDeadline)")
        ContextLogger.shared.logRequestTimedOut(
          timeoutSeconds: Int(NetworkDeadline.transcriptionRequestTimeout),
          logPrefix: mode,
          origin: origin)
        throw TranscriptionError.requestTimeout
      } catch let error as URLError {
        // User-initiated cancellations (pressing the shortcut again, starting a new
        // request) surface as URLError.cancelled. They are normal control flow, not
        // failures, so handle them first and log at debug — this keeps the on-disk
        // errors log free of benign -999 entries that would otherwise mask real errors.
        if error.code == .cancelled {
          DebugLogger.log("\(mode)-RETRY: Request cancelled by user")
          throw CancellationError()
        }
        // Log detailed network error information. Redact the API key from the failing
        // URL so it never reaches the on-disk error log or the unified log.
        DebugLogger.logError("\(mode)-NETWORK-ERROR: URLError code: \(error.code.rawValue), description: \(error.logDescription)")
        if let failingURL = error.userInfo["NSErrorFailingURLStringKey"] as? String {
          DebugLogger.logError("\(mode)-NETWORK-ERROR: Failing URL: \(Self.redactingAPIKey(failingURL))")
        }
        if let underlyingError = error.userInfo["NSUnderlyingErrorKey"] as? Error {
          DebugLogger.logError("\(mode)-NETWORK-ERROR: Underlying error: \(underlyingError.logDescription)")
        }

        if error.code == .timedOut {
          DebugLogger.logError("\(mode)-NETWORK-ERROR: Request timed out")
          throw error.localizedDescription.contains("request")
            ? TranscriptionError.requestTimeout
            : TranscriptionError.resourceTimeout
        } else if error.code.rawValue == -1005 || error.localizedDescription.contains("connection was lost") || error.localizedDescription.contains("network connection") {
          // Network connection lost (code -1005)
          DebugLogger.logError("\(mode)-NETWORK-ERROR: Connection lost (URLError code: \(error.code.rawValue)) - will retry if attempts remaining")
          lastError = TranscriptionError.networkError(String(localized: "Network connection lost: \(error.localizedDescription)"))
          if attempt < maxAttempts {
            DebugLogger.log("\(mode)-RETRY: Connection lost, retrying in \(Constants.retryDelaySeconds)s...")
            try? await Task.sleep(nanoseconds: UInt64(Constants.retryDelaySeconds * 1_000_000_000))
            continue
          }
          throw TranscriptionError.networkError(String(localized: "Network connection lost: \(error.localizedDescription)"))
        } else {
          DebugLogger.logError("\(mode)-NETWORK-ERROR: Other network error: \(error.logDescription)")
          lastError = TranscriptionError.networkError(error.localizedDescription)
          if attempt < maxAttempts {
            DebugLogger.log("\(mode)-RETRY: Network error, retrying in \(Constants.retryDelaySeconds)s...")
            try? await Task.sleep(nanoseconds: UInt64(Constants.retryDelaySeconds * 1_000_000_000))
            continue
          }
          throw TranscriptionError.networkError(error.localizedDescription)
        }
      } catch {
        lastError = error

        // Do not retry on invalid/incorrect API key – fail immediately
        if let te = error as? TranscriptionError, te == .invalidAPIKey || te == .incorrectAPIKey {
          DebugLogger.log("\(mode)-RETRY: API key error – not retrying")
          throw error
        }

        // Only handle rate limit retries when withRetry is enabled
        // When withRetry: false, the caller (e.g., chunk services) handles retries with their own coordinator
        if withRetry {
          // Check if this is a rate limit error with a retry delay
          if let transcriptionError = error as? TranscriptionError,
             let retryAfter = transcriptionError.retryAfter {
            // Use the API-provided retry delay
            let waitTime = retryAfter + 2.0  // Add small buffer
            DebugLogger.log("\(mode)-RETRY: Rate limited, waiting \(String(format: "%.1f", waitTime))s as requested by API...")

            // Notify UI about rate limit waiting
            await MainActor.run {
              NotificationCenter.default.post(
                name: .rateLimitWaiting,
                object: nil,
                userInfo: ["waitTime": waitTime]
              )
            }

            try? await Task.sleep(nanoseconds: UInt64(waitTime * 1_000_000_000))

            // Notify UI that wait is complete
            await MainActor.run {
              NotificationCenter.default.post(name: .rateLimitResolved, object: nil)
            }

            continue  // Always retry after API-requested wait
          }

          if RetryBackoff.isPermanentRateLimit(error) {
            DebugLogger.log("\(mode)-RETRY: Permanent rate/quota limit (no retryDelay) – not retrying")
            throw error
          }
        }

        // For server errors (503/500), allow more retry attempts with longer backoff
        if let te = error as? TranscriptionError, te.isServerOrUnavailable, withRetry {
          maxAttempts = max(maxAttempts, Constants.maxServerErrorRetryAttempts)
        }

        if attempt < maxAttempts {
          let isServerError = (error as? TranscriptionError)?.isServerOrUnavailable ?? false
          let delay = RetryBackoff.delay(
            attempt: attempt, retryAfter: nil,
            base: isServerError ? 2.0 : Constants.retryDelaySeconds, exponential: isServerError)
          DebugLogger.log("\(mode)-RETRY: Attempt \(attempt) failed, retrying in \(String(format: "%.1f", delay))s: \(error.logDescription)")
          await RetryBackoff.sleep(delay)
        }
      }
    }

    DebugLogger.log("\(mode)-RETRY: All \(maxAttempts) attempts failed")
    throw lastError ?? TranscriptionError.networkError(String(localized: "Gemini request failed after retries"))
  }
  
  /// Box so `openSSEStream`'s escaping `onNon2xx` callback can record the HTTP status.
  /// An escaping closure cannot assign a captured `var`, and the status has to be stored
  /// before the error body is drained — a drain failure must still leave it set.
  private final class HTTPStatusBox {
    var code: Int?
  }

  // MARK: - Streaming Chat

  /// One event emitted while streaming a Gemini chat reply.
  enum GeminiStreamEvent {
    /// Incremental text appended to the model's reply.
    case textDelta(String)
    /// Model requested a local tool call. The caller should execute the tool,
    /// append a `functionResponse` turn to `contents`, and re-invoke the stream.
    /// `thoughtSignature` must be echoed back in the model turn on the next request
    /// (required by Gemini 3 — missing it returns HTTP 400).
    case functionCall(name: String, args: [String: Any], thoughtSignature: String?)
    /// The round's model turn exactly as received (`GeminiModelTurnAccumulator.echoParts`).
    /// Yielded once, before the function-call events, when the turn contains at least one call.
    case modelTurn(parts: [[String: Any]])
    /// Final event with grounding metadata and finish reason. Emitted exactly once, just before the stream ends.
    case finished(sources: [GroundingSource], supports: [GroundingSupport], finishReason: String?)
    /// The model is busy with something the user cannot see yet (a Google-Search grounding
    /// round). Purely informational — lets the UI say why the reply is taking a while.
    case activity(ChatStreamActivity)
  }

  /// Streams a chat reply from Gemini via the backend proxy (SSE). Yields text deltas as they arrive,
  /// then a single `.finished` event with grounding metadata. Cancel the consuming Task to abort the upstream request.
  /// - Parameter functionDeclarations: Optional list of custom function declarations (Gemini Tool format)
  ///   to enable function calling. When the model requests a call, a `.functionCall` event is yielded.
  func sendChatMessageStream(
    model: String,
    contents: [[String: Any]],
    credential: GeminiCredential,
    useGrounding: Bool = false,
    systemInstruction: [String: Any]? = nil,
    functionDeclarations: [[String: Any]] = [],
    thinkingLevel: ThinkingLevel = .default,
    disableBuiltInTools: Bool = false
  ) -> AsyncThrowingStream<GeminiStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        // Retry transient pre-stream failures (HTTP 503/500/429) with exponential
        // backoff. We only retry while no event has been yielded yet: the 503 is
        // raised at the HTTP status check before any content is streamed, so a retry
        // is safe there. Once we begin consuming the response body we set
        // `hasYielded` and never retry, since that would duplicate streamed output.
        var attempt = 0
        var hasYielded = false
        // Mutable so the YouTube fallback below can re-send the same turn with the video clipped.
        var effectiveContents = contents
        var didClipVideoForRetry = false
        var didStripVideoForRetry = false
        let statusSink = HTTPStatusBox()
        // Text actually handed to the UI (unlike `hasYielded`, which flips before the body is
        // read). A stalled stream is retried only while nothing is on screen.
        var didYieldText = false
        var didRetryForStall = false
        var connectionLostRetries = 0
        while true {
        attempt += 1
        // Per attempt: a mid-body -1005 retry must not skip this attempt's 503, rate-limit, or YouTube retries. didYieldText stays set.
        hasYielded = false
        let attemptStart = Date()
        var bodyBytes = 0
        let progress = StreamProgressClock()
        do {
          let endpoint = "https://generativelanguage.googleapis.com/v1beta/models/\(model):streamGenerateContent?alt=sse"

          var body: [String: Any] = ["contents": effectiveContents]
          var tools: [[String: Any]] = []
          if useGrounding {
            tools.append(["google_search": [:]])
            tools.append(["url_context": [:]])
          }
          // Custom function declarations take precedence: when tools are defined,
          // Gemini's built-in code_execution can conflict on some model versions,
          // so we only include it when no custom tools are provided. Pure text
          // transforms (Read Aloud rewrite, Writing Style profile) pass
          // `disableBuiltInTools` so the model never runs code and pollutes the
          // reply with executable_code / code_execution_result parts.
          if functionDeclarations.isEmpty {
            if !disableBuiltInTools {
              tools.append(["code_execution": [:]])
            }
          } else {
            tools.append(["function_declarations": functionDeclarations])
            // Gemini 3 Flash rejects built-in tools (google_search/url_context)
            // combined with function_declarations unless this flag is set.
            body["tool_config"] = [
              "include_server_side_tool_invocations": true
            ]
          }
          if !tools.isEmpty {
            body["tools"] = tools
          }
          if let sys = systemInstruction {
            body["system_instruction"] = sys
          }
          // Cost fuse — see AppConstants.llmMaxOutputTokens.
          var generationConfig: [String: Any] = [
            "temperature": 0.7,
            "topP": 0.95,
            "maxOutputTokens": AppConstants.llmMaxOutputTokens
          ]
          if let thinkingConfig = self.resolvedThinkingConfig(
            modelRawValue: model, thinkingLevel: thinkingLevel, logPrefix: "GEMINI-CHAT-STREAM") {
            generationConfig["thinkingConfig"] = thinkingConfig
          }
          body["generationConfig"] = generationConfig
          body["safetySettings"] = Constants.safetySettings
          let bodyData = try JSONSerialization.data(withJSONObject: body)
          bodyBytes = bodyData.count
          let (bytes, _) = try await self.openSSEStream(
            endpoint: endpoint,
            credential: credential,
            body: bodyData,
            logPrefix: "GEMINI-CHAT-STREAM",
            onNon2xx: { statusSink.code = $0 })

          // Stall watchdog: cancels the data task (not this Task) when the stream stops making
          // progress, so the byte loop below throws and the catch decides between retry, partial
          // finish and error. See Constants.streamStallTimeout.
          progress.touch(chunk: false)
          let dataTask = bytes.task
          let watchdog = progress.startWatchdog(
            pollInterval: Constants.streamWatchdogPollInterval,
            firstChunkTimeout: Constants.streamFirstChunkTimeout,
            stallTimeout: Constants.streamStallTimeout,
            logPrefix: "GEMINI-CHAT-STREAM",
            noun: "progress",
            firstLabel: "before first chunk",
            midLabel: "mid-stream",
            cancel: { dataTask.cancel() })
          defer { watchdog.cancel() }

          var aggregatedSources: [GroundingSource] = []
          var aggregatedSupports: [GroundingSupport] = []
          var finishReason: String?
          // The model turn is echoed verbatim (ids, signatures, server-side tool parts).
          // Rebuilding a function call from name/args drops the id Gemini sets when
          // `include_server_side_tool_invocations` is on, and Gemini 3 then rejects the
          // next request with HTTP 400. A signature that arrives on its own text part
          // stays on that part; it is not moved onto a function call.
          var modelTurn = GeminiModelTurnAccumulator()

          // Decode one complete top-level JSON object from the stream.
          // Highest token total seen so far: usage chunks repeat verbatim while the model is
          // idle, so only a *growing* total counts as progress (thinking or a search round).
          var maxTotalTokens = 0
          var lastToolTokens = 0
          // Grounding offsets index this round's text, so they are converted against it.
          var roundText = ""
          func processChunk(_ jsonData: Data) {
            if let chunk = try? JSONDecoder().decode(GeminiResponse.self, from: jsonData) {
              let deltaText = self.extractText(from: chunk)
              roundText += deltaText
              if !deltaText.isEmpty {
                didYieldText = true
                progress.touch()
                continuation.yield(.textDelta(deltaText))
              }
              let chunkSources = self.extractGroundingSources(from: chunk)
              let chunkSupports = self.extractGroundingSupports(from: chunk, text: roundText)
              if !chunkSources.isEmpty { aggregatedSources = chunkSources }
              if !chunkSupports.isEmpty { aggregatedSupports = chunkSupports }
              if let reason = chunk.candidates.first?.finishReason { finishReason = reason }
              if let usage = chunk.usageMetadata, let total = usage.totalTokenCount, total > 0 {
                let prompt = usage.promptTokenCount ?? 0
                let output = usage.candidatesTokenCount ?? 0
                let thoughts = usage.thoughtsTokenCount ?? 0
                // Older responses omit the field; the remainder is the same number.
                let toolTokens = usage.toolUsePromptTokenCount ?? max(0, total - prompt - output - thoughts)
                DebugLogger.logNetwork(
                  "GEMINI-CHAT-STREAM: usage prompt=\(prompt) output=\(output) thoughts=\(thoughts) tools=\(toolTokens) total=\(total) cached=\(usage.cachedContentTokenCount ?? 0)")
                if total > maxTotalTokens {
                  maxTotalTokens = total
                  progress.touch()
                }
                // Search results landing in the prompt = a grounding round just ran. Tell the
                // UI only while nothing is on screen yet; once text flows the label is noise.
                if toolTokens > lastToolTokens {
                  lastToolTokens = toolTokens
                  if useGrounding, !didYieldText {
                    continuation.yield(.activity(.searchingWeb))
                  }
                }
              }
            }
            // Feed every part of the chunk into the model-turn accumulator.
            //
            // Deliberately NOT gated on `functionDeclarations` being non-empty: Gemini 3.x keeps
            // emitting functionCall parts even when the request declares no tools at all (verified
            // against gemini-3.6-flash — a history full of calls yields another call and zero text).
            // The chat tool loop relies on that: its final round strips every tool to force a
            // synthesis, and if we dropped the model's calls there the turn looked empty and the
            // user got a "found nothing" fallback after a dozen successful tool calls.
            if let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
               let candidates = obj["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
              if parts.contains(where: GeminiModelTurnAccumulator.isFunctionCall) {
                progress.touch()
              }
              modelTurn.feed(parts: parts)
            }
          }

          // Byte-level parser (`GeminiStreamObjectSplitter`): emits each complete top-level
          // `{…}` as soon as it arrives, whether the body is SSE or a JSON array.
          var splitter = GeminiStreamObjectSplitter()
          var chunkCount = 0
          // Past this point we may emit deltas to the UI, so disable retries.
          hasYielded = true
          do {
          for try await byte in bytes {
            try Task.checkCancellation()
            if !progress.sawChunk { progress.touch() }
            if let objectBytes = splitter.feed(byte) {
              chunkCount += 1
              processChunk(objectBytes)
            }
          }
          } catch where progress.isStalled {
            // The watchdog cancelled the data task. With text already on screen, end the turn
            // on the partial rather than blanking it; a pending function call is incomplete
            // without its signature and is dropped with the rest of the stalled round.
            guard didYieldText else {
              // Reaches the user only when the automatic re-send (outer catch) stalled as well.
              let seconds = Int(Constants.streamStallTimeout)
              throw TranscriptionError.networkError(
                String(localized: "\(model) stopped responding twice in a row (no progress for \(seconds)s). Please try again."))
            }
            DebugLogger.logWarning(
              "GEMINI-CHAT-STREAM: stalled after streaming text — finishing with the partial reply (objects=\(chunkCount))")
            // A stalled round's calls are incomplete. Yield neither the model turn nor the calls.
            modelTurn = GeminiModelTurnAccumulator()
            finishReason = "STALL"
          }
          DebugLogger.logNetwork("GEMINI-CHAT-STREAM: stream end, totalObjects=\(chunkCount)")

          // Yield the verbatim model turn, then the calls derived from it.
          let callParts = modelTurn.functionCallParts
          if functionDeclarations.isEmpty && !callParts.isEmpty {
            DebugLogger.logWarning(
              "GEMINI-CHAT-STREAM: model emitted \(callParts.count) function call(s) although no tools were declared")
          }
          if !callParts.isEmpty {
            DebugLogger.logNetwork(
              "GEMINI-CHAT-STREAM: model turn parts=[\(GeminiModelTurnAccumulator.logSummary(of: modelTurn.echoParts))]")
            continuation.yield(.modelTurn(parts: modelTurn.echoParts))
          }
          for part in callParts {
            if let fc = part["functionCall"] as? [String: Any] ?? part["function_call"] as? [String: Any],
               let name = fc["name"] as? String {
              let args = (fc["args"] as? [String: Any]) ?? [:]
              let thoughtSignature = GeminiModelTurnAccumulator.signature(of: part)
              DebugLogger.logNetwork("GEMINI-CHAT-STREAM: functionCall name=\(name) sig=\(thoughtSignature != nil ? "yes" : "no")")
              continuation.yield(.functionCall(name: name, args: args, thoughtSignature: thoughtSignature))
            }
          }

          if let reason = finishReason, reason != "STOP" {
            DebugLogger.logWarning("GEMINI-CHAT-STREAM: finishReason=\(reason)")
          }
          DebugLogger.logNetwork("GEMINI-CHAT-STREAM: grounding sources=\(aggregatedSources.count) supports=\(aggregatedSupports.count)")
          continuation.yield(.finished(sources: aggregatedSources, supports: aggregatedSupports, finishReason: finishReason))
          continuation.finish()
          return
        } catch {
          if Task.isCancelled {
            continuation.finish(throwing: error)
            return
          }
          // A stalled stream with nothing on screen: re-send the same turn once. The retry has
          // been much faster than the original every time it was observed (the 2026-09-16 case
          // took 36s against a 2m19s stall) — the search-round chaining is not deterministic.
          if progress.isStalled, !didYieldText, !didRetryForStall {
            didRetryForStall = true
            DebugLogger.logWarning("GEMINI-CHAT-STREAM: stalled with no text shown — re-sending the turn once")
            continue
          }
          if RetryBackoff.isConnectionLost(error) && !didYieldText && connectionLostRetries < 2 {
            connectionLostRetries += 1
            let phase = didYieldText ? "afterText" : (hasYielded ? "beforeText" : "beforeHeaders")
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(attemptStart))
            DebugLogger.logWarning(
              "GEMINI-CHAT-STREAM: connection lost (-1005) phase=\(phase) elapsed=\(elapsed)s bodyBytes=\(bodyBytes) retry=\(connectionLostRetries)/2")
            await RetryBackoff.sleep(1.0)
            // RetryBackoff.sleep swallows cancellation; a cancelled turn must not fire another POST.
            if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
            continue
          }
          // A YouTube video attached without a clip window fails with a bare HTTP 400 once the
          // video is longer than the model accepts (verified 2026-08-03 against gemini-3.6-flash:
          // a 19-minute video passes, a 2-hour one is rejected). The API gives no distinguishable
          // reason — same generic INVALID_ARGUMENT as a malformed request — so the only way to
          // tell the cases apart is to retry with the opening window clipped. One attempt only.
          if !hasYielded, retryYouTubeAttachment(
            contents: &effectiveContents,
            alreadyRetried: &didClipVideoForRetry,
            when: statusSink.code == 400,
            transform: YouTubeVideoLink.clipUnclippedVideoParts(in:),
            note: YouTubeVideoLink.fallbackClipNote,
            log: "GEMINI-CHAT-STREAM: HTTP 400 with an unclipped YouTube video — retrying clipped to the first \(YouTubeVideoLink.clipWindowSeconds)s"
          ) {
            continue
          }
          // Gemini only opens *public* YouTube videos: a private, unlisted, or region-restricted
          // link comes back as a bare 403 PERMISSION_DENIED. The video was attached automatically
          // from a link in the user's text, so failing the turn punishes the user for a question
          // that may have nothing to do with the video. Retry once without it.
          if !hasYielded, retryYouTubeAttachment(
            contents: &effectiveContents,
            alreadyRetried: &didStripVideoForRetry,
            when: statusSink.code == 403,
            transform: YouTubeVideoLink.removeVideoParts(in:),
            note: YouTubeVideoLink.permissionDeniedNote,
            log: "GEMINI-CHAT-STREAM: HTTP 403 with a YouTube video attached — video is not public, retrying without it"
          ) {
            continue
          }
          // Retry only transient, pre-stream failures (server/unavailable or rate limit).
          // Not RetryBackoff.isTransientPreFirstToken: that treats some URLErrors as transient, which would change retry behaviour here.
          let te = error as? TranscriptionError
          let isTransient: Bool = {
            guard let te else { return false }
            if te.isServerOrUnavailable { return true }
            switch te {
            case .rateLimited, .quotaExceeded:
              // Only retry when the API told us the limit is temporary; a permanent block burns
              // ~9s of doomed requests before the error surfaces. See `isPermanentRateLimit`.
              return !RetryBackoff.isPermanentRateLimit(te)
            case .slowDown:
              return true
            default:
              return false
            }
          }()
          if !hasYielded, isTransient, attempt < Constants.maxServerErrorRetryAttempts {
            let isServerError = te?.isServerOrUnavailable ?? false
            let delay = RetryBackoff.delay(
              attempt: attempt, retryAfter: te?.retryAfter,
              base: isServerError ? 2.0 : Constants.retryDelaySeconds,
              exponential: isServerError, buffer: 2.0)
            DebugLogger.log("GEMINI-CHAT-STREAM-RETRY: Attempt \(attempt) failed, retrying in \(String(format: "%.1f", delay))s: \(error.logDescription)")
            await RetryBackoff.sleep(delay)
            // RetryBackoff.sleep swallows cancellation; a cancelled turn must not fire another POST.
            if Task.isCancelled { continuation.finish(throwing: CancellationError()); return }
            continue
          }
          if RetryBackoff.isConnectionLost(error) {
            let phase = didYieldText ? "afterText" : (hasYielded ? "beforeText" : "beforeHeaders")
            let elapsed = String(format: "%.1f", Date().timeIntervalSince(attemptStart))
            DebugLogger.logError(
              "GEMINI-CHAT-STREAM: connection lost (-1005) phase=\(phase) elapsed=\(elapsed)s bodyBytes=\(bodyBytes) retry=\(connectionLostRetries)/2")
          }
          continuation.finish(throwing: error)
          return
        }
        }
      }
      continuation.onTermination = { @Sendable _ in task.cancel() }
    }
  }

  /// Lightweight single-shot text generation — no tools, no retry, minimal tokens.
  /// Used for background tasks like session title generation. API key only.
  func generateText(model: String, prompt: String, apiKey: String) async throws -> String {
    try await generateText(model: model, prompt: prompt, credential: .apiKey(apiKey))
  }

  func generateText(model: String, prompt: String, credential: GeminiCredential) async throws -> String {
    let endpoint = Self.generateContentEndpoint(model: model)
    var request = try createRequest(endpoint: endpoint, credential: credential)
    let body: [String: Any] = [
      "contents": [["role": "user", "parts": [["text": prompt]]]],
      "generationConfig": ["maxOutputTokens": AppConstants.llmMaxOutputTokens],
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    let response: GeminiResponse = try await performRequest(
      request, responseType: GeminiResponse.self, mode: "GEMINI-TITLE", withRetry: false)
    return extractText(from: response)
  }

  /// Per-model thinking config plus per-call/per-session override — shared by the streaming chat
  /// path and structured generation so both send the same thinking policy (thinking tokens bill
  /// at the output rate, so an omitted config silently runs 3.5/3.6 Flash at their `medium`
  /// default).
  ///
  /// Gemini 3.x uses `thinkingLevel` (Pro→high, Flash→minimal); 2.5 uses `thinkingBudget`
  /// (Pro→-1 dynamic, Flash→0 off). Sending `thinkingBudget` to a 3.x model is the wrong knob
  /// and can make it leak raw `start_thought` tokens into the reply — see
  /// `PromptModel.geminiThinkingConfig`. Unknown models get no thinkingConfig (the model's own
  /// default applies).
  ///
  /// The override starts from the model's built-in config and reuses its shape to know which
  /// knob this model uses: a 3.x model carries `thinkingLevel` (override the level directly);
  /// a 2.5 model carries `thinkingBudget` (no granular levels, so map minimal→0 off, anything
  /// higher→-1 dynamic).
  private func resolvedThinkingConfig(
    modelRawValue: String, thinkingLevel: ThinkingLevel, logPrefix: String
  ) -> [String: Any]? {
    let promptModel = PromptModel(rawValue: modelRawValue)
    if promptModel == nil {
      DebugLogger.logError("\(logPrefix): unknown model rawValue \(modelRawValue), omitting thinkingConfig")
    }
    var thinkingConfig = promptModel?.geminiThinkingConfig
    if thinkingLevel != .default, var cfg = thinkingConfig {
      if cfg["thinkingLevel"] != nil, let level = thinkingLevel.geminiThinkingLevel {
        // 4 Hydrogen/Neon, 3.1 Pro, and 3.8 Flash reject MINIMAL (HTTP 400). Clamp to the model's floor.
        if promptModel?.geminiRejectsMinimalThinking == true && level == "minimal" {
          cfg["thinkingLevel"] = "low"
        } else {
          cfg["thinkingLevel"] = level
        }
      } else if cfg["thinkingBudget"] != nil {
        cfg["thinkingBudget"] = (thinkingLevel == .minimal) ? 0 : -1
      }
      thinkingConfig = cfg
    }
    return thinkingConfig
  }

  /// Non-streaming structured generation: constrains the model to `schema` via
  /// `generationConfig.responseSchema` + `responseMimeType:"application/json"` and returns the
  /// parsed top-level JSON object. `schema` is the canonical JSON Schema (Gemini accepts the
  /// OpenAPI-3.0 subset directly; it must NOT contain `additionalProperties`). Used by
  /// `GeminiChatProvider.generateStructured`, the chat/meeting title path, and the Writing Style profile.
  ///
  /// `origin` and `withRetry` were hardcoded off here, so the derivation path kept a private
  /// copy of this body (no `thinkingConfig`, and its own retry/origin). Defaults match the
  /// previous call.
  func generateStructured(
    model: String,
    contents: [[String: Any]],
    systemInstruction: [String: Any]?,
    schema: [String: Any],
    credential: GeminiCredential,
    thinkingLevel: ThinkingLevel = .default,
    origin: RequestOrigin? = nil,
    withRetry: Bool = false
  ) async throws -> [String: Any] {
    let endpoint = Self.generateContentEndpoint(model: model)
    var request = try createRequest(endpoint: endpoint, credential: credential)
    request.httpBody = try JSONSerialization.data(withJSONObject: structuredRequestBody(
      model: model,
      contents: contents,
      systemInstruction: systemInstruction,
      schema: schema,
      thinkingLevel: thinkingLevel))
    let response: GeminiResponse = try await performRequest(
      request, responseType: GeminiResponse.self, mode: "GEMINI-STRUCTURED",
      origin: origin, withRetry: withRetry)
    let text = extractText(from: response)
    guard let data = text.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw TranscriptionError.networkError("Gemini structured response was not valid JSON: \(text.prefix(200))")
    }
    return obj
  }

  /// JSON body `generateStructured` posts. Visible so a test can diff it against the old
  /// hand-built Smart Improvement request, which was this shape without `thinkingConfig`.
  func structuredRequestBody(
    model: String,
    contents: [[String: Any]],
    systemInstruction: [String: Any]?,
    schema: [String: Any],
    thinkingLevel: ThinkingLevel
  ) -> [String: Any] {
    var generationConfig: [String: Any] = [
      "responseMimeType": "application/json",
      "responseSchema": schema,
      "maxOutputTokens": AppConstants.llmMaxOutputTokens,
    ]
    if let thinkingConfig = resolvedThinkingConfig(
      modelRawValue: model, thinkingLevel: thinkingLevel, logPrefix: "GEMINI-STRUCTURED") {
      generationConfig["thinkingConfig"] = thinkingConfig
    }
    var body: [String: Any] = [
      "contents": contents,
      "generationConfig": generationConfig,
    ]
    if let systemInstruction {
      body["system_instruction"] = systemInstruction
    }
    return body
  }

  /// Native image generation/editing ("Nano Banana") via a single non-streaming `:generateContent`
  /// call. Setting `responseModalities: ["TEXT","IMAGE"]` makes the model return image parts, which
  /// `extractText(from:)` embeds as `⟦GEMINI_IMG:…⟧` markers in the returned string — the chat view
  /// then renders them inline (`ChatView.extractInlineImageData`). These models don't support tools,
  /// grounding, thinking, or SSE streaming, so none of those are sent. Any input image to edit rides
  /// along inside `contents` as an `inline_data` part (built by `ChatView.buildContents`).
  func generateImageContent(
    model: String,
    contents: [[String: Any]],
    credential: GeminiCredential
  ) async throws -> String {
    let endpoint = Self.generateContentEndpoint(model: model)
    var request = try createRequest(endpoint: endpoint, credential: credential)
    request.timeoutInterval = Constants.resourceTimeout
    let body: [String: Any] = [
      "contents": contents,
      // No maxOutputTokens: image tokens are large and an 8k cap would truncate the picture.
      "generationConfig": ["responseModalities": ["TEXT", "IMAGE"]] as [String: Any],
      "safetySettings": Constants.safetySettings,
    ]
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    DebugLogger.logNetwork("GEMINI-IMAGE: POST \(Self.redactingAPIKey(endpoint)) model=\(model) (responseModalities=TEXT,IMAGE)")
    let response: GeminiResponse = try await performRequest(
      request, responseType: GeminiResponse.self, mode: "GEMINI-IMAGE", withRetry: false)
    let text = extractText(from: response)
    if !text.contains(Self.imageMarkerPrefix) {
      // The model returned only text (e.g. a refusal or a "describe what you want" reply). Surface
      // the text as-is; the caller shows it like any other assistant message.
      DebugLogger.logNetwork("GEMINI-IMAGE: response contained no image part (text-only reply)")
    }
    return text
  }

  // Meeting summary, rolling summary, and speaker consolidation now route through
  // `MeetingListService` + `LLMProviderFactory` (provider-agnostic), so a selected Grok/OpenAI model
  // is no longer forced onto the Gemini endpoint. See `MeetingListService.generateSummaryText` etc.

  /// Extracts grounding sources (web URIs + titles) from a Gemini response.
  private func extractGroundingSources(from response: GeminiResponse) -> [GroundingSource] {
    guard let candidate = response.candidates.first,
      let metadata = candidate.groundingMetadata,
      let chunks = metadata.groundingChunks
    else { return [] }

    return chunks.compactMap { chunk -> GroundingSource? in
      guard let uri = chunk.web?.uri, !uri.isEmpty else { return nil }
      let title = chunk.web?.title ?? uri
      return GroundingSource(uri: uri, title: title)
    }
  }

  /// Gemini's `segment.startIndex`/`endIndex` are UTF-8 byte offsets; the citation UI counts
  /// Characters. Returns nil when the converted range is empty.
  static func characterRange(utf8Start: Int, utf8End: Int, in text: String) -> Range<Int>? {
    var start = 0
    var end = 0
    var bytesBefore = 0
    var count = 0
    for ch in text {
      let next = bytesBefore + ch.utf8.count
      if next <= utf8Start { start = count + 1 }
      if bytesBefore < utf8End { end = count + 1 }
      bytesBefore = next
      count += 1
    }
    if utf8Start >= bytesBefore { start = count }
    return end > start ? start..<end : nil
  }

  /// Extracts grounding supports (text ranges → chunk indices) for inline citations. `text` is the
  /// round's accumulated reply, which the byte offsets index into.
  func extractGroundingSupports(from response: GeminiResponse, text: String) -> [GroundingSupport] {
    guard let candidate = response.candidates.first,
          let metadata = candidate.groundingMetadata,
          let raw = metadata.groundingSupports
    else { return [] }

    return raw.compactMap { s -> GroundingSupport? in
      guard let seg = s.segment,
            let start = seg.startIndex,
            let end = seg.endIndex,
            start >= 0, end > start,
            let indices = s.groundingChunkIndices, !indices.isEmpty,
            let range = Self.characterRange(utf8Start: start, utf8End: end, in: text)
      else { return nil }
      return GroundingSupport(
        startIndex: range.lowerBound, endIndex: range.upperBound, groundingChunkIndices: indices)
    }
  }

  /// Shared body of the HTTP 400 (clip) and HTTP 403 (strip) YouTube retries.
  /// Returns true when the turn should be re-sent. `when`, `transform`, `note`, and `log`
  /// are the only differences between the two call sites.
  private func retryYouTubeAttachment(
    contents: inout [[String: Any]],
    alreadyRetried: inout Bool,
    when condition: Bool,
    transform: ([[String: Any]]) -> [[String: Any]]?,
    note: String,
    log: String
  ) -> Bool {
    guard condition, !alreadyRetried, let transformed = transform(contents) else { return false }
    alreadyRetried = true
    contents = transformed
    if let lastIndex = contents.indices.last,
       var parts = contents[lastIndex]["parts"] as? [[String: Any]] {
      parts.append(["text": note])
      contents[lastIndex]["parts"] = parts
    }
    DebugLogger.log(log)
    return true
  }

  /// Files API init and upload share the "HTTPURLResponse and status 200, else log and throw" check.
  /// The two log sentences differ, so both are passed in.
  private func filesAPIRequireHTTP200(
    data: Data,
    response: URLResponse,
    invalidTypeLog: String,
    failureLog: String
  ) throws -> HTTPURLResponse {
    guard let httpResponse = response as? HTTPURLResponse else {
      DebugLogger.log(invalidTypeLog)
      throw TranscriptionError.networkError(String(localized: "Invalid response"))
    }
    guard httpResponse.statusCode == 200 else {
      let errorBody = String(data: data, encoding: .utf8) ?? "Unable to decode error response"
      DebugLogger.log("\(failureLog) \(httpResponse.statusCode): \(errorBody.prefix(500))")
      let error = try parseErrorResponse(data: data, statusCode: httpResponse.statusCode)
      throw error
    }
    return httpResponse
  }

  // MARK: - File Upload
  /// Uploads a file to Gemini using resumable upload protocol.
  func uploadFile(audioURL: URL, credential: GeminiCredential) async throws -> String {
    let audioData = try Data(contentsOf: audioURL)

    let fileExtension = audioURL.pathExtension.lowercased()
    let mimeType = getMimeType(for: fileExtension)
    let numBytes = audioData.count
    DebugLogger.log("GEMINI-FILES-API: Uploading file (\(numBytes) bytes, \(mimeType))")

    var initRequest = try createRequest(endpoint: Constants.filesAPIBaseURL, credential: credential)
    initRequest.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
    initRequest.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
    initRequest.setValue("\(numBytes)", forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
    initRequest.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")

    let metadata: [String: Any] = [
      "file": [
        "display_name": "audio_\(Date().timeIntervalSince1970)"
      ]
    ]
    initRequest.httpBody = try JSONSerialization.data(withJSONObject: metadata)
    
    let (initData, initResponse) = try await session.data(for: initRequest)
    let httpResponse = try filesAPIRequireHTTP200(
      data: initData,
      response: initResponse,
      invalidTypeLog: "GEMINI-FILES-API: ERROR - Invalid response type",
      failureLog: "GEMINI-FILES-API: ERROR - Init failed with status")
    
    // Extract upload URL from response headers (case-insensitive search)
    let allHeaders = httpResponse.allHeaderFields
    
    // Search for upload URL header case-insensitively
    var uploadURLString: String?
    for (key, value) in allHeaders {
      if let keyString = key as? String,
         keyString.lowercased() == "x-goog-upload-url",
         let valueString = value as? String {
        uploadURLString = valueString
        break
      }
    }
    
    guard let uploadURLString = uploadURLString,
          let uploadURL = URL(string: uploadURLString) else {
      DebugLogger.log("GEMINI-FILES-API: ERROR - Failed to get upload URL from headers")
      throw TranscriptionError.networkError(String(localized: "Failed to get upload URL"))
    }
    
    // Step 2: Upload file data
    var uploadRequest = URLRequest(url: uploadURL)
    uploadRequest.httpMethod = "PUT"
    uploadRequest.setValue("\(numBytes)", forHTTPHeaderField: "Content-Length")
    uploadRequest.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
    uploadRequest.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
    uploadRequest.httpBody = audioData
    
    let (uploadData, uploadResponse) = try await session.data(for: uploadRequest)
    _ = try filesAPIRequireHTTP200(
      data: uploadData,
      response: uploadResponse,
      invalidTypeLog: "GEMINI-FILES-API: ERROR - Invalid upload response type",
      failureLog: "GEMINI-FILES-API: ERROR - Upload failed with status")
    
    // Parse file info to get URI
    let fileInfo = try JSONDecoder().decode(GeminiFileInfo.self, from: uploadData)
    DebugLogger.log("GEMINI-FILES-API: Upload successful, file URI: \(fileInfo.file.uri)")
    
    return fileInfo.file.uri
  }
  
  // MARK: - Helper Methods
  
  /// Gets the MIME type for a given file extension
  func getMimeType(for fileExtension: String) -> String {
    switch fileExtension {
    case "wav": return "audio/wav"
    case "mp3": return "audio/mp3"
    case "aiff": return "audio/aiff"
    case "aac": return "audio/aac"
    case "ogg": return "audio/ogg"
    case "flac": return "audio/flac"
    default: return "audio/wav"
    }
  }
  
  /// Extracts text content from a Gemini transcription response
  /// Marker prefix/suffix for inline images embedded in text content.
  /// Format: ⟦GEMINI_IMG:base64data:mimetype⟧
  static let imageMarkerPrefix = "⟦GEMINI_IMG:"
  static let imageMarkerSuffix = "⟧"
  /// Short stand-in when ⟦GEMINI_IMG:…⟧ markers are stripped (clipboard, API history, logs).
  static let generatedImagePlaceholder = "[generated image]"

  static func isGeneratedImagePlaceholder(_ text: String) -> Bool {
    text.trimmingCharacters(in: .whitespacesAndNewlines) == generatedImagePlaceholder
  }

  static func containsImageMarker(in content: String) -> Bool {
    content.contains(imageMarkerPrefix)
  }

  static func walkImageMarkers(
    _ content: String,
    onText: (Substring) -> Void,
    onMarker: (Substring) -> Void,
    onUnterminatedMarker: (Substring) -> Void
  ) {
    var rest = Substring(content)
    while let start = rest.range(of: imageMarkerPrefix) {
      onText(rest[rest.startIndex..<start.lowerBound])
      guard let end = rest.range(of: imageMarkerSuffix, range: start.upperBound..<rest.endIndex) else {
        onUnterminatedMarker(rest[start.lowerBound...])
        return
      }
      onMarker(rest[start.lowerBound..<end.upperBound])
      rest = rest[end.upperBound...]
    }
    onText(rest)
  }

  /// Replaces inline image markers with a short placeholder so marker base64 never enters
  /// clipboard/search/TTS pipelines.
  static func stripImageMarkers(_ content: String, placeholder: String = generatedImagePlaceholder) -> String {
    guard containsImageMarker(in: content) else { return content }
    var result = ""
    walkImageMarkers(
      content,
      onText: { result += $0 },
      onMarker: { _ in result += placeholder },
      onUnterminatedMarker: { result += $0 }
    )
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Decodes the base64 payload from a single `⟦GEMINI_IMG:...⟧` marker.
  static func decodeImageMarkerData(_ marker: String) -> Data? {
    decodeImageMarker(marker)?.data
  }

  /// Decodes both the base64 payload and the mime type from a single `⟦GEMINI_IMG:...⟧` marker.
  static func decodeImageMarker(_ marker: String) -> (data: Data, mimeType: String)? {
    guard marker.hasPrefix(imageMarkerPrefix), marker.hasSuffix(imageMarkerSuffix) else { return nil }
    let inner = String(marker.dropFirst(imageMarkerPrefix.count).dropLast(imageMarkerSuffix.count))
    guard let lastColon = inner.lastIndex(of: ":") else { return nil }
    let base64 = String(inner[inner.startIndex..<lastColon])
    let mimeType = String(inner[inner.index(after: lastColon)...])
    guard !base64.isEmpty, let data = Data(base64Encoded: base64) else { return nil }
    return (data, mimeType)
  }

  /// Returns the first inline image (data + mime type) embedded in `content`, if any.
  static func firstImageMarker(in content: String) -> (data: Data, mimeType: String)? {
    guard containsImageMarker(in: content) else { return nil }
    var result: (data: Data, mimeType: String)?
    walkImageMarkers(
      content,
      onText: { _ in },
      onMarker: { marker in
        if result == nil { result = decodeImageMarker(String(marker)) }
      },
      onUnterminatedMarker: { _ in }
    )
    return result
  }

  func extractText(from response: GeminiResponse) -> String {
    guard let candidate = response.candidates.first,
          let content = candidate.content,
          let parts = content.parts else {
      return ""
    }

    // Extract text from parts, including code execution (executable_code, code_execution_result)
    // and inline images (inlineData) embedded as markers in the text.
    var text = ""
    var hadCodeParts = false
    var imageCount = 0
    for part in parts {
      // Skip the model's internal reasoning — thought parts are never shown to the user.
      if part.thought == true { continue }
      if let partText = part.text {
        text += partText
      }
      if let code = part.executableCode?.code, !code.isEmpty {
        text += "\n\n```\n\(code)\n```"
        hadCodeParts = true
      }
      if let output = part.codeExecutionResult?.output,
         !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        text += "\n\n**Code output:**\n\(output)"
        hadCodeParts = true
      }
      if let inline = part.inlineData, inline.mimeType.hasPrefix("image/") {
        text += "\n\n\(Self.imageMarkerPrefix)\(inline.data):\(inline.mimeType)\(Self.imageMarkerSuffix)\n\n"
        imageCount += 1
      }
    }
    if hadCodeParts {
      DebugLogger.logNetwork("GEMINI-CHAT: Response contained code execution (code/result parts included in reply)")
    }
    if imageCount > 0 {
      DebugLogger.logNetwork("GEMINI-CHAT: Response contained \(imageCount) inline image(s)")
    }
    return text
  }
  
  /// Replaces the value of any `key` query parameter with `REDACTED` so API keys
  /// never reach the logs. Returns the input unchanged if it isn't a parseable URL.
  static func redactingAPIKey(_ urlString: String) -> String {
    guard var comps = URLComponents(string: urlString), let items = comps.queryItems else {
      return urlString
    }
    comps.queryItems = items.map { item in
      item.name.lowercased() == "key" ? URLQueryItem(name: item.name, value: "REDACTED") : item
    }
    return comps.url?.absoluteString ?? urlString
  }

  /// Parses Gemini error responses into TranscriptionError
  func parseErrorResponse(data: Data, statusCode: Int) throws -> TranscriptionError {
    // Backend 402 means the signed-in user has no active subscription, whatever the body says.
    if statusCode == 402 {
      return .subscriptionRequired
    }
    // Backend proxy 429: { error: string, code: "rate_limit_exceeded", top_up_url: string }
    if statusCode == 429,
       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let code = json["code"] as? String,
       code == "rate_limit_exceeded",
       let topUpUrlString = json["top_up_url"] as? String,
       let topUpURL = URL(string: topUpUrlString) {
      return .rateLimited(retryAfter: nil, topUpURL: topUpURL)
    }

    // Extract message/status via the typed model, falling back to manual JSON parsing;
    // the mapping below is shared by both paths.
    var message: String?
    var status = ""
    if let errorResponse = try? JSONDecoder().decode(GeminiErrorResponse.self, from: data) {
      message = errorResponse.error.message
      status = errorResponse.error.status ?? ""
    } else if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let msg = error["message"] as? String {
      message = msg
      status = error["status"] as? String ?? ""
    }

    var retryAfter: TimeInterval? = nil
    if let message {
      DebugLogger.log("GEMINI-ERROR: status=\(status) message=\(message)")
      retryAfter = GeminiErrorResponse.parseRetryDelayFromMessage(message)
      if let retryAfter {
        DebugLogger.log("GEMINI-ERROR: Found retryDelay: \(retryAfter)s")
      }

      // Map common Gemini errors to TranscriptionError.
      // Voice/allowlist is checked before the generic api-key branch: the voice
      // error says "requires an api key", which the api-key substring would swallow.
      // Rate limit is checked before "exceeded": "Rate limit exceeded" is a rate
      // limit, and the quota branch's `exceeded` match would claim it first.
      let lowerMessage = message.lowercased()
      if statusCode == 400 && (lowerMessage.contains("allowlist") || lowerMessage.contains("audio output") || lowerMessage.contains("voice output") || lowerMessage.contains("requires an api key")) {
        return .voiceRequiresAPIKey
      }
      if lowerMessage.contains("api key") || lowerMessage.contains("authentication") {
        return statusCode == 401 ? .invalidAPIKey : .incorrectAPIKey
      }
      // 400 FAILED_PRECONDITION often means "enable billing" (e.g. free tier not available in region or for preview models)
      if statusCode == 400 && (status == "FAILED_PRECONDITION" || lowerMessage.contains("billing") || lowerMessage.contains("free tier") || lowerMessage.contains("payment")) {
        return .billingRequired()
      }
      if lowerMessage.contains("rate limit") {
        return .rateLimited(retryAfter: retryAfter, topUpURL: nil)
      }
      if lowerMessage.contains("quota") || lowerMessage.contains("exceeded") {
        return .quotaExceeded(retryAfter: retryAfter)
      }
      if statusCode == 404 && (lowerMessage.contains("no longer available") || lowerMessage.contains("deprecated")) {
        return .modelDeprecated
      }
    }

    // Fall back to status code parsing
    return parseStatusCodeError(statusCode, retryAfter: retryAfter)
  }

  /// Maps HTTP status codes to TranscriptionError
  private func parseStatusCodeError(_ statusCode: Int, retryAfter: TimeInterval? = nil) -> TranscriptionError {
    switch statusCode {
    case 400: return .invalidRequest
    case 401: return .invalidAPIKey
    case 402: return .subscriptionRequired
    case 403: return .permissionDenied
    case 404: return .notFound
    case 429: return .rateLimited(retryAfter: retryAfter, topUpURL: nil)
    case 500: return .serverError(statusCode)
    case 503: return .serviceUnavailable
    default: return .serverError(statusCode)
    }
  }
}




