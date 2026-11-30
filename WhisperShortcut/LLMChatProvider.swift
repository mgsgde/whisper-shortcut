import Foundation

// MARK: - Shared URLSession

/// Single URLSession reused by every LLM provider and the OpenAI-compatible transcription
/// paths. URLSession is thread-safe and pools connections per host, so one instance is
/// strictly better than each call site spinning up its own with identical config.
enum LLMHTTPSession {
  private static let redirectGuard = LLMHTTPRedirectGuard()

  static let shared: URLSession = {
    makeSession(requestTimeout: 60, resourceTimeout: 300)
  }()

  /// Session for the non-LLM integrations (Google, Trello, the OpenRouter catalog and OAuth
  /// exchanges, API-key validation). They used `URLSession.shared`, which cannot carry the
  /// Offline Mode guard — a session the app configures itself can. Default timeouts are kept:
  /// these are short REST calls, not the long-running model requests `shared` is tuned for.
  static let integrations: URLSession = {
    makeSession(requestTimeout: nil, resourceTimeout: nil)
  }()

  /// Shared factory so a caller with different timeouts (own-server transcription) still
  /// installs the offline-mode protocol and the redirect guard that strips credentials.
  static func makeSession(requestTimeout: TimeInterval?, resourceTimeout: TimeInterval?) -> URLSession {
    let config = URLSessionConfiguration.default
    if let requestTimeout { config.timeoutIntervalForRequest = requestTimeout }
    if let resourceTimeout { config.timeoutIntervalForResource = resourceTimeout }
    OfflineModeURLProtocol.install(on: config)
    return URLSession(configuration: config, delegate: redirectGuard, delegateQueue: nil)
  }
}

/// Cross-host redirects must not carry API credentials. A 307 from a LiteLLM box (or a
/// compromised tenant) to another host would otherwise forward `Authorization`, `api-key`
/// and Cloudflare Access secrets in the follow-up request.
enum LLMHTTPRedirectPolicy {
  static let secretHeaderNames: Set<String> = [
    "authorization",
    "api-key",
    "x-api-key",
    "x-goog-api-key",
    "cf-access-client-id",
    "cf-access-client-secret",
  ]

  /// The request to follow. Same scheme, host, and effective port keeps headers.
  /// https defaults to 443 and http to 80, so `https://h` and `https://h:443` are one origin.
  /// A scheme downgrade (`https://h` → `http://h`), or a host or port change, strips
  /// credential headers, including any extra names the caller configured.
  static func follow(
    original: URLRequest,
    proposed: URLRequest,
    extraSecretHeaderNames: [String] = []
  ) -> URLRequest {
    if isSameOrigin(original.url, proposed.url) { return proposed }
    return strippingSecrets(proposed, extraNames: extraSecretHeaderNames)
  }

  /// Scheme plus host plus the port a client actually connects to. A missing port is 443 for
  /// https and 80 for http, so an explicit default port is not a different origin.
  private static func isSameOrigin(_ from: URL?, _ to: URL?) -> Bool {
    guard let from, let to else { return false }
    guard from.scheme?.lowercased() == to.scheme?.lowercased() else { return false }
    guard from.host?.lowercased() == to.host?.lowercased() else { return false }
    return effectivePort(of: from) == effectivePort(of: to)
  }

  private static func effectivePort(of url: URL) -> Int? {
    if let port = url.port { return port }
    switch url.scheme?.lowercased() {
    case "https": return 443
    case "http": return 80
    default: return nil
    }
  }

  static func strippingSecrets(_ request: URLRequest, extraNames: [String] = []) -> URLRequest {
    var names = secretHeaderNames
    for name in extraNames { names.insert(name.lowercased()) }
    var next = request
    for (key, _) in request.allHTTPHeaderFields ?? [:] where names.contains(key.lowercased()) {
      next.setValue(nil, forHTTPHeaderField: key)
    }
    return next
  }
}

private final class LLMHTTPRedirectGuard: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let original = task.originalRequest ?? request
    // Header names were snapshotted when the request was built (`extraHeaders`).
    // Reading the Keychain again on every hop would take that lock per redirect.
    completionHandler(
      LLMHTTPRedirectPolicy.follow(
        original: original,
        proposed: request,
        extraSecretHeaderNames: CustomEndpointPreferences.extraHeaderNamesSnapshot))
  }
}

// MARK: - Chat Stream Event (provider-agnostic)

/// Events emitted while streaming a chat reply from any LLM provider.
enum ChatStreamEvent {
  /// Incremental text appended to the model's reply.
  case textDelta(String)
  /// Model requested a local tool call. The caller should execute the tool,
  /// append the response, and re-invoke the stream.
  /// `thoughtSignature` is Gemini-specific (required by Gemini 3); nil for other providers.
  case functionCall(name: String, args: [String: Any], thoughtSignature: String?)
  /// Gemini-only, the round's model turn exactly as received, to be echoed back verbatim.
  case modelTurn(parts: [[String: Any]])
  /// Final event with optional grounding metadata and finish reason.
  /// Grounding sources/supports are Gemini-specific; empty for other providers.
  case finished(sources: [GroundingSource], supports: [GroundingSupport], finishReason: String?)
  /// Progress the user cannot see in the text yet (e.g. a web-search round). Informational only;
  /// ChatViewModel turns it into a tool step (`ChatToolRegistry.webSearchStepName`) for the indicator.
  case activity(ChatStreamActivity)
}

/// What a provider is doing while the reply bubble is still empty.
enum ChatStreamActivity: Equatable {
  /// A built-in web-search (grounding) round is running — Gemini spends 10–30k tokens per round
  /// and can chain several before the first visible word.
  case searchingWeb
}

// MARK: - Thinking Level (provider-agnostic)

/// User-facing reasoning/thinking intensity, settable per chat session via the `/think` command
/// and persisted on `ChatSession`. Each provider maps it to its native knob:
///   - Gemini 3.x → `generationConfig.thinkingConfig.thinkingLevel`
///   - Gemini 2.5 → `generationConfig.thinkingConfig.thinkingBudget` (coarse: minimal→0, else dynamic)
///   - OpenAI / Grok → `reasoning_effort` (Chat Completions) or `reasoning.effort` (Responses API)
///
/// `.default` means "don't override — use the model's built-in per-model config" (except Grok and
/// OpenAI's reasoning models, which default to `low`; see
/// `GrokChatProvider.reasoningEffort` and `OpenAIChatProvider.reasoningEffort`). All field names
/// and accepted values below were verified live against each provider's API (see
/// reference_provider_endpoints_verified memory).
enum ThinkingLevel: String, Codable, CaseIterable {
  case `default`
  case minimal
  case low
  case medium
  case high

