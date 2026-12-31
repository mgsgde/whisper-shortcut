import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// Opus 5.5 / Sonnet 5.5 think on every request and reject a tool loop whose assistant turn comes
/// back without its thinking blocks (HTTP 400). These pin the round trip through the opaque
/// `thoughtSignature` string that the chat loop carries.
@Suite("Anthropic thinking round-trip")
struct AnthropicMessagesConverterTests {

  private let thinking: [[String: Any]] = [
    ["type": "thinking", "thinking": "", "signature": "sig-abc"],
    ["type": "redacted_thinking", "data": "opaque"],
  ]

  @Test("Envelope round-trips id and thinking; a bare id still decodes")
  func envelopeRoundTrip() {
    let encoded = AnthropicToolCallEnvelope.encode(toolUseId: "toolu_1", thinking: thinking)
    let decoded = AnthropicToolCallEnvelope.decode(encoded)
    #expect(decoded.toolUseId == "toolu_1")
    #expect(decoded.thinking.count == 2)
    #expect(decoded.thinking[0]["signature"] as? String == "sig-abc")

    #expect(AnthropicToolCallEnvelope.encode(toolUseId: "toolu_2", thinking: []) == "toolu_2")
    let legacy = AnthropicToolCallEnvelope.decode("toolu_3")
    #expect(legacy.toolUseId == "toolu_3")
    #expect(legacy.thinking.isEmpty)
  }

  private func toolTurn(signature: String) -> [String: Any] {
    [
      "role": "model",
      "parts": [
        ["text": "Looking that up."],
        ["functionCall": ["name": "get_time", "args": [:] as [String: Any]], "thoughtSignature": signature],
      ],
    ]
  }

  private let toolResult: [String: Any] = [
    "role": "user",
    "parts": [["functionResponse": ["name": "get_time", "response": ["time": "08:00"]]]],
  ]

  @Test("Open tool loop: thinking leads the assistant turn, ids pair with tool_result")
  func openLoopKeepsThinking() {
    let sig = AnthropicToolCallEnvelope.encode(toolUseId: "toolu_1", thinking: thinking)
    let messages = AnthropicMessagesConverter.messages(from: [
      ["role": "user", "parts": [["text": "What time is it?"]]],
      toolTurn(signature: sig),
      toolResult,
    ])
    #expect(messages.count == 3)
    let blocks = messages[1]["content"] as? [[String: Any]] ?? []
    #expect(blocks.map { $0["type"] as? String } == ["thinking", "redacted_thinking", "text", "tool_use"])
    #expect(blocks[3]["id"] as? String == "toolu_1")
    let results = messages[2]["content"] as? [[String: Any]] ?? []
    #expect(results.first?["tool_use_id"] as? String == "toolu_1")
  }

