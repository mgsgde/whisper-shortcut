import Testing
import Foundation
@testable import WhisperShortcut_AppStore

/// Live roundtrip against every LLM provider. The cheapest model in each
/// family is asked to reply with a single word; the test passes if any
/// non-empty text comes back. Catches: broken auth, request-shape drift,
/// structured-output parsing regressions, and silent provider API changes —
/// the failure modes that otherwise only surface in production.
///
/// A test is skipped when its provider's key is missing, so a single-provider
/// user doesn't see red for providers they don't use. Keys resolve from
/// environment variables first (`WHISPERSHORTCUT_GOOGLE_API_KEY`/`GOOGLE_API_KEY`,
/// `WHISPERSHORTCUT_XAI_API_KEY`/`XAI_API_KEY`, `WHISPERSHORTCUT_OPENAI_API_KEY`/
/// `OPENAI_API_KEY`), set in the test plan's Environment Variables or on the
/// xcodebuild command line, falling back to the Keychain — env injection avoids
/// the macOS Keychain ACL prompt that the `xctest` binary would otherwise
/// trigger on every run.
@Suite("LLM provider roundtrip (live)", .serialized, .tags(.liveNetwork), .enabled(if: !TestRun.isHermetic))
struct LLMProviderRoundtripTests {

    private static let prompt = "Reply with exactly the word: pong"

    /// Runs a live chat roundtrip and asserts a non-empty reply, but treats a provider quota or
    /// rate-limit answer as "not run" rather than a failure, same as
    /// `TranscriptionRoundtripTests.expectTranscript`.
    private static func expectReply(
        _ label: String,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ generate: () async throws -> String
    ) async throws {
        do {
            let reply = try await generate()
            #expect(!reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "\(label) returned an empty reply", sourceLocation: sourceLocation)
        } catch let error as TranscriptionError {
            switch error {
            case .rateLimited, .quotaExceeded, .billingRequired:
                print("SKIP: \(label) roundtrip — provider quota/rate limit (\(error)), not a code failure")
            default:
                throw error
            }
        }
    }

    @Test(
        "Gemini provider returns a non-empty reply",
        .enabled(if: KeychainManager.shared.hasNonEmpty(.google),
                 "No Google API key (env WHISPERSHORTCUT_GOOGLE_API_KEY or Keychain)")
    )
    func gemini() async throws {
        try await Self.expectReply("Gemini") {
            try await GeminiChatProvider.shared.generateText(
                // Track the shipped chat/Dictate Prompt default rather than a pinned tier.
                model: SettingsDefaults.selectedChatModel.rawValue,
                prompt: Self.prompt
            )
        }
    }

    @Test(
        "OpenAI provider returns a non-empty reply",
        .enabled(if: KeychainManager.shared.hasNonEmpty(.openAI),
                 "No OpenAI API key (env WHISPERSHORTCUT_OPENAI_API_KEY or Keychain)")
    )
    func openai() async throws {
        try await Self.expectReply("OpenAI") {
            try await OpenAIChatProvider.shared.generateText(
                model: PromptModel.openaiGPT5Mini.rawValue,
                prompt: Self.prompt
            )
        }
    }

    @Test(
        "Grok provider returns a non-empty reply",
        .enabled(if: KeychainManager.shared.hasNonEmpty(.xai),
                 "No xAI API key (env WHISPERSHORTCUT_XAI_API_KEY or Keychain)")
    )
    func grok() async throws {
        try await Self.expectReply("Grok") {
            try await GrokChatProvider.shared.generateText(
                model: PromptModel.grok43.rawValue,
                prompt: Self.prompt
            )
        }
    }

    @Test(
        "Claude Sonnet 5.6 rewrites a selection in Dictate Prompt",
        .enabled(if: KeychainManager.shared.hasNonEmpty(.anthropic),
                 "No Anthropic API key (env WHISPERSHORTCUT_ANTHROPIC_API_KEY or Keychain)")
    )
    func claudeSonnet56DictatePrompt() async throws {
        // `SpeechService.getPromptModel()` reads this key; restore the developer's pick afterwards.
        let promptKey = UserDefaultsKeys.selectedPromptModel
        let previousPromptModel = UserDefaults.standard.object(forKey: promptKey)
        defer {
            if let previousPromptModel {
                UserDefaults.standard.set(previousPromptModel, forKey: promptKey)
            } else {
                UserDefaults.standard.removeObject(forKey: promptKey)
            }
        }
        UserDefaults.standard.set(PromptModel.claudeSonnet56.rawValue, forKey: promptKey)

        // Offline Mode blocks the Anthropic request (`OfflineModeURLProtocol`); same save/restore
        // as `ChatModelLineupTests`.
        let previousOffline = OfflineMode.isEnabled
        defer { OfflineMode.setEnabled(previousOffline) }
        OfflineMode.setEnabled(false)

        // A typed instruction is a quick action: `performPrompt` skips the speech gate and
        // `validateAudioFileFormat`, and `executePromptWithLocal` uses the text instead of
        // transcribing. Later duration probes catch a missing file and return nil.
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dictate-prompt-unused-\(UUID().uuidString).wav")

        try await Self.expectReply("Claude Sonnet 5.6 Dictate Prompt") {
            let reply = try await SpeechService().executePrompt(
                audioURL: audioURL,
                instruction: "Korrigiere die Rechtschreibung",
                selectedText: "Der Export hengt noch manchmal, wen man zwei Fenster offen hat."
            )
            #expect(reply.contains("hängt"), "reply should correct hengt → hängt: \(reply)")
            #expect(reply.contains("wenn man"), "reply should correct wen man → wenn man: \(reply)")
            #expect(!reply.contains("hengt"), "reply should not keep the misspelling hengt: \(reply)")
            return reply
        }
    }