  /// Unknown values (a newer build's level, read after a downgrade) decode as `.default` instead
  /// of failing the whole session file (R216).
  init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    self = ThinkingLevel(rawValue: raw) ?? .default
  }

  /// OpenAI `reasoning_effort` / Responses `reasoning.effort`, or nil to omit (model default).
  /// gpt-5.5 rejects `minimal` (allowed: none/low/medium/high), so map minimal → `none` (the floor).
  var openAIReasoningEffort: String? {
    switch self {
    case .default: return nil
    case .minimal: return "none"
    case .low: return "low"
    case .medium: return "medium"
    case .high: return "high"
    }
  }

  /// Grok `reasoning_effort` / Responses `reasoning.effort`, or nil to omit. Grok accepts all four
  /// levels natively (verified: minimal/low/medium/high/none all 200). The `.default` → `low`
  /// policy lives in `GrokChatProvider.reasoningEffort`, because it depends on the model.
  var grokReasoningEffort: String? {
    self == .default ? nil : rawValue
  }

  /// Gemini 3.x `thinkingLevel` value (minimal/low/medium/high), or nil to use the model default.
  var geminiThinkingLevel: String? {
    self == .default ? nil : rawValue
  }
}

// MARK: - Tool Declaration (provider-agnostic)

/// A tool/function declaration that can be sent to any LLM provider.
/// Each provider translates this into its native format.
struct LLMToolDeclaration {
  let name: String
  let description: String
  /// JSON Schema for parameters, e.g. ["type": "object", "properties": [...], "required": [...]]
  let parameters: [String: Any]
}

extension LLMToolDeclaration {
  /// Chat Completions wants the declaration nested under `function`; the Responses API wants the
  /// same fields flat on the tool object. Both shapes were previously written out by hand in every
  /// OpenAI-compatible provider, so a field added to one endpoint's shape silently skipped the other.
  var chatCompletionsDeclaration: [String: Any] {
    [
      "type": "function",
      "function": [
        "name": name,
        "description": description,
        "parameters": parameters,
      ] as [String: Any],
    ]
  }

  var responsesDeclaration: [String: Any] {
    [
      "type": "function",
      "name": name,
      "description": description,
      "parameters": parameters,
    ]
  }
}

// MARK: - System Instruction Extraction

/// Pulls the plain text out of the Gemini-format `systemInstruction` dict that every provider
/// receives. Providers consume it differently — OpenAI/Grok/local prepend a `system` message,
/// Anthropic sets a top-level `system` field, the Responses API uses `instructions` — but they all
/// need the same string out of the same nested shape, which used to be re-derived in five places.
enum GeminiSystemInstruction {
  static func text(from systemInstruction: [String: Any]?) -> String? {
    guard let sys = systemInstruction,
          let parts = sys["parts"] as? [[String: Any]],
          let text = parts.first?["text"] as? String, !text.isEmpty else { return nil }
    return text
  }
}

// MARK: - Per-Request Options

/// The knobs that ride along with a chat turn without being part of the conversation itself.
///
/// Bundled into one value because all five providers take the identical set: every new knob used
/// to mean five signature edits plus every call site, and each provider had to re-declare the
/// parameters it ignores just to satisfy the protocol. Defaults describe a plain, ungrounded turn,
/// so call sites name only what they actually want.
struct ChatRequestOptions {
  /// Web-search grounding: Gemini's `google_search` + `url_context`, the hosted `web_search` tool
  /// on the Grok/OpenAI Responses API, or Anthropic's server-side `web_search`. Local models ignore it.
  var useGrounding: Bool = false

  /// Per-session reasoning intensity (set via `/think`). `.default` keeps the model's built-in
  /// config; each provider maps the other levels to its native knob.
  var thinkingLevel: ThinkingLevel = .default

  /// When true the provider sends no built-in tools (e.g. Gemini's `code_execution`). Pure text
  /// transforms (Read Aloud rewrite, Writing Style profile) set this so the model returns only prose,
  /// never code or tool output. Ignored by providers that don't auto-enable built-ins.
  /// Dictate Prompt sets this on every round; it must not be read as "final round".
  var disableBuiltInTools: Bool = false

  /// True only on the agent's last synthesis round. `ChatAgentRunner` sets this after the
  /// caller's options closure. Anthropic keeps `tools` and sends `tool_choice: none` when it
  /// is set. `disableBuiltInTools` does not imply this.
  var isFinalRound: Bool = false

  /// Stable per-conversation identifier that improves provider prompt-cache hit rates — OpenAI
  /// maps it to `prompt_cache_key`, Grok to the `x-grok-conv-id` header. `nil` for one-shot
  /// transforms with no conversation continuity. Gemini caches implicitly and ignores it.
  var cacheKey: String? = nil

  /// Whether this request's system prompt is stable enough that a provider may keep the prefill
  /// of it across requests.
  ///
  /// Only the in-process MLX provider acts on it, and only because priming a prefix is expensive:
  /// seconds of generation, and tens of megabytes held per distinct prompt. That pays when the
  /// same prompt really does come back — Dictate Prompt and the Read Aloud rewrite send a fixed
  /// one — and is a straight loss otherwise.
  ///
  /// Chat must leave this false. `ChatView.buildSystemInstruction` folds in today's date, the
  /// live meeting transcript, persistent memory and the workspace map, so the prompt differs on
  /// nearly every message; caching it would prime a prefix per message and never reuse one.
  var reusablePromptPrefix: Bool = false

  /// Whether an on-device provider shows the floating "Downloading … / Loading …" popup while the
  /// model gets ready. Chat turns it off: it shows the same status inline in place of the typing
  /// dots (`OfflineModelStatusView`), and a popup on top of the window saying the same thing is
  /// noise. Dictate Prompt and Read Aloud have no window of their own, so they keep it.
  var showsModelReadinessPopup: Bool = true