  @Test("Interleaved thinking keeps its position between parallel tool calls")
  func interleavedThinkingKeepsOrder() {
    let layout = [
      AnthropicToolCallEnvelope.thinkingSlot(0), AnthropicToolCallEnvelope.textSlot,
      AnthropicToolCallEnvelope.toolUseSlot("toolu_1"), AnthropicToolCallEnvelope.thinkingSlot(1),
      AnthropicToolCallEnvelope.toolUseSlot("toolu_2"),
    ]
    let sig = AnthropicToolCallEnvelope.encode(toolUseId: "toolu_1", thinking: thinking, layout: layout)
    let turn: [String: Any] = [
      "role": "model",
      "parts": [
        ["text": "Checking both."],
        ["functionCall": ["name": "a", "args": [:] as [String: Any]], "thoughtSignature": sig],
        ["functionCall": ["name": "b", "args": [:] as [String: Any]], "thoughtSignature": "toolu_2"],
      ],
    ]
    let messages = AnthropicMessagesConverter.messages(from: [
      ["role": "user", "parts": [["text": "Go"]]], turn,
    ])
    let blocks = messages[1]["content"] as? [[String: Any]] ?? []
    #expect(blocks.map { $0["type"] as? String }
      == ["thinking", "text", "tool_use", "redacted_thinking", "tool_use"])
    #expect(blocks[4]["id"] as? String == "toolu_2")
  }

  @Test("A web search before a client tool call is replayed in place, verbatim")
  func webSearchBlocksKeepPosition() {
    let preserved: [[String: Any]] = [
      ["type": "thinking", "thinking": "", "signature": "sig-abc"],
      ["type": "server_tool_use", "id": "srvtoolu_1", "name": "web_search", "input": ["query": "q"]],
      ["type": "web_search_tool_result", "tool_use_id": "srvtoolu_1",
       "content": [["type": "web_search_result", "url": "https://a.example", "encrypted_content": "enc"]]],
    ]
    let layout = [
      AnthropicToolCallEnvelope.thinkingSlot(0), AnthropicToolCallEnvelope.textSlot,
      AnthropicToolCallEnvelope.thinkingSlot(1), AnthropicToolCallEnvelope.thinkingSlot(2),
      AnthropicToolCallEnvelope.toolUseSlot("toolu_1"),
    ]
    let sig = AnthropicToolCallEnvelope.encode(toolUseId: "toolu_1", thinking: preserved, layout: layout)
    let messages = AnthropicMessagesConverter.messages(from: [
      ["role": "user", "parts": [["text": "What time is it?"]]],
      toolTurn(signature: sig),
      toolResult,
    ])
    let blocks = messages[1]["content"] as? [[String: Any]] ?? []
    #expect(blocks.map { $0["type"] as? String }
      == ["thinking", "text", "server_tool_use", "web_search_tool_result", "tool_use"])
    let result = blocks[3]["content"] as? [[String: Any]]
    #expect(result?.first?["encrypted_content"] as? String == "enc")
  }

  @Test("Closed tool loop from an earlier question drops its thinking")
  func closedLoopDropsThinking() {
    let sig = AnthropicToolCallEnvelope.encode(toolUseId: "toolu_1", thinking: thinking)
    let messages = AnthropicMessagesConverter.messages(from: [
      ["role": "user", "parts": [["text": "What time is it?"]]],
      toolTurn(signature: sig),
      toolResult,
      ["role": "model", "parts": [["text": "It is 08:00."]]],
      ["role": "user", "parts": [["text": "Thanks. And the date?"]]],
    ])
    let blocks = messages[1]["content"] as? [[String: Any]] ?? []
    #expect(blocks.map { $0["type"] as? String } == ["text", "tool_use"])
    #expect(blocks[1]["id"] as? String == "toolu_1")
  }

  struct FinalRound: Sendable {
    let note: String
    let isFinalRound: Bool
    let toolCount: Int
    /// Nil means `messagesToolChoice` returns nil.
    let choiceType: String?
  }

  @Test(
    "tool_choice none is only the final round when any tool is present, and the body keeps those tools",
    arguments: [
      FinalRound(note: "final round with client tools", isFinalRound: true, toolCount: 3, choiceType: "none"),
      FinalRound(note: "earlier round stays callable", isFinalRound: false, toolCount: 3, choiceType: nil),
      FinalRound(note: "final round without tools", isFinalRound: true, toolCount: 0, choiceType: nil),
    ])
  func finalRoundUsesToolChoiceNone(_ row: FinalRound) throws {
    let choice = AnthropicChatProvider.messagesToolChoice(
      isFinalRound: row.isFinalRound, toolCount: row.toolCount)
    if let choiceType = row.choiceType {
      #expect(choice?["type"] as? String == choiceType, "\(row.note)")
    } else {
      #expect(choice == nil, "\(row.note)")
    }
    guard row.toolCount > 0 else { return }

    let tool = LLMToolDeclaration(
      name: "fake_lookup", description: "Look something up",
      parameters: ["type": "object", "properties": [:] as [String: Any]])
    let contents: [[String: Any]] = [
      ["role": "user", "parts": [["text": "Find it"]]],
    ]
    let body = AnthropicChatProvider.requestBody(
      model: "claude-sonnet-5",
      contents: contents,
      systemInstruction: nil,
      tools: [tool],
      options: ChatRequestOptions(disableBuiltInTools: true, isFinalRound: row.isFinalRound),
      includesWebSearch: false)
    let tools = try #require(body["tools"] as? [[String: Any]])
    #expect(tools.contains { ($0["name"] as? String) == "fake_lookup" }, "\(row.note)")
    if row.isFinalRound {
      let bodyChoice = try #require(body["tool_choice"] as? [String: Any])
      #expect(bodyChoice["type"] as? String == "none", "\(row.note)")
    } else {
      // Dictate Prompt sets disableBuiltInTools on every round. That is not the final round,
      // so the tools stay callable.
      #expect(body["tool_choice"] == nil, "\(row.note)")
    }
  }

  @Test("An echoed Gemini turn with call ids and unknown parts does not throw")
  func skipsUnknownGeminiEchoParts() {
    let contents: [[String: Any]] = [
      ["role": "user", "parts": [["text": "Go"]]],
      [
        "role": "model",
        "parts": [
          ["text": "Checking.", "thoughtSignature": "text-sig"],
          [
            "functionCall": ["name": "gmail_search", "args": ["q": "x"], "id": "a"],
            "thoughtSignature": "sig-a",
          ],
          ["toolCall": ["name": "google_search"]],
          ["mystery": ["kept": true]],
        ],
      ],
      [
        "role": "user",
        "parts": [[
          "functionResponse": [
            "name": "gmail_search",
            "response": ["ok": true],
            "id": "a",
          ],
        ]],
      ],
    ]
    let anthropic = AnthropicMessagesConverter.messages(from: contents)
    #expect(anthropic.count == 3)
    let blocks = anthropic[1]["content"] as? [[String: Any]] ?? []
    #expect(blocks.contains {
      ($0["type"] as? String) == "tool_use" && ($0["name"] as? String) == "gmail_search"
    })
    #expect(blocks.allSatisfy { ($0["type"] as? String) != "toolCall" })

    let openAI = OpenAIChatCompletionsConverter.messages(from: contents)
    #expect(openAI.contains { ($0["role"] as? String) == "assistant" && $0["tool_calls"] != nil })

    let responses = OpenAIResponsesAPIConverter.input(from: contents)
    #expect(responses.contains { ($0["type"] as? String) == "function_call" })
  }

  @Test("Web search stays on for a grounded final round and stays off for Dictate Prompt")
  func shouldIncludeWebSearchByRound() {
    let normal = ChatRequestOptions(useGrounding: true)
    #expect(
      AnthropicChatProvider.shouldIncludeWebSearch(
        options: normal, enabledInSettings: true, rejected: false))

    let final = ChatRequestOptions(
      useGrounding: true, disableBuiltInTools: true, isFinalRound: true)
    #expect(
      AnthropicChatProvider.shouldIncludeWebSearch(
        options: final, enabledInSettings: true, rejected: false))

    let dictatePrompt = ChatRequestOptions(useGrounding: true, disableBuiltInTools: true)
    #expect(
      !AnthropicChatProvider.shouldIncludeWebSearch(
        options: dictatePrompt, enabledInSettings: true, rejected: false))
  }

  @Test("A normal round and the final round send equal tools; the final round sets tool_choice none")
  func finalRoundKeepsToolsAndSetsNone() throws {
    let tool = LLMToolDeclaration(
      name: "fake_lookup", description: "Look something up",
      parameters: ["type": "object", "properties": [:] as [String: Any]])
    let contents: [[String: Any]] = [
      ["role": "user", "parts": [["text": "Find it"]]],
    ]
    func body(isFinal: Bool, tools: [LLMToolDeclaration], search: Bool) -> [String: Any] {
      AnthropicChatProvider.requestBody(
        model: "claude-sonnet-5-6",
        contents: contents,
        systemInstruction: nil,
        tools: tools,
        options: ChatRequestOptions(
          useGrounding: search, disableBuiltInTools: isFinal, isFinalRound: isFinal),
        includesWebSearch: search)
    }

    let normal = body(isFinal: false, tools: [tool], search: true)
    let final = body(isFinal: true, tools: [tool], search: true)
    let normalTools = try #require(normal["tools"] as? [[String: Any]])
    let finalTools = try #require(final["tools"] as? [[String: Any]])
    #expect(NSArray(array: normalTools).isEqual(finalTools))
    #expect(normal["tool_choice"] == nil)
    let finalChoice = try #require(final["tool_choice"] as? [String: Any])
    #expect(finalChoice["type"] as? String == "none")

    let searchOnlyNormal = body(isFinal: false, tools: [], search: true)
    let searchOnlyFinal = body(isFinal: true, tools: [], search: true)
    let searchNormalTools = try #require(searchOnlyNormal["tools"] as? [[String: Any]])
    let searchFinalTools = try #require(searchOnlyFinal["tools"] as? [[String: Any]])
    #expect(NSArray(array: searchNormalTools).isEqual(searchFinalTools))
    #expect(searchOnlyNormal["tool_choice"] == nil)
    let searchFinalChoice = try #require(searchOnlyFinal["tool_choice"] as? [String: Any])
    #expect(searchFinalChoice["type"] as? String == "none")
  }

  @Test("requestBody carries the drop_block thinking safety net")
  func requestBodyCarriesDropBlockThinking() throws {
    let body = AnthropicChatProvider.requestBody(
      model: "claude-sonnet-5-6",
      contents: [["role": "user", "parts": [["text": "Hi"]]]],
      systemInstruction: nil,
      tools: [],
      options: ChatRequestOptions(),
      includesWebSearch: false)
    let thinking = try #require(body["thinking"] as? [String: Any])
    #expect(thinking["type"] as? String == "adaptive")
    let binding = try #require(thinking["block_binding"] as? [String: Any])
    #expect(binding["prefix_mismatch_behavior"] as? String == "drop_block")
  }
}
