import Foundation

/// One agent turn — model rounds, tool calls, loop guards — with no UI attached.
///
/// Lifted out of `ChatViewModel.performSend` (plans/active/voice-agent-core.md, slice 1) so the
/// same loop can run outside the chat window. Everything that is about *how an agent turn works*
/// lives here: the round cap and the final tool-less round, text accumulation with the leaked
/// thought-token strip and the repeating-status guard, per-round grounding sources, generated-image
/// markers, tool execution with approval, the per-turn memo, and the tool records kept for history.
/// Everything that is about *where the turn is shown* — the streaming bubble, the approval card,
/// persistence, titles — stays with the caller and is reached through the closures below.
///
/// One instance per turn. After `run` throws (Stop, provider error), `partialText` and `records`
/// still hold what the turn produced, so the caller can keep it.
@MainActor
final class ChatAgentRunner {

  struct Result {
    /// Model text with image markers, thought tokens stripped, trailing whitespace trimmed.
    /// Empty when the model wrote nothing — the caller picks the fallback copy.
    let text: String
    /// Only the text of the round that ended the turn — no lead-in narration from rounds that
    /// called tools ("Let me check your calendar."). What a paste wants; the chat shows `text`.
    let finalRoundText: String
    let sources: [GroundingSource]
    let supports: [GroundingSupport]
    let records: [ChatToolCallRecord]
    let executedToolCalls: Int
    /// The model was still calling tools when the round cap's tool-less final round ran.
    let toolLoopExhausted: Bool
    /// The provider cut the reply short (max tokens).
    let truncated: Bool
  }

  private let provider: LLMChatProvider
  private let model: String
  private let tools: [LLMToolDeclaration]
  private let maxToolRounds: Int
  private let steps: ToolStepsBuffer
  /// Rebuilt every round, as before the extraction: memory or meeting context can change mid-turn.
  private let systemInstruction: () -> [String: Any]
  /// Request options for a round; `isFinalRound` must disable built-in tools.
  private let options: (_ isFinalRound: Bool) -> ChatRequestOptions
  private let toolContext: () -> ChatToolContext
  /// Asks the user about a side-effectful call; `stepId` identifies the step awaiting approval.
  private let approve: (_ name: String, _ summary: String, _ preview: ToolApprovalPreview?, _ stepId: UUID) async -> Bool
  /// Asked before the first configuration tool call of a turn (weak-model warning). Once it
  /// answers `.proceed` it is not asked again this turn.
  private let configGuard: (_ toolName: String) async -> WeakModelGuardDecision
  private var configGuardProceeded = false
  /// The reply so far. `immediate` marks one-shot swaps (image fold, loop-guard notice) that must
  /// not wait for the caller's throttle.
  private let onDisplayText: (_ text: String, _ immediate: Bool) -> Void

  /// Finalized content, including ⟦GEMINI_IMG:…⟧ markers (multi-MB base64). Split from `streamed`
  /// so per-token work never re-scans marker bytes; the reply is always `markerPrefix + streamed`.
  private var markerPrefix = ""
  private var streamed = ""
  private(set) var records: [ChatToolCallRecord] = []
  /// Characters of tool results sent back to the model this turn, and the largest single one —
  /// logged per turn so a future context budget is decided on measured sizes (there were none).
  private var toolResultChars = 0
  private var largestToolResultChars = 0

  /// What the turn has shown so far, for a caller that keeps the partial after a throw.
  var partialText: String { ChatViewModel.stripLeakedThoughtTokens(markerPrefix + streamed) }

  /// Most providers drop tools on the final synthesis round so the model must answer.
  /// A provider with `requiresToolsOnFinalRound` keeps the declarations and sends
  /// `tool_choice: none` instead — Anthropic 400s if history still has `tool_use` /
  /// `tool_result` and `tools` is omitted.
  static func declarationsForRound(
    _ tools: [LLMToolDeclaration],
    isFinalRound: Bool,
    provider: LLMChatProvider
  ) -> [LLMToolDeclaration] {
    (isFinalRound && !provider.requiresToolsOnFinalRound) ? [] : tools
  }