  /// Sampling temperature, or nil for the provider's default. Only the on-device providers read
  /// it (MLX, the local OpenAI-compatible server): Dictate Prompt in Offline Mode sends 0, so the
  /// same dictation is ordered the same way every time instead of sampled — a structured clinical
  /// note must not pick up wording the dictation did not contain by chance.
  var temperature: Double? = nil

  /// A one-shot text transform: no grounding, no built-in tools, no cache key, model-default
  /// thinking, and a system prompt that repeats. Used by Read Aloud's rewrite pass and the
  /// Dictate Prompt paths.
  static let textTransform = ChatRequestOptions(
    disableBuiltInTools: true, reusablePromptPrefix: true)
}

// MARK: - LLM Chat Provider Protocol

/// Abstraction over different LLM chat APIs (Gemini, Grok/xAI, etc.).
/// Each provider translates the unified interface into its native API format.
protocol LLMChatProvider {
  /// When true, the final agent round still sends tool declarations. Anthropic rejects a
  /// history that contains `tool_use` / `tool_result` once `tools` is omitted, and instead
  /// wants `tool_choice: none`. Everyone else drops the tools so the model must answer.
  var requiresToolsOnFinalRound: Bool { get }

  /// Streams a chat reply. Returns an async stream of `ChatStreamEvent`.
  ///
  /// - Parameters:
  ///   - model: The model ID string (e.g. "gemini-3.5-flash", "grok-4.3").
  ///   - contents: Conversation history in Gemini's `contents` format (array of role/parts dicts).
  ///     Each provider translates this into its native message format.
  ///   - systemInstruction: System instruction dict in Gemini format, or nil.
  ///   - tools: Tool declarations for function calling.
  ///   - options: Per-request knobs (grounding, reasoning depth, cache key). Providers
  ///     read the ones their API supports and ignore the rest — see `ChatRequestOptions`.
  func sendChatStream(
    model: String,
    contents: [[String: Any]],
    systemInstruction: [String: Any]?,
    tools: [LLMToolDeclaration],
    options: ChatRequestOptions
  ) -> AsyncThrowingStream<ChatStreamEvent, Error>

  /// Generates a single, non-streaming JSON object constrained to `schema` (a JSON Schema dict).
  /// For internal "machine-read" tasks (chat titles, log analysis) where free-text + regex parsing
  /// is fragile — the model cannot return anything that violates the schema. Each provider maps it
  /// to its native structured-output mechanism:
  ///   - Gemini: `generationConfig.responseMimeType="application/json"` + `responseSchema`
  ///   - OpenAI / Grok: `response_format={type:"json_schema", json_schema:{name, strict, schema}}`
  ///
  /// `schema` is the *canonical* schema (`type`/`properties`/`required`/`enum`/`description`); the
  /// OpenAI/Grok paths adapt it for strict mode via `StructuredOutputSchema.strictified`. `schemaName`
  /// labels the schema for the OpenAI/Grok APIs (Gemini ignores it). Returns the parsed top-level
  /// object; throws on network error or if the model's output is not valid JSON.
  func generateStructured(
    model: String,
    contents: [[String: Any]],
    systemInstruction: [String: Any]?,
    schema: [String: Any],
    schemaName: String,
    thinkingLevel: ThinkingLevel
  ) async throws -> [String: Any]
}

extension LLMChatProvider {
  var requiresToolsOnFinalRound: Bool { false }

  /// Provider-agnostic single-shot text generation. Routes through `generateStructured` with a
  /// one-field `{ text }` schema, so features like meeting summaries / speaker consolidation work
  /// uniformly on Gemini, OpenAI, and Grok without a per-provider endpoint. Returns the generated
  /// text (empty string if the model omits the field).
  func generateText(
    model: String,
    prompt: String,
    systemInstruction: String? = nil,
    thinkingLevel: ThinkingLevel = .default
  ) async throws -> String {
    let schema: [String: Any] = [
      "type": "object",
      "properties": ["text": ["type": "string"] as [String: Any]],
      "required": ["text"],
    ]
    let contents: [[String: Any]] = [["role": "user", "parts": [["text": prompt]]]]
    let sys: [String: Any]? = systemInstruction.map { ["parts": [["text": $0]]] }
    let obj = try await generateStructured(
      model: model,
      contents: contents,
      systemInstruction: sys,
      schema: schema,
      schemaName: "text_output",
      thinkingLevel: thinkingLevel)
    return (obj["text"] as? String) ?? ""
  }
}

// MARK: - Structured Output Schema Adapter

enum StructuredOutputSchema {
  /// Adapts a canonical JSON Schema to OpenAI/xAI **strict** `json_schema` rules: every object node
  /// gets `additionalProperties: false` and a `required` array listing all of its property keys
  /// (strict mode demands both). Recurses into nested `properties` and array `items`. Gemini uses the
  /// canonical schema unchanged — it rejects `additionalProperties`, so this adapter is applied only
  /// on the OpenAI/Grok paths.
  static func strictified(_ schema: [String: Any]) -> [String: Any] {
    var node = schema
    if (node["type"] as? String) == "object", let props = node["properties"] as? [String: Any] {
      var newProps: [String: Any] = [:]
      for (key, value) in props {
        newProps[key] = (value as? [String: Any]).map(strictified) ?? value
      }
      node["properties"] = newProps
      node["required"] = props.keys.sorted()
      node["additionalProperties"] = false
    }
    if (node["type"] as? String) == "array", let items = node["items"] as? [String: Any] {
      node["items"] = strictified(items)
    }
    return node
  }
}

// MARK: - OpenAI-Compatible Structured Output (shared by OpenAI + Grok)