    private static let warehouseCity = "Reykjavik"

    /// Hard enough that Claude thinks before the first tool call. The tools accept any
    /// `order_id`, so the computed number is not asserted.
    private static let orderCityQuestion =
        "Work out this order number carefully: it is the 7th prime number times 271, plus 104. Look that order up and tell me in which city it is stored."

    private static func carriedThinking(
        _ calls: [(name: String, args: [String: Any], thoughtSignature: String?)]
    ) -> Bool {
        calls.contains { call in
            !AnthropicToolCallEnvelope.decode(call.thoughtSignature).thinking.isEmpty
        }
    }

    private static let orderTools: [LLMToolDeclaration] = [
        LLMToolDeclaration(
            name: "get_order",
            description: "Look up an order and return its warehouse_id.",
            parameters: [
                "type": "object",
                "properties": ["order_id": ["type": "string"]],
                "required": ["order_id"],
            ]),
        LLMToolDeclaration(
            name: "get_warehouse",
            description: "Look up a warehouse and return its city.",
            parameters: [
                "type": "object",
                "properties": ["warehouse_id": ["type": "string"]],
                "required": ["warehouse_id"],
            ]),
    ]

    private static func collectRound(
        model: String,
        contents: [[String: Any]],
        systemInstruction: [String: Any],
        options: ChatRequestOptions
    ) async throws -> (
        text: String,
        calls: [(name: String, args: [String: Any], thoughtSignature: String?)]
    ) {
        var text = ""
        var calls: [(name: String, args: [String: Any], thoughtSignature: String?)] = []
        let stream = AnthropicChatProvider.shared.sendChatStream(
            model: model,
            contents: contents,
            systemInstruction: systemInstruction,
            tools: orderTools,
            options: options)
        for try await event in stream {
            switch event {
            case .textDelta(let delta):
                text += delta
            case .functionCall(let name, let args, let thoughtSignature):
                calls.append((name, args, thoughtSignature))
            default:
                break
            }
        }
        return (text, calls)
    }

    /// History turns matching `ChatAgentRunner.executeToolCalls`: functionCall parts with
    /// thoughtSignature plus narration text, then functionResponse parts.
    private static func toolTurns(
        calls: [(name: String, args: [String: Any], thoughtSignature: String?)],
        narration: String
    ) -> [[String: Any]] {
        var callParts: [[String: Any]] = calls.map { call in
            var part: [String: Any] = ["functionCall": ["name": call.name, "args": call.args]]
            if let sig = call.thoughtSignature { part["thoughtSignature"] = sig }
            return part
        }
        if !narration.isEmpty {
            callParts.insert(["text": narration], at: 0)
        }
        let responseParts: [[String: Any]] = calls.map { call in
            let response: [String: Any]
            switch call.name {
            case "get_order":
                response = ["warehouse_id": "WH-42"]
            case "get_warehouse":
                response = ["city": warehouseCity]
            default:
                response = ["error": "The tool \(call.name) is not available in this conversation."]
            }
            return ["functionResponse": ["name": call.name, "response": response]]
        }
        return [
            ["role": "model", "parts": callParts],
            ["role": "user", "parts": responseParts],
        ]
    }

