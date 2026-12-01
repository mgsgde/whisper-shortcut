import Foundation
import Testing
@testable import WhisperShortcut_AppStore

/// Decision helpers only — the Keychain / UserDefaults wiring stays out of this suite
/// so CI never touches the login Keychain.
/// `@MainActor` because `ModelSelectionReconciler` is — the helpers below are pure, but they
/// inherit the type's isolation.
@Suite("ModelSelectionReconciler (pure helpers)")
@MainActor
struct ModelSelectionReconcilerTests {

  private let chatCandidates: [PromptModel] = [
    .gemini38Flash, .openaiGPT6Sol, .grok43,
  ]

  private struct PreferredRow: Sendable {
    let hasKey: @Sendable (ChatModelProvider) -> Bool
    let withOpenRouter: Bool
    let expected: PromptModel?
    let label: String
  }

  @Test(
    "Preferred prompt model follows Gemini → OpenAI → Grok, OpenRouter last, nil without a key",
    arguments: [
      PreferredRow(hasKey: { $0 == .gemini }, withOpenRouter: false, expected: .gemini38Flash, label: "Gemini key"),
      PreferredRow(hasKey: { $0 == .openai }, withOpenRouter: false, expected: .openaiGPT6Sol, label: "OpenAI key"),
      PreferredRow(hasKey: { $0 == .grok }, withOpenRouter: false, expected: .grok43, label: "Grok key"),
      // Gemini wins when more than one key is present.
      PreferredRow(
        hasKey: { $0 == .gemini || $0 == .openai }, withOpenRouter: false, expected: .gemini38Flash,
        label: "Gemini wins over OpenAI"),
      // An OpenRouter-only user is moved onto OpenRouter, but only as the last resort.
      PreferredRow(
        hasKey: { $0 == .openRouter }, withOpenRouter: true, expected: .openRouterChat, label: "OpenRouter only"),
      PreferredRow(
        hasKey: { $0 == .openRouter || $0 == .grok }, withOpenRouter: true, expected: .grok43,
        label: "Grok beats OpenRouter"),
      PreferredRow(hasKey: { _ in false }, withOpenRouter: false, expected: nil, label: "no key"),
      // Anthropic is never a substitute — `providerPreference` does not include it.
      PreferredRow(hasKey: { $0 == .anthropic }, withOpenRouter: false, expected: nil, label: "Anthropic only"),
    ])
  private func preferredPrompt(_ row: PreferredRow) {
    let candidates = row.withOpenRouter ? chatCandidates + [.openRouterChat] : chatCandidates
    #expect(
      ModelSelectionReconciler.preferredPromptModel(among: candidates, hasKey: row.hasKey) == row.expected,
      Comment(rawValue: row.label))
  }

  @Test("Falls back to the first candidate of a keyed provider")
  func preferredPromptFallsBackToFirstCandidate() {
    // When the canonical default is in the list, prefer it even if it is not first.
    let withDefault: [PromptModel] = [.openaiGPT5Mini, .openaiGPT6Sol]
    #expect(
      ModelSelectionReconciler.preferredPromptModel(among: withDefault, hasKey: { $0 == .openai })
        == ChatModelProvider.openai.defaultChatModel)
    // When the canonical default is not in the list, take the first of that provider.
    let noDefault: [PromptModel] = [.openaiGPT5Mini]
    #expect(
      ModelSelectionReconciler.preferredPromptModel(among: noDefault, hasKey: { $0 == .openai })
        == .openaiGPT5Mini)
  }

  @Test("A keyed provider is not enough: a model the slot does not offer is replaced")
  func selectionMustBeOneOfTheCandidates() {
    // Users already migrated in v8.48 hold `openrouter-chat` in the Dictate Prompt slot.
    let dictate = PromptModel.dictatePromptCapableModels
    #expect(!dictate.contains(.openRouterChat))
    let allKeyed: (ChatModelProvider) -> Bool = { _ in true }
    #expect(!ModelSelectionReconciler.selectionIsUsable(.openRouterChat, among: dictate, hasKey: allKeyed))
    #expect(ModelSelectionReconciler.selectionIsUsable(.gemini38Flash, among: dictate, hasKey: allKeyed))
    // Candidate but key-less is still unusable.
    #expect(!ModelSelectionReconciler.selectionIsUsable(.gemini38Flash, among: dictate, hasKey: { $0 == .openRouter }))

    // Replacement tiers for the Dictate Prompt slot, in order.
    // 1. preferred: a Gemini key wins; OpenRouter is not a Dictate Prompt candidate.
    #expect(
      ModelSelectionReconciler.preferredPromptModel(among: dictate, hasKey: { $0 == .gemini || $0 == .openRouter })
        == .gemini38Flash)
    // 2. offline fallback for an OpenRouter-only user (Apple Silicon: the MLX default is a candidate).
    let offline = PromptModel.forLocalLLMModel(LocalLLMModelType.defaultModel)
    let openRouterOnly: (ChatModelProvider) -> Bool = { $0 == .openRouter || $0 == .local || $0 == .localMLX }
    #expect(ModelSelectionReconciler.preferredPromptModel(among: dictate, hasKey: openRouterOnly) == nil)
    if dictate.contains(offline) {
      #expect(ModelSelectionReconciler.keylessOfflineModel(among: dictate, hasKey: openRouterOnly) == offline)
    }
  }

  @Test("When preferred and offline both yield nothing, a non-candidate still moves")
  func nonCandidateAlwaysMoves() {
    let fallback = SettingsDefaults.selectedPromptModel
    let customOnly: (ChatModelProvider) -> Bool = { $0 == .customOpenAI || $0 == .local || $0 == .localMLX }
    // Only a custom endpoint is keyed: `providerPreference` skips it and the key blocks the offline pick.
    let dictate = PromptModel.dictatePromptCapableModels
    #expect(ModelSelectionReconciler.preferredPromptModel(among: dictate, hasKey: customOnly) == nil)
    #expect(ModelSelectionReconciler.keylessOfflineModel(among: dictate, hasKey: customOnly) == nil)
    let moved = ModelSelectionReconciler.lastResortReplacement(
      among: dictate, fallback: fallback, hasKey: customOnly)
    #expect(moved == .customOpenAIEndpoint)
    #expect(moved.map { dictate.contains($0) } == true)

    // Intel-like list (no MLX default among the candidates), no keys at all: the factory default.
    let intel: [PromptModel] = [.gemini38Flash, .openaiGPT4oAudio, .localModel]
    #expect(ModelSelectionReconciler.keylessOfflineModel(among: intel, hasKey: { _ in false }) == nil)
    #expect(
      ModelSelectionReconciler.lastResortReplacement(
        among: intel, fallback: .gemini38Flash, hasKey: { $0 == .local }) == .gemini38Flash)
    // A keyed cloud candidate beats the factory default.
    #expect(
      ModelSelectionReconciler.lastResortReplacement(
        among: intel, fallback: .gemini38Flash, hasKey: { $0 == .openai }) == .openaiGPT4oAudio)
    #expect(ModelSelectionReconciler.lastResortReplacement(among: [], fallback: fallback, hasKey: { _ in true }) == nil)
  }

  @Test("Key-less fallback picks the offline MLX default only when no cloud provider has a key")
  func keylessOfflineModelRule() {
    let offline = PromptModel.forLocalLLMModel(LocalLLMModelType.defaultModel)
    let candidates: [PromptModel] = chatCandidates + [.claudeOpus55, .localModel, offline]
    // No key anywhere: offline. The always-"keyed" local server must not count as a cloud key.
    #expect(
      ModelSelectionReconciler.keylessOfflineModel(
        among: candidates, hasKey: { $0 == .local || $0 == .localMLX }) == offline)
    // Any cloud key — including Anthropic, which `preferredPromptModel` never substitutes — wins.
    for provider: ChatModelProvider in [.gemini, .openai, .grok, .anthropic] {
      #expect(
        ModelSelectionReconciler.keylessOfflineModel(among: candidates, hasKey: { $0 == provider })
          == nil)
    }
    // Intel / no MLX in the list: nothing to fall back to.
    #expect(ModelSelectionReconciler.keylessOfflineModel(among: chatCandidates, hasKey: { _ in false }) == nil)
  }

  @Test("Key-less upgrade restores the previous pick, then the preferred default, then any keyed cloud model")
  func keylessUpgradeOrder() {
    let offline = PromptModel.forLocalLLMModel(LocalLLMModelType.defaultModel)
    let candidates: [PromptModel] = chatCandidates + [.gemini31Pro, .claudeOpus55, .localModel, offline]
    // A keychain read that failed at launch: the explicit pick comes back, not the provider default.
    #expect(
      ModelSelectionReconciler.keylessUpgrade(
        previous: .gemini31Pro, among: candidates, hasKey: { $0 == .gemini }) == .gemini31Pro)
    // Previous provider still keyless, another keyed: that provider's default.
    #expect(
      ModelSelectionReconciler.keylessUpgrade(
        previous: .gemini31Pro, among: candidates, hasKey: { $0 == .openai }) == .openaiGPT6Sol)
    // Anthropic is never a `providerPreference` substitute, but a Claude key still ends the fallback.
    #expect(
      ModelSelectionReconciler.keylessUpgrade(
        previous: nil, among: candidates, hasKey: { $0 == .anthropic }) == .claudeOpus55)
    // Still no cloud key (the local server does not count): stay.
    #expect(
      ModelSelectionReconciler.keylessUpgrade(
        previous: .gemini31Pro, among: candidates, hasKey: { $0 == .local || $0 == .localMLX }) == nil)
  }

  @Test("Preferred cloud transcription follows the reconciler, OpenRouter only as last resort")
  func preferredCloudTranscriptionOrder() {
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .gemini })
        == .gemini35Transcribe)
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .openai })
        == .openAIGPTTranscribe)
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .grok })
        == .xaiTranscribe)
    #expect(ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .anthropic }) == nil)
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .openRouter })
        == .openRouterTranscription)
    // Gemini wins when both keys are present — the reconciler's first, not allCases order.
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .gemini || $0 == .openai })
        == .gemini35Transcribe)
    // A chat-only key does not block the only account that can transcribe.
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .anthropic || $0 == .openRouter })
        == .openRouterTranscription)
    #expect(
      ModelSelectionReconciler.preferredCloudTranscription(hasKey: { $0 == .grok || $0 == .openRouter })
        == .xaiTranscribe)
  }

  @Test("Transcription replacement maps each cloud provider and rejects the rest")
  func transcriptionReplacementTable() {
    #expect(
      ModelSelectionReconciler.transcriptionReplacement(for: .gemini)
        == .gemini35Transcribe)
    #expect(
      ModelSelectionReconciler.transcriptionReplacement(for: .openai)
        == .openAIGPTTranscribe)
    #expect(ModelSelectionReconciler.transcriptionReplacement(for: .grok) == .xaiTranscribe)
    for provider: ChatModelProvider in [.local, .localMLX, .customOpenAI, .openRouter, .anthropic] {
      #expect(ModelSelectionReconciler.transcriptionReplacement(for: provider) == nil)
    }
  }

  @Test("Offline transcription prefers a downloaded model, else the accuracy pick")
  func offlineTranscriptionReplacement() {
    #expect(
      ModelSelectionReconciler.offlineTranscriptionReplacement(downloaded: nil)
        == TranscriptionModel.forOfflineModel(OfflineModelType.mostAccurate))
    #expect(
      ModelSelectionReconciler.offlineTranscriptionReplacement(downloaded: .whisperBase)
        == TranscriptionModel.forOfflineModel(.whisperBase))
    #expect(
      ModelSelectionReconciler.offlineTranscriptionReplacement(downloaded: .whisperLargeTurbo)
        == TranscriptionModel.forOfflineModel(.whisperLargeTurbo))
  }

  @Test("A key-less cloud transcription slot falls back to a downloaded offline model, else stays")
  func offlineFallbackTranscriptionRule() {
    // The bug: OpenAI key removed, slot still on GPT Transcribe, turbo on disk.
    #expect(
      ModelSelectionReconciler.offlineFallbackTranscription(available: [.whisperLargeTurbo])
        == TranscriptionModel.forOfflineModel(.whisperLargeTurbo))
    // The most accurate downloaded model wins, not the first one found.
    #expect(
      ModelSelectionReconciler.offlineFallbackTranscription(
        available: [.whisperBase, .whisperLargeTurbo, .whisperTiny])
        == TranscriptionModel.forOfflineModel(.whisperLargeTurbo))
    // Nothing on disk: leave the selection alone rather than point at a download.
    #expect(ModelSelectionReconciler.offlineFallbackTranscription(available: []) == nil)
  }

  @Test("Offline Mode moves the meeting summary and Writing Style slots onto the Dictate Prompt model and back")
  func meetingSummaryOfflineRoundTrip() {
    let suiteName = "ModelSelectionReconcilerTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let summaryKey = UserDefaultsKeys.selectedMeetingSummaryModel
    let improvementKey = UserDefaultsKeys.selectedImprovementModel
    let onDevice = PromptModel.forLocalLLMModel(LocalLLMModelType.defaultModel)
    defaults.set(PromptModel.gemini38Flash.rawValue, forKey: summaryKey)
    defaults.set(PromptModel.openaiGPT6Sol.rawValue, forKey: improvementKey)
    defaults.set(onDevice.rawValue, forKey: UserDefaultsKeys.selectedPromptModel)

    // Offline Mode on: snapshot, then follow Dictate Prompt.
    ModelSelectionReconciler.snapshotPreOfflineSelectionsIfNeeded(defaults: defaults)
    ModelSelectionReconciler.reconcileSlotToDictatePromptModelForOfflineMode(key: summaryKey, defaults: defaults)
    ModelSelectionReconciler.reconcileSlotToDictatePromptModelForOfflineMode(key: improvementKey, defaults: defaults)
    #expect(defaults.string(forKey: summaryKey) == onDevice.rawValue)
    #expect(defaults.string(forKey: improvementKey) == onDevice.rawValue)

    // A second pass while the mode stays on must not overwrite the snapshot.
    ModelSelectionReconciler.snapshotPreOfflineSelectionsIfNeeded(defaults: defaults)

    // Offline Mode off: the cloud choices come back.
    ModelSelectionReconciler.restorePreOfflineSelectionsIfNeeded(defaults: defaults)
    #expect(defaults.string(forKey: summaryKey) == PromptModel.gemini38Flash.rawValue)
    #expect(defaults.string(forKey: improvementKey) == PromptModel.openaiGPT6Sol.rawValue)
  }

  @Test("A snapshot from an older build gets the newer keys merged in and restored")
  func oldSnapshotGainsNewKeys() {
    let suiteName = "ModelSelectionReconcilerTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let summaryKey = UserDefaultsKeys.selectedMeetingSummaryModel
    let improvementKey = UserDefaultsKeys.selectedImprovementModel
    let promptKey = UserDefaultsKeys.selectedPromptModel
    let onDevice = PromptModel.forLocalLLMModel(LocalLLMModelType.defaultModel)
    // Old build: snapshot only knows the prompt slot, which is already on-device.
    defaults.set([promptKey: PromptModel.gemini38Flash.rawValue],
                 forKey: UserDefaultsKeys.offlineModePreOfflineSelections)
    defaults.set(onDevice.rawValue, forKey: promptKey)
    defaults.set(PromptModel.gemini38Flash.rawValue, forKey: summaryKey)
    defaults.set(PromptModel.openaiGPT6Sol.rawValue, forKey: improvementKey)

    ModelSelectionReconciler.snapshotPreOfflineSelectionsIfNeeded(defaults: defaults)
    ModelSelectionReconciler.reconcileSlotToDictatePromptModelForOfflineMode(key: summaryKey, defaults: defaults)
    ModelSelectionReconciler.reconcileSlotToDictatePromptModelForOfflineMode(key: improvementKey, defaults: defaults)
    #expect(defaults.string(forKey: summaryKey) == onDevice.rawValue)

    ModelSelectionReconciler.restorePreOfflineSelectionsIfNeeded(defaults: defaults)
    #expect(defaults.string(forKey: summaryKey) == PromptModel.gemini38Flash.rawValue)
    #expect(defaults.string(forKey: improvementKey) == PromptModel.openaiGPT6Sol.rawValue)
    #expect(defaults.string(forKey: promptKey) == PromptModel.gemini38Flash.rawValue)
  }

  @Test("A stored __unset__ sentinel still removes the key")
  func legacyUnsetSentinelRestores() {
    let suiteName = "ModelSelectionReconcilerTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let key = UserDefaultsKeys.selectedTranscriptionModel
    defaults.set("parakeet-ultra", forKey: key)
    defaults.set(
      [key: "__unset__", UserDefaultsKeys.selectedChatModel: "gemini-3.8-flash"],
      forKey: UserDefaultsKeys.offlineModePreOfflineSelections)
    ModelSelectionReconciler.restorePreOfflineSelectionsIfNeeded(defaults: defaults)
    #expect(defaults.object(forKey: key) == nil)
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedChatModel) == "gemini-3.8-flash")
    #expect(defaults.object(forKey: UserDefaultsKeys.offlineModePreOfflineSelections) == nil)
  }

  @Test("A key that was unset is removed on restore; toggling twice is stable")
  func unsetKeyRemovedOnRestoreAndToggleTwice() {
    let suiteName = "ModelSelectionReconcilerTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let summaryKey = UserDefaultsKeys.selectedMeetingSummaryModel
    let onDevice = PromptModel.forLocalLLMModel(LocalLLMModelType.defaultModel)
    defaults.set(onDevice.rawValue, forKey: UserDefaultsKeys.selectedPromptModel)

    for _ in 0..<2 {
      ModelSelectionReconciler.snapshotPreOfflineSelectionsIfNeeded(defaults: defaults)
      ModelSelectionReconciler.reconcileSlotToDictatePromptModelForOfflineMode(key: summaryKey, defaults: defaults)
      #expect(defaults.string(forKey: summaryKey) == onDevice.rawValue)
      ModelSelectionReconciler.restorePreOfflineSelectionsIfNeeded(defaults: defaults)
      #expect(defaults.object(forKey: summaryKey) == nil)
      #expect(defaults.object(forKey: UserDefaultsKeys.offlineModePreOfflineSelections) == nil)
    }
  }

  @Test("Structured MLX calls refuse to download in Offline Mode")
  func structuredPathBlocksDownloadOffline() {
    #expect(MLXChatProvider.blocksUnattendedDownload(offlineMode: true, isDownloaded: false))
    #expect(!MLXChatProvider.blocksUnattendedDownload(offlineMode: true, isDownloaded: true))
    #expect(!MLXChatProvider.blocksUnattendedDownload(offlineMode: false, isDownloaded: false))
  }

  @Test("Read Aloud leaves the macOS fallback once a keyed cloud model exists")
  func readAloudUpgradeOrder() {
    func upgrade(_ previous: TTSModel?, keyed: Set<String>) -> TTSModel? {
      ModelSelectionReconciler.readAloudUpgrade(previous: previous) { provider in
        switch provider {
        case .gemini: return keyed.contains("gemini")
        case .openai: return keyed.contains("openai")
        case .xai: return keyed.contains("xai")
        case .system: return true
        case .localMLX: return true
        // Own server is not a cloud fallback; usable only with a base URL.
        case .custom: return keyed.contains("custom")
        }
      }
    }
    #expect(upgrade(.gemini38FlashTTS, keyed: ["gemini"]) == .gemini38FlashTTS)
    #expect(upgrade(nil, keyed: ["gemini"]) == .gemini38FlashLiteTTS)
    #expect(upgrade(.gemini38FlashTTS, keyed: ["openai"]) == .openAIRealtimeMiniTTS)
    #expect(upgrade(nil, keyed: ["xai"]) == .grokVoiceTTS)
    #expect(upgrade(.gemini38FlashTTS, keyed: []) == nil)
    #expect(upgrade(.systemMacOS, keyed: ["gemini"]) == .gemini38FlashLiteTTS)
  }

  @Test("Unset meetings key stays unset: it follows dictation, not the factory default")
  func unsetMeetingsKeyIsLeftAlone() {
    let suite = "reconcile-unset-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = UserDefaultsKeys.selectedTranscriptionModelForMeetings
    ModelSelectionReconciler.reconcileTranscription(
      key: key, fallback: SettingsDefaults.selectedTranscriptionModel,
      skipWhenUnset: true, defaults: defaults)
    #expect(defaults.string(forKey: key) == nil)
  }
}