/// Non-streaming Chat Completions call constrained to a JSON Schema via strict `json_schema`
/// `response_format`. Shared by `OpenAIChatProvider` and `GrokChatProvider` — both post to
/// OpenAI-Chat-Completions-compatible endpoints, so the request/response shape is identical; only
/// the endpoint, key, and reasoning-effort knob differ.
enum OpenAICompatibleStructured {
  static func generate(
    endpoint: String,
    /// Auth headers, not a bare key: an Azure endpoint authenticates with `api-key` rather than
    /// `Authorization: Bearer`. Built by `CustomEndpointAuth.headers` for custom endpoints.
    authHeaders: [String: String],
    model: String,
    contents: [[String: Any]],
    systemInstruction: [String: Any]?,
    schema: [String: Any],
    schemaName: String,
    reasoningEffort: String?,
    maxTokensKey: String,
    session: URLSession,
    logTag: String
  ) async throws -> [String: Any] {
    guard let url = URL(string: endpoint) else {
      throw TranscriptionError.networkError(String(localized: "Invalid \(logTag) endpoint URL"))
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    for (name, value) in authHeaders {
      request.setValue(value, forHTTPHeaderField: name)
    }
    request.timeoutInterval = 120

    let messages = OpenAIChatCompletionsConverter.messages(
      from: contents, systemInstruction: systemInstruction)

    var body: [String: Any] = [
      "model": model,
      "messages": messages,
      "stream": false,
      "response_format": [
        "type": "json_schema",
        "json_schema": [
          "name": schemaName,
          "strict": true,
          "schema": StructuredOutputSchema.strictified(schema),
        ] as [String: Any],
      ] as [String: Any],
    ]
    // Cost fuse — see AppConstants.llmMaxOutputTokens. The key differs by endpoint
    // (`max_completion_tokens` vs `max_tokens`); the caller picks it.
    body[maxTokensKey] = AppConstants.llmMaxOutputTokens
    if let reasoningEffort = reasoningEffort {
      body["reasoning_effort"] = reasoningEffort
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    DebugLogger.logNetwork("\(logTag)-STRUCTURED: POST \(endpoint) model=\(model) schema=\(schemaName)")
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw TranscriptionError.networkError(String(localized: "Invalid response from \(logTag) API"))
    }
    if http.statusCode < 200 || http.statusCode >= 300 {
      let text = String(data: data, encoding: .utf8) ?? ""
      DebugLogger.logError("\(logTag)-STRUCTURED: HTTP \(http.statusCode) body=\(text.prefix(500))")
      if http.statusCode == 401 {
        throw TranscriptionError.networkError(String(localized: "\(logTag) API key is invalid. Check the key in Settings."))
      }
      if http.statusCode == 429 {
        throw TranscriptionError.rateLimited(retryAfter: nil)
      }
      let status = http.statusCode
      let body = String(text.prefix(500))
      throw TranscriptionError.networkError(String(localized: "\(logTag) API error HTTP \(status): \(body)"))
    }

    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let choices = obj["choices"] as? [[String: Any]],
          let message = choices.first?["message"] as? [String: Any],
          let content = message["content"] as? String,
          let contentData = content.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: contentData) as? [String: Any] else {
      throw TranscriptionError.networkError(String(localized: "\(logTag) structured response was not valid JSON"))
    }
    return parsed
  }
}

// MARK: - OpenAI-Compatible Streaming (shared by OpenAI + Grok + Local)

/// The SSE plumbing behind every OpenAI-compatible streaming provider: issue the POST, map the
/// HTTP failure, then parse the event stream into `ChatStreamEvent`s.
///
/// Three providers post to `/v1/chat/completions` (OpenAI, xAI, and any local Ollama/LM Studio
/// server) and two post to `/v1/responses` (OpenAI, xAI). Each used to carry its own verbatim copy
/// of the parser — including the tool-call accumulator, the single most delicate part of the chat
/// path, where a fix had to be applied identically in three files or the providers silently drifted.
///
/// What genuinely differs per provider stays with the provider: the endpoint, the auth headers, the
/// body knobs (`temperature`, `max_tokens`, `modalities`, …) and the error mapping all arrive
/// through `Config`.
enum OpenAICompatibleStream {

  struct Config {
    let endpoint: String
    /// Auth and provider-specific headers (`Authorization`, `x-grok-conv-id`, …). `Content-Type`
    /// and `Accept` are always set.
    let headers: [String: String]
    /// Prefix for this provider's `DebugLogger` lines, e.g. `OPENAI-CHAT-STREAM`.
    let logTag: String
    /// Maps a non-2xx response + body to the error the user should see. Providers differ sharply
    /// here — xAI folds "out of credits" into 429, a local server's 404 means "model not pulled".
    /// The response is how a 429 keeps its `Retry-After`; without one the delay stays nil and
    /// the pre-first-token loop treats the limit as permanent.
    let mapHTTPError: (HTTPURLResponse, String) -> Error
    /// Maps a transport failure (connection refused, host unreachable) before any HTTP status
    /// exists. Only the local provider needs this; the default rethrows unchanged.
    var mapTransportError: (Error) -> Error = { $0 }
    var session: URLSession = LLMHTTPSession.shared
    /// Responses API only. When set, a stream counts as a success **only** if it ends with
    /// `response.completed`: `response.failed`, `response.incomplete`, an `error` event, or a stream
    /// that closes without a terminal event throw whatever this returns (arguments: the event type,
    /// or `stream_ended`, and the event's payload). `nil` is the lenient OpenAI/Grok path:
    /// `response.incomplete` finishes with `"length"` (reason `max_output_tokens`) or `"incomplete"`,
    /// and `response.failed` / `error` throw `TranscriptionError.networkError` instead of looking
    /// like an empty success. The ChatGPT-plan route sets this because usage-limit errors arrive
    /// mid-stream as `response.failed` and need their own mapping.
    var terminalFailure: ((_ eventType: String, _ payload: [String: Any]) -> Error)? = nil
  }

  /// POSTs `body` and returns the byte stream, or throws the provider-mapped error.
  /// Transient failures (Wi-Fi blip, 5xx) are retried only here — once the caller begins
  /// consuming `bytes`, a retry would duplicate streamed output.
  private static func openStream(
    _ config: Config, body: [String: Any]
  ) async throws -> URLSession.AsyncBytes {
    try await RetryBackoff.withPreFirstTokenRetry(logTag: config.logTag) {
      try await openStreamOnce(config, body: body)
    }
  }