  /// True when `text` still has a `start_thought` with no `end_thought` after it.
  private static func hasUnclosedLeakedThought(_ text: String) -> Bool {
    guard let start = text.range(of: "start_thought", options: .backwards) else { return false }
    return text.range(of: "end_thought", range: start.upperBound..<text.endIndex) == nil
  }

  init(
    provider: LLMChatProvider,
    model: String,
    tools: [LLMToolDeclaration],
    maxToolRounds: Int,
    steps: ToolStepsBuffer,
    systemInstruction: @escaping () -> [String: Any],
    options: @escaping (_ isFinalRound: Bool) -> ChatRequestOptions,
    toolContext: @escaping () -> ChatToolContext,
    approve: @escaping (_ name: String, _ summary: String, _ preview: ToolApprovalPreview?, _ stepId: UUID) async -> Bool,
    configGuard: @escaping (_ toolName: String) async -> WeakModelGuardDecision = { _ in .proceed },
    onDisplayText: @escaping (_ text: String, _ immediate: Bool) -> Void
  ) {
    self.provider = provider
    self.model = model
    self.tools = tools
    self.maxToolRounds = maxToolRounds
    self.steps = steps
    self.systemInstruction = systemInstruction
    self.options = options
    self.toolContext = toolContext
    self.approve = approve
    self.configGuard = configGuard
    self.onDisplayText = onDisplayText
  }

