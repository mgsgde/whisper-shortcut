import Foundation
import Testing

@testable import WhisperShortcut_AppStore

@Suite("Dictation only mode")
struct DictationOnlyModeTests {

  /// A throwaway defaults domain so no test touches the real preferences.
  private func makeDefaults() -> UserDefaults {
    let name = "DictationOnlyModeTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  // MARK: - Flag

  @Test("Off by default")
  func defaultsOff() {
    #expect(makeDefaults().bool(forKey: UserDefaultsKeys.dictationOnlyMode) == false)
  }

  @Test("setEnabled writes the key and posts the notification")
  func setEnabledWritesAndPosts() {
    let defaults = makeDefaults()
    let center = NotificationCenter()
    var posted = 0
    let token = center.addObserver(forName: .dictationOnlyModeChanged, object: nil, queue: nil) { _ in
      posted += 1
    }
    defer { center.removeObserver(token) }
    let changed = DictationOnlyMode.setEnabled(
      true, meetingActive: false, recording: false, defaults: defaults, notificationCenter: center)
    #expect(changed)
    #expect(defaults.bool(forKey: UserDefaultsKeys.dictationOnlyMode))
    #expect(posted == 1)
  }

  @Test("setEnabled is refused while a meeting or a recording runs")
  func setEnabledRefusedWhileBusy() {
    for (meeting, recording) in [(true, false), (false, true), (true, true)] {
      let defaults = makeDefaults()
      let center = NotificationCenter()
      var posted = 0
      let token = center.addObserver(forName: .dictationOnlyModeChanged, object: nil, queue: nil) { _ in
        posted += 1
      }
      defer { center.removeObserver(token) }
      let changed = DictationOnlyMode.setEnabled(
        true, meetingActive: meeting, recording: recording, defaults: defaults,
        notificationCenter: center)
      #expect(!changed)
      #expect(defaults.object(forKey: UserDefaultsKeys.dictationOnlyMode) == nil)
      #expect(posted == 0)
    }
  }

  @Test("On then off leaves every other stored key untouched")
  func roundTripLeavesOtherKeys() {
    let defaults = makeDefaults()
    defaults.set("de", forKey: UserDefaultsKeys.whisperLanguage)
    defaults.set("parakeet-ultra", forKey: UserDefaultsKeys.selectedTranscriptionModel)
    defaults.set(true, forKey: UserDefaultsKeys.offlineModeEnabled)
    defaults.set(Data([1, 2, 3]), forKey: "someShortcutBinding")
    let before = defaults.dictionaryRepresentation().filter { $0.key != UserDefaultsKeys.dictationOnlyMode }

    DictationOnlyMode.setEnabled(true, meetingActive: false, recording: false, defaults: defaults)
    DictationOnlyMode.setEnabled(false, meetingActive: false, recording: false, defaults: defaults)

    let after = defaults.dictionaryRepresentation().filter { $0.key != UserDefaultsKeys.dictationOnlyMode }
    #expect(NSDictionary(dictionary: before).isEqual(to: after))
    #expect(defaults.bool(forKey: UserDefaultsKeys.dictationOnlyMode) == false)
  }

  // MARK: - What the mode shows

  @Test("Settings tabs: everything with the mode off, four with it on")
  func tabList() {
    #expect(
      DictationOnlyMode.visibleTabs(SettingsTab.allCases, enabled: false, selectedModelIsCloud: false)
        == SettingsTab.allCases)
    #expect(
      DictationOnlyMode.visibleTabs(SettingsTab.allCases, enabled: true, selectedModelIsCloud: false)
        == [.general, .speechToText, .permissions, .about])
  }

  @Test("A cloud transcription model keeps Accounts visible; an offline model does not")
  func accountsFollowsTranscriptionModel() {
    #expect(
      DictationOnlyMode.visibleTabs(SettingsTab.allCases, enabled: true, selectedModelIsCloud: true)
        == [.general, .accounts, .speechToText, .permissions, .about])
    #expect(
      DictationOnlyMode.visibleTabs(SettingsTab.allCases, enabled: true, selectedModelIsCloud: false)
        == [.general, .speechToText, .permissions, .about])
    #expect(DictationOnlyMode.reachableTab(.accounts, enabled: true, selectedModelIsCloud: true) == .accounts)
    #expect(
      DictationOnlyMode.reachableTab(.accounts, enabled: true, selectedModelIsCloud: false) == .speechToText)
    #expect(
      SettingsTab.SettingsSection.general.tabs(enabled: true, selectedModelIsCloud: true)
        == [.general, .accounts, .permissions])
  }

  @Test("Sidebar sections lose the ones with no tab left")
  func sectionList() {
    #expect(
      SettingsTab.sections(enabled: false, selectedModelIsCloud: false) == SettingsTab.SettingsSection.allCases)
    #expect(
      SettingsTab.sections(enabled: true, selectedModelIsCloud: false) == [.general, .dictation, .more])
    #expect(
      SettingsTab.SettingsSection.general.tabs(enabled: true, selectedModelIsCloud: false)
        == [.general, .permissions])
    #expect(
      SettingsTab.SettingsSection.dictation.tabs(enabled: true, selectedModelIsCloud: false) == [.speechToText])
    #expect(SettingsTab.SettingsSection.more.tabs(enabled: true, selectedModelIsCloud: false) == [.about])
  }

  @Test("Every status-menu row names the tags dictation-only shows and hides")
  func menuRowTags() {
    #expect(StatusMenuRow.dictate.tags == [.dictate])
    #expect(StatusMenuRow.dictateLive.tags == [.liveDictate])
    #expect(StatusMenuRow.addToGlossary.tags == [.addToGlossary])
    #expect(StatusMenuRow.dictatePrompt.tags == [.dictatePrompt])
    #expect(StatusMenuRow.readAloud.tags == [.readAloud])
    #expect(StatusMenuRow.readAloudPrompt.tags == [.readAloudPrompt])
    #expect(StatusMenuRow.screenshot.tags == [.screenshot])
    #expect(StatusMenuRow.liveMeeting.tags == [.liveMeeting])
    #expect(StatusMenuRow.meetingBacklog.tags == [.retryMeetingTranscription, .showMeetingAudio])
    #expect(StatusMenuRow.meetingBacklog.ownsVisibility)
    #expect(StatusMenuRow.chat.tags == [.chat, .improveSetup, .chatSeparator])
    #expect(StatusMenuRow.aiAppProposals.tags == [.aiAppProposals, .aiAppProposalsSeparator])
    #expect(StatusMenuRow.aiAppProposals.ownsVisibility)
    #expect(StatusMenuRow.settings.tags == [.settings])
    #expect(StatusMenuRow.updates.tags == [.updates])
    #expect(StatusMenuRow.quit.tags == [.quit])
    #expect(!StatusMenuRow.dictate.ownsVisibility)
    #expect(StatusMenuRow.allCases.allSatisfy { !$0.tags.isEmpty })
  }

  @Test("Status menu rows: all with the mode off, dictation rows, Microphone, Settings, updates and Quit with it on")
  func menuRows() {
    #expect(DictationOnlyMode.menuRows(enabled: false) == StatusMenuRow.allCases)
    #expect(
      Set(DictationOnlyMode.menuRows(enabled: true))
        == [.dictate, .dictateLive, .addToGlossary, .microphone, .settings, .updates, .quit])
  }

  @Test("Shortcuts: all register with the mode off, only dictation ones and Settings with it on")
  func shortcutList() {
    for slot in ShortcutSlot.allCases {
      #expect(DictationOnlyMode.registersShortcut(slot, enabled: false))
    }
    let registered = Set(ShortcutSlot.allCases.filter {
      DictationOnlyMode.registersShortcut($0, enabled: true)
    })
    #expect(registered == [.dictate, .dictateLive, .addToGlossary, .pasteLastDictation, .openSettings])
  }
}

