import AppKit
import Foundation
import SwiftUI
import ServiceManagement

/// ViewModel for centralized Settings state management.
@MainActor
class SettingsViewModel: ObservableObject {
  // MARK: - Published State
  @Published var data = SettingsData()

  /// What is on disk as far as this view model knows: set after a load, after a reconcile reload,
  /// after a focus reload and after a successful save. `saveSettings()` writes only what differs
  /// from it, so a value changed elsewhere since Settings loaded (Chat `/model`, `/pin`, a key
  /// pasted in the Welcome Tour) is not overwritten by this window's stale copy. It is never
  /// assigned from `data` before the save has run.
  private var persisted = SettingsData()

  // MARK: - Initialization
  private var reconcileObserver: NSObjectProtocol?
  private var keyWindowObserver: NSObjectProtocol?
  private var settingsChangedExternallyObserver: NSObjectProtocol?
  private var shortcutRecordingStartedObserver: NSObjectProtocol?
  private var shortcutRecordingStoppedObserver: NSObjectProtocol?
  /// True while a `ShortcutRecorderRow` is mid-capture. A reload from
  /// `.settingsChangedExternally` must not replace its pending value.
  private var isRecordingShortcut = false

  init() {
    loadCurrentSettings()
    // The reconciler may rewrite selections while this window is open (Offline Mode toggled, a
    // key entered). Reload them, or the pickers show the old models and the next save writes them
    // back. Slots only: `loadCurrentSettings` would run the reconciler again.
    reconcileObserver = NotificationCenter.default.addObserver(
      forName: .modelSelectionsReconciled, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        var reloaded = self.data
        for slot in Self.slots { slot.load(&reloaded) }
        self.data = reloaded
        // Mirror the reloaded slot values into `persisted` only — the other fields of `data`
        // may hold unsaved state and must keep differing.
        for slot in Self.slots { slot.load(&self.persisted) }
      }
    }
    // Re-read from disk when the Settings window becomes key, so the pickers show a model chosen
    // in Chat meanwhile. Filtered to the Settings window (this class also backs the Welcome Tour).
    keyWindowObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
    ) { [weak self] note in
      MainActor.assumeIsolated {
        guard let window = note.object as? NSWindow,
              window.delegate is SettingsWindowController
        else { return }
        self?.reloadFromDisk()
      }
    }
    shortcutRecordingStartedObserver = NotificationCenter.default.addObserver(
      forName: .shortcutRecordingStarted, object: nil, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.isRecordingShortcut = true } }
    shortcutRecordingStoppedObserver = NotificationCenter.default.addObserver(
      forName: .shortcutRecordingStopped, object: nil, queue: .main
    ) { [weak self] _ in MainActor.assumeIsolated { self?.isRecordingShortcut = false } }
    // An AI app changed a setting through MCP while this window was open. Reload everything the
    // slots cover, plus shortcuts (not covered by `reloadFromDisk()`, since a mid-recording
    // shortcut must not be clobbered — not a risk here because the recorder posts
    // `.shortcutRecordingStarted` first).
    settingsChangedExternallyObserver = NotificationCenter.default.addObserver(
      forName: .settingsChangedExternally, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.reloadFromDisk()
        if !self.isRecordingShortcut { self.reloadShortcutsFromDisk() }
      }
    }
  }

  deinit {
    if let reconcileObserver { NotificationCenter.default.removeObserver(reconcileObserver) }
    if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver) }
    if let settingsChangedExternallyObserver {
      NotificationCenter.default.removeObserver(settingsChangedExternallyObserver)
    }
    if let shortcutRecordingStartedObserver {
      NotificationCenter.default.removeObserver(shortcutRecordingStartedObserver)
    }
    if let shortcutRecordingStoppedObserver {
      NotificationCenter.default.removeObserver(shortcutRecordingStoppedObserver)
    }
  }

  /// Re-reads the slots and the Google key from disk into both `data` and `persisted`.
  /// Shortcuts are deliberately not re-read: a shortcut recorder may be mid-recording and its
  /// pending value must not be replaced. Does not run the model reconciler.
  func reloadFromDisk() {
    guard !data.isLoading else { return }
    var reloaded = data
    for slot in Self.slots { slot.load(&reloaded) }
    reloaded.googleAPIKey = KeychainManager.shared.get(.google) ?? ""
    data = reloaded
    for slot in Self.slots { slot.load(&persisted) }
    persisted.googleAPIKey = reloaded.googleAPIKey
  }

  /// Re-reads the shortcut half of `data` and `persisted` from `ShortcutConfigManager`. Separate
  /// from `reloadFromDisk()` because most callers of that method must not touch shortcuts (see
  /// its doc comment); only the `.settingsChangedExternally` path wants this, and only when no
  /// recorder is mid-capture.
  private func reloadShortcutsFromDisk() {
    let currentConfig = ShortcutConfigManager.shared.loadConfiguration()
    func apply(to target: inout SettingsData) {
      target.toggleDictation = currentConfig.startRecording.isEnabled ? currentConfig.startRecording : nil
      target.togglePrompting = currentConfig.startPrompting.isEnabled ? currentConfig.startPrompting : nil
      target.openSettings = currentConfig.openSettings.isEnabled ? currentConfig.openSettings : nil
      target.openChat = currentConfig.openChat.isEnabled ? currentConfig.openChat : nil
      target.screenshotCapture = currentConfig.screenshotCapture.isEnabled ? currentConfig.screenshotCapture : nil
      target.readAloud = currentConfig.readAloud.isEnabled ? currentConfig.readAloud : nil
      target.readAloudPrompt = currentConfig.readAloudPrompt.isEnabled ? currentConfig.readAloudPrompt : nil
      target.addToGlossary = currentConfig.addToGlossary.isEnabled ? currentConfig.addToGlossary : nil
      target.liveDictate = currentConfig.liveDictate.isEnabled ? currentConfig.liveDictate : nil
      target.pasteLastDictation = currentConfig.pasteLastDictation.isEnabled ? currentConfig.pasteLastDictation : nil
    }
    apply(to: &data)
    apply(to: &persisted)
  }


  // MARK: - Persisted settings

  /// Every UserDefaults-backed setting, declared once with both halves of its round-trip.
  ///
  /// System prompts are deliberately absent — they live in `UserContext/system-prompts.md`
  /// (see `SystemPromptsStore`), not UserDefaults.
  ///
  /// Internal rather than private so `SettingsSlotRoundTripTests` can drive the real table —
  /// a round-trip test over a copy of the list would lock in nothing.
  static let slots: [SettingsSlot] = [
    // Models. These route through migrating loaders, which forward a renamed or superseded
    // model id to its replacement and persist the rewrite, so a stale selection still appears
    // in the pickers instead of silently falling back to the default.
    //
    // The notice is the one the picker used to post by hand, with the same object and no
    // userInfo. Read Aloud, the Writing Style model and both meeting models never posted one.
    .custom(\.selectedTranscriptionModel,
            load: { TranscriptionModel.loadSelected() },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedTranscriptionModel) },
            onDidChange: { data in
              NotificationCenter.default.post(name: .modelChanged, object: data.selectedTranscriptionModel)
            }),
    .custom(\.selectedPromptModel,
            load: { PromptModel.loadPromptModel(forKey: UserDefaultsKeys.selectedPromptModel,
                                                default: SettingsDefaults.selectedPromptModel) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedPromptModel) },
            onDidChange: { data in
              NotificationCenter.default.post(name: .promptModelChanged, object: data.selectedPromptModel)
            }),
    .custom(\.selectedChatModel,
            load: { PromptModel.loadChatSlotModel(forKey: UserDefaultsKeys.selectedChatModel,
                                                  default: SettingsDefaults.selectedChatModel) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedChatModel) },
            onDidChange: { data in
              NotificationCenter.default.post(name: .promptModelChanged, object: data.selectedChatModel)
            }),
    .custom(\.selectedImprovementModel,
            load: { PromptModel.loadChatSlotModel(forKey: UserDefaultsKeys.selectedImprovementModel,
                                                  default: SettingsDefaults.selectedImprovementModel) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedImprovementModel) }),

    // Whisper language
    .rawValue(\.whisperLanguage, key: UserDefaultsKeys.whisperLanguage,
              default: SettingsDefaults.whisperLanguage),
    .rawValue(\.punctuationMode, key: UserDefaultsKeys.punctuationMode,
              default: SettingsDefaults.punctuationMode),

    // Transcription tuning
    .rawValue(\.transcriptionTemperature, key: UserDefaultsKeys.transcriptionTemperature,
              default: SettingsDefaults.transcriptionTemperature),
    .rawValue(\.transcriptionThinkingEffort, key: UserDefaultsKeys.transcriptionThinkingEffort,
              default: SettingsDefaults.transcriptionThinkingEffort),
    .string(\.openRouterTranscriptionModelID, key: UserDefaultsKeys.openRouterTranscriptionModelID,
            default: SettingsDefaults.openRouterTranscriptionModelID),
    .bool(\.filterKnownWhisperHallucinations,
          key: UserDefaultsKeys.filterKnownWhisperHallucinations,
          default: SettingsDefaults.filterKnownWhisperHallucinations),
    .bool(\.dictateFieldHintEnabled,
          key: UserDefaultsKeys.dictateFieldHintEnabled,
          default: SettingsDefaults.dictateFieldHintEnabled),
    .bool(\.dictateCleanupEnabled,
          key: UserDefaultsKeys.dictateCleanupEnabled,
          default: SettingsDefaults.dictateCleanupEnabled),

    // Notifications
    .bool(\.showPopupNotifications, key: UserDefaultsKeys.showPopupNotifications,
          default: SettingsDefaults.showPopupNotifications),
    .rawValue(\.notificationPosition, key: UserDefaultsKeys.notificationPosition,
              default: SettingsDefaults.notificationPosition),
    .custom(\.notificationDuration,
            load: { NotificationDuration.loadFromUserDefaults(forKey: UserDefaultsKeys.notificationDuration,
                                                              default: SettingsDefaults.notificationDuration) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.notificationDuration) }),
    .custom(\.errorNotificationDuration,
            load: { NotificationDuration.loadFromUserDefaults(forKey: UserDefaultsKeys.errorNotificationDuration,
                                                              default: SettingsDefaults.errorNotificationDuration) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.errorNotificationDuration) }),

    // Recording safeguard (0 = never)
    .custom(\.confirmAboveDuration,
            load: { ConfirmAboveDuration.loadFromUserDefaults() },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.confirmAboveDurationSeconds) }),

    // Dictation behaviour
    .bool(\.autoPasteAfterDictation, key: UserDefaultsKeys.autoPasteAfterDictation,
          default: AutoPasteDefault.effectiveDefault),
    .bool(\.restoreClipboardAfterPaste, key: UserDefaultsKeys.restoreClipboardAfterPaste,
          default: SettingsDefaults.restoreClipboardAfterPaste),
    .bool(\.clearClipboardAfterAutoPaste, key: UserDefaultsKeys.clearClipboardAfterAutoPaste,
          default: SettingsDefaults.clearClipboardAfterAutoPaste),
    .bool(\.fnKeyDictation, key: UserDefaultsKeys.fnKeyDictation,
          default: SettingsDefaults.fnKeyDictation),
    .custom(\.dictateMode,
            load: { DictateMode.loadFromUserDefaults() },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.dictateMode) }),

    // Screenshot. The folder bookmark itself is owned by `ScreenshotSaveLocation` and written
    // when the user picks a folder, so only the toggle round-trips here.
    .bool(\.screenshotInPromptMode, key: UserDefaultsKeys.screenshotInPromptMode,
          default: SettingsDefaults.screenshotInPromptMode),
    .bool(\.promptSendsFocusedFieldText, key: UserDefaultsKeys.promptSendsFocusedFieldText,
          default: SettingsDefaults.promptSendsFocusedFieldText),
    .custom(\.screenshotSaveEnabled,
            load: { ScreenshotSaveLocation.isEnabled },
            save: { UserDefaults.standard.set($0, forKey: UserDefaultsKeys.screenshotSaveEnabled) }),

    // Read Aloud
    .custom(\.readAloudSmartRewriteEnabled,
            load: { ReadAloudPreferences.smartRewriteEnabled },
            save: { UserDefaults.standard.set($0, forKey: UserDefaultsKeys.readAloudSmartRewriteEnabled) }),
    .custom(\.readAloudSpeed,
            load: { ReadAloudPreferences.speed },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.readAloudSpeed) }),
    .custom(\.selectedReadAloudModel,
            load: { TTSModel.loadReadAloudModel(forKey: UserDefaultsKeys.selectedReadAloudModel,
                                                default: SettingsDefaults.readAloudModel) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedReadAloudModel) }),
    // Per-provider Read Aloud voice ("" → that provider's default voice).
    .string(\.readAloudVoiceGemini, key: UserDefaultsKeys.selectedReadAloudVoiceGemini),
    .string(\.readAloudVoiceOpenAI, key: UserDefaultsKeys.selectedReadAloudVoiceOpenAI),
    .string(\.readAloudVoiceXAI, key: UserDefaultsKeys.selectedReadAloudVoiceXAI),
    .string(\.readAloudVoiceSystem, key: UserDefaultsKeys.selectedReadAloudVoiceSystem),
    .string(\.readAloudVoiceCustom, key: UserDefaultsKeys.selectedReadAloudVoiceCustom),

    // Window behaviour
    .bool(\.chatCloseOnFocusLoss, key: UserDefaultsKeys.chatCloseOnFocusLoss,
          default: SettingsDefaults.chatCloseOnFocusLoss),
    .bool(\.settingsCloseOnFocusLoss, key: UserDefaultsKeys.settingsCloseOnFocusLoss,
          default: SettingsDefaults.settingsCloseOnFocusLoss),
    .bool(\.showDockIcon, key: UserDefaultsKeys.showDockIcon,
          default: SettingsDefaults.showDockIcon),

    // Chat appearance. The notice is what makes a long-lived chat window re-render its
    // transcript with the new typeface without being rebuilt.
    .rawValue(\.chatFontDesign, key: UserDefaultsKeys.chatFontDesign,
              default: SettingsDefaults.chatFontDesign,
              onDidChange: { data in
                NotificationCenter.default.post(
                  name: .chatFontDesignChanged, object: data.chatFontDesign)
              }),
    .bool(\.chatFollowNewContent, key: UserDefaultsKeys.chatFollowNewContent,
          default: SettingsDefaults.chatFollowNewContent),

    // Live Meeting
    .custom(\.liveMeetingChunkInterval,
            load: {
              guard let raw = UserDefaults.standard.object(forKey: UserDefaultsKeys.liveMeetingChunkInterval) as? Double,
                    let parsed = LiveMeetingChunkInterval(rawValue: raw)
              else { return SettingsDefaults.liveMeetingChunkInterval }
              return parsed
            },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.liveMeetingChunkInterval) }),
    .bool(\.liveMeetingRecognizeSpeakers, key: UserDefaultsKeys.liveMeetingRecognizeSpeakers,
          default: SettingsDefaults.liveMeetingRecognizeSpeakers),
    .custom(\.liveMeetingSafeguardDuration,
            load: { MeetingSafeguardDuration.loadFromUserDefaults() },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.liveMeetingSafeguardDurationSeconds) }),
    // Routes through the canonical loader so a legacy/renamed meetings value is migrated
    // (a hand-rolled `TranscriptionModel(rawValue:)` here used to skip that and silently
    // fall back to the Dictate model instead of forwarding to the replacement).
    .custom(\.selectedTranscriptionModelForMeetings,
            load: { TranscriptionModel.loadSelectedForMeeting() },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedTranscriptionModelForMeetings) }),
    .custom(\.selectedMeetingSummaryModel,
            load: { PromptModel.loadChatSlotModel(forKey: UserDefaultsKeys.selectedMeetingSummaryModel,
                                                  default: SettingsDefaults.selectedMeetingSummaryModel) },
            save: { UserDefaults.standard.set($0.rawValue, forKey: UserDefaultsKeys.selectedMeetingSummaryModel) }),
    .bool(\.meetingCallDetectionEnabled,
          key: UserDefaultsKeys.meetingCallDetectionEnabled,
          default: SettingsDefaults.meetingCallDetectionEnabled),
  ]

  // MARK: - Data Loading

  private func loadCurrentSettings() {
    // Adapt persisted selections to the keys present before reading them into `data`, so the
    // settings UI shows each feature on a provider the user actually has a key for.
    ModelSelectionReconciler.reconcileAll()

    // Load toggle shortcuts configuration. `nil` in SettingsData means "no
    // shortcut / disabled"; the recorder treats nil as "Not set". A disabled
    // (`isEnabled == false`) persisted shortcut maps to `nil` so the UI
    // doesn't surface a phantom binding.
    let currentConfig = ShortcutConfigManager.shared.loadConfiguration()
    data.toggleDictation = currentConfig.startRecording.isEnabled ? currentConfig.startRecording : nil
    data.togglePrompting = currentConfig.startPrompting.isEnabled ? currentConfig.startPrompting : nil
    data.openSettings = currentConfig.openSettings.isEnabled ? currentConfig.openSettings : nil
    data.openChat = currentConfig.openChat.isEnabled ? currentConfig.openChat : nil
    data.screenshotCapture = currentConfig.screenshotCapture.isEnabled ? currentConfig.screenshotCapture : nil
    data.readAloud = currentConfig.readAloud.isEnabled ? currentConfig.readAloud : nil
    data.readAloudPrompt = currentConfig.readAloudPrompt.isEnabled ? currentConfig.readAloudPrompt : nil
    data.addToGlossary = currentConfig.addToGlossary.isEnabled ? currentConfig.addToGlossary : nil
    data.liveDictate = currentConfig.liveDictate.isEnabled ? currentConfig.liveDictate : nil
    data.pasteLastDictation = currentConfig.pasteLastDictation.isEnabled ? currentConfig.pasteLastDictation : nil

    for slot in Self.slots { slot.load(&data) }

    // Not UserDefaults-backed, so outside the slot table:
    data.screenshotSaveFolderDisplayPath = ScreenshotSaveLocation.displayPath  // display only
    data.googleAPIKey = KeychainManager.shared.get(.google) ?? ""              // Keychain
    data.launchAtLogin = SMAppService.mainApp.status == .enabled               // SMAppService
    persisted = data
  }

  // MARK: - Validation
  func validateSettings() -> String? {
    // Note: Dictate Prompt API key validation is handled at runtime in SpeechService.
    // Transcription model is always allowed to be saved (including Gemini without API key)
    // so state stays consistent; Dictate is disabled at runtime when Gemini is selected and no key is set.

    // Shortcuts are now captured via the recorder (NSEvent) and stored as
    // `ShortcutDefinition?` — no string parsing, no format validation. Only
    // duplicate detection across the enabled set is needed.
    let enabledByLabel = Self.configurableShortcutSlots.compactMap { slot -> (String, ShortcutDefinition)? in
      guard let shortcut = slot.read(data) else { return nil }
      return (slot.label, shortcut)
    }

    let enabledShortcuts = enabledByLabel.map(\.1)
    let uniqueShortcuts = Set(enabledShortcuts)
    if enabledShortcuts.count != uniqueShortcuts.count {
      var shortcutCounts: [ShortcutDefinition: [String]] = [:]
      for (label, shortcut) in enabledByLabel {
        shortcutCounts[shortcut, default: []].append(label)
      }

      let duplicatedShortcuts = shortcutCounts.filter { $0.value.count > 1 }
      if let firstDuplicate = duplicatedShortcuts.first {
        let shortcutDisplay = firstDuplicate.key.displayString
        let conflictingActions = ListFormatter.localizedString(byJoining: firstDuplicate.value)
        return
          String(localized: "Shortcut '\(shortcutDisplay)' is used by both \(conflictingActions). Please use unique shortcuts.")
      }

      return String(localized: "All enabled shortcuts must be different. Please use unique shortcuts.")
    }

    return nil
  }

  // MARK: - Real-time Conflict Detection
  /// Returns the conflicting field + label when `candidate` is already bound to
  /// another slot; `nil` otherwise. Format validation is unnecessary because
  /// the recorder only produces structurally valid `ShortcutDefinition` values.
  func findShortcutConflict(_ candidate: ShortcutDefinition, for field: SettingsFocusField)
    -> ShortcutConflict?
  {
    // Delegates to `ShortcutValidation.conflictingSlot`, the same conflict rule
    // `get_settings`/`update_settings`'s shortcut entries use, so the two surfaces can't drift
    // apart. `excluding` is a label here (this registry has no slot names otherwise); labels are
    // unique across `configurableShortcutSlots`, so excluding by label is equivalent to excluding
    // by field.
    guard let excludingLabel = Self.configurableShortcutSlots.first(where: { $0.field == field })?.label
    else { return nil }
    return appSlotConflict(candidate, excludingLabel: excludingLabel)
      ?? Self.templateKeyConflict(
        candidate, templates: DictationTemplateStore.load(),
        pickerShortcut: DictationTemplateStore.loadPickerShortcut())
  }

  private func appSlotConflict(_ candidate: ShortcutDefinition, excludingLabel: String)
    -> ShortcutConflict?
  {
    let slots: [(name: String, definition: ShortcutDefinition?)] = Self.configurableShortcutSlots.map {
      ($0.label, $0.read(data))
    }
    guard
      let conflictLabel = ShortcutValidation.conflictingSlot(
        key: candidate.key, modifiers: candidate.modifiers, among: slots, excluding: excludingLabel),
      let conflictField = Self.configurableShortcutSlots.first(where: { $0.label == conflictLabel })?.field
    else { return nil }
    return ShortcutConflict(field: conflictField, label: conflictLabel)
  }

  /// The Template key or a template's own key already bound to `candidate`, as a conflict whose
  /// Reassign `clearShortcut(for:)` can clear. App slots are checked by the caller first; between
  /// the two template owners the Template key wins, as in `TemplateShortcuts`. Pure so tests can
  /// call it without touching UserDefaults.
  nonisolated static func templateKeyConflict(
    _ candidate: ShortcutDefinition, templates: [DictationTemplate],
    pickerShortcut: ShortcutDefinition?
  ) -> ShortcutConflict? {
    guard candidate.isEnabled else { return nil }
    if let picker = pickerShortcut, picker.isEnabled, picker.key == candidate.key,
      picker.modifiers == candidate.modifiers, templates.contains(where: \.isUsable)
    {
      return ShortcutConflict(field: .templatePickerShortcut, label: String(localized: "Template"))
    }
    guard
      let owner = templates.first(where: { template in
        guard template.isUsable, let shortcut = template.shortcut, shortcut.isEnabled else { return false }
        return shortcut.key == candidate.key && shortcut.modifiers == candidate.modifiers
      })
    else { return nil }
    return ShortcutConflict(
      field: .templateShortcut(owner.id),
      label: String(localized: "Template “\(owner.displayName)”"))
  }

  /// Used by the recorder's "Reassign" action — clears the conflicting slot
  /// without saving. The recorder's `onChanged` triggers a single `saveSettings`
  /// afterwards that captures both the cleared slot and the new binding.
  func clearShortcut(for field: SettingsFocusField) {
    // Template keys live in the template store, not in `data`; saving it posts
    // `.dictationTemplatesChanged`, which re-registers the hotkeys.
    switch field {
    case .templatePickerShortcut:
      DictationTemplateStore.savePickerShortcut(nil)
      return
    case .templateShortcut(let id):
      var templates = DictationTemplateStore.load()
      if let index = templates.firstIndex(where: { $0.id == id }) {
        templates[index].shortcut = nil
        DictationTemplateStore.save(templates)
      }
      return
    default:
      break
    }
    guard let slot = Self.configurableShortcutSlots.first(where: { $0.field == field }) else {
      assertionFailure("clearShortcut(for:): missing slot for \(field) — add it to configurableShortcutSlots")
      return
    }
    slot.write(&data, nil)
  }

  /// Single registry for user-configurable shortcuts — field, label, and data access
  /// stay in one place so conflict detection, validation, and clear can't drift apart.
  private struct ConfigurableShortcutSlot {
    let field: SettingsFocusField
    let label: String
    let read: (SettingsData) -> ShortcutDefinition?
    let write: (inout SettingsData, ShortcutDefinition?) -> Void
    /// Writes this slot's value into a `ShortcutConfig`, so `saveSettings()` can update one
    /// slot of an on-disk config without rebuilding (and overwriting) the other six.
    let applyToConfig: (inout ShortcutConfig, ShortcutDefinition?) -> Void
  }

  /// `nil` persists as a disabled placeholder using the matching factory default's keycode, so
  /// the stored shape stays stable (shared by `shortcutConfig(from:)` and `applyToConfig`).
  private static func resolvedOrDisabled(_ value: ShortcutDefinition?, factoryDefault: ShortcutDefinition) -> ShortcutDefinition {
    value ?? ShortcutDefinition(key: factoryDefault.key, modifiers: factoryDefault.modifiers, isEnabled: false)
  }

  private static let configurableShortcutSlots: [ConfigurableShortcutSlot] = [
    ConfigurableShortcutSlot(
      field: .toggleDictation, label: String(localized: "Toggle Dictation"),
      read: { $0.toggleDictation }, write: { $0.toggleDictation = $1 },
      applyToConfig: { $0.startRecording = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.startRecording) }),
    ConfigurableShortcutSlot(
      field: .togglePrompting, label: String(localized: "Toggle Dictate Prompt"),
      read: { $0.togglePrompting }, write: { $0.togglePrompting = $1 },
      applyToConfig: { $0.startPrompting = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.startPrompting) }),
    ConfigurableShortcutSlot(
      field: .toggleSettings, label: String(localized: "Toggle Settings"),
      read: { $0.openSettings }, write: { $0.openSettings = $1 },
      applyToConfig: { $0.openSettings = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.openSettings) }),
    ConfigurableShortcutSlot(
      field: .toggleChat, label: String(localized: "Chat"),
      read: { $0.openChat }, write: { $0.openChat = $1 },
      applyToConfig: { $0.openChat = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.openChat) }),
    ConfigurableShortcutSlot(
      field: .screenshotCapture, label: String(localized: "Screenshot to Clipboard"),
      read: { $0.screenshotCapture }, write: { $0.screenshotCapture = $1 },
      applyToConfig: { $0.screenshotCapture = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.screenshotCapture) }),
    ConfigurableShortcutSlot(
      field: .readAloudShortcut, label: String(localized: "Read Aloud"),
      read: { $0.readAloud }, write: { $0.readAloud = $1 },
      applyToConfig: { $0.readAloud = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.readAloud) }),
    ConfigurableShortcutSlot(
      field: .readAloudPromptShortcut, label: String(localized: "Read Aloud Prompt"),
      read: { $0.readAloudPrompt }, write: { $0.readAloudPrompt = $1 },
      applyToConfig: { $0.readAloudPrompt = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.readAloudPrompt) }),
    ConfigurableShortcutSlot(
      field: .addToGlossaryShortcut, label: String(localized: "Add Selection to Glossary"),
      read: { $0.addToGlossary }, write: { $0.addToGlossary = $1 },
      applyToConfig: { $0.addToGlossary = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.addToGlossary) }),
    ConfigurableShortcutSlot(
      field: .liveDictateShortcut, label: String(localized: "Dictate Live"),
      read: { $0.liveDictate }, write: { $0.liveDictate = $1 },
      applyToConfig: { $0.liveDictate = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.liveDictate) }),
    ConfigurableShortcutSlot(
      field: .pasteLastDictationShortcut, label: String(localized: "Paste Last Dictation"),
      read: { $0.pasteLastDictation }, write: { $0.pasteLastDictation = $1 },
      applyToConfig: { $0.pasteLastDictation = resolvedOrDisabled($1, factoryDefault: ShortcutConfig.default.pasteLastDictation) }),
  ]

  /// The shortcut half of `data` as a `ShortcutConfig`. Also used by the onboarding Done step,
  /// which must persist shortcuts without writing every other settings slot.
  static func shortcutConfig(from data: SettingsData) -> ShortcutConfig {
    // Save toggle shortcuts. `nil` in SettingsData means "user cleared this
    // shortcut" — we persist a disabled placeholder using the matching
    // factory default's keycode so the stored shape stays stable.
    func disable(_ template: ShortcutDefinition) -> ShortcutDefinition {
      ShortcutDefinition(key: template.key, modifiers: template.modifiers, isEnabled: false)
    }
    let factory = ShortcutConfig.default
    // Break the assembly into locals — a single 6-way `??`/`disable()` literal pushed the
    // type-checker past its time budget once a 7th shortcut was added.
    let startRecording = data.toggleDictation ?? disable(factory.startRecording)
    let startPrompting = data.togglePrompting ?? disable(factory.startPrompting)
    let openSettings = data.openSettings ?? disable(factory.openSettings)
    let openChat = data.openChat ?? disable(factory.openChat)
    let screenshotCapture = data.screenshotCapture ?? disable(factory.screenshotCapture)
    let readAloud = data.readAloud ?? disable(factory.readAloud)
    let readAloudPrompt = data.readAloudPrompt ?? disable(factory.readAloudPrompt)
    let addToGlossary = data.addToGlossary ?? disable(factory.addToGlossary)
    let liveDictate = data.liveDictate ?? disable(factory.liveDictate)
    let pasteLastDictation = data.pasteLastDictation ?? disable(factory.pasteLastDictation)
    let newConfig = ShortcutConfig(
      startRecording: startRecording,
      startPrompting: startPrompting,
      openSettings: openSettings,
      openChat: openChat,
      screenshotCapture: screenshotCapture,
      readAloud: readAloud,
      addToGlossary: addToGlossary,
      liveDictate: liveDictate,
      pasteLastDictation: pasteLastDictation,
      readAloudPrompt: readAloudPrompt
    )
    return newConfig
  }

  // MARK: - Save Settings
  func saveSettings() async -> String? {
    data.isLoading = true

    // Validate first
    if let error = validateSettings() {
      data.isLoading = false
      // Show error to user instead of just returning it
      showError(error)
      return error
    }

    // Save Google API key. The key field's onChange already persists every edit (including
    // clearing the field) live, so this write is only a safety net for a non-empty value.
    // Never write an empty value here: after a failed Keychain read at load,
    // data.googleAPIKey is "" while the real key is still stored — persisting "" would
    // wipe it.
    // Only what differs from `persisted` is written (see its doc comment).
    var googleKeySaved = true
    if !data.googleAPIKey.isEmpty, data.googleAPIKey != persisted.googleAPIKey,
       !KeychainManager.shared.save(data.googleAPIKey, for: .google)
    {
      googleKeySaved = false
      DebugLogger.logError("SETTINGS: Failed to save Google API key to Keychain")
    }

    // Captured before `persisted` is replaced: after that assignment every slot compares equal
    // and a notice for the change just written would be dropped.
    let changedSlots = SettingsSlot.slotsToSave(Self.slots, data: data, persisted: persisted)
    for slot in changedSlots {
      slot.save(data)
    }

    // Per-slot: load the on-disk config fresh and override only the slots this window actually
    // changed. Rebuilding the whole `ShortcutConfig` from `data` (as before) would silently
    // revert any slot changed on disk since this window loaded — e.g. by an AI app through MCP
    // while this window sat open.
    let changedShortcutSlots = Self.configurableShortcutSlots.filter { $0.read(data) != $0.read(persisted) }
    if !changedShortcutSlots.isEmpty {
      var onDisk = ShortcutConfigManager.shared.loadConfiguration()
      for slot in changedShortcutSlots { slot.applyToConfig(&onDisk, slot.read(data)) }
      ShortcutConfigManager.shared.saveConfiguration(onDisk)
    }

    let previousGoogleKey = persisted.googleAPIKey
    persisted = data
    if !googleKeySaved { persisted.googleAPIKey = previousGoogleKey }
    for slot in changedSlots {
      slot.onDidChange?(data)
    }

    data.isLoading = false

    return nil
  }

  // MARK: - Launch at Login
  func setLaunchAtLogin(_ enabled: Bool) {
    // A test profile must not register a login item on the developer's Mac (TestProfile.swift).
    if TestProfile.isActive {
      DebugLogger.logInfo("LAUNCH: test profile, not touching the login item (requested \(enabled))")
      data.launchAtLogin = enabled
      return
    }
    do {
      if enabled {
        if SMAppService.mainApp.status == .enabled {
          DebugLogger.logInfo("LAUNCH: App is already registered for launch at login")
        } else {
          try SMAppService.mainApp.register()
          DebugLogger.logInfo("LAUNCH: Successfully registered for launch at login")
        }
      } else {
        if SMAppService.mainApp.status == .enabled {
          try SMAppService.mainApp.unregister()
          DebugLogger.logInfo("LAUNCH: Successfully unregistered from launch at login")
        } else {
          DebugLogger.logInfo("LAUNCH: App is already unregistered from launch at login")
        }
      }
      
      // Update state
      data.launchAtLogin = SMAppService.mainApp.status == .enabled
      
    } catch {
      DebugLogger.logError("LAUNCH: Failed to toggle launch at login: \(error.logDescription)")
      // Revert state on error
      data.launchAtLogin = SMAppService.mainApp.status == .enabled
      showError(String(localized: "Failed to update Launch at Login setting: \(SpeechErrorFormatter.formatForUser(error))"))
    }
  }

  // MARK: - Error Handling
  func showError(_ message: String) {
    DebugLogger.logError("SETTINGS-VM-ERROR: \(message)")
    data.errorMessage = message
    data.showAlert = true
    data.isLoading = false
  }

  func clearError() {
    data.showAlert = false
    data.errorMessage = ""
  }

  // MARK: - Feedback
  func openProblemReport() {
    ProblemReport.open(startOnGeneral: true)
  }

  // MARK: - App Store Link
  func copyAppStoreLink() {
    let appStoreURL = "https://apps.apple.com/us/app/whispershortcut/id6749648401"
    
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(appStoreURL, forType: .string)
    
    // Show visual feedback
    data.appStoreLinkCopied = true
    
    // Reset the feedback after 2 seconds
    Task {
      try? await Task.sleep(nanoseconds: 2_000_000_000) // 2 seconds
      await MainActor.run {
        data.appStoreLinkCopied = false
      }
    }
    
    DebugLogger.logInfo("APP-STORE: App Store link copied to clipboard")
  }

  // MARK: - App Store Review
  func openAppStoreReview() {
    let reviewURL = "https://apps.apple.com/us/app/whispershortcut/id6749648401?action=write-review"
    
    if let url = URL(string: reviewURL) {
      if NSWorkspace.shared.open(url) {
        DebugLogger.logInfo("REVIEW: Opened App Store review page")
      } else {
        DebugLogger.logError("REVIEW: Failed to open App Store review page")
      }
    } else {
      DebugLogger.logError("REVIEW: Invalid review URL")
    }
  }

  // MARK: - GitHub
  func openGitHub() {
    if let url = URL(string: AppConstants.githubRepositoryURL) {
      if NSWorkspace.shared.open(url) {
        DebugLogger.logInfo("GITHUB: Opened GitHub repository")
      } else {
        DebugLogger.logError("GITHUB: Failed to open GitHub repository")
      }
    } else {
      DebugLogger.logError("GITHUB: Invalid GitHub URL")
    }
  }

  /// Reveals `hang-*.txt` watchdog captures in Finder (the Logs folder if none exist yet).
  func revealHangReports() {
    let directory = HangReports.directoryURL()
    AppSupportPaths.ensureDirectoryExists(directory)
    let reports = HangReports.existingReportURLs(in: directory)
    if reports.isEmpty {
      NSWorkspace.shared.open(directory)
    } else {
      NSWorkspace.shared.activateFileViewerSelecting(reports)
    }
    DebugLogger.log("SETTINGS: Revealed hang reports folder (\(reports.count) file(s))")
  }

  // MARK: - Live Meeting Transcripts Folder
  func openTranscriptsFolder() {
    let transcriptsDir = AppSupportPaths.whisperShortcutApplicationSupportURL()
      .appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory)

    if !FileManager.default.fileExists(atPath: transcriptsDir.path) {
      do {
        try FileManager.default.createDirectory(at: transcriptsDir, withIntermediateDirectories: true)
      } catch {
        DebugLogger.logError("LIVE-MEETING: Failed to create transcripts folder: \(error)")
        return
      }
    }

    NSWorkspace.shared.open(transcriptsDir)
    DebugLogger.log("LIVE-MEETING: Opened transcripts folder from Settings")
  }

  /// Tilde-abbreviated path for the context folder (interaction logs, suggestions).
  var contextFolderDisplayPath: String {
    let path = ContextLogger.shared.directoryURL.path
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if path.hasPrefix(home) {
      return "~" + String(path.dropFirst(home.count))
    }
    return path
  }

  /// Opens the context folder in Finder; creates it if it does not exist.
  func openContextFolder() {
    let url = ContextLogger.shared.directoryURL
    if !FileManager.default.fileExists(atPath: url.path) {
      try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    NSWorkspace.shared.open(url)
    DebugLogger.log("SETTINGS: Opened context folder from Context tab")
  }

  // MARK: - Reset to Defaults
  /// Deletes all context data (context folder) and recreates system prompts with app defaults. Settings and shortcuts are unchanged; app does not quit.
  func deleteInteractionData() {
    do {
      try ContextLogger.shared.deleteAllContextData()
      QuickActionStore.shared.clear()
      SystemPromptsStore.shared.resetSystemPromptsToDefaults()
      DebugLogger.log("RESET: Deleted context data and reset system prompts to defaults")
    } catch {
      DebugLogger.logError("RESET: Failed to delete context data: \(error.logDescription)")
    }
  }

  /// Deletes UserDefaults, context data, chat sessions, meeting transcripts, the meeting-audio
  /// backlog, recent transcriptions, raw model responses, pending telemetry and the live-meeting
  /// marker, then terminates the app so the user can relaunch with defaults. Downloaded models
  /// and Keychain items (API keys, OAuth tokens) are preserved.
  func resetAllDataAndRestart() {
    do {
      try ContextLogger.shared.deleteAllContextData()
    } catch {
      DebugLogger.logError("RESET: Failed to delete context data: \(error.logDescription)")
    }

    ChatSessionStore.shared.deleteAllSessions()

    let appSupport = AppSupportPaths.whisperShortcutApplicationSupportURL()
    Self.removeResetAllPrivateData(appSupport: appSupport)

    let bundleID = Bundle.main.bundleIdentifier ?? ""
    UserDefaults.standard.removePersistentDomain(forName: bundleID)
    UserDefaults.standard.set(true, forKey: UserDefaultsKeys.shouldTerminate)
    UserDefaults.standard.synchronize()
    DebugLogger.log("RESET: Cleared all app data; terminating app")
    NSApplication.shared.terminate(nil)
  }

  /// On-disk private data "Reset all to defaults" removes, besides the context folder
  /// (`ContextLogger.deleteAllContextData`) and the UserDefaults domain. Downloaded models
  /// (WhisperKit, MLXModels, FluidAudio) are not in this list.
  nonisolated static func resetAllPrivateDataURLs(appSupport: URL) -> [URL] {
    [
      appSupport.appendingPathComponent(AppConstants.liveMeetingTranscriptDirectory),
      appSupport.appendingPathComponent("UserContext").appendingPathComponent(SystemPromptsStore.fileName),
      appSupport.appendingPathComponent(MeetingAudioBacklog.directoryName),
      appSupport.appendingPathComponent(TranscriptionHistoryStore.fileName),
      AppSupportPaths.debugRawResponsesURL(in: appSupport),
      appSupport.appendingPathComponent(TelemetryService.pendingFileName),
      appSupport.appendingPathComponent(LiveMeetingRecordingMarker.fileName),
    ]
  }

  nonisolated static func removeResetAllPrivateData(appSupport: URL, fileManager: FileManager = .default) {
    for url in resetAllPrivateDataURLs(appSupport: appSupport) {
      try? fileManager.removeItem(at: url)
    }
  }

}

extension UserDefaults {
  /// Returns the stored bool for `key`, or `defaultValue` when the key was never written.
  func bool(forKey key: String, default defaultValue: Bool) -> Bool {
    object(forKey: key) != nil ? bool(forKey: key) : defaultValue
  }
}
