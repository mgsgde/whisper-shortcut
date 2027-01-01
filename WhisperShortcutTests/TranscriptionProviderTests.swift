import Testing
import Foundation
@testable import WhisperShortcut_AppStore

/// Pins the model → provider mapping that the Dictate grid groups by.
///
/// Adding a case to `TranscriptionModel` breaks the `provider` switch at compile time, which is the
/// protection that matters. What compiles fine is a *wrong* assignment — a new router landing in
/// `.direct` would silently reintroduce exactly the confusion the grouping exists to remove, so the
/// group membership is asserted explicitly rather than derived.
@Suite("Transcription provider")
struct TranscriptionProviderTests {

  @Test("Gemini 3.1 Pro is never offered as a dictation choice, and persisted picks migrate away")
  func proIsNotSelectableForDictation() {
    // It returns nothing at all for short audio (2026-08-03 measurement; see isSelectableForDictation),
    // and the app waits 300 s before giving up — so it must not reach a picker.
    #expect(!TranscriptionModel.gemini31Pro.isSelectableForDictation)
    #expect(!TranscriptionModel.selectableForDictation.contains(.gemini31Pro))

    // Everything else stays offerable, except the two Whisper sizes turbo supersedes (hidden unless on
    // disk), Qwen3-ASR (offered only on machines with enough RAM), gpt-4o-transcribe and
    // gpt-4o-mini-transcribe (hidden, forwarded to gpt-transcribe) and gemini-3.8-flash (hidden,
    // forwarded to gemini-3.1-flash-lite), so the count is an exclusion set.
    let hidden = Set(
      TranscriptionModel.allCases.filter { !$0.isSelectableForDictation })
    #expect(
      hidden.subtracting([
        .whisperMedium, .whisperLarge, .qwen3ASR, .cohereTranscribe2, .cohereTranscribe2Nano,
      ])
        == [.geminiHelium, .gemini4Neon, .gemini31Pro, .gemini38Flash, .openAIGPT4oTranscribe, .openAIGPT4oMiniTranscribe])
    #expect(TranscriptionModel.qwen3ASR.isSelectableForDictation == Qwen3ModelType.asr.isOfferable)
    #expect(TranscriptionModel.cohereTranscribe2.isSelectableForDictation == CohereModelType.transcribe2.isOfferable)
    #expect(
      TranscriptionModel.cohereTranscribe2Nano.isSelectableForDictation
        == CohereModelType.nano.isOfferable)
    #expect(!TranscriptionModel.selectableForDictation.contains(.whisperMedium))
    #expect(!TranscriptionModel.selectableForDictation.contains(.whisperLarge))
    // Turbo replaces them and is offered whether or not it is downloaded.
    #expect(TranscriptionModel.selectableForDictation.contains(.whisperLargeTurbo))

    // Both Pro slugs land on the working default, so no one is left stuck on it.
    for slug in ["gemini-3.1-pro-preview", "gemini-3-pro-preview"] {
      #expect(
        TranscriptionModel.migrateLegacyTranscriptionRawValue(slug)
          == TranscriptionModel.gemini31FlashLite.rawValue, "\(slug)")
    }

    // The case itself must stay: PromptModel.asTranscriptionModel resolves the Gemini endpoint
    // through it for Dictate Prompt and the Writing Style profile.
    #expect(PromptModel.gemini31Pro.asTranscriptionModel == .gemini31Pro)
    #expect(TranscriptionModel.gemini31Pro.apiEndpoint.contains("gemini-3.1-pro-preview"))
    #expect(!TranscriptionModel.geminiHelium.isSelectableForDictation)
    #expect(PromptModel.geminiHelium.asTranscriptionModel == .geminiHelium)
    #expect(TranscriptionModel.geminiHelium.apiEndpoint.contains("gemini-helium"))
    #expect(
      TranscriptionModel.migrateLegacyTranscriptionRawValue("gemini-4-hydrogen")
        == TranscriptionModel.gemini31FlashLite.rawValue)
    #expect(
      TranscriptionModel.migrateLegacyTranscriptionRawValue("gemini-3.5-transcribe")
        == TranscriptionModel.geminiTranscribe1.rawValue)
    #expect(
      TranscriptionModel.migrateLegacyTranscriptionRawValue("openai-gpt-4o-mini-transcribe")
        == TranscriptionModel.openAIGPTTranscribe.rawValue)
    #expect(!TranscriptionModel.gemini4Neon.isSelectableForDictation)
    #expect(PromptModel.gemini4Neon.asTranscriptionModel == .gemini4Neon)
    #expect(TranscriptionModel.gemini4Neon.apiEndpoint.contains("gemini-4-neon"))
  }

  @Test("Routed contains exactly the entries that are not themselves models")
  func routedGroupHoldsOnlyRouters() {
    let routed = Set(
      TranscriptionModel.allCases
        .filter { $0.provider.group == .routed })

    #expect(routed == [.openRouterTranscription, .selfHostedTranscription])
  }

  @Test("Every on-device model is offline, and nothing else is")
  func offlineGroupIsOnDeviceOnly() {
    let offline = Set(TranscriptionModel.allCases.filter { $0.provider == .offline })
    #expect(
      offline == [
        .whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLarge, .whisperLargeTurbo,
        .parakeetUltra, .qwen3ASR, .cohereTranscribe2, .cohereTranscribe2Nano,
      ])

    for model in offline {
      #expect(model.provider.group == .offline, "\(model.rawValue)")
    }
  }

  /// `.offline` deliberately returns false from the provider-level check because availability is
  /// per downloaded file — `TranscriptionModel.hasRequiredCredential` special-cases it. If that
  /// special case is ever dropped, every Whisper model silently becomes unselectable.
  @Test("Offline credential checks stay per model, not per provider")
  func offlineCredentialIsPerModel() {
    #expect(TranscriptionProvider.offline.hasCredential == false)
    #expect(
      TranscriptionModel.whisperBase.hasRequiredCredential
        == TranscriptionModel.whisperBase.isOfflineModelAvailable())
  }

  /// "Needs a key" and "needs a download" are different states, and the menu bar / onboarding used
  /// to collapse them: a user who had already selected an offline model was told to add an API key.
  @Test("An undownloaded offline model asks for a download, not for a key")
  func offlineModelDownloadIsNotAKeyProblem() {
    // The reported bug: offline selected, file not on disk.
    #expect(TranscriptionModel.needsOfflineModelDownload(isOffline: true, available: false))
    // Downloaded: ready, no warning at all.
    #expect(!TranscriptionModel.needsOfflineModelDownload(isOffline: true, available: true))
    // A cloud model never asks for a download, whatever the store says.
    #expect(!TranscriptionModel.needsOfflineModelDownload(isOffline: false, available: false))
    #expect(!TranscriptionModel.needsOfflineModelDownload(isOffline: false, available: true))

    // The instance property is that rule over the live store, so the two can never drift apart.
    for model in TranscriptionModel.allCases {
      #expect(
        model.needsOfflineModelDownload
          == TranscriptionModel.needsOfflineModelDownload(
            isOffline: model.isOffline, available: model.isOfflineModelAvailable()),
        "\(model.rawValue)")
      // Exactly the offline models that cannot run yet are the ones asking for a download.
      #expect(
        model.needsOfflineModelDownload == (model.isOffline && !model.hasRequiredCredential),
        "\(model.rawValue)")
    }
  }

  @Test("Only models that act on the dictation prompt claim to, and gpt-transcribe says so")
  func systemPromptApplicabilityIsHonest() {
    // The Settings editor shows one "System prompt" for every model. Two families drop it, and
    // until 2026-08-27 the editor's subtitle named "OpenAI Transcribe" among the models that use
    // it — so anyone dictating with gpt-transcribe kept every filler word while the UI promised
    // they would be removed. Pinned here because the fix lives in a subtitle string, which nothing
    // else would catch.
    #expect(!TranscriptionModel.openAIGPTTranscribe.honorsSystemPrompt)
    // Own servers mostly run Whisper, where a prompt is text to continue, not an instruction.
    #expect(!TranscriptionModel.selfHostedTranscription.honorsSystemPrompt)
    for offline in [TranscriptionModel.whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLarge] {
      #expect(!offline.honorsSystemPrompt, "\(offline.rawValue)")
    }

    // The instructable ones must keep honouring it — this is a two-model-family exception, not a
    // general disclaimer.
    for instructable in [TranscriptionModel.gemini31FlashLite, .gemini38Flash,
                         .openAIGPT4oTranscribe, .openAIGPT4oMiniTranscribe, .xaiTranscribe,
                         .openRouterTranscription] {
      #expect(instructable.honorsSystemPrompt, "\(instructable.rawValue)")
    }

    // A reason exists exactly when the prompt is dropped, so the banner can never render empty or
    // be silently skipped for a model that needs it.
    for model in TranscriptionModel.allCases {
      #expect((model.systemPromptIgnoredReason != nil) == !model.honorsSystemPrompt, "\(model.rawValue)")
    }

    // The wire-level switch in SpeechService keys off this id; if the raw value ever moves, the
    // request builder and this property stop agreeing and the UI starts lying again.
    #expect(TranscriptionModel.openAIGPTTranscribe.openAIAPIModelID == "gpt-transcribe")
  }

}