  private static func openStreamOnce(
    _ config: Config, body: [String: Any]
  ) async throws -> URLSession.AsyncBytes {
    guard let url = URL(string: config.endpoint) else {
      throw TranscriptionError.networkError(String(localized: "Invalid \(config.logTag) endpoint URL"))
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    for (field, value) in config.headers {
      request.setValue(value, forHTTPHeaderField: field)
    }
    request.timeoutInterval = 300
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let bytes: URLSession.AsyncBytes
    let response: URLResponse
    do {
      (bytes, response) = try await config.session.bytes(for: request)
    } catch {
      throw config.mapTransportError(error)
    }

    guard let http = response as? HTTPURLResponse else {
      throw TranscriptionError.networkError(String(localized: "Invalid response from \(config.logTag) API"))
    }
    if http.statusCode < 200 || http.statusCode >= 300 {
      var errData = Data()
      for try await b in bytes { errData.append(b) }
      let text = String(data: errData, encoding: .utf8) ?? ""
      DebugLogger.logError("\(config.logTag): HTTP \(http.statusCode) body=\(text.prefix(500))")
      throw config.mapHTTPError(http, text)
    }
    return bytes
  }

  // MARK: Chat Completions

  /// Streams `/v1/chat/completions` SSE. Tool calls arrive in fragments across many deltas, so they
  /// are accumulated and emitted once the stream ends.
  static func chatCompletions(
    _ config: Config, body: [String: Any]
  ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let bytes = try await openStream(config, body: body)

          // Keyed by the delta's `index` (Int, not String) so emission order survives double-digit
          // parallel tool calls — a string-keyed dict sorts "10" before "2".
          var pendingToolCalls: [Int: (id: String, name: String, arguments: String)] = [:]
          var finishReason: String?

          for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            // A mid-stream `{"error": ...}` has no `choices`. Dropping it used to end the reply
            // as a normal finish with whatever text had already arrived.
            if obj["error"] as? [String: Any] != nil || obj["error"] as? String != nil {
              try throwLenientTerminalFailure(eventType: "error", payload: obj, logTag: config.logTag)
            }
            guard let choices = obj["choices"] as? [[String: Any]],
                  let choice = choices.first else { continue }

            if let reason = choice["finish_reason"] as? String {
              finishReason = reason
            }
            guard let delta = choice["delta"] as? [String: Any] else { continue }

            if let content = delta["content"] as? String, !content.isEmpty {
              continuation.yield(.textDelta(content))
            }

            // Merge name/args without clobbering an in-flight accumulator if `name` arrives
            // mid-stream.
            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
              for tc in toolCalls {
                let index = tc["index"] as? Int ?? 0
                let toolID = tc["id"] as? String
                if let function = tc["function"] as? [String: Any] {
                  let existing = pendingToolCalls[index]
                  let updatedName = (function["name"] as? String) ?? existing?.name ?? ""
                  let updatedId = toolID ?? existing?.id ?? "call_\(index)"
                  var updatedArgs = existing?.arguments ?? ""
                  if let argChunk = function["arguments"] as? String {
                    updatedArgs += argChunk
                  }
                  pendingToolCalls[index] = (id: updatedId, name: updatedName, arguments: updatedArgs)
                } else if let toolID = toolID, pendingToolCalls[index] == nil {
                  pendingToolCalls[index] = (id: toolID, name: "", arguments: "")
                }
              }
            }
          }

          // Round-trip `tool_call.id` via `thoughtSignature` so the message loop's tool-response
          // turn preserves the link.
          for key in pendingToolCalls.keys.sorted() {
            guard let tc = pendingToolCalls[key], !tc.name.isEmpty else { continue }
            let args = parseArguments(tc.arguments)
            DebugLogger.logNetwork("\(config.logTag): functionCall name=\(tc.name) id=\(tc.id)")
            continuation.yield(.functionCall(name: tc.name, args: args, thoughtSignature: tc.id))
          }