  func run(contents initialContents: [[String: Any]]) async throws -> Result {
    var currentContents = initialContents
    // Gemini 3.x can leak a `start_thought`…`end_thought` block into the visible answer (see
    // `stripLeakedThoughtTokens`). A block can be longer than 512 bytes, so keep re-scanning
    // until the text has no unclosed `start_thought` and has grown past that size — the scan is
    // O(N) per token on the MainActor. An open block stays in `streamed` so a later `end_thought`
    // can still close it; the bubble shows the stripped text. Reset when `streamed` restarts
    // after an image-marker fold, since fresh narration begins there.
    var thoughtStripSettled = false
    // Consecutive in-place-status ignores (same trailing sentence, not appended).
    // Three of these must stop the stream even though `streamed` stayed at one copy.
    var duplicateStatusStreak = 0
    var loopDeltaIndex = 0
    var finalSources: [GroundingSource] = []
    var finalSupports: [GroundingSupport] = []
    var truncatedFinish = false
    var toolLoopExhausted = false
    // Counts the tool calls executed this turn. Lets the caller tell an empty final turn that
    // *followed* tool work apart from a model that just said nothing, and lets the exhaustion
    // copy say how much work actually ran.
    var executedToolCalls = 0
    // Remembers the read-only calls this turn already made, so a model that keeps re-issuing
    // the same fruitless lookup is answered from the cache and told it is repeating itself,
    // instead of burning another provider round trip per repeat (see ChatToolTurnMemo).
    let toolMemo = ChatToolTurnMemo()
    var lastRoundText = ""
    // The system prompt must stay byte-identical within a tool loop (Claude rejects replayed
    // thinking otherwise; every provider's prompt cache benefits).
    let turnSystemInstruction = systemInstruction()

    toolLoop: for round in 0..<(maxToolRounds + 1) {
      // Final round: drop tools so the model has to answer from what it already gathered,
      // instead of firing another call this loop would discard. Without that, a model that
      // keeps searching (e.g. re-querying Gmail with reworded terms) ends on an unanswered
      // batch and the user sees nothing. Providers with `requiresToolsOnFinalRound` keep the
      // declarations and refuse further calls via `tool_choice: none`.
      let isFinalRound = (round == maxToolRounds)
      let roundTools = Self.declarationsForRound(tools, isFinalRound: isFinalRound, provider: provider)
      var pendingCalls: [(name: String, args: [String: Any], thoughtSignature: String?)] = []
      // Narration the model emits in THIS round; echoed back in the model turn that carries
      // the round's function calls so the re-sent history is faithful (see executeToolCalls).
      // Gemini sends the whole turn as `.modelTurn`; when that arrives it is echoed instead.
      var roundText = ""
      var roundModelTurn: [[String: Any]]?
      // Grounding supports index this round's own stream; earlier rounds' text (and any image
      // markers) already sit in front of it in the final reply.
      let roundOffset = (markerPrefix + streamed).count
      // Stamp the round here. Callers such as Dictate Prompt set `disableBuiltInTools` on
      // every round, which is not the same signal.
      var roundOptions = options(isFinalRound)
      roundOptions.isFinalRound = isFinalRound
      let stream = provider.sendChatStream(
        model: model,
        contents: currentContents,
        systemInstruction: turnSystemInstruction,
        tools: roundTools,
        options: roundOptions)
      for try await event in stream {
        try Task.checkCancellation()
        switch event {
        case .activity(let activity):
          switch activity {
          case .searchingWeb:
            if steps.activeStep?.name != ChatToolRegistry.webSearchStepName {
              DebugLogger.log("CHAT-SEND: activity=\(activity)")
              steps.begin(name: ChatToolRegistry.webSearchStepName, args: [:])
            }
          }
        case .textDelta(let delta):
          if steps.activeStep?.name == ChatToolRegistry.webSearchStepName {
            steps.finishActive(named: ChatToolRegistry.webSearchStepName)
          }
          roundText = ChatStreamLoopGuard.mergeDelta(streamed: roundText, delta: delta)
          let merge = ChatStreamLoopGuard.merge(streamed: streamed, delta: delta)
          streamed = merge.text
          let trimmedDelta = delta.trimmingCharacters(in: .whitespacesAndNewlines)
          if merge.kind == .ignored, !trimmedDelta.isEmpty {
            duplicateStatusStreak += 1
          } else if merge.kind != .ignored {
            duplicateStatusStreak = 0
          }
          // Settle only once there is no `start_thought` still waiting for `end_thought` and the
          // stripped reply is past 512 bytes. Stripping an open block out of `streamed` would
          // drop the opener, and the rest of a long thought would then append as the answer.
          if !thoughtStripSettled {
            let unclosed = Self.hasUnclosedLeakedThought(streamed)
            let stripped = ChatViewModel.stripLeakedThoughtTokens(streamed)
            if !unclosed {
              streamed = stripped
              if streamed.utf8.count > 512 { thoughtStripSettled = true }
            }
            onDisplayText(markerPrefix + stripped, false)
          } else {
            onDisplayText(markerPrefix + streamed, false)
          }
          loopDeltaIndex += 1
          // Gemini can repeat the same status sentence for minutes. Stop only this stream so the
          // good prefix is kept. Breaking `toolLoop` releases the AsyncThrowingStream iterator;
          // Gemini's `onTermination` cancels the URLSession task the same way a consumer stop
          // does, and the turn finalizes the partial normally.
          if ChatStreamLoopGuard.shouldStop(
            streamed: streamed, ignoredStreak: duplicateStatusStreak, deltaIndex: loopDeltaIndex
          ) {
            DebugLogger.logWarning(
              "CHAT: stream loop detected — stopping this reply without dropping the queue (chars=\(streamed.count))")
            // Strip before the notice: an open thought is still in `streamed`, and the final
            // strip would otherwise drop the notice along with the unclosed tail.
            streamed = ChatViewModel.stripLeakedThoughtTokens(streamed)
            streamed = ChatStreamLoopGuard.appendStopNotice(to: streamed)
            onDisplayText(markerPrefix + streamed, true)
            lastRoundText = roundText
            break toolLoop
          }
        case .modelTurn(let parts):
          roundModelTurn = parts
        case .functionCall(let name, let args, let thoughtSignature):
          steps.finishActive(named: ChatToolRegistry.webSearchStepName)
          pendingCalls.append((name, args, thoughtSignature))
        case .finished(let sources, let supports, let finishReason):
          // Each round cites on its own: a search before a tool call must keep its chips when
          // the next round answers without searching. Append this round's sources (reusing
          // ones already listed) and remap its supports onto the combined list.
          let indexMap = sources.map { source -> Int in
            if let existing = finalSources.firstIndex(where: { $0.uri == source.uri }) {
              return existing
            }
            finalSources.append(source)
            return finalSources.count - 1
          }
          finalSupports += supports.map {
            GroundingSupport(
              startIndex: $0.startIndex + roundOffset, endIndex: $0.endIndex + roundOffset,
              groundingChunkIndices: $0.groundingChunkIndices.compactMap {
                indexMap.indices.contains($0) ? indexMap[$0] : nil
              })
          }
          if ChatViewModel.isTruncatedFinishReason(finishReason) { truncatedFinish = true }
        }
      }
      lastRoundText = roundText
      if pendingCalls.isEmpty { break toolLoop }
      // Tools were already disabled this round, yet the model still emitted only function
      // calls and no usable text — nothing left to try, so surface the exhaustion.
      if isFinalRound {
        DebugLogger.logWarning(
          "CHAT: tool loop exceeded \(maxToolRounds) rounds after \(executedToolCalls) call(s) — stopping (final round wanted \(pendingCalls.map(\.name).joined(separator: ", ")))")
        toolLoopExhausted = true
        break toolLoop
      }
      executedToolCalls += pendingCalls.count
      let (turns, imageMarkers) = try await executeToolCalls(
        pendingCalls,
        narration: ChatViewModel.stripLeakedThoughtTokens(roundText),
        modelTurn: roundModelTurn,
        memo: toolMemo)
      // Generated images go straight into the reply: the image shows up the moment the tool
      // finishes, and the model's follow-up narration streams below it. The marker becomes part
      // of the persisted message content (rendered inline); buildContents strips it again before
      // re-sending history.
      if !imageMarkers.isEmpty {
        let joined = imageMarkers.joined(separator: "\n\n")
        // Trailing break: the model's follow-up narration streams directly after the
        // marker block, and a glued `…⟧Text` paragraph wouldn't render as an image.
        let current = markerPrefix + streamed
        markerPrefix = (current.isEmpty ? joined : current + "\n\n" + joined) + "\n\n"
        streamed = ""
        thoughtStripSettled = false
        duplicateStatusStreak = 0
        loopDeltaIndex = 0
        onDisplayText(markerPrefix, true)
      } else if let last = streamed.last, !last.isNewline {
        // The next round's narration streams into the same reply. Without a paragraph
        // break it glues onto this round's last sentence ("…zu Grok 4.7.Noch kurz…").
        streamed += "\n\n"
      }
      currentContents.append(contentsOf: turns)
    }

    // A cancelled turn must never reach the caller's fallback copy: cancelling the task makes
    // the provider's `AsyncThrowingStream` *finish* rather than throw, so the loop above exits
    // normally with an empty reply. This check turns that into a `CancellationError`.
    try Task.checkCancellation()

    // Final belt-and-suspenders strip: streaming stops re-scanning past the marker zone
    // (see `thoughtStripSettled`), so a marker leaking later would otherwise reach the reply.
    var text = ChatViewModel.stripLeakedThoughtTokens(markerPrefix + streamed)
    // A round-boundary paragraph break (above) dangles when the final round emitted only
    // function calls; a whitespace-only reply must count as empty.
    while let last = text.last, last.isWhitespace { text.removeLast() }
    if executedToolCalls > 0 {
      DebugLogger.log(
        "CHAT-TOOL-BUDGET: calls=\(executedToolCalls) resultChars=\(toolResultChars) largest=\(largestToolResultChars) exhausted=\(toolLoopExhausted)")
    }
    var finalRoundText = ChatViewModel.stripLeakedThoughtTokens(lastRoundText)
    while let last = finalRoundText.last, last.isWhitespace { finalRoundText.removeLast() }
    return Result(
      text: text, finalRoundText: finalRoundText,
      sources: finalSources, supports: finalSupports, records: records,
      executedToolCalls: executedToolCalls, toolLoopExhausted: toolLoopExhausted,
      truncated: truncatedFinish)
  }