@Suite("Dictation only defaults")
@MainActor
struct DictationOnlyDefaultsTests {

  private func makeDefaults() -> UserDefaults {
    let name = "DictationOnlyDefaultsTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  private func apply(
    _ defaults: UserDefaults, languages: [String] = ["de-DE"], appleSilicon: Bool = true,
    appStore: Bool = false, offlineCalls: Counter = Counter()
  ) -> DictationOnlyDefaults.Result {
    DictationOnlyDefaults.apply(
      defaults: defaults, preferredLanguages: languages, isAppleSilicon: appleSilicon,
      isAppStore: appStore, switchOfflineOn: { offlineCalls.count += 1 },
      notifySelectionsChanged: {})
  }

  final class Counter { var count = 0 }

  @Test("A pass that writes tells listeners once; a second apply does not")
  func notifiesSelectionsOnce() {
    let defaults = makeDefaults()
    let notes = Counter()
    let first = DictationOnlyDefaults.apply(
      defaults: defaults, preferredLanguages: ["de-DE"], isAppleSilicon: true, isAppStore: false,
      switchOfflineOn: {}, notifySelectionsChanged: { notes.count += 1 })
    #expect(!first.alreadyApplied)
    #expect(notes.count == 1)
    let second = DictationOnlyDefaults.apply(
      defaults: defaults, preferredLanguages: ["de-DE"], isAppleSilicon: true, isAppStore: false,
      switchOfflineOn: {}, notifySelectionsChanged: { notes.count += 1 })
    #expect(second.alreadyApplied)
    #expect(notes.count == 1)
  }

