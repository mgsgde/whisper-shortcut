import Foundation
import Testing

@testable import WhisperShortcut_AppStore

@Suite("Dictation cleanup")
struct DictationCleanupTests {

  /// Scripted text-model fake. `@unchecked Sendable`: only read inside the one awaited call.
  final class FakeProvider: LLMChatProvider, @unchecked Sendable {
    enum Mode { case reply(String), fail, hang }
    let mode: Mode
    init(_ mode: Mode) { self.mode = mode }

    func sendChatStream(
      model: String, contents: [[String: Any]], systemInstruction: [String: Any]?,
      tools: [LLMToolDeclaration], options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error> {
      let mode = self.mode
      return AsyncThrowingStream { continuation in
        switch mode {
        case .reply(let text):
          continuation.yield(.textDelta(text))
          continuation.finish()
        case .fail:
          continuation.finish(throwing: TranscriptionError.noGoogleAPIKey)
        case .hang:
          break  // never finishes; the deadline must end the call
        }
      }
    }

    func generateStructured(
      model: String, contents: [[String: Any]], systemInstruction: [String: Any]?,
      schema: [String: Any], schemaName: String, thinkingLevel: ThinkingLevel
    ) async throws -> [String: Any] { [:] }
  }

  private let text = "ähm also ich komme um zehn nee um halb elf"

  private func run(_ mode: FakeProvider.Mode, timeout: TimeInterval? = nil) async -> DictationCleanup.Outcome {
    let provider = FakeProvider(mode)
    return await DictationCleanup.clean(
      text, transcriptionModel: .gemini35Transcribe, glossary: [], spokenPunctuationOnly: false,
      timeoutOverride: timeout, hasCredential: { _ in true }, provider: { _ in provider })
  }

  @Test("Cleanup model follows the transcription provider")
  func modelMapping() {
    #expect(DictationCleanup.cleanupModel(for: .gemini35Transcribe) == .gemini35FlashLite)
    #expect(DictationCleanup.cleanupModel(for: .gemini31FlashLite) == .gemini35FlashLite)
    #expect(DictationCleanup.cleanupModel(for: .openAIGPTTranscribe) == .openaiGPT5Mini)
    #expect(DictationCleanup.cleanupModel(for: .xaiTranscribe) == .grok43)
    #expect(DictationCleanup.cleanupModel(for: .whisperSmall) == nil)
    #expect(DictationCleanup.cleanupModel(for: .openRouterTranscription) == nil)
    #expect(DictationCleanup.cleanupModel(for: .selfHostedTranscription) == nil)
  }

  @Test("Gate: empty and 3 words skip, 4 words run")
  func gate() {
    #expect(!DictationCleanup.shouldRun(transcript: ""))
    #expect(!DictationCleanup.shouldRun(transcript: "  \n "))
    #expect(!DictationCleanup.shouldRun(transcript: "eins zwei drei"))
    #expect(DictationCleanup.shouldRun(transcript: "eins zwei drei vier"))
  }

  @Test("Timeout is 2.5 s plus 0.02 s per word")
  func timeoutFormula() {
    #expect(DictationCleanup.timeout(words: 0) == 2.5)
    #expect(abs(DictationCleanup.timeout(words: 100) - 4.5) < 1e-9)
  }

  @Test("Glossary line only when the glossary is not empty")
  func promptGlossary() {
    let without = DictationCleanup.systemPrompt(glossary: [], spokenPunctuationOnly: false)
    #expect(!without.contains("Spelling reference"))
    let with = DictationCleanup.systemPrompt(glossary: ["Wibutler", "Gödde"], spokenPunctuationOnly: false)
    #expect(with.contains("Spelling reference"))
    #expect(with.hasSuffix("Wibutler, Gödde\n- If the transcript is empty or only noise, output nothing."))
  }

  @Test("Spoken-only swaps the grammar bullet")
  func promptSpokenOnly() {
    let normal = DictationCleanup.systemPrompt(glossary: [], spokenPunctuationOnly: false)
    let spoken = DictationCleanup.systemPrompt(glossary: [], spokenPunctuationOnly: true)
    #expect(normal.contains("Fix grammar and punctuation lightly."))
    #expect(!spoken.contains("Fix grammar and punctuation lightly."))
    #expect(spoken.contains("Do not add punctuation that was not spoken."))
  }

  @Test("A reply becomes the cleaned text")
  func cleaned() async {
    let outcome = await run(.reply("  Ich komme um halb elf.  "))
    guard case .cleaned(let out, let model, _) = outcome else {
      Issue.record("expected cleaned, got \(outcome)")
      return
    }
    #expect(out == "Ich komme um halb elf.")
    #expect(model == .gemini35FlashLite)
  }

  @Test("A throwing provider falls back with error")
  func providerError() async {
    guard case .fellBack(let reason, _) = await run(.fail) else {
      Issue.record("expected fellBack")
      return
    }
    #expect(reason == .error)
  }

  @Test("A slow provider falls back with timeout")
  func slowProvider() async {
    guard case .fellBack(let reason, _) = await run(.hang, timeout: 0.1) else {
      Issue.record("expected fellBack")
      return
    }
    #expect(reason == .timeout)
  }

  @Test("Empty output falls back")
  func emptyOutput() async {
    guard case .fellBack(let reason, _) = await run(.reply("  \n")) else {
      Issue.record("expected fellBack")
      return
    }
    #expect(reason == .emptyOutput)
  }

  @Test("An echoed transcript wrapper is stripped")
  func echoedTags() async {
    let outcome = await run(.reply("<transcript>\nIch komme um halb elf.\n</transcript>"))
    guard case .cleaned(let out, _, _) = outcome else {
      Issue.record("expected cleaned, got \(outcome)")
      return
    }
    #expect(out == "Ich komme um halb elf.")
  }

  @Test("Too short and key-less transcripts are skipped without a call")
  func skipped() async {
    let provider = FakeProvider(.fail)
    let short = await DictationCleanup.clean(
      "zu kurz", transcriptionModel: .gemini35Transcribe, glossary: [], spokenPunctuationOnly: false,
      hasCredential: { _ in true }, provider: { _ in provider })
    #expect(short == .skipped("too short"))
    let noKey = await DictationCleanup.clean(
      text, transcriptionModel: .gemini35Transcribe, glossary: [], spokenPunctuationOnly: false,
      hasCredential: { _ in false }, provider: { _ in provider })
    #expect(noKey == .skipped("no key"))
  }

  @Test("The setting is off by default")
  func defaultOff() {
    #expect(SettingsDefaults.dictateCleanupEnabled == false)
    #expect(SettingsData().dictateCleanupEnabled == false)
  }
}
