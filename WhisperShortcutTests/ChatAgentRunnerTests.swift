import Foundation
import Testing

@testable import WhisperShortcut_AppStore

/// Pins the agent loop now that it runs outside the chat window (`ChatAgentRunner`).
///
/// These are the behaviours the chat relied on while the loop lived inline in `performSend`:
/// tool results fed back to the model, records kept for history, the round cap ending in a
/// tool-less final round, and a denied approval never reaching the tool.
@MainActor
@Suite("Chat agent runner")
struct ChatAgentRunnerTests {

  /// Replays one scripted round per request and remembers what each request carried.
  final class ScriptedProvider: LLMChatProvider {
    var rounds: [[ChatStreamEvent]]
    /// When the script runs out, repeat the last round (to model a model that never stops).
    var repeatLast = false
    private(set) var requests: [(contents: [[String: Any]], toolCount: Int, disableBuiltIns: Bool)] = []
    private(set) var systemInstructions: [[String: Any]?] = []

    init(_ rounds: [[ChatStreamEvent]]) { self.rounds = rounds }

    func sendChatStream(
      model: String, contents: [[String: Any]], systemInstruction: [String: Any]?,
      tools: [LLMToolDeclaration], options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
      requests.append((contents, tools.count, options.disableBuiltInTools))
      systemInstructions.append(systemInstruction)
      let events: [ChatStreamEvent]
      if !rounds.isEmpty && !(repeatLast && rounds.count == 1) {
        events = rounds.removeFirst()
      } else {
        events = rounds.first ?? []
      }
      return AsyncThrowingStream { continuation in
        for event in events { continuation.yield(event) }
        continuation.finish()
      }
    }

    func generateStructured(
      model: String, contents: [[String: Any]], systemInstruction: [String: Any]?,
      schema: [String: Any], schemaName: String, thinkingLevel: ThinkingLevel
    ) async throws -> [String: Any] { [:] }
  }

  private let tool = LLMToolDeclaration(
    name: "fake_lookup", description: "test", parameters: ["type": "object", "properties": [:] as [String: Any]])

  private func makeRunner(
    _ provider: ScriptedProvider,
    maxToolRounds: Int = 16,
    extraTools: [String] = [],
    handlers: [String: ChatToolContext.Handler] = [:],
    approve: @escaping (String, String, ToolApprovalPreview?, UUID) async -> Bool = { _, _, _, _ in true },
    configGuard: @escaping (String) async -> WeakModelGuardDecision = { _ in .proceed },
    systemInstruction: @escaping () -> [String: Any] = { ["parts": [["text": "sys"]]] }
  ) -> ChatAgentRunner {
    ChatAgentRunner(
      provider: provider, model: "test-model",
      tools: [tool] + extraTools.map {
        LLMToolDeclaration(name: $0, description: "test", parameters: ["type": "object"])
      },
      maxToolRounds: maxToolRounds,
      steps: ToolStepsBuffer(),
      systemInstruction: systemInstruction,
      options: { isFinal in ChatRequestOptions(disableBuiltInTools: isFinal) },
      toolContext: { ChatToolContext(sessionHandlers: handlers) },
      approve: approve,
      configGuard: configGuard,
      onDisplayText: { _, _ in })
  }

  @Test("A text-only turn returns the text and no tool records")
  func textOnly() async throws {
    let provider = ScriptedProvider([[.textDelta("Hello"), .textDelta(" there")]])
    let result = try await makeRunner(provider).run(contents: [["role": "user", "parts": [["text": "hi"]]]])
    #expect(result.text == "Hello there")
    #expect(result.records.isEmpty)
    #expect(result.executedToolCalls == 0)
    #expect(provider.requests.count == 1)
  }