  @Test("Ready checks follow the selected offline model and fall back to the default")
  func offlineModelFollowsSelection() {
    let defaults = makeDefaults()
    #expect(DictationOnlyDefaults.offlineModel(defaults: defaults) == DictationOnlyDefaults.model.offlineModelType)
    defaults.set(TranscriptionModel.openAIGPTTranscribe.rawValue, forKey: UserDefaultsKeys.selectedTranscriptionModel)
    #expect(DictationOnlyDefaults.offlineModel(defaults: defaults) == DictationOnlyDefaults.model.offlineModelType)
    defaults.set(TranscriptionModel.whisperTiny.rawValue, forKey: UserDefaultsKeys.selectedTranscriptionModel)
    #expect(DictationOnlyDefaults.offlineModel(defaults: defaults) == .whisperTiny)
  }

  @Test("Applies Offline Mode, Parakeet, Mac language, Dictate Live and spoken punctuation")
  func appliesAll() {
    let defaults = makeDefaults()
    let offline = Counter()
    let result = apply(defaults, offlineCalls: offline)
    #expect(offline.count == 1)
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "parakeet-ultra")
    #expect(defaults.string(forKey: UserDefaultsKeys.whisperLanguage) == "de")
    #expect(defaults.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.live.rawValue)
    #expect(defaults.string(forKey: UserDefaultsKeys.punctuationMode) == PunctuationMode.spokenOnly.rawValue)
    #expect(defaults.bool(forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied))
    #expect(result == .init(alreadyApplied: false, language: .set(.de), dictateMode: .live))
  }

  @Test("A second call changes nothing, even after the user changed a value")
  func appliesOnce() {
    let defaults = makeDefaults()
    let offline = Counter()
    _ = apply(defaults, offlineCalls: offline)
    defaults.set(DictateMode.dictate.rawValue, forKey: UserDefaultsKeys.dictateMode)
    defaults.set("fr", forKey: UserDefaultsKeys.whisperLanguage)
    defaults.set(PunctuationMode.automatic.rawValue, forKey: UserDefaultsKeys.punctuationMode)
    let result = apply(defaults, offlineCalls: offline)
    #expect(result.alreadyApplied)
    #expect(offline.count == 1)
    #expect(defaults.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.dictate.rawValue)
    #expect(defaults.string(forKey: UserDefaultsKeys.whisperLanguage) == "fr")
    #expect(defaults.string(forKey: UserDefaultsKeys.punctuationMode) == PunctuationMode.automatic.rawValue)
  }

  @Test("An unsupported Mac language is never silently Auto: the caller is told to ask")
  func unsupportedLanguage() {
    let defaults = makeDefaults()
    let result = apply(defaults, languages: ["uk-UA"])
    #expect(result.language == .needsExplicitPick)
    #expect(defaults.string(forKey: UserDefaultsKeys.whisperLanguage) == nil)
    let other = makeDefaults()
    #expect(apply(other, languages: []).language == .needsExplicitPick)
  }

  @Test("An explicit language already chosen is kept")
  func explicitLanguageKept() {
    let defaults = makeDefaults()
    defaults.set("en", forKey: UserDefaultsKeys.whisperLanguage)
    let result = apply(defaults, languages: ["de-DE"])
    #expect(result.language == .kept(.en))
    #expect(defaults.string(forKey: UserDefaultsKeys.whisperLanguage) == "en")
  }

  @Test("The App Store build and Intel Macs get plain Dictate")
  func plainDictateBranches() {
    let appStore = makeDefaults()
    #expect(apply(appStore, appStore: true).dictateMode == .dictate)
    #expect(appStore.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.dictate.rawValue)
    let intel = makeDefaults()
    #expect(apply(intel, appleSilicon: false).dictateMode == .dictate)
    #expect(intel.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.dictate.rawValue)
  }

  // MARK: - Snapshot and restore

  /// A fake Offline switch. Turning it off restores the model snapshot, which is what
  /// `OfflineMode.switchTo(false)` does through the reconciler. The transcription model lives there.
  private func offlineSwitch(_ defaults: UserDefaults, calls: Counter = Counter()) -> @MainActor (Bool) -> Void {
    { enabled in
      calls.count += 1
      if !enabled { ModelSelectionReconciler.restorePreOfflineSelectionsIfNeeded(defaults: defaults) }
      defaults.set(enabled, forKey: UserDefaultsKeys.offlineModeEnabled)
    }
  }

  private func applyWithSwitch(_ defaults: UserDefaults, calls: Counter = Counter()) {
    let toggle = offlineSwitch(defaults, calls: calls)
    _ = DictationOnlyDefaults.apply(
      defaults: defaults, preferredLanguages: ["de-DE"], isAppleSilicon: true, isAppStore: false,
      switchOfflineOn: {
        ModelSelectionReconciler.snapshotPreOfflineSelectionsIfNeeded(defaults: defaults)
        toggle(true)
      }, notifySelectionsChanged: {})
  }

  @Test("Apply then restore gives every key back, absent ones removed")
  func restoreReturnsEveryKey() {
    let defaults = makeDefaults()
    defaults.set("gemini", forKey: UserDefaultsKeys.selectedTranscriptionModel)
    defaults.set(DictateMode.dictate.rawValue, forKey: UserDefaultsKeys.dictateMode)
    // whisperLanguage, punctuationMode and offlineModeEnabled are absent before.
    applyWithSwitch(defaults)
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "parakeet-ultra")
    #expect(defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled))

    let offline = Counter()
    #expect(DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults, calls: offline)))
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "gemini")
    #expect(defaults.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.dictate.rawValue)
    #expect(defaults.object(forKey: UserDefaultsKeys.whisperLanguage) == nil)
    #expect(defaults.object(forKey: UserDefaultsKeys.punctuationMode) == nil)
    #expect(defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled) == false)
    #expect(offline.count == 1)
    #expect(defaults.object(forKey: UserDefaultsKeys.dictationOnlyDefaultsSnapshot) == nil)
    #expect(defaults.object(forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied) == nil)
  }

  @Test("Offline Mode already on before is left alone by restore")
  func restoreKeepsOfflineWhenItWasOn() {
    let defaults = makeDefaults()
    defaults.set(true, forKey: UserDefaultsKeys.offlineModeEnabled)
    applyWithSwitch(defaults)
    let offline = Counter()
    DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults, calls: offline))
    #expect(offline.count == 0)
    #expect(defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled))
  }

  @Test("Restore without a snapshot changes nothing")
  func restoreWithoutSnapshot() {
    let defaults = makeDefaults()
    defaults.set("fr", forKey: UserDefaultsKeys.whisperLanguage)
    defaults.set(true, forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied)
    let offline = Counter()
    #expect(DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults, calls: offline)) == false)
    #expect(defaults.string(forKey: UserDefaultsKeys.whisperLanguage) == "fr")
    #expect(defaults.bool(forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied))
    #expect(offline.count == 0)
  }

  @Test("Applying twice keeps the first snapshot")
  func secondApplyKeepsFirstSnapshot() {
    let defaults = makeDefaults()
    defaults.set("gemini", forKey: UserDefaultsKeys.selectedTranscriptionModel)
    applyWithSwitch(defaults)
    // A second apply is a no-op while the flag is set; even with the flag cleared by hand the
    // existing snapshot must survive.
    defaults.removeObject(forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied)
    applyWithSwitch(defaults)
    DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults))
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "gemini")
  }

  @Test("After a restore, apply applies again")
  func applyAgainAfterRestore() {
    let defaults = makeDefaults()
    applyWithSwitch(defaults)
    DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults))
    let offline = Counter()
    applyWithSwitch(defaults, calls: offline)
    #expect(offline.count == 1)
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "parakeet-ultra")
    #expect(defaults.bool(forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied))
  }

  @Test("The transcription model comes back from the Offline Mode snapshot, not the dictation one")
  func restoreTranscriptionFromOfflineSnapshot() {
    let defaults = makeDefaults()
    defaults.set("gemini", forKey: UserDefaultsKeys.selectedTranscriptionModel)
    defaults.set(DictateMode.dictate.rawValue, forKey: UserDefaultsKeys.dictateMode)
    applyWithSwitch(defaults)
    let stored = defaults.dictionary(forKey: UserDefaultsKeys.dictationOnlyDefaultsSnapshot)
    let present = stored?["present"] as? [String: Any]
    #expect(present?[UserDefaultsKeys.selectedTranscriptionModel] == nil)
    defaults.set("whisper-large", forKey: UserDefaultsKeys.selectedTranscriptionModel)

    let offline = Counter()
    #expect(DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults, calls: offline)))
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "gemini")
    #expect(defaults.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.dictate.rawValue)
    #expect(defaults.object(forKey: UserDefaultsKeys.whisperLanguage) == nil)
    #expect(defaults.object(forKey: UserDefaultsKeys.punctuationMode) == nil)
    #expect(defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled) == false)
    #expect(offline.count == 1)
  }

  @Test("Fn dictation still on after the tour returns to the value from before it")
  func restoreFnWhenStillApplied() {
    let defaults = makeDefaults()
    defaults.set(false, forKey: UserDefaultsKeys.fnKeyDictation)
    applyWithSwitch(defaults)
    defaults.set(true, forKey: UserDefaultsKeys.fnKeyDictation)
    DictationOnlyDefaults.recordApplied(key: UserDefaultsKeys.fnKeyDictation, value: true, defaults: defaults)

    DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults))
    #expect(defaults.bool(forKey: UserDefaultsKeys.fnKeyDictation) == false)
  }

  @Test("Fn the user turned off after the tour stays off")
  func restoreKeepsFnTheUserTurnedOff() {
    let defaults = makeDefaults()
    defaults.set(true, forKey: UserDefaultsKeys.fnKeyDictation)
    applyWithSwitch(defaults)
    defaults.set(true, forKey: UserDefaultsKeys.fnKeyDictation)
    DictationOnlyDefaults.recordApplied(key: UserDefaultsKeys.fnKeyDictation, value: true, defaults: defaults)
    defaults.set(false, forKey: UserDefaultsKeys.fnKeyDictation)

    DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults))
    #expect(defaults.object(forKey: UserDefaultsKeys.fnKeyDictation) as? Bool == false)
  }

  @Test("Offline Mode the user turned off after the tour stays off")
  func restoreKeepsOfflineTheUserTurnedOff() {
    let defaults = makeDefaults()
    applyWithSwitch(defaults)
    defaults.set(false, forKey: UserDefaultsKeys.offlineModeEnabled)
    let offline = Counter()
    DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults, calls: offline))
    #expect(offline.count == 0)
    #expect(defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled) == false)
  }

  @Test("A snapshot without applied restores every key it captured, even ones changed since")
  func oldSnapshotRestoresEverything() {
    let defaults = makeDefaults()
    defaults.set(
      [
        "present": [
          UserDefaultsKeys.selectedTranscriptionModel: "gemini",
          UserDefaultsKeys.dictateMode: DictateMode.dictate.rawValue,
          UserDefaultsKeys.offlineModeEnabled: false,
        ] as [String: Any],
        "absent": [UserDefaultsKeys.whisperLanguage, UserDefaultsKeys.punctuationMode],
      ],
      forKey: UserDefaultsKeys.dictationOnlyDefaultsSnapshot)
    defaults.set(true, forKey: UserDefaultsKeys.dictationOnlyDefaultsApplied)
    defaults.set("parakeet-ultra", forKey: UserDefaultsKeys.selectedTranscriptionModel)
    defaults.set(DictateMode.live.rawValue, forKey: UserDefaultsKeys.dictateMode)
    defaults.set("de", forKey: UserDefaultsKeys.whisperLanguage)
    defaults.set(PunctuationMode.spokenOnly.rawValue, forKey: UserDefaultsKeys.punctuationMode)
    defaults.set(true, forKey: UserDefaultsKeys.offlineModeEnabled)
    defaults.set(true, forKey: UserDefaultsKeys.fnKeyDictation)

    let offline = Counter()
    #expect(DictationOnlyDefaults.restore(defaults: defaults, switchOffline: offlineSwitch(defaults, calls: offline)))
    #expect(defaults.string(forKey: UserDefaultsKeys.selectedTranscriptionModel) == "gemini")
    #expect(defaults.string(forKey: UserDefaultsKeys.dictateMode) == DictateMode.dictate.rawValue)
    #expect(defaults.object(forKey: UserDefaultsKeys.whisperLanguage) == nil)
    #expect(defaults.object(forKey: UserDefaultsKeys.punctuationMode) == nil)
    #expect(defaults.bool(forKey: UserDefaultsKeys.offlineModeEnabled) == false)
    #expect(offline.count == 1)
    // Fn was not in this snapshot, so the user's value stays.
    #expect(defaults.bool(forKey: UserDefaultsKeys.fnKeyDictation))
  }
}

