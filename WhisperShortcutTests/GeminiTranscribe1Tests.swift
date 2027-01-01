import Foundation
import Testing
@testable import WhisperShortcut_AppStore

@Suite("Gemini Transcribe 1 replaces 3.8 Flash for dictation")
@MainActor
struct GeminiTranscribe1Tests {

  /// Real response of one `generateContent` call (2026-12-01, German clip "Hallo, das ist ein
  /// Test."), request body audio only. Note the transcript sits in `audioTranscription.text`.
  private static let fixture = #"""
{
  "candidates": [
    {
      "content": {
        "parts": [
          {
            "text": "Hallo, das ist ein Test.",
            "audioTranscription": {
              "text": "Hallo, das ist ein Test."
            }
          }
        ],
        "role": "model"
      },
      "finishReason": "STOP",
      "index": 0
    }
  ],
  "usageMetadata": {
    "promptTokenCount": 44,
    "candidatesTokenCount": 7,
    "totalTokenCount": 51,
    "promptTokensDetails": [
      {
        "modality": "AUDIO",
        "tokenCount": 44
      }
    ],
    "serviceTier": "standard"
  },
  "modelVersion": "gemini-transcribe-1",
  "responseId": "SKIOa8yDN7TmnsEPp8TEqAg"
}
"""#

  @Test("Dictation offers Gemini Transcribe 1 and no longer 3.8 Flash")
  func selectableForDictation() {
    let selectable = TranscriptionModel.selectableForDictation(offlineMode: false)
    #expect(selectable.contains(.geminiTranscribe1))
    #expect(!selectable.contains(.gemini38Flash))
    #expect(selectable.contains(.gemini31FlashLite))
  }

  @Test("Every stored dictation selection that named 3.8 Flash forwards to 3.1 Flash-Lite")
  func migrationArms() {
    for raw in [
      "gemini-3.8-flash", "gemini-2.5-flash", "gemini-3.6-flash", "gemini-3.7-flash",
      "gemini-3-flash-preview", "gemini-3.5-flash",
    ] {
      #expect(
        TranscriptionModel.migrateLegacyTranscriptionRawValue(raw) == "gemini-3.1-flash-lite",
        "\(raw)")
    }
    // Arms that landed on Flash-Lite stay there.
    #expect(
      TranscriptionModel.migrateLegacyTranscriptionRawValue("gemini-2.5-flash-lite")
        == "gemini-3.1-flash-lite")
    #expect(
      TranscriptionModel.migrateLegacyTranscriptionRawValue("gemini-3.1-pro-preview")
        == "gemini-3.1-flash-lite")
    #expect(
      TranscriptionModel.migrateLegacyTranscriptionRawValue("gemini-3.5-transcribe")
        == "gemini-transcribe-1")
  }

  @Test("The Gemini replacement for a keyless slot is Gemini Transcribe 1")
  func reconcilerReplacement() {
    #expect(
      ModelSelectionReconciler.transcriptionReplacement(for: .gemini) == .geminiTranscribe1)
  }

  @Test("Dictate Prompt and Chat keep sending gemini-3.8-flash")
  func promptModelStillMapsTo38Flash() {
    #expect(PromptModel.gemini38Flash.asTranscriptionModel == .gemini38Flash)
    #expect(PromptModel.gemini38Flash.asTranscriptionModel?.rawValue == "gemini-3.8-flash")
    #expect(
      PromptModel.migrateLegacyPromptRawValue("gemini-3.8-flash") == "gemini-3.8-flash")
  }

  @Test("Gemini Transcribe 1 is a Google model, takes no system prompt and targets its own endpoint")
  func modelTraits() {
    let model = TranscriptionModel.geminiTranscribe1
    #expect(model.provider == .google)
    #expect(model.isGemini)
    #expect(!model.honorsSystemPrompt)
    #expect(model.systemPromptIgnoredReason != nil)
    #expect(
      model.apiEndpoint
        == "https://generativelanguage.googleapis.com/v1beta/models/gemini-transcribe-1:generateContent"
    )
  }

  @Test("The transcript is read from audioTranscription.text, not from text")
  func decodesFixture() throws {
    let response = try JSONDecoder().decode(
      GeminiResponse.self, from: Data(Self.fixture.utf8))
    #expect(response.audioTranscriptionText == "Hallo, das ist ein Test.")
  }

  @Test("Several audioTranscription parts are concatenated and trimmed")
  func concatenatesParts() throws {
    let json = #"""
      {"candidates":[{"content":{"parts":[
        {"audioTranscription":{"text":" Hallo "}},
        {"audioTranscription":{"text":"Welt. "}}]}}]}
      """#
    let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
    #expect(response.audioTranscriptionText == "Hallo Welt.")
  }

  @Test("A missing seam space is inserted after sentence punctuation")
  func insertsSpaceAtSentenceSeams() throws {
    func joined(_ left: String, _ right: String) throws -> String {
      let json = """
        {"candidates":[{"content":{"parts":[
          {"audioTranscription":{"text":"\(left)"}},
          {"audioTranscription":{"text":"\(right)"}}]}}]}
        """
      let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
      return response.audioTranscriptionText
    }
    #expect(try joined("option.", "Please") == "option. Please")
    #expect(try joined("February.", "Kannst") == "February. Kannst")
  }

  @Test("Parts that already carry a space are not given a second one")
  func noDoubleSpaceWhenSeamAlreadySpaced() throws {
    let json = #"""
      {"candidates":[{"content":{"parts":[
        {"audioTranscription":{"text":"option."}},
        {"audioTranscription":{"text":" Please"}}]}}]}
      """#
    let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
    #expect(response.audioTranscriptionText == "option. Please")
  }

  @Test("A part split inside a word is concatenated without a space")
  func noSpaceInsideWord() throws {
    let json = #"""
      {"candidates":[{"content":{"parts":[
        {"audioTranscription":{"text":"hel"}},
        {"audioTranscription":{"text":"lo"}}]}}]}
      """#
    let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
    #expect(response.audioTranscriptionText == "hello")
  }

  @Test("A single audioTranscription part is returned unchanged")
  func singlePart() throws {
    let json = #"""
      {"candidates":[{"content":{"parts":[
        {"audioTranscription":{"text":"Hallo, das ist ein Test."}}]}}]}
      """#
    let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
    #expect(response.audioTranscriptionText == "Hallo, das ist ein Test.")
  }

  @Test("A response without audioTranscription yields an empty transcript")
  func emptyWithoutTranscription() throws {
    let json = #"{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}"#
    let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
    #expect(response.audioTranscriptionText.isEmpty)
  }
}
