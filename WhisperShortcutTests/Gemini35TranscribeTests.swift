import Foundation
import Testing
@testable import WhisperShortcut_AppStore

@Suite("Gemini 3.5 Transcribe replaces 3.8 Flash for dictation")
@MainActor
struct Gemini35TranscribeTests {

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
  "modelVersion": "gemini-3.5-transcribe",
  "responseId": "SKIOa8yDN7TmnsEPp8TEqAg"
}
"""#

  @Test("Dictation offers 3.5 Transcribe and no longer 3.8 Flash")
  func selectableForDictation() {
    let selectable = TranscriptionModel.selectableForDictation(offlineMode: false)
    #expect(selectable.contains(.gemini35Transcribe))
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
  }

  @Test("The Gemini replacement for a keyless slot is 3.5 Transcribe")
  func reconcilerReplacement() {
    #expect(
      ModelSelectionReconciler.transcriptionReplacement(for: .gemini) == .gemini35Transcribe)
  }

  @Test("Dictate Prompt and Chat keep sending gemini-3.8-flash")
  func promptModelStillMapsTo38Flash() {
    #expect(PromptModel.gemini38Flash.asTranscriptionModel == .gemini38Flash)
    #expect(PromptModel.gemini38Flash.asTranscriptionModel?.rawValue == "gemini-3.8-flash")
    #expect(
      PromptModel.migrateLegacyPromptRawValue("gemini-3.8-flash") == "gemini-3.8-flash")
  }

  @Test("3.5 Transcribe is a Google model, takes no system prompt and targets its own endpoint")
  func modelTraits() {
    let model = TranscriptionModel.gemini35Transcribe
    #expect(model.provider == .google)
    #expect(model.isGemini)
    #expect(!model.honorsSystemPrompt)
    #expect(model.systemPromptIgnoredReason != nil)
    #expect(
      model.apiEndpoint
        == "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-transcribe:generateContent"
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

  @Test("A response without audioTranscription yields an empty transcript")
  func emptyWithoutTranscription() throws {
    let json = #"{"candidates":[{"content":{"parts":[{"text":"x"}]}}]}"#
    let response = try JSONDecoder().decode(GeminiResponse.self, from: Data(json.utf8))
    #expect(response.audioTranscriptionText.isEmpty)
  }
}
