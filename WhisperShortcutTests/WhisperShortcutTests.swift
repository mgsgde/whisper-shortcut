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
@Suite("LLM provider roundtrip (live)", .tags(.liveNetwork), .enabled(if: !TestRun.isHermetic))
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
}