    @Test(
        "Claude chat tool loop keeps thinking across rounds and a grounded final round",
        .enabled(if: KeychainManager.shared.hasNonEmpty(.anthropic),
                 "No Anthropic API key (env WHISPERSHORTCUT_ANTHROPIC_API_KEY or Keychain)"),
        arguments: [
            PromptModel.claudeSonnet56, .claudeSonnet55, .claudeOpus55, .claudeHaiku55,
        ]
    )
    func claudeChatToolLoop(model: PromptModel) async throws {
        let previousOffline = OfflineMode.isEnabled
        defer { OfflineMode.setEnabled(previousOffline) }
        OfflineMode.setEnabled(false)

        try await Self.expectReply("Claude \(model.displayName) chat tool loop") {
            let system: [String: Any] = [
                "parts": [["text": "Use the declared tools. Do not guess warehouse cities."]],
            ]
            var contents: [[String: Any]] = [
                [
                    "role": "user",
                    "parts": [["text": Self.orderCityQuestion]],
                ],
            ]
            var calledOrder = false
            var calledWarehouse = false
            var rounds = 0
            var finalText = ""
            var finalCalls = 0
            var sawThinking = false

            while rounds < 6 {
                rounds += 1
                let bothCalled = calledOrder && calledWarehouse
                let options = ChatRequestOptions(
                    useGrounding: true,
                    thinkingLevel: .high,
                    disableBuiltInTools: bothCalled,
                    isFinalRound: bothCalled)
                let round = try await Self.collectRound(
                    model: model.rawValue,
                    contents: contents,
                    systemInstruction: system,
                    options: options)
                if Self.carriedThinking(round.calls) { sawThinking = true }
                if bothCalled {
                    finalText = round.text
                    finalCalls = round.calls.count
                    break
                }
                #expect(!round.calls.isEmpty, "round \(rounds) made no tool call")
                for call in round.calls {
                    if call.name == "get_order" { calledOrder = true }
                    if call.name == "get_warehouse" { calledWarehouse = true }
                }
                contents.append(contentsOf: Self.toolTurns(calls: round.calls, narration: round.text))
            }

            if model == .claudeSonnet56 {
                #expect(sawThinking, "no thinking block to replay, the safety net was not exercised")
            } else if !sawThinking {
                print("NOTE: \(model.displayName) returned no thinking block to replay")
            }
            #expect(calledOrder, "get_order was not called")
            #expect(calledWarehouse, "get_warehouse was not called")
            #expect(finalCalls == 0, "final round made a tool call")
            #expect(
                finalText.localizedCaseInsensitiveContains(Self.warehouseCity),
                "final reply should contain the city: \(finalText)")

            contents.append(["role": "model", "parts": [["text": finalText]]])
            contents.append([
                "role": "user",
                "parts": [["text": "Reply with only the city name again."]],
            ])
            let followUp = try await Self.collectRound(
                model: model.rawValue,
                contents: contents,
                systemInstruction: system,
                options: ChatRequestOptions(useGrounding: true, thinkingLevel: .medium))
            #expect(
                followUp.text.localizedCaseInsensitiveContains(Self.warehouseCity),
                "follow-up should contain the city: \(followUp.text)")
            return followUp.text
        }
    }

    @Test(
        "Claude Sonnet 5.6 still completes a tool loop after the system instruction changes",
        .enabled(if: KeychainManager.shared.hasNonEmpty(.anthropic),
                 "No Anthropic API key (env WHISPERSHORTCUT_ANTHROPIC_API_KEY or Keychain)")
    )
    func claudeSonnet56SystemInstructionChangeStillCompletes() async throws {
        let previousOffline = OfflineMode.isEnabled
        defer { OfflineMode.setEnabled(previousOffline) }
        OfflineMode.setEnabled(false)

        try await Self.expectReply("Claude Sonnet 5.6 prefix-mismatch safety net") {
            var contents: [[String: Any]] = [
                [
                    "role": "user",
                    "parts": [["text": Self.orderCityQuestion]],
                ],
            ]
            var rounds = 0
            var lastText = ""
            var calledOrder = false
            var calledWarehouse = false
            var round1CarriedThinking = false

            while rounds < 6 {
                rounds += 1
                let system: [String: Any] = [
                    "parts": [[
                        "text": rounds == 1
                            ? "Use the declared tools. Clock: 12:00."
                            : "Use the declared tools. Clock: 12:01.",
                    ]],
                ]
                let bothCalled = calledOrder && calledWarehouse
                let round = try await Self.collectRound(
                    model: PromptModel.claudeSonnet56.rawValue,
                    contents: contents,
                    systemInstruction: system,
                    options: ChatRequestOptions(
                        useGrounding: true,
                        thinkingLevel: .high,
                        disableBuiltInTools: bothCalled,
                        isFinalRound: bothCalled))
                lastText = round.text
                if rounds == 1 {
                    round1CarriedThinking = Self.carriedThinking(round.calls)
                }
                if bothCalled { break }
                if round.calls.isEmpty { break }
                for call in round.calls {
                    if call.name == "get_order" { calledOrder = true }
                    if call.name == "get_warehouse" { calledWarehouse = true }
                }
                contents.append(contentsOf: Self.toolTurns(calls: round.calls, narration: round.text))
            }

            #expect(
                round1CarriedThinking,
                "no thinking block to replay, the safety net was not exercised")
            #expect(calledOrder, "get_order was not called")
            #expect(calledWarehouse, "get_warehouse was not called")
            #expect(
                lastText.contains(Self.warehouseCity),
                "last reply should contain the city: \(lastText)")
            return lastText
        }
    }
}