@Suite("Dictation only MCP")
struct DictationOnlyMCPLifecycleTests {

  @Test("Turning the mode on stops MCP; turning it off starts it")
  func mcpFollowsMode() {
    var stoppedServer = 0
    var stoppedWindows = 0
    var startedServer = 0
    var startedWindows = 0
    func apply(_ enabled: Bool) {
      DictationOnlyMCPLifecycle.apply(
        modeEnabled: enabled,
        stopServer: { stoppedServer += 1 },
        stopProposalWindows: { stoppedWindows += 1 },
        startServer: { startedServer += 1 },
        startProposalWindows: { startedWindows += 1 })
    }
    apply(true)
    #expect(stoppedServer == 1)
    #expect(stoppedWindows == 1)
    #expect(startedServer == 0)
    #expect(startedWindows == 0)
    apply(false)
    #expect(stoppedServer == 1)
    #expect(stoppedWindows == 1)
    #expect(startedServer == 1)
    #expect(startedWindows == 1)
  }

  @MainActor
  @Test("Proposal windows can start again after stop")
  func proposalWindowsRestart() {
    let windows = MCPProposalWindows()
    defer { windows.stop() }
    #expect(!windows.isStarted)
    windows.start()
    #expect(windows.isStarted)
    windows.start()
    #expect(windows.isStarted)
    windows.stop()
    #expect(!windows.isStarted)
    windows.stop()
    windows.start()
    #expect(windows.isStarted)
  }
}
