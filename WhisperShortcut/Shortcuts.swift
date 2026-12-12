import Foundation
import HotKey

protocol ShortcutDelegate: AnyObject {
  func toggleDictation()
  func togglePrompting()
  /// A template's own shortcut.
  func toggleTemplatePrompting(id: UUID)
  /// The generic template shortcut: record, then format with a template.
  func toggleTemplatePicker()
  func openSettings()
  func openChat()
  func takeScreenshot()
  #if !APP_STORE
  func readAloud()
  /// Dictate Prompt whose reply is spoken instead of pasted. Same build gate as Read Aloud.
  func toggleReadAloudPrompting()
  /// Appends the current selection to the Glossary. Selection-based like Read Aloud, so it shares
  /// its build gate: the synthetic ⌘C needs Accessibility, which the App Store build cannot ask for.
  func addSelectionToGlossary()
  /// Dictate Live: text at the cursor while speaking. Pastes, so it shares the build gate.
  func toggleLiveDictation()
  /// Pastes the newest dictation at the cursor. Same build gate as Dictate Live.
  func pasteLastDictation()
  #endif
}

// Configurable shortcuts using ShortcutConfigManager
class Shortcuts {
  weak var delegate: ShortcutDelegate?

  // The recording shortcuts are pure toggles: one press starts, the next one stops. There is
  // deliberately no hold-to-talk gesture — no press-duration threshold can tell an unhurried
  // toggle press from a deliberate hold, so slow presses ended the recording they had just
  // started. Fn behaves the same way, see `FnDictationToggle`.

  private var toggleDictationKey: HotKey?
  private var togglePromptingKey: HotKey?
  private var openSettingsKey: HotKey?
  private var openChatKey: HotKey?
  private var screenshotCaptureKey: HotKey?
  private var readAloudKey: HotKey?
  #if !APP_STORE
  private var readAloudPromptKey: HotKey?
  private var addToGlossaryKey: HotKey?
  private var liveDictateKey: HotKey?
  private var pasteLastDictationKey: HotKey?
  #endif
  /// Hotkeys for templates that have their own shortcut. Empty when nothing is saved, so a user
  /// without templates pays for one UserDefaults read and no extra registration.
  private var templateKeys: [HotKey] = []
  /// The generic template shortcut. Nil when it is unassigned, or when no usable template
  /// exists, so the key does nothing rather than start a recording with no format.
  private var templatePickerKey: HotKey?
  /// True while the Settings recorder has asked the global hotkeys to step aside. A template-list
  /// save during that pause must not register them again, or the recorder never sees the key.
  private var hotkeysSuspended = false
  /// What the template hotkeys were last registered from. A save that leaves it unchanged (a
  /// name or instruction edit) does not touch the hotkeys.
  private var registeredTemplateFingerprint: DictationTemplateStore.ShortcutFingerprint?
  private var currentConfig: ShortcutConfig

  init() {
    // Load current configuration
    currentConfig = ShortcutConfigManager.shared.loadConfiguration()

    // Listen for configuration changes
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(shortcutsChanged),
      name: .shortcutsChanged,
      object: nil
    )

