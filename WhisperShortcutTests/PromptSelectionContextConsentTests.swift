import Foundation
import Testing
@testable import WhisperShortcut_AppStore

@Suite("Prompt selection context consent")
struct PromptSelectionContextConsentTests {

  @Test("A fresh install with settings off then turned on is covered")
  func freshInstallTurnedOnIsCovered() {
    let defaults = suite()
    PromptSelectionContextConsent.migrateIfNeeded(in: defaults)
    defaults.set(true, forKey: UserDefaultsKeys.promptSendsFocusedFieldText)
    defaults.set(true, forKey: UserDefaultsKeys.screenshotInPromptMode)
    #expect(PromptSelectionContextConsent.coversSelection(.fieldText, in: defaults))
    #expect(PromptSelectionContextConsent.coversSelection(.windowImage, in: defaults))
    #expect(PromptSelectionContextConsent.pendingKinds(in: defaults).isEmpty)
  }

  @Test("An existing user with one setting on is pending for that kind only")
  func existingUserOneSettingPending() {
    let defaults = suite()
    defaults.set(true, forKey: UserDefaultsKeys.promptSendsFocusedFieldText)
    PromptSelectionContextConsent.migrateIfNeeded(in: defaults)
    #expect(!PromptSelectionContextConsent.coversSelection(.fieldText, in: defaults))
    #expect(PromptSelectionContextConsent.coversSelection(.windowImage, in: defaults))
    #expect(PromptSelectionContextConsent.pendingKinds(in: defaults) == [.fieldText])
  }

  @Test("A second migration changes nothing")
  func secondMigrationIsNoOp() {
    let defaults = suite()
    defaults.set(true, forKey: UserDefaultsKeys.screenshotInPromptMode)
    PromptSelectionContextConsent.migrateIfNeeded(in: defaults)
    PromptSelectionContextConsent.grant(.windowImage, in: defaults)
    PromptSelectionContextConsent.migrateIfNeeded(in: defaults)
    #expect(PromptSelectionContextConsent.coversSelection(.windowImage, in: defaults))
    #expect(PromptSelectionContextConsent.pendingKinds(in: defaults).isEmpty)
  }

  @Test("Before migration a kind is not covered")
  func beforeMigrationNotCovered() {
    let defaults = suite()
    defaults.set(true, forKey: UserDefaultsKeys.promptSendsFocusedFieldText)
    #expect(!PromptSelectionContextConsent.coversSelection(.fieldText, in: defaults))
    #expect(!PromptSelectionContextConsent.coversSelection(.windowImage, in: defaults))
  }

  @Test("Grant clears pending for that kind")
  func grantClearsPending() {
    let defaults = suite()
    defaults.set(true, forKey: UserDefaultsKeys.promptSendsFocusedFieldText)
    defaults.set(true, forKey: UserDefaultsKeys.screenshotInPromptMode)
    PromptSelectionContextConsent.migrateIfNeeded(in: defaults)
    PromptSelectionContextConsent.grant(.fieldText, in: defaults)
    #expect(PromptSelectionContextConsent.coversSelection(.fieldText, in: defaults))
    #expect(!PromptSelectionContextConsent.coversSelection(.windowImage, in: defaults))
    #expect(PromptSelectionContextConsent.pendingKinds(in: defaults) == [.windowImage])
  }

  @Test("shouldAsk is true until markAsked, and only while a kind is pending")
  func shouldAskAndMarkAsked() {
    let defaults = suite()
    defaults.set(true, forKey: UserDefaultsKeys.promptSendsFocusedFieldText)
    PromptSelectionContextConsent.migrateIfNeeded(in: defaults)
    #expect(PromptSelectionContextConsent.shouldAsk(in: defaults))
    PromptSelectionContextConsent.markAsked(in: defaults)
    #expect(!PromptSelectionContextConsent.shouldAsk(in: defaults))

    let fresh = suite()
    PromptSelectionContextConsent.migrateIfNeeded(in: fresh)
    #expect(!PromptSelectionContextConsent.shouldAsk(in: fresh))
  }

  private func suite() -> UserDefaults {
    UserDefaults(suiteName: "prompt-selection-consent-\(UUID().uuidString)")!
  }
}