  @Test("A tool call's result goes back to the model and is recorded")
  func toolRoundTrip() async throws {
    let provider = ScriptedProvider([
      [.functionCall(name: "fake_lookup", args: ["q": "x"], thoughtSignature: nil)],
      [.textDelta("Found it: C42")],
    ])
    let runner = makeRunner(provider, handlers: [
      "fake_lookup": { _ in ChatToolOutcome(response: ["id": "C42"]) }
    ])
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "find"]]]])

    #expect(result.text == "Found it: C42")
    #expect(result.executedToolCalls == 1)
    #expect(result.records.map(\.name) == ["fake_lookup"])
    #expect(result.records.first?.resultJSON.contains("C42") == true)
    // Second request carries the model's call turn and the tool response turn.
    // No `.modelTurn` was yielded, so the call is still rebuilt from name and args.
    let second = provider.requests[1].contents
    #expect(second.count == 3)
    let modelParts = (second[1]["parts"] as? [[String: Any]]) ?? []
    #expect(modelParts.count == 1)
    let fc = modelParts.first?["functionCall"] as? [String: Any]
    #expect(fc?["name"] as? String == "fake_lookup")
    #expect(fc?["id"] == nil)
    let responsePart = (second[2]["parts"] as? [[String: Any]])?.first
    #expect(responsePart?["functionResponse"] != nil)
    let fr = responsePart?["functionResponse"] as? [String: Any]
    #expect(fr?["id"] == nil)
  }

  @Test("The round cap ends with a tool-less final round and reports exhaustion")
  func roundCap() async throws {
    let provider = ScriptedProvider([
      [.functionCall(name: "fake_lookup", args: [:], thoughtSignature: nil)]
    ])
    provider.repeatLast = true
    let runner = makeRunner(provider, maxToolRounds: 2, handlers: [
      "fake_lookup": { _ in ChatToolOutcome(response: ["ok": true]) }
    ])
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "loop"]]]])

    #expect(result.toolLoopExhausted)
    #expect(result.executedToolCalls == 2)
    #expect(provider.requests.count == 3)
    #expect(provider.requests.last?.toolCount == 0)
    #expect(provider.requests.last?.disableBuiltIns == true)
  }

  @Test("Anthropic keeps tool declarations on the final round; others drop them")
  func anthropicKeepsToolsOnFinalRound() {
    let tools = [tool]
    let other = ScriptedProvider([])
    #expect(
      ChatAgentRunner.declarationsForRound(tools, isFinalRound: true, provider: other).isEmpty)
    #expect(
      ChatAgentRunner.declarationsForRound(
        tools, isFinalRound: true, provider: AnthropicChatProvider.shared
      ).count == 1)
    #expect(
      ChatAgentRunner.declarationsForRound(
        tools, isFinalRound: false, provider: AnthropicChatProvider.shared
      ).count == 1)
  }

  @Test("An undeclared tool is refused even when it needs no approval")
  func undeclaredToolRefused() async throws {
    let provider = ScriptedProvider([
      [.functionCall(name: "copy_to_clipboard", args: ["text": "x"], thoughtSignature: nil)],
      [.textDelta("Done.")],
    ])
    var ran = false
    let runner = makeRunner(provider, handlers: [
      "copy_to_clipboard": { _ in ran = true; return ChatToolOutcome(response: ["ok": true]) }
    ])
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "go"]]]])
    #expect(!ran)
    #expect(result.records.first?.resultJSON.contains("not available") == true)
  }

  @Test("finalRoundText drops the lead-in narration of tool rounds")
  func finalRoundTextDropsNarration() async throws {
    let provider = ScriptedProvider([
      [.textDelta("Let me check."), .functionCall(name: "fake_lookup", args: [:], thoughtSignature: nil)],
      [.textDelta("Thursday 3 pm works.")],
    ])
    let runner = makeRunner(provider, handlers: [
      "fake_lookup": { _ in ChatToolOutcome(response: ["slot": "Thu 15:00"]) }
    ])
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "slot?"]]]])
    #expect(result.text.contains("Let me check."))
    #expect(result.finalRoundText == "Thursday 3 pm works.")
    // Without a model turn, the narration is still inserted in front of the rebuilt call.
    let modelParts = (provider.requests[1].contents[1]["parts"] as? [[String: Any]]) ?? []
    #expect(modelParts.first?["text"] as? String == "Let me check.")
    #expect((modelParts.dropFirst().first?["functionCall"] as? [String: Any])?["name"] as? String == "fake_lookup")
  }

  @Test("A denied approval never runs the tool and tells the model")
  func deniedApproval() async throws {
    let provider = ScriptedProvider([
      [.functionCall(name: "remember_about_user", args: ["fact": "x"], thoughtSignature: nil)],
      [.textDelta("Okay, not saved.")],
    ])
    var ran = false
    let runner = makeRunner(
      provider,
      extraTools: ["remember_about_user"],
      handlers: ["remember_about_user": { _ in ran = true; return ChatToolOutcome(response: ["ok": true]) }],
      approve: { _, _, _, _ in false })
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "remember"]]]])

    #expect(!ran)
    #expect(result.records.first?.resultJSON.contains("denied") == true)
    #expect(result.text == "Okay, not saved.")
  }

  @Test("Stop mid-round keeps the calls that already ran")
  func stopMidRoundKeepsFinishedCalls() async throws {
    let provider = ScriptedProvider([
      [
        .functionCall(name: "fake_lookup", args: ["q": "x"], thoughtSignature: nil),
        .functionCall(name: "fake_create", args: [:], thoughtSignature: nil),
      ],
      [.textDelta("never")],
    ])
    var ranSecond = false
    let runner = makeRunner(
      provider,
      extraTools: ["fake_create"],
      handlers: [
        "fake_lookup": { _ in
          withUnsafeCurrentTask { $0?.cancel() }
          return ChatToolOutcome(response: ["id": "E7"])
        },
        "fake_create": { _ in
          ranSecond = true
          return ChatToolOutcome(response: ["id": "E8"])
        },
      ])
    let task = Task { @MainActor in
      try await runner.run(contents: [["role": "user", "parts": [["text": "go"]]]])
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!ranSecond)
    #expect(runner.records.map(\.name) == ["fake_lookup"])
    #expect(runner.records.first?.resultJSON.contains("E7") == true)
    #expect(runner.records.first?.status == .done)
  }

  @Test("Stop while the first call awaits approval keeps its denied record")
  func stopDuringApprovalKeepsDeniedRecord() async throws {
    let provider = ScriptedProvider([
      [
        .functionCall(name: "remember_about_user", args: ["fact": "x"], thoughtSignature: nil),
        .functionCall(name: "fake_create", args: [:], thoughtSignature: nil),
      ],
      [.textDelta("never")],
    ])
    var remembered = false
    var ranSecond = false
    let runner = makeRunner(
      provider,
      extraTools: ["remember_about_user", "fake_create"],
      handlers: [
        "remember_about_user": { _ in
          remembered = true
          return ChatToolOutcome(response: ["ok": true])
        },
        "fake_create": { _ in
          ranSecond = true
          return ChatToolOutcome(response: ["id": "E8"])
        },
      ],
      approve: { _, _, _, _ in
        withUnsafeCurrentTask { $0?.cancel() }
        return false
      })
    let task = Task { @MainActor in
      try await runner.run(contents: [["role": "user", "parts": [["text": "go"]]]])
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(runner.records.count == 1)
    #expect(runner.records.first?.name == "remember_about_user")
    #expect(runner.records.first?.status == .denied)
    #expect(!remembered)
    #expect(!ranSecond)
  }

  @Test("A full multi-call round records every call once, in call order")
  func fullMultiCallRoundRecordsEachCallOnce() async throws {
    let provider = ScriptedProvider([
      [
        .functionCall(name: "fake_lookup", args: ["q": "x"], thoughtSignature: nil),
        .functionCall(name: "fake_create", args: ["title": "B"], thoughtSignature: nil),
      ],
      [.textDelta("Done.")],
    ])
    let runner = makeRunner(
      provider,
      extraTools: ["fake_create"],
      handlers: [
        "fake_lookup": { _ in ChatToolOutcome(response: ["id": "E7"]) },
        "fake_create": { _ in ChatToolOutcome(response: ["id": "E8"]) },
      ])
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "both"]]]])
    #expect(result.records.map(\.name) == ["fake_lookup", "fake_create"])
    #expect(result.records == runner.records)
  }

  @Test("A weak-model switch request throws and the configuration tool never runs")
  func configGuardSwitchModelThrows() async throws {
    let name = ChatToolRegistry.updateInstructionsToolName
    let provider = ScriptedProvider([
      [.functionCall(name: name, args: ["text": "x"], thoughtSignature: nil)],
      [.textDelta("never")],
    ])
    var ran = false
    let runner = makeRunner(
      provider,
      extraTools: [name],
      handlers: [name: { _ in ran = true; return ChatToolOutcome(response: ["ok": true]) }],
      configGuard: { _ in .switchModel(.gemini4Neon) })
    do {
      _ = try await runner.run(contents: [["role": "user", "parts": [["text": "change it"]]]])
      Issue.record("expected ChatTurnSwitchModelRequested")
    } catch let error as ChatTurnSwitchModelRequested {
      #expect(error.model == .gemini4Neon)
    }
    #expect(!ran)
    #expect(runner.records.isEmpty)
  }

  @Test("The config guard is asked once per turn when it answers proceed")
  func configGuardAskedOncePerTurn() async throws {
    let name = ChatToolRegistry.updateInstructionsToolName
    let provider = ScriptedProvider([
      [
        .functionCall(name: name, args: ["text": "a"], thoughtSignature: nil),
        .functionCall(name: name, args: ["text": "b"], thoughtSignature: nil),
      ],
      [.textDelta("Done.")],
    ])
    var asked = 0
    var ranCount = 0
    let runner = makeRunner(
      provider,
      extraTools: [name],
      handlers: [name: { _ in ranCount += 1; return ChatToolOutcome(response: ["ok": true]) }],
      configGuard: { _ in asked += 1; return .proceed })
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "go"]]]])
    #expect(asked == 1)
    #expect(ranCount == 2)
    #expect(result.text == "Done.")
  }

  @Test("A Gemini model turn is echoed verbatim and function responses keep call ids")
  func geminiModelTurnEchoedVerbatim() async throws {
    let modelParts: [[String: Any]] = [
      ["text": "Checking three.", "thoughtSignature": "sig-text"],
      ["functionCall": ["name": "fake_lookup", "args": ["q": "1"], "id": "a"]],
      ["functionCall": ["name": "fake_lookup", "args": ["q": "2"], "id": "b"]],
      ["functionCall": ["name": "fake_lookup", "args": ["q": "3"], "id": "c"]],
    ]
    let provider = ScriptedProvider([
      [
        .textDelta("Checking three."),
        .modelTurn(parts: modelParts),
        .functionCall(name: "fake_lookup", args: ["q": "1"], thoughtSignature: nil),
        .functionCall(name: "fake_lookup", args: ["q": "2"], thoughtSignature: nil),
        .functionCall(name: "fake_lookup", args: ["q": "3"], thoughtSignature: nil),
        .finished(sources: [], supports: [], finishReason: "STOP"),
      ],
      [.textDelta("All three are in.")],
    ])
    let runner = makeRunner(provider, handlers: [
      "fake_lookup": { _ in ChatToolOutcome(response: ["ok": true]) }
    ])
    let result = try await runner.run(contents: [["role": "user", "parts": [["text": "go"]]]])

    #expect(result.text.contains("Checking three."))
    #expect(result.text.contains("All three are in."))
    let second = provider.requests[1].contents
    let echoed = (second[1]["parts"] as? [[String: Any]]) ?? []
    #expect(NSArray(array: echoed).isEqual(modelParts))
    let responses = (second[2]["parts"] as? [[String: Any]]) ?? []
    #expect(responses.count == 3)
    let ids = responses.map { ($0["functionResponse"] as? [String: Any])?["id"] as? String }
    #expect(ids == ["a", "b", "c"])
  }

  @Test("Every round of one turn gets the same system instruction")
  func systemInstructionIsStableAcrossRounds() async throws {
    let provider = ScriptedProvider([
      [.functionCall(name: "fake_lookup", args: ["q": "x"], thoughtSignature: nil)],
      [.textDelta("Found it.")],
    ])
    var calls = 0
    let runner = makeRunner(
      provider,
      handlers: ["fake_lookup": { _ in ChatToolOutcome(response: ["ok": true]) }],
      systemInstruction: {
        calls += 1
        return ["parts": [["text": "sys-\(calls)"]]]
      })
    _ = try await runner.run(contents: [["role": "user", "parts": [["text": "find"]]]])

    #expect(provider.requests.count == 2)
    #expect(calls == 1)
    let first = provider.systemInstructions[0]?["parts"] as? [[String: Any]]
    let second = provider.systemInstructions[1]?["parts"] as? [[String: Any]]
    #expect(first?.first?["text"] as? String == "sys-1")
    #expect(second?.first?["text"] as? String == "sys-1")
  }
}