          DebugLogger.logNetwork("\(config.logTag): stream end, finishReason=\(finishReason ?? "nil")")
          continuation.yield(.finished(sources: [], supports: [], finishReason: finishReason))
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { @Sendable _ in task.cancel() }
    }
  }

  // MARK: Responses API

  /// Streams `/v1/responses` SSE (`event: <type>` + `data: <json>` pairs).
  ///
  /// `collectCitations` gathers `url_citation` annotations into the `finished` event's sources.
  /// Only providers that do *not* already write inline `[N]` markers into the reply text should
  /// enable it, otherwise the reply renders two competing sets of citation markers.
  static func responses(
    _ config: Config, body: [String: Any], collectCitations: Bool
  ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          let bytes = try await openStream(config, body: body)

          var pendingFunctionCalls: [(name: String, args: [String: Any], callId: String)] = []
          var functionCallNames: [String: String] = [:]  // item_id → function name
          var currentEventType: String?
          var finishReason: String?
          // Unique URLs in first-seen order for the collapsed "Sources" list. Per-paragraph chips
          // come from the `[[N]](url)` markers in the text itself (`InlineCitationExtractor`).
          var citationURLs: [String] = []
          var seenCitationURLs: Set<String> = []
          var hasYieldedText = false
          var needsMessageSeparator = false
          var sawCompleted = false
          // Diagnostics for truncated-reply reports.
          var eventTypeCounts: [String: Int] = [:]
          var messageItemCount = 0
          var textCharCount = 0
          // Latency split for "why was this slow" reports: wait before the first visible word
          // (reasoning + search rounds) vs. the actual text stream.
          let startedAt = Date()
          var firstTextAt: Date?
          var searchRounds = 0

          for try await line in bytes.lines {
            try Task.checkCancellation()

            if line.hasPrefix("event: ") {
              currentEventType = String(line.dropFirst(7))
              continue
            }

            guard line.hasPrefix("data: ") else { continue }
            let payload = String(line.dropFirst(6))
            guard let data = payload.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

            let eventType = currentEventType ?? obj["type"] as? String ?? ""
            currentEventType = nil
            eventTypeCounts[eventType, default: 0] += 1

            switch eventType {
            case "response.output_text.delta":
              if let delta = obj["delta"] as? String, !delta.isEmpty {
                // A preamble message can precede the final answer message; insert a break so
                // the two don't run together.
                if needsMessageSeparator {
                  continuation.yield(.textDelta("\n\n"))
                  needsMessageSeparator = false
                }
                continuation.yield(.textDelta(delta))
                hasYieldedText = true
                if firstTextAt == nil { firstTextAt = Date() }
                textCharCount += delta.count
              }

            case let type where type.hasSuffix("_search_call.in_progress"):
              // Built-in web/X search round (`web_search_call`, `x_search_call`). Surface it like
              // Gemini/Anthropic do, otherwise the UI shows bare dots for the whole round.
              searchRounds += 1
              if !hasYieldedText {
                continuation.yield(.activity(.searchingWeb))
              }

            case "response.function_call_arguments.done":
              // The name arrived earlier on `output_item.added`, keyed by item_id.
              let argsString = obj["arguments"] as? String ?? "{}"
              let itemId = obj["item_id"] as? String ?? ""
              if let existing = functionCallNames[itemId] {
                pendingFunctionCalls.append(
                  (name: existing, args: parseArguments(argsString), callId: itemId))
              }

            case "response.output_item.added":
              if let item = obj["item"] as? [String: Any],
                 let type = item["type"] as? String {
                if type == "function_call",
                   let name = item["name"] as? String,
                   let itemId = item["id"] as? String {
                  functionCallNames[itemId] = name
                  DebugLogger.logNetwork("\(config.logTag): function_call added name=\(name) id=\(itemId)")
                } else if type == "message" {
                  messageItemCount += 1
                  if hasYieldedText {
                    needsMessageSeparator = true
                  }
                }
              }

            case "response.output_text.annotation.added":
              guard collectCitations else { break }
              if let ann = obj["annotation"] as? [String: Any],
                 (ann["type"] as? String) == "url_citation",
                 let url = (ann["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                 !url.isEmpty, seenCitationURLs.insert(url).inserted {
                citationURLs.append(url)
              }

            case "response.completed":
              sawCompleted = true
              if let resp = obj["response"] as? [String: Any],
                 let status = resp["status"] as? String {
                finishReason = status == "completed" ? "stop" : status
              }

            case "response.failed":
              if let fail = config.terminalFailure {
                throw fail(eventType, obj["response"] as? [String: Any] ?? obj)
              }
              try throwLenientTerminalFailure(eventType: eventType, payload: obj, logTag: config.logTag)

            case "response.incomplete":
              if let fail = config.terminalFailure {
                throw fail(eventType, obj["response"] as? [String: Any] ?? obj)
              }
              // A cap (`max_output_tokens`) is a finished reply, not a transport failure. It is
              // mapped to "length": the vocabulary ChatViewModel and Dictate Prompt already read
              // as truncation. Strict mode never reaches this.
              let details = (obj["response"] as? [String: Any])?["incomplete_details"] as? [String: Any]
              let reason = details?["reason"] as? String
              finishReason = reason == "max_output_tokens" ? "length" : "incomplete"
              sawCompleted = true

            case "error":
              if let fail = config.terminalFailure { throw fail(eventType, obj) }
              try throwLenientTerminalFailure(eventType: eventType, payload: obj, logTag: config.logTag)

            default:
              break
            }
          }

          if let fail = config.terminalFailure, !sawCompleted {
            throw fail("stream_ended", [:])
          }

          // Pass callId via thoughtSignature for round-trip.
          for call in pendingFunctionCalls {
            DebugLogger.logNetwork("\(config.logTag): functionCall name=\(call.name) callId=\(call.callId)")
            continuation.yield(.functionCall(name: call.name, args: call.args, thoughtSignature: call.callId))
          }

          let sources = citationURLs.map {
            GroundingSource(uri: $0, title: GroundingSource.displayTitle(for: $0))
          }
          let summary = eventTypeCounts.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: ",")
          let total = Date().timeIntervalSince(startedAt)
          let firstText = firstTextAt.map { String(format: "%.1fs", $0.timeIntervalSince(startedAt)) } ?? "none"
          DebugLogger.logNetwork("SPEED: \(config.logTag): firstText=\(firstText) total=\(String(format: "%.1fs", total)) searchRounds=\(searchRounds)")
          DebugLogger.logNetwork("\(config.logTag): stream end, finishReason=\(finishReason ?? "nil") sources=\(sources.count) messages=\(messageItemCount) textChars=\(textCharCount) events=\(summary)")
          // No `supports`: these providers write inline [N] markers into the reply text themselves,
          // so emitting grounding supports would render a second, duplicate set of markers.
          continuation.yield(.finished(sources: sources, supports: [], finishReason: finishReason))
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { @Sendable _ in task.cancel() }
    }
  }

  // MARK: Helpers

  /// Lenient providers used to drop `response.failed` and `error` and finish as an empty success.
  /// `response.failed` nests the text at `response.error.message`; an `error` event (and a Chat
  /// Completions error line) uses a top-level `message`, `error.message`, or `error` as a string.
  private static func throwLenientTerminalFailure(
    eventType: String, payload: [String: Any], logTag: String
  ) throws -> Never {
    func text(of error: Any?) -> String? {
      if let dict = error as? [String: Any],
         let message = dict["message"] as? String, !message.isEmpty {
        return message
      }
      if let string = error as? String, !string.isEmpty { return string }
      return nil
    }
    let message: String
    if let response = payload["response"] as? [String: Any], let nested = text(of: response["error"]) {
      message = nested
    } else if let top = payload["message"] as? String, !top.isEmpty {
      message = top
    } else if let direct = text(of: payload["error"]) {
      message = direct
    } else {
      message = String(localized: "\(logTag) response failed")
    }
    DebugLogger.logError("\(logTag): \(eventType) \(message)")
    throw TranscriptionError.networkError(message)
  }

  /// Tool-call arguments arrive as a JSON *string*; a malformed one yields no arguments rather
  /// than failing the whole stream.
  private static func parseArguments(_ json: String) -> [String: Any] {
    guard let data = json.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return [:]
    }
    return parsed
  }
}

// MARK: - Provider Factory

extension ChatModelProvider {
  /// On this Mac: a local server (Ollama / LM Studio) or in-process MLX. An own server
  /// (`.customOpenAI`) is not included — its host may be remote, so it still counts as cloud.
  var isLocal: Bool {
    switch self {
    case .local, .localMLX:
      return true
    case .gemini, .grok, .openai, .anthropic, .customOpenAI, .openRouter, .chatGPTPlan:
      return false
    }
  }
}

enum LLMProviderFactory {
  /// Returns the appropriate chat provider for the given model.
  static func provider(for model: PromptModel) -> LLMChatProvider {
    switch model.provider {
    case .gemini:
      return GeminiChatProvider.shared
    case .grok:
      return GrokChatProvider.shared
    case .openai:
      return OpenAIChatProvider.shared
    case .anthropic:
      return AnthropicChatProvider.shared
    case .customOpenAI, .openRouter:
      return OpenAIChatProvider.shared
    case .chatGPTPlan:
      #if APP_STORE
        return ChatGPTPlanUnavailableProvider()
      #else
        return ChatGPTPlanChatProvider.shared
      #endif
    case .local:
      return LocalLLMChatProvider.shared
    case .localMLX:
      return MLXChatProvider.shared
    }
  }
}