  /// Records one finished call right away, so a Stop later in the same round keeps it.
  private func record(
    _ call: (name: String, args: [String: Any], thoughtSignature: String?),
    response: [String: Any], stepId: UUID
  ) {
    records += ChatToolHistory.records(
      calls: [(call.name, call.args)], responses: [response], steps: [steps.step(stepId)])
  }

  private func executeToolCalls(
    _ calls: [(name: String, args: [String: Any], thoughtSignature: String?)],
    narration: String,
    modelTurn: [[String: Any]]?,
    memo: ChatToolTurnMemo
  ) async throws -> (turns: [[String: Any]], imageMarkers: [String]) {
    // Gemini's `.modelTurn` is the round exactly as received (text, signatures, call ids,
    // server-side tool parts). The narration is already in there. Other providers leave
    // `modelTurn` nil and still get the rebuilt call parts plus the narration text.
    let callParts: [[String: Any]]
    let responseIDs: [String?]
    if let modelTurn {
      callParts = modelTurn
      responseIDs = modelTurn.filter(GeminiModelTurnAccumulator.isFunctionCall)
        .map(GeminiModelTurnAccumulator.functionCallID(in:))
    } else {
      var rebuilt: [[String: Any]] = calls.map { call in
        var part: [String: Any] = ["functionCall": ["name": call.name, "args": call.args]]
        if let sig = call.thoughtSignature { part["thoughtSignature"] = sig }
        return part
      }
      // Echo the narration the model emitted alongside the calls: the function-calling contract
      // (Gemini docs; the Responses/Chat Completions converters mirror it) expects the model turn
      // re-sent as received. Without it the model can't see what it already told the user
      // mid-loop and may repeat itself across rounds.
      if !narration.isEmpty {
        rebuilt.insert(["text": narration], at: 0)
      }
      callParts = rebuilt
      responseIDs = []
    }
    var responseParts: [[String: Any]] = []
    // ⟦GEMINI_IMG:…⟧ markers produced by generate_image. They go straight into the reply,
    // NOT back through the model — the functionResponse only carries a short status, so
    // megabytes of base64 never enter the model's context.
    var imageMarkers: [String] = []
    let context = toolContext()
    // Gemini 3.x sometimes calls tools it was never offered. Only declared tools run: the caller's
    // tool list is the policy, and an undeclared call such as `copy_to_clipboard` must not slip
    // past it just because it needs no approval.
    let declaredNames = Set(tools.map(\.name))
    func appendResponse(name: String, response: [String: Any], callIndex: Int) {
      var body: [String: Any] = ["name": name, "response": response]
      // Present only when the model turn was echoed verbatim. The i-th response carries the
      // id of the i-th functionCall part; a call with no id gets no key.
      if callIndex < responseIDs.count, let id = responseIDs[callIndex] {
        body["id"] = id
      }
      responseParts.append(["functionResponse": body])
    }
    for (index, call) in calls.enumerated() {
      try Task.checkCancellation()
      guard declaredNames.contains(call.name) else {
        let stepId = steps.begin(name: call.name, args: call.args)
        steps.finish(stepId, phase: .failed, summary: String(localized: "Not available here"))
        DebugLogger.logWarning("CHAT-TOOL-UNDECLARED: refused \(call.name)")
        let response = ["error": "The tool \(call.name) is not available in this conversation."]
        appendResponse(name: call.name, response: response, callIndex: index)
        record(call, response: response, stepId: stepId)
        continue
      }
      if ChatToolRegistry.isConfigurationTool(call.name, args: call.args), !configGuardProceeded {
        switch await configGuard(call.name) {
        case .proceed:
          configGuardProceeded = true
        case .switchModel(let target):
          DebugLogger.log("CHAT-WEAK-MODEL: switch to \(target.rawValue) requested at \(call.name)")
          throw ChatTurnSwitchModelRequested(model: target)
        }
      }
      let needsApproval = ChatToolRegistry.requiresUserApproval(call.name, args: call.args)
      let stepId = steps.begin(
        name: call.name, args: call.args, phase: needsApproval ? .awaitingApproval : .running)
      if needsApproval {
        let summary = ChatToolRegistry.approvalSummary(name: call.name, args: call.args)
        let preview = ChatToolRegistry.approvalPreview(name: call.name, args: call.args)
        let allowed = await approve(call.name, summary, preview, stepId)
        if allowed { steps.setPhase(stepId, .running) }
        if !allowed {
          steps.finish(stepId, phase: .denied)
          DebugLogger.log("CHAT-TOOL-DENIED: \(call.name)")
          ChatToolRegistry.onDenied(name: call.name, args: call.args)
          let response = ["error": "The user denied this \(call.name) call."]
          appendResponse(name: call.name, response: response, callIndex: index)
          record(call, response: response, stepId: stepId)
          continue
        }
      }
      DebugLogger.log("CHAT-TOOL-CALL: \(call.name) args=\(Self.shapeDescription(call.args))")
      let response: [String: Any]
      if let cached = memo.cachedResponse(name: call.name, args: call.args) {
        // Identical read-only call, same turn: the answer cannot have changed, and re-running it
        // would hide from the model that it is going in circles.
        DebugLogger.log("CHAT-TOOL-REPEAT: \(call.name) served from this turn's cache")
        response = cached
      } else {
        let outcome = await ChatToolRegistry.execute(
          name: call.name, args: call.args, context: context)
        Self.countIntegrationTool(call.name)
        imageMarkers.append(contentsOf: outcome.imageMarkers)
        response = memo.record(name: call.name, args: call.args, response: outcome.response)
      }
      if let error = ChatToolRegistry.resultError(response) {
        steps.finish(stepId, phase: .failed, summary: error)
      } else {
        steps.finish(
          stepId, phase: .done, summary: ChatToolRegistry.resultSummary(name: call.name, response: response))
      }
      DebugLogger.log("CHAT-TOOL-RESULT: \(call.name) -> \(Self.shapeDescription(response))")
      let sent = ChatToolHistory.cappedForModel(response)
      toolResultChars += sent.chars
      largestToolResultChars = max(largestToolResultChars, sent.chars)
      appendResponse(name: call.name, response: sent.response, callIndex: index)
      record(call, response: sent.response, stepId: stepId)
    }
    DebugLogger.log("CHAT: executed \(calls.count) tool call(s), continuing stream")
    let turns: [[String: Any]] = [
      ["role": "model", "parts": callParts],
      ["role": "user", "parts": responseParts],
    ]
    return (turns, imageMarkers)
  }

  /// One count per tool the registry actually ran. Prefixes are the app's own tool names.
  private static func countIntegrationTool(_ name: String) {
    let area: TelemetryArea?
    if name.hasPrefix("google_") || name.hasPrefix("gmail_") {
      area = .googleTool
    } else if name.hasPrefix("trello_") {
      area = .trelloTool
    } else if name.hasPrefix("mail_") || name == ChatToolRegistry.connectMailAccountToolName {
      area = .mailTool
    } else {
      area = nil
    }
    if let area {
      TelemetryService.shared.count(area, .used)
    }
  }

  /// Keys and size of tool-call args/results for the log, never their values: those carry email
  /// bodies, calendar entries, task titles and file contents (see `DebugLogger.redacted`).
  static func shapeDescription(_ value: [String: Any]) -> String {
    let raw: String
    if let data = try? JSONSerialization.data(withJSONObject: value),
       let json = String(data: data, encoding: .utf8) {
      raw = json
    } else {
      raw = String(describing: value)
    }
    return "keys=[\(value.keys.sorted().joined(separator: ","))] \(DebugLogger.redacted(raw))"
  }
}