    // Pause/resume global hotkeys while the Settings recorder is open, so the
    // recorder's NSEvent local monitor sees the keystroke instead of Carbon
    // firing the global handler.
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(recordingStarted),
      name: .shortcutRecordingStarted,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(recordingStopped),
      name: .shortcutRecordingStopped,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(dictationTemplatesChanged),
      name: .dictationTemplatesChanged,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(dictationOnlyModeChanged),
      name: .dictationOnlyModeChanged,
      object: nil
    )
  }

  /// "Dictation only" switched: register what the mode now allows. Stored bindings are untouched.
  @objc private func dictationOnlyModeChanged() {
    let apply = { [weak self] in
      guard let self, !self.hotkeysSuspended else { return }
      self.setupShortcuts(with: self.currentConfig)
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
  }

  @objc private func recordingStarted(_ notification: Notification) {
    hotkeysSuspended = true
    cleanup()
  }

  @objc private func recordingStopped(_ notification: Notification) {
    hotkeysSuspended = false
    setupShortcuts(with: currentConfig)
  }

  /// Re-register on the main thread. Ignored while the Settings recorder is open: stopping that
  /// recording calls `setupShortcuts`, which reads the list just saved.
  @objc private func dictationTemplatesChanged() {
    let apply = { [weak self] in
      guard let self, !self.hotkeysSuspended else { return }
      guard DictationTemplateStore.currentShortcutFingerprint() != self.registeredTemplateFingerprint
      else { return }
      self.setupShortcuts(with: self.currentConfig)
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
  }

  func setup() {
    // Setup shortcuts with current configuration
    setupShortcuts(with: currentConfig)

  }

  private func setupShortcuts(with config: ShortcutConfig) {
    // Clean up existing shortcuts
    cleanup()

    // Sidecar: the user's instance owns the global hotkeys. This guard lives here (not in setup())
    // because setupShortcuts is re-called on config change and after recording.
    if AppConstants.isSidecarInstance {
      DebugLogger.log("SHORTCUTS: sidecar instance, not registering global hotkeys")
      return
    }

    // "Dictation only" registers the dictation shortcuts alone; stored bindings stay as saved.
    let dictationOnly = DictationOnlyMode.isEnabled
    func registers(_ slot: ShortcutSlot) -> Bool {
      DictationOnlyMode.registersShortcut(slot, enabled: dictationOnly)
    }

    // Create toggle shortcuts (only if enabled)
    if config.startRecording.isEnabled {
      toggleDictationKey = HotKey(
        key: config.startRecording.key, modifiers: config.startRecording.modifiers)
      toggleDictationKey?.keyDownHandler = { [weak self] in
        self?.delegate?.toggleDictation()
      }
    }

    if config.startPrompting.isEnabled && registers(.dictatePrompt) {
      togglePromptingKey = HotKey(
        key: config.startPrompting.key, modifiers: config.startPrompting.modifiers)
      togglePromptingKey?.keyDownHandler = { [weak self] in
        self?.delegate?.togglePrompting()
      }
    }

    #if !APP_STORE
    if config.addToGlossary.isEnabled && registers(.addToGlossary) {
      addToGlossaryKey = HotKey(
        key: config.addToGlossary.key, modifiers: config.addToGlossary.modifiers)
      addToGlossaryKey?.keyDownHandler = { [weak self] in
        self?.delegate?.addSelectionToGlossary()
      }
    }
    if config.liveDictate.isEnabled && registers(.dictateLive) {
      liveDictateKey = HotKey(key: config.liveDictate.key, modifiers: config.liveDictate.modifiers)
      liveDictateKey?.keyDownHandler = { [weak self] in
        self?.delegate?.toggleLiveDictation()
      }
    }
    if config.pasteLastDictation.isEnabled && registers(.pasteLastDictation) {
      pasteLastDictationKey = HotKey(
        key: config.pasteLastDictation.key, modifiers: config.pasteLastDictation.modifiers)
      pasteLastDictationKey?.keyDownHandler = { [weak self] in
        self?.delegate?.pasteLastDictation()
      }
    }
    #endif

    // Create settings shortcut (only if enabled)
    if config.openSettings.isEnabled && registers(.openSettings) {
      openSettingsKey = HotKey(
        key: config.openSettings.key, modifiers: config.openSettings.modifiers)
      openSettingsKey?.keyDownHandler = { [weak self] in
        self?.delegate?.openSettings()
      }
    }

    // Create chat window shortcut (only if enabled)
    if config.openChat.isEnabled && registers(.chat) {
      openChatKey = HotKey(
        key: config.openChat.key, modifiers: config.openChat.modifiers)
      openChatKey?.keyDownHandler = { [weak self] in
        self?.delegate?.openChat()
      }
    }

    // Create screenshot capture shortcut (only if enabled)
    if config.screenshotCapture.isEnabled && registers(.screenshot) {
      screenshotCaptureKey = HotKey(
        key: config.screenshotCapture.key, modifiers: config.screenshotCapture.modifiers)
      screenshotCaptureKey?.keyDownHandler = { [weak self] in
        self?.delegate?.takeScreenshot()
      }
    }

    // Create Read Aloud shortcut (only if enabled). Selection-based Read Aloud copies via ⌘C
    // (Accessibility), so the global shortcut is omitted from the App Store build.
    #if !APP_STORE
    if config.readAloud.isEnabled && registers(.readAloud) {
      readAloudKey = HotKey(
        key: config.readAloud.key, modifiers: config.readAloud.modifiers)
      readAloudKey?.keyDownHandler = { [weak self] in
        self?.delegate?.readAloud()
      }
    }
    if config.readAloudPrompt.isEnabled && registers(.readAloudPrompt) {
      readAloudPromptKey = HotKey(
        key: config.readAloudPrompt.key, modifiers: config.readAloudPrompt.modifiers)
      readAloudPromptKey?.keyDownHandler = { [weak self] in
        self?.delegate?.toggleReadAloudPrompting()
      }
    }
    #endif

    registerTemplateShortcuts(config, enabled: registers(.templates))
  }

  /// With no saved templates the list is empty and nothing is registered — the generic template
  /// shortcut stays off too, so a key saved for it does nothing until a template exists.
  private func registerTemplateShortcuts(_ config: ShortcutConfig, enabled: Bool) {
    let templates = DictationTemplateStore.load()
    let pickerShortcut = DictationTemplateStore.loadPickerShortcut()
    registeredTemplateFingerprint = DictationTemplateStore.shortcutFingerprint(
      templates: templates, picker: pickerShortcut)
    guard enabled, !templates.isEmpty else { return }
    let bindings = TemplateShortcuts.activeBindings(
      templates: templates, appConfig: config, pickerShortcut: pickerShortcut)
    var boundIDs = Set<UUID>()
    for (template, shortcut) in bindings {
      let hotKey = HotKey(key: shortcut.key, modifiers: shortcut.modifiers)
      let templateID = template.id
      hotKey.keyDownHandler = { [weak self] in
        self?.delegate?.toggleTemplatePrompting(id: templateID)
      }
      templateKeys.append(hotKey)
      boundIDs.insert(template.id)
      DebugLogger.log("SHORTCUTS: template shortcut \(shortcut.displayString) registered")
    }
    let skipped = templates.contains { template in
      guard template.isUsable, let shortcut = template.shortcut, shortcut.isEnabled else { return false }
      return !boundIDs.contains(template.id)
    }
    if skipped {
      DebugLogger.log("SHORTCUTS: template shortcut skipped — key already used")
    }
    // No usable template, or an app shortcut already has the key: leave it unregistered so
    // the press cannot start a recording that has nothing to format.
    if let pickerShortcut,
       TemplateShortcuts.pickerIsActive(
        pickerShortcut: pickerShortcut, templates: templates, appConfig: config)
    {
      templatePickerKey = HotKey(key: pickerShortcut.key, modifiers: pickerShortcut.modifiers)
      templatePickerKey?.keyDownHandler = { [weak self] in
        self?.delegate?.toggleTemplatePicker()
      }
      DebugLogger.log("SHORTCUTS: template shortcut \(pickerShortcut.displayString) registered")
    }
  }

  @objc private func shortcutsChanged(_ notification: Notification) {
    if let newConfig = notification.object as? ShortcutConfig {
      currentConfig = newConfig
      setupShortcuts(with: newConfig)

    }
  }

  func cleanup() {
    toggleDictationKey = nil
    togglePromptingKey = nil
    openSettingsKey = nil
    openChatKey = nil
    screenshotCaptureKey = nil
    readAloudKey = nil
    #if !APP_STORE
    readAloudPromptKey = nil
    addToGlossaryKey = nil
    liveDictateKey = nil
    pasteLastDictationKey = nil
    #endif
    templateKeys = []
    templatePickerKey = nil
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
  }
}