// MARK: - OpenAI Chat Completions Converter (shared by OpenAI + Grok)

/// Converts Gemini-format `contents` (role/parts dicts) to OpenAI Chat Completions
/// `messages`. Both `OpenAIChatProvider` and `GrokChatProvider` post to OpenAI-compatible
/// `/v1/chat/completions` endpoints, so they share this translator.
///
/// Handles:
///   - Plain text turns
///   - Image content (Gemini `inline_data` with `image/*` mime) → `image_url` part
///   - Audio content (Gemini `inline_data` with `audio/*` mime) → `input_audio` part
///   - Function calls (`functionCall` part on a model turn) → `assistant.tool_calls`
///   - Function responses (`functionResponse` part on a user turn) → `role=tool` message
///
/// `stripImages: true` drops image parts silently — required for audio-only models like
/// `gpt-4o-audio-preview` that reject `image_url` with HTTP 400.
///
/// Tool-call IDs round-trip via `thoughtSignature` on the functionCall part when present;
/// otherwise fall back to positional `call_<index>` (the format Grok's code path produces).
/// Tool-result turns pair `tool_call_id` positionally against the preceding assistant
/// turn's `toolCallIds`.
enum OpenAIChatCompletionsConverter {
  /// Converts `contents` and prepends the system instruction as the leading `system` message —
  /// the exact pair of steps every Chat Completions caller performs. Callers that need the
  /// instruction somewhere other than a message (Anthropic's `system` field, the Responses API's
  /// `instructions`) use `GeminiSystemInstruction.text(from:)` directly instead.
  static func messages(
    from contents: [[String: Any]],
    systemInstruction: [String: Any]?,
    stripImages: Bool = false
  ) -> [[String: Any]] {
    var messages = self.messages(from: contents, stripImages: stripImages)
    if let text = GeminiSystemInstruction.text(from: systemInstruction) {
      messages.insert(["role": "system", "content": text], at: 0)
    }
    return messages
  }

  static func messages(
    from contents: [[String: Any]],
    stripImages: Bool = false
  ) -> [[String: Any]] {
    var messages: [[String: Any]] = []
    var lastToolCallIds: [String] = []

    for content in contents {
      guard let role = content["role"] as? String,
            let parts = content["parts"] as? [[String: Any]] else { continue }

      let openAIRole: String
      switch role {
      case "model": openAIRole = "assistant"
      case "user": openAIRole = "user"
      default: openAIRole = role
      }

      // Assistant turn that emitted function calls.
      let functionCallParts = parts.filter { $0["functionCall"] != nil }
      if !functionCallParts.isEmpty {
        var toolCalls: [[String: Any]] = []
        var toolCallIds: [String] = []
        for (idx, part) in functionCallParts.enumerated() {
          guard let fc = part["functionCall"] as? [String: Any],
                let name = fc["name"] as? String else { continue }
          let args = fc["args"] as? [String: Any] ?? [:]
          let argsJSON = (try? JSONSerialization.data(withJSONObject: args))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
          let callId = part["thoughtSignature"] as? String ?? "call_\(idx)"
          toolCalls.append([
            "id": callId,
            "type": "function",
            "function": [
              "name": name,
              "arguments": argsJSON,
            ] as [String: Any],
          ])
          toolCallIds.append(callId)
        }
        let textParts = parts.compactMap { $0["text"] as? String }.joined()
        var msg: [String: Any] = ["role": "assistant", "tool_calls": toolCalls]
        if !textParts.isEmpty { msg["content"] = textParts }
        messages.append(msg)
        lastToolCallIds = toolCallIds
        continue
      }

      // Tool-result turn.
      let functionResponseParts = parts.filter { $0["functionResponse"] != nil }
      if !functionResponseParts.isEmpty {
        for (idx, part) in functionResponseParts.enumerated() {
          guard let fr = part["functionResponse"] as? [String: Any],
                let resp = fr["response"] as? [String: Any] else { continue }
          let respJSON = (try? JSONSerialization.data(withJSONObject: resp))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
          let toolCallId = idx < lastToolCallIds.count ? lastToolCallIds[idx] : "call_\(idx)"
          messages.append([
            "role": "tool",
            "tool_call_id": toolCallId,
            "content": respJSON,
          ])
        }
        continue
      }

      // Regular text / image / audio parts.
      let hasMedia = parts.contains { part in
        if let inline = part["inline_data"] as? [String: Any],
           let mime = inline["mime_type"] as? String {
          if mime.hasPrefix("image/") { return !stripImages }
          if mime.hasPrefix("audio/") { return true }
        }
        return false
      }

      if hasMedia {
        var contentArray: [[String: Any]] = []
        for part in parts {
          if let text = part["text"] as? String, !text.isEmpty {
            contentArray.append(["type": "text", "text": text])
          } else if let inlineData = part["inline_data"] as? [String: Any],
                    let mimeType = inlineData["mime_type"] as? String,
                    let data = inlineData["data"] as? String {
            if mimeType.hasPrefix("image/") {
              if stripImages { continue }
              contentArray.append([
                "type": "image_url",
                "image_url": ["url": "data:\(mimeType);base64,\(data)"],
              ])
            } else if mimeType.hasPrefix("audio/") {
              contentArray.append([
                "type": "input_audio",
                "input_audio": [
                  "data": data,
                  "format": OpenAIChatProvider.openAIAudioFormat(forMimeType: mimeType),
                ] as [String: Any],
              ])
            }
          }
        }
        messages.append(["role": openAIRole, "content": contentArray])
      } else {
        let textParts = parts.compactMap { $0["text"] as? String }
        let joined = textParts.joined()
        if !joined.isEmpty {
          messages.append(["role": openAIRole, "content": joined])
        }
      }
    }
    return messages
  }
}

// MARK: - OpenAI/xAI Responses API Converter (shared by OpenAI + Grok)

