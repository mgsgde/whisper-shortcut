import Testing
@testable import WhisperShortcut_AppStore

@Suite("Dictate Prompt speech gate")
struct PromptSpeechGateTests {
  private func applies(
    _ kind: SpeechService.PromptTurnKind = .compose, quickAction: Bool = false,
    local: Bool = false, offline: Bool = false
  ) -> Bool {
    SpeechService.promptSpeechGateApplies(
      turnKind: kind, isQuickAction: quickAction, providerIsLocal: local, offlineMode: offline)
  }

  @Test("Cloud compose and edit turns are gated")
  func cloudTurns() {
    #expect(applies(.compose))
    #expect(applies(.edit))
  }

  @Test("A template turn is not gated")
  func templateTurn() {
    let turn = SpeechService.DictationTemplateTurn(instructions: "Format", displayName: "Praxis")
    #expect(!applies(.template(turn)))
  }

  @Test("Quick action, local model and Offline Mode are not gated")
  func exclusions() {
    #expect(!applies(quickAction: true))
    #expect(!applies(local: true))
    #expect(!applies(offline: true))
  }

  @Test("A press loads Silero only when audio can reach the cloud")
  func pressNeedsSpeechGate() {
    // offlineMode, providerIsLocal, transcriptionIsOffline
    #expect(pressNeeds(false, false, false))
    #expect(pressNeeds(false, false, true))
    #expect(pressNeeds(false, true, false))
    #expect(!pressNeeds(false, true, true))
    #expect(!pressNeeds(true, false, false))
    #expect(!pressNeeds(true, false, true))
    #expect(!pressNeeds(true, true, false))
    #expect(!pressNeeds(true, true, true))
  }

  private func pressNeeds(_ offline: Bool, _ local: Bool, _ transcriptionOffline: Bool) -> Bool {
    SpeechService.promptPressNeedsSpeechGate(
      providerIsLocal: local, transcriptionIsOffline: transcriptionOffline, offlineMode: offline)
  }
}