/// Converts Gemini-format `contents` to the Responses API `input` array used by both
/// OpenAI's `/v1/responses` and xAI's `/v1/responses`. The shape differs from Chat
/// Completions:
///   - Text content uses `{"type": "input_text"/"output_text", "text": "..."}`.
///   - Images use `{"type": "input_image", "image_url": "data:..."}`.
///   - Function calls become top-level `function_call` items.
///   - Function responses become top-level `function_call_output` items, matched by
///     `call_id` positionally against the preceding model turn's `function_call` items.
///
/// Tool-call IDs round-trip via `thoughtSignature` on the functionCall part when present;
/// otherwise we fall back to a positional `call_<index>` to avoid name collisions when
/// the same function is invoked twice in one turn.
enum OpenAIResponsesAPIConverter {
  static func input(from contents: [[String: Any]]) -> [[String: Any]] {
    var input: [[String: Any]] = []
    for content in contents {
      guard let role = content["role"] as? String,
            let parts = content["parts"] as? [[String: Any]] else { continue }

      let functionCallParts = parts.filter { $0["functionCall"] != nil }
      if !functionCallParts.isEmpty {
        // Narration the model emitted alongside the calls (mixed Gemini-style model turn):
        // echo it as an assistant message item before the function_call items, mirroring how
        // the Responses API itself interleaves message and function_call output items.
        let narration = parts.compactMap { $0["text"] as? String }.joined()
        if !narration.isEmpty {
          input.append([
            "role": "assistant",
            "content": [["type": "output_text", "text": narration]],
          ])
        }
        for (idx, part) in functionCallParts.enumerated() {
          guard let fc = part["functionCall"] as? [String: Any],
                let name = fc["name"] as? String else { continue }
          let args = fc["args"] as? [String: Any] ?? [:]
          let argsJSON = (try? JSONSerialization.data(withJSONObject: args))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
          let callId = part["thoughtSignature"] as? String ?? "call_\(idx)"
          input.append([
            "type": "function_call",
            "id": callId,
            "call_id": callId,
            "name": name,
            "arguments": argsJSON,
          ])
        }
        continue
      }

      let functionResponseParts = parts.filter { $0["functionResponse"] != nil }
      if !functionResponseParts.isEmpty {
        var callIds: [String] = []
        for item in input.reversed() {
          if let type = item["type"] as? String, type == "function_call",
             let cid = item["call_id"] as? String {
            callIds.insert(cid, at: 0)
          } else if !callIds.isEmpty {
            break
          }
        }
        for (idx, part) in functionResponseParts.enumerated() {
          guard let fr = part["functionResponse"] as? [String: Any],
                let resp = fr["response"] as? [String: Any] else { continue }
          let respJSON = (try? JSONSerialization.data(withJSONObject: resp))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
          let callId = idx < callIds.count ? callIds[idx] : "call_\(idx)"
          input.append([
            "type": "function_call_output",
            "call_id": callId,
            "output": respJSON,
          ])
        }
        continue
      }

      let apiRole: String
      switch role {
      case "model": apiRole = "assistant"
      case "user": apiRole = "user"
      default: apiRole = role
      }

      var contentParts: [[String: Any]] = []
      for part in parts {
        if let text = part["text"] as? String, !text.isEmpty {
          let textType = apiRole == "assistant" ? "output_text" : "input_text"
          contentParts.append(["type": textType, "text": text])
        } else if let inlineData = part["inline_data"] as? [String: Any],
                  let mimeType = inlineData["mime_type"] as? String,
                  let data = inlineData["data"] as? String,
                  mimeType.hasPrefix("image/") {
          contentParts.append([
            "type": "input_image",
            "image_url": "data:\(mimeType);base64,\(data)",
          ])
        }
      }

      if !contentParts.isEmpty {
        input.append([
          "role": apiRole,
          "content": contentParts,
        ])
      }
    }
    return input
  }
}

// MARK: - Chat HTTP / attachment helpers

/// Maps a provider HTTP error into a typed `TranscriptionError` without leaking raw JSON.
enum ChatProviderHTTPError {
  static func map(
    provider: String, status: Int, body: String, response: HTTPURLResponse? = nil, invalidKey: Error? = nil
  ) -> Error {
    if (status == 401 || status == 403), let invalidKey {
      return invalidKey
    }
    if status == 429 {
      // OpenAI reports "no credit on the account" as 429 insufficient_quota. That is a billing
      // problem with a top-up link, not a rate limit to wait out (same rule as the transcription
      // path and the classic Dictate Prompt request) — a `Retry-After` on that body changes nothing.
      // Any other 429 keeps the server's delay. Nil means "no delay advertised", which the
      // pre-first-token loop treats as a permanent cap and does not retry.
      if body.contains("insufficient_quota") {
        return TranscriptionError.billingRequired(topUpURL: TranscriptionError.openAIBillingURL)
      }
      return RetryBackoff.rateLimitedError(from: response)
    }
    if (500...599).contains(status) {
      return TranscriptionError.serverError(status)
    }
    let detail = message(from: body) ?? "HTTP \(status)"
    return TranscriptionError.networkError(String(localized: "\(provider) API error: \(detail)"))
  }

  /// Pulls `error.message` (or `message`) out of a JSON body; otherwise a short plaintext snippet.
  static func message(from body: String) -> String? {
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return nil }
    if let data = trimmed.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let err = obj["error"] as? [String: Any],
         let msg = err["message"] as? String, !msg.isEmpty {
        return msg
      }
      if let msg = obj["message"] as? String, !msg.isEmpty { return msg }
      if let err = obj["error"] as? String, !err.isEmpty { return err }
    }
    return String(trimmed.prefix(200))
  }
}

/// Rejects MIME types the converter would otherwise drop silently (PDFs, documents).
enum ChatAttachmentGuard {
  static func rejectUnsupported(
    in contents: [[String: Any]],
    provider: String,
    allowedPrefixes: [String]
  ) -> Error? {
    var unsupported: Set<String> = []
    for content in contents {
      guard let parts = content["parts"] as? [[String: Any]] else { continue }
      for part in parts {
        guard let inlineData = part["inline_data"] as? [String: Any],
              let mimeType = inlineData["mime_type"] as? String else { continue }
        if allowedPrefixes.contains(where: { mimeType.hasPrefix($0) }) { continue }
        unsupported.insert(mimeType)
      }
    }
    guard !unsupported.isEmpty else { return nil }
    let types = unsupported.sorted().joined(separator: ", ")
    return TranscriptionError.fileError(
      String(localized: "\(provider) can't use \(types) attachments. Switch to a Gemini model to chat about PDFs and documents.")
    )
  }
}
