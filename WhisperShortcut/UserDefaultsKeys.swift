import Foundation

/// Centralized UserDefaults keys for type-safe access throughout the app
/// This prevents typos and makes refactoring easier
enum UserDefaultsKeys {
  /// Kill switch for Dictate Live's soft max piece length (`ChunkedDictateRecorder.RotationPolicy.live`).
  static let liveSoftCutDisabled = "liveSoftCutDisabled"
  /// Kill switch for the always-on app index in cloud Chat (`ChatAppIndex`).
  static let chatAppIndexDisabled = "chatAppIndexDisabled"
  // MARK: - Chat Window Settings
  static let chatCloseOnFocusLoss = "geminiCloseOnFocusLoss"
  static let chatSidebarVisible = "geminiSidebarVisible"
  /// Per-session reading position: maps session UUID → id of the message kept at the top of the
  /// chat scroll view. Stored as [String: String]. Lets the scroll position survive window
  /// hide/show (incl. the cross-screen resize that recreates the list), tab switches, and relaunch.
  static let chatScrollAnchors = "chatScrollAnchors"
  /// Per-session follow flag: sessions whose chat was left scrolled to the bottom, stored as an
  /// array of session UUID strings. Without it a tab switch back to a live conversation stopped
  /// the autoscroll, because a bottom-read session still has a top message.
  static let chatScrollFollowing = "chatScrollFollowing"
  /// Tool names the user chose "Always allow" for, stored as `[String]`. Later calls skip the
  /// approval card in every chat. See `ChatToolAlwaysAllow`.
  static let chatAlwaysAllowedTools = "chatAlwaysAllowedTools"
  /// Finding ids dismissed from `/improve`, each stored with the value it had then.
  /// Model nags store `current→recommended` so either side changing brings the nag back.
  static let improveSuppressions = "improveSuppressions"

  // MARK: - Settings Window
  static let settingsCloseOnFocusLoss = "settingsCloseOnFocusLoss"
  /// Last Settings sidebar pane (`SettingsTab.rawValue`). Restored on next open, matching
  /// the macOS HIG recommendation for multi-pane settings windows.
  static let settingsSelectedTab = "settingsSelectedTab"
  /// One-shot migration flag: the `settingsCloseOnFocusLoss` default moved true → false in 7.62,
  /// but older builds had already written `true` out explicitly, so the new default never reached
  /// those installs. See `FullAppDelegate.migrateSettingsCloseOnFocusLossToOff`.
  static let didMigrateSettingsCloseOnFocusLossToOff = "didMigrateSettingsCloseOnFocusLossToOff"

  // MARK: - Dock Icon
  /// Show a Dock icon (activation policy `.regular`) so the app can be reached with ⌘-Tab.
  /// Default false: this is a menu-bar app (`LSUIElement`). See `DockIconPreference`.
  static let showDockIcon = "showDockIcon"

  // MARK: - Model Settings
  static let selectedTranscriptionModel = "selectedTranscriptionModel"
  static let selectedPromptModel = "selectedPromptModel"
  static let selectedChatModel = "selectedOpenGeminiModel"
  /// Most-recently-used chat models (array of PromptModel rawValues, most recent first).
  /// Drives the recency ordering of the model-switch commands in chat autocomplete.
  static let chatModelRecency = "chatModelRecency"

  // MARK: - Prompt Settings
  static let customPromptText = "customPromptText"
  static let promptModeSystemPrompt = "promptModeSystemPrompt"

  // MARK: - Whisper Settings
  static let whisperLanguage = "whisperLanguage"
  static let punctuationMode = "punctuationMode"
  /// When true, a transcript that is *entirely* one of the known Whisper silence hallucinations
  /// ("Thank you.", "Thanks for watching!") is treated as no speech instead of being pasted.
  /// Default: enabled. See `TextProcessingUtility.knownWhisperHallucinations`.
  static let filterKnownWhisperHallucinations = "filterKnownWhisperHallucinations"
  /// GPT Transcribe only: names from the focused text field go along as `keywords`.
  /// Off by default. See `plans/active/dictate-field-hint.md`.
  static let dictateFieldHintEnabled = "dictateFieldHintEnabled"
  /// Dictate only: a second text model cleans the transcript before it is inserted. Off by
  /// default. See `plans/active/clean-dictation.md`.
  static let dictateCleanupEnabled = "dictateCleanupEnabled"
  /// Silero gate in front of cloud dictation. Unset means on. No Settings row;
  /// set this to false to upload every chunk the way the app did before the gate.
  static let speechActivityGateEnabled = "speechActivityGateEnabled"

  // MARK: - Notification Settings
  static let showPopupNotifications = "showPopupNotifications"
  static let notificationPosition = "notificationPosition"
  /// Bottom-center of the recording pill, as fractions of the screen's visible frame.
  /// Absent means the default spot. The pill has always stored this under the same name.
  static let recordingIndicatorAnchor = "RecordingIndicatorAnchor"
  static let notificationDuration = "notificationDuration"
  static let errorNotificationDuration = "errorNotificationDuration"
  /// One-shot migration flag: default notification position moved left-top → center-bottom.
  static let didMigrateNotificationPositionToCenterBottom = "didMigrateNotificationPositionToCenterBottom"

  /// One-shot migration flag: default Gemini models moved to the 3.5 Flash-Lite / 3.6 Flash tier.
  static let didMigrateGeminiDefaultsTo36 = "didMigrateGeminiDefaultsTo36"

  /// One-shot migration flag: chat / Dictate Prompt / meeting-summary defaults moved 3.6 Flash →
  /// 3.5 Flash-Lite, and Smart Improvement moved 3.1 Pro → 3.6 Flash (cost).
  static let didMigrateGeminiDefaultsToFlashLite = "didMigrateGeminiDefaultsToFlashLite"

  /// One-shot migration flag: dictation + meeting transcription moved back 3.5 Flash-Lite →
  /// 3.1 Flash-Lite (speed, glossary adherence, hallucination containment).
  static let didMigrateTranscriptionTo31FlashLite = "didMigrateTranscriptionTo31FlashLite"

  /// One-shot migration flag: Smart Improvement default moved 3.6 Flash → 3.7 Flash.
  static let didMigrateImprovementTo37Flash = "didMigrateImprovementTo37Flash"

  /// One-shot migration flag: chat-window default moved 3.5 Flash-Lite → 3.7 Flash.
  static let didMigrateChatDefaultTo37Flash = "didMigrateChatDefaultTo37Flash"

  /// One-shot migration flag: chat-window and Smart Improvement defaults moved 3.7 Flash → 3.8 Flash.
  static let didMigrateDefaultsTo38Flash = "didMigrateDefaultsTo38Flash"

  // MARK: - Microphone
  /// CoreAudio UID of the chosen input; absent means follow the macOS default.
  static let selectedMicrophoneUID = "selectedMicrophoneUID"
  /// Display name of that device when it was chosen; names it in Settings while it is unplugged.
  static let selectedMicrophoneName = "selectedMicrophoneName"

  // MARK: - Recording Safeguards
  static let confirmAboveDurationSeconds = "confirmAboveDurationSeconds"

  // MARK: - Auto-Paste Settings
  static let autoPasteAfterDictation = "autoPasteAfterDictation"
  /// After auto-paste, put back whatever was on the clipboard before dictation
  /// ("non-destructive paste"). Only has an effect while auto-paste is on.
  static let restoreClipboardAfterPaste = "restoreClipboardAfterPaste"
  /// After auto-paste, empty the clipboard so a later manual ⌘V cannot paste the dictation.
  /// Only has an effect while auto-paste is on and restore is off (restore wins).
  static let clearClipboardAfterAutoPaste = "clearClipboardAfterAutoPaste"

  // MARK: - Fn Key Dictation
  /// Fn (Globe) key dictation: press to start the recording, press again to stop and
  /// transcribe. The raw value predates the removal of the hold-to-talk gesture and is kept
  /// so a value the user already stored still wins over the default.
  static let fnKeyDictation = "holdFnToDictate"
  static let dictateMode = "dictateMode"
  /// `TranscriptionModel` raw value that was selected before choosing Dictate Live switched the
  /// model to Parakeet Ultra; restored when the mode goes back to Dictate. Empty → nothing to restore.
  static let modelBeforeDictateLive = "modelBeforeDictateLive"

  // MARK: - Chat
  /// `PromptModel` raw value last picked for an `/improve` review. Absent → no remembered choice.
  static let improveReviewModel = "improveReviewModel"
  /// When `/improve` last took the online path. Absent → never.
  static let improveLastRunAt = "improveLastRunAt"
  /// When the menu-bar Improve nudge was last counted. Absent → never.
  static let improveNudgeShownAt = "improveNudgeShownAt"
  /// How many 30-day windows have counted the Improve nudge. Absent → 0.
  static let improveNudgeCount = "improveNudgeCount"

  // MARK: - Chat Appearance
  /// Prose typeface of the chat transcript (`ChatFontDesign` raw value). Absent → `.sans`.
  static let chatFontDesign = "chatFontDesign"
  /// Bool: the chat follows new content (streaming replies, live notes) while at the bottom. Absent → on.
  static let chatFollowNewContent = "chatFollowNewContent"
  /// One-shot migration flag: the `chatFollowNewContent` default moved false → true (2026-11),
  /// but `SettingsViewModel.save()` had already written `false` out on most installs.
  /// See `FullAppDelegate.migrateChatFollowNewContentToOn`.
  static let didMigrateChatFollowNewContentToOn = "didMigrateChatFollowNewContentToOn"

  // MARK: - Screenshot Settings
  static let screenshotInPromptMode = "screenshotInPromptMode"
  /// Bool: Dictate Prompt sends the text around the cursor of the focused field to the model. Absent → off.
  static let promptSendsFocusedFieldText = "promptSendsFocusedFieldText"
  /// Bool: field-text context is waiting for renewed consent before it may be sent on an edit turn.
  static let promptFieldTextSelectionConsentPending = "promptFieldTextSelectionConsentPending"
  /// Bool: window-image context is waiting for renewed consent before it may be sent on an edit turn.
  static let promptWindowImageSelectionConsentPending = "promptWindowImageSelectionConsentPending"
  /// Bool: `PromptSelectionContextConsent.migrateIfNeeded` has run once. Absent → not yet migrated.
  static let didMigratePromptSelectionContextConsent = "didMigratePromptSelectionContextConsent"
  /// Bool: the user has already been asked to renew selection-context consent. Absent → not asked.
  static let askedPromptSelectionContextConsent = "askedPromptSelectionContextConsent"
  /// When true, captured screenshots (the Screenshot shortcut and the in-chat button) are also written
  /// as PNG files into the user-selected folder, in addition to the clipboard.
  static let screenshotSaveEnabled = "screenshotSaveEnabled"
  /// Security-scoped bookmark (Data) for the folder screenshots are saved into.
  static let screenshotSaveBookmark = "screenshotSaveBookmark"
  /// Human-readable path of the screenshot save folder, for display in Settings.
  static let screenshotSaveFolderDisplayPath = "screenshotSaveFolderDisplayPath"
  /// Last directory the chat Attach picker landed on; reopened next time (see C2 behavior).
  static let lastAttachDirectoryPath = "lastAttachDirectoryPath"
  /// Last directory the "Transcribe Audio File…" picker landed on.
  static let lastTranscribeFileDirectoryPath = "lastTranscribeFileDirectoryPath"
  /// Model last chosen in the "Transcribe Audio File…" picker (`TranscriptionModel` raw value).
  static let transcribeFileModel = "transcribeFileModel"

  // MARK: - Workspace Folders
  /// Folders the chat may read from, as `[[String: Any]]` entries holding a security-scoped
  /// bookmark (Data) plus the originally picked path (String). See `WorkspaceFolders`.
  static let workspaceFolders = "workspaceFolders"
  /// Whether the chat may create and change files in those folders. Off unless the user turns it
  /// on in Settings → Chat → Workspace Folders. See `WorkspaceWriteAccess`.
  static let chatWorkspaceWriteEnabled = "chatWorkspaceWriteEnabled"

  // MARK: - App State
  static let shouldTerminate = "shouldTerminate"
  static let hasUsedPromptFeature = "hasUsedPromptFeature"
  /// Whether we've already shown the native macOS Accessibility prompt (which also pre-registers
  /// the app in System Settings). macOS suppresses the prompt after a prior denial, so once this
  /// is set we deep-link into System Settings instead of re-prompting.
  static let hasShownAccessibilityPrompt = "hasShownAccessibilityPrompt"
  /// Whether this app has called a Screen Recording request API (`CGRequestScreenCaptureAccess`
  /// or `SCShareableContent`). `CGPreflightScreenCaptureAccess` cannot tell "never asked" from
  /// "denied"; once this is set, a missing grant is `.denied`.
  static let hasRequestedScreenRecording = "hasRequestedScreenRecording"
  static let hasAppliedLaunchAtLoginDefault = "hasAppliedLaunchAtLoginDefault"
  static let hasCompletedOnboarding = "hasCompletedOnboarding"
  /// WelcomeStep.rawValue the onboarding tour is currently on. Persisted so a mid-tour
  /// restart (e.g. macOS "Quit & Reopen" after granting a permission) resumes on the same
  /// step instead of starting over. Reset to 0 when onboarding finishes or is dismissed.
  static let onboardingCurrentStep = "onboardingCurrentStep"
  /// Last app version for which the About "What's new" card was dismissed.
  static let lastSeenWhatsNewVersion = "lastSeenWhatsNewVersion"
  
  // MARK: - Review Prompter
  static let successfulOperationsCount = "successfulOperationsCount"
  static let lastReviewPromptDate = "lastReviewPromptDate"
  /// True when the counter+cooldown have been satisfied but the prompt hasn't been
  /// shown yet — we wait for the user to focus this app (menu bar or chat window)
  /// so we don't steal focus from whatever app they're working in.
  static let pendingReviewPrompt = "pendingReviewPrompt"
  /// GitHub-distribution one-time "support me on the App Store" popup state.
  /// Set once shown (regardless of choice) so we never nag a second time.
  static let githubSupportPromptShown = "githubSupportPromptShown"
  
  // MARK: - Debug (commented out in code, kept for reference)
  static let enableDebugTestMenu = "enableDebugTestMenu"
  /// When true, the final assistant response of each chat send is written as a `.md`
  /// file under `AppSupportPaths.debugRawResponsesURL()`. Used to reproduce markdown
  /// rendering bugs without instrumenting code each time. Off by default.
  static let saveRawAssistantResponses = "saveRawAssistantResponses"

  // MARK: - Live Meeting Settings
  static let meetingTranscriptSectionExpanded = "meetingTranscriptSectionExpanded"
  static let liveMeetingChunkInterval = "liveMeetingChunkInterval"
  /// Local FluidAudio speaker labels ("Speaker 1", "Speaker 2") for meeting chunks.
  static let liveMeetingRecognizeSpeakers = "liveMeetingRecognizeSpeakers"
  /// Legacy Online / In person switch. Read only by `MeetingAudioPreference.migrateLegacyAudioMode`.
  static let liveMeetingAudioMode = "liveMeetingAudioMode"
  static let liveMeetingAudioPreference = "liveMeetingAudioPreference"
  static let liveMeetingSafeguardDurationSeconds = "liveMeetingSafeguardDurationSeconds"
  static let selectedTranscriptionModelForMeetings = "selectedTranscriptionModelForMeetings"
  static let selectedMeetingSummaryModel = "selectedMeetingSummaryModel"
  /// Offer to start Live Meeting when a call app uses the microphone. On unless the user turns it off.
  static let meetingCallDetectionEnabled = "meetingCallDetectionEnabled"

  // MARK: - Offline Mode
  /// Device-local-only operation: on-device models only, no cloud request, no usage log on
  /// disk. See `OfflineMode`.
  static let offlineModeEnabled = "offlineModeEnabled"

  // MARK: - Dictation only
  /// "Dictation only" mode (see `DictationOnlyMode`). Default off.
  static let dictationOnlyMode = "dictationOnlyMode"
  /// Set once `DictationOnlyDefaults.apply` ran, so it never runs twice.
  static let dictationOnlyDefaultsApplied = "dictationOnlyDefaultsApplied"
  /// What `DictationOnlyDefaults.apply` found before it changed anything (`present` / `absent`),
  /// plus the values that pass wrote (`applied`: each key, or "absent" when it left the key
  /// unset). `restore` puts a before-value back only while the key still holds what was applied,
  /// then removes the snapshot. A snapshot without `applied` is restored in full.
  static let dictationOnlyDefaultsSnapshot = "dictationOnlyDefaultsSnapshot"

  // MARK: - Opt-in usage statistics (TelemetryService)
  /// The user's "Share anonymous usage statistics" choice. Off unless set.
  static let telemetryEnabled = "telemetryEnabled"
  /// Administrator override — `defaults write <bundle id> telemetryForceDisabled -bool true`, or a
  /// managed preference. Forces sharing off and hides the switch (regulated installs).
  static let telemetryForceDisabled = "telemetryForceDisabled"
  /// Local only, never sent: first launch of a telemetry-aware build, for `dayIndex`/`cohortWeek`.
  static let telemetryFirstLaunchDate = "telemetryFirstLaunchDate"
  /// Local only: this install finished onboarding before telemetry existed (cohort unknown).
  static let telemetryPreExistingInstall = "telemetryPreExistingInstall"
  /// Local only: once-per-install milestones already queued, so none is sent twice.
  static let telemetrySentMilestones = "telemetrySentMilestones"
  /// Local only: activation "firsts" that already happened, whether or not sharing was on.
  static let telemetryActivationSeen = "telemetryActivationSeen"
  /// The last payload actually delivered, shown verbatim in Settings.
  static let telemetryLastSentPayload = "telemetryLastSentPayload"
  /// Local only: the one-time invitation for pre-telemetry installs was shown (`UsageStatisticsNotice`).
  static let usageStatisticsNoticeShown = "usageStatisticsNoticeShown"

  // MARK: - Context Settings
  static let contextLoggingEnabled = "userContextLoggingEnabled"
  /// One-shot marker: the Welcome Tour's last step turned "Save usage data" on (UsageDataTourDefault). Never reset.
  static let contextLoggingTourDefaultApplied = "contextLoggingTourDefaultApplied"
  static let contextInPromptEnabled = "userContextInPromptEnabled"
  static let contextMaxEntriesPerMode = "userContextMaxEntriesPerMode"
  static let contextMaxTotalChars = "userContextMaxTotalChars"
  /// The Writing Style model. Named after Smart Improvement, which used it until that feature was
  /// removed (2026-11-02); the key is kept so the user's choice carries over.
  static let selectedImprovementModel = "selectedImprovementModel"
  /// Append the learned writing style (profile + example messages) to Dictate Prompt. Off by
  /// default. See `WritingStyleStore`.
  static let writingStyleEnabled = "writingStyleEnabled"
  /// Writing samples added since the profile was last derived or the review was dismissed.
  static let writingStyleSamplesSinceProfile = "writingStyleSamplesSinceProfile"
  /// When the Writing Style profile was last derived and accepted.
  static let writingStyleProfileUpdatedAt = "writingStyleProfileUpdatedAt"
  /// When the user last dismissed the Writing Style profile review (Cancel). Stops the first-profile offer from repeating.
  static let writingStyleProfileDismissedAt = "writingStyleProfileDismissedAt"
  /// When the Writing Style Gmail import last finished without error.
  static let writingStyleLastGmailImportAt = "writingStyleLastGmailImportAt"
  static let writingStyleLastProposedAt = "writingStyleLastProposedAt"

  // MARK: - Custom Transcription API
  static let customTranscriptionAPIURL = "customTranscriptionAPIURL"
  /// Model id for the shared custom endpoint's transcription request. Empty → `whisper-1`.
  static let customTranscriptionModelID = "customTranscriptionModelID"
  /// Set once a legacy Dictate-only transcription URL has been considered for the shared endpoint.
  static let customEndpointUnifiedMigrationDone = "customEndpointUnifiedMigrationDone"

  // MARK: - Transcription tuning (Gemini + OpenRouter)
  /// `generationConfig.temperature` sent with transcription requests. Before this existed nothing
  /// was sent and every request ran at the model default of 1.0.
  static let transcriptionTemperature = "transcriptionTemperature"
  /// `generationConfig.thinkingConfig.thinkingLevel` for transcription.
  static let transcriptionThinkingEffort = "transcriptionThinkingEffort"

  // MARK: - OpenRouter transcription
  /// Model slug sent to OpenRouter for dictation (e.g. `google/gemini-3.5-flash-lite`). OpenRouter
  /// has no `/v1/audio/transcriptions`, so audio goes through chat completions — see
  /// `SpeechService.transcribeWithOpenRouter`.
  static let openRouterTranscriptionModelID = "openRouterTranscriptionModelID"

  // MARK: - OpenRouter chat
  /// Model slug sent to OpenRouter for chat (e.g. `openai/gpt-4o`); read via `OpenRouterChatPreferences`.
  static let openRouterChatModelID = "openRouterChatModelID"

  // MARK: - ChatGPT plan (Sign in with ChatGPT)
  /// Model slug sent to the Responses API for chat; read via `ChatGPTPlanPreferences`.
  static let chatGPTPlanModelID = "chatGPTPlanModelID"
  /// Cached `[slug, displayName]` list from `GET /v1/models` (JSON), see `ChatGPTPlanModelCatalog`.
  static let chatGPTPlanModelCatalog = "chatGPTPlanModelCatalog"
  /// Stable `urn:uuid:` host identifier sent as `ext_agent_host_id`. Opaque, not user-identifying.
  static let chatGPTPlanHostID = "chatGPTPlanHostID"
  /// Set once the "You're using your ChatGPT plan" notice was shown after the first sign-in.
  static let chatGPTPlanFirstUseNoticeShown = "chatGPTPlanFirstUseNoticeShown"

  // MARK: - Custom OpenAI-compatible Chat Endpoint (OpenInference, Azure, Vertex, LiteLLM, self-hosted)
  /// Base URL up to `/v1` (the app appends `/chat/completions`). Empty → official OpenAI API.
  static let customOpenAIChatEndpointURL = "customOpenAIChatEndpointURL"
  /// Model tag for the Custom endpoint chat model (e.g. `zai-org/GLM-5.2`).
  static let customOpenAIChatModelID = "customOpenAIChatModelID"
  /// Model id sent to the same server's `/audio/speech` for Read Aloud. Separate from the chat
  /// model on purpose: a chat model cannot synthesize speech. Empty → `tts-1`.
  static let customTTSModelID = "customTTSModelID"

  // MARK: - Claude web search
  /// Whether Claude models get Anthropic's server-side web search (billed per search on the
  /// user's key). Unset → on. Settings → Chat → "Web Search for Claude".
  static let claudeWebSearchEnabled = "claudeWebSearchEnabled"
  /// The user's own Dictate Prompt quick prompts, in display order. `[String]`. May contain
  /// blank entries while editing; readers drop them.
  static let dictatePromptCustomQuickActions = "dictatePromptCustomQuickActions"
  /// Dictate Prompt instructions last run from the card (an entry or typed text), most recent
  /// first. `[String]`, at most `QuickActionStore.cardEntries`. Recency for the slot list.
  static let dictatePromptRecentQuickActions = "dictatePromptRecentQuickActions"
  /// Display order of Dictate Prompt quick actions when the user has no prompts of their own.
  /// `[String]`, at most `QuickActionStore.cardEntries`. A slot stays put while its instruction
  /// is still recent; a new one fills the slot of the instruction that dropped out. Empty on
  /// the first run after this key exists, which shows the recent list instead.
  static let dictatePromptQuickActionSlots = "dictatePromptQuickActionSlots"
  /// Whether the last Dictate Prompt run picked a list entry. `Bool`. True → the card opens with
  /// the last-run entry highlighted where it stands; false or unset → on the text field.
  static let dictatePromptPreselectRecent = "dictatePromptPreselectRecent"
  /// JSON-encoded `[DictationTemplate]`. Absent means no templates (today's behaviour).
  static let dictationTemplates = "dictationTemplates"
  /// JSON-encoded `ShortcutDefinition` for the generic template shortcut. Absent means
  /// unassigned, so nothing is registered and Dictate Prompt is unchanged.
  static let dictationTemplatePickerShortcut = "dictationTemplatePickerShortcut"
  /// UUID string of the template the generic shortcut last applied. Absent until one is used;
  /// the shortcut then starts on the first usable template.
  static let dictationTemplateLastUsedID = "dictationTemplateLastUsedID"
  /// Also show Dictate Prompt prompts learned from usage. Bool, default true.
  static let dictatePromptLearnedQuickActionsEnabled = "dictatePromptLearnedQuickActionsEnabled"

  // MARK: - Local LLM (OpenAI-compatible, e.g. Ollama / LM Studio)
  /// Base URL of the local OpenAI-compatible server (the part before `/chat/completions`),
  /// e.g. `http://localhost:11434/v1`. Empty → SettingsDefaults.localEndpointURL.
  static let localPromptEndpointURL = "localPromptEndpointURL"
  /// The model tag to request from the local server (e.g. an Ollama tag like `qwen3`).
  /// Empty → SettingsDefaults.localModelID.
  static let localPromptModelID = "localPromptModelID"
  /// Slice 1 measurement switch: in-process MLX instead of the local HTTP server. No Settings UI.
  static let useInProcessMLX = "useInProcessMLX"

  // MARK: - Read Aloud
  /// When true, selected text is run through a Gemini "rewrite for speech" pass before TTS.
  /// Default: enabled. Stored under SettingsDefaults.readAloudSmartRewriteEnabled.
  static let readAloudSmartRewriteEnabled = "readAloudSmartRewriteEnabled"
  /// Local playback rate for Read Aloud TTS. Stored as Double (e.g. 1.0, 1.25, 1.5).
  static let readAloudSpeed = "readAloudSpeed"
  /// Kill switch: Qwen3 Read Aloud streams every sentence immediately instead of pre-buffering.
  static let qwen3TTSPrebufferDisabled = "qwen3TTSPrebufferDisabled"
  /// Selected Read Aloud TTS model raw value (macOS / Gemini / OpenAI / xAI). See TTSModel.
  static let selectedReadAloudModel = "selectedReadAloudModel"
  /// Selected Read Aloud voice per provider. Stored separately so switching providers and back
  /// keeps each provider's chosen voice. Empty/unknown → that provider's default voice.
  /// See TTSProvider.voices / ReadAloudPreferences.voice(for:).
  static let selectedReadAloudVoiceGemini = "selectedReadAloudVoiceGemini"
  static let selectedReadAloudVoiceOpenAI = "selectedReadAloudVoiceOpenAI"
  static let selectedReadAloudVoiceXAI = "selectedReadAloudVoiceXAI"
  static let selectedReadAloudVoiceSystem = "selectedReadAloudVoiceSystem"
  /// Qwen3-TTS VoiceDesign persona id (see `Qwen3VoicePersonas`).
  static let selectedReadAloudVoiceQwen3 = "selectedReadAloudVoiceQwen3"
  /// Voice id sent to the user's own OpenAI-compatible TTS server. Free text, because the
  /// catalogue lives on that server (`GET /v1/audio/voices` on mlx-audio), not in the app.
  static let selectedReadAloudVoiceCustom = "selectedReadAloudVoiceCustom"

  /// Snapshot of model selections taken when Offline Mode is turned on, restored when it is
  /// turned off. Dictionary of UserDefaults key → raw value. See `ModelSelectionReconciler`.
  static let offlineModePreOfflineSelections = "offlineModePreOfflineSelections"

  /// Selections the reconciler put on the offline MLX model because no cloud key existed.
  /// Dictionary of UserDefaults key → ["fallback": raw, "previous": raw]; until the offline model is
  /// first used, entering a key moves the slot back. See `ModelSelectionReconciler.keylessUpgrade`.
  static let keylessOfflineFallbacks = "keylessOfflineFallbacks"

  /// Raw `TTSModel` value the user had before the reconciler moved Read Aloud to the macOS voice
  /// for lack of a key. Present only while the slot still holds that automatic fallback; adding a
  /// cloud key moves the slot back. See `ModelSelectionReconciler.readAloudUpgrade`.
  static let keylessReadAloudFallback = "keylessReadAloudFallback"

  /// Cloud providers (`ChatModelProvider` raw values) whose "use them instead of the on-device
  /// models?" offer the user declined. A key for a provider not in this list asks again.
  /// See `CloudModelOffer`.
  static let cloudModelOfferDeclinedProviders = "cloudModelOfferDeclinedProviders"

  /// Bundle path for which the user chose Not Now on the move-to-Applications offer.
  /// The same path is not offered again; a different path (a new download) is.
  /// See `ApplicationsFolderMove.shouldOffer`.
  static let applicationsMoveDeclinedPath = "applicationsMoveDeclinedPath"

  // MARK: - MCP Server

  /// Whether the local read-only MCP server (meeting transcripts for Claude & other AI apps) runs.
  /// Default false. See MCPServer.
  static let mcpServerEnabled = "mcpServerEnabled"
  /// Optional override of the MCP server's loopback port. Unset/0 → MCPServer.defaultPort.
  static let mcpServerPort = "mcpServerPort"
  /// Last port the MCP server bound after falling back from the default (another macOS user held it).
  /// Sticky so connected clients keep working across restarts. Removed when the default is bound again.
  static let mcpServerBoundPort = "mcpServerBoundPort"
  /// Kill switch for the MCP port fallback. Unset → on; only an explicit false disables the fallback.
  static let mcpPortFallbackEnabled = "mcpPortFallbackEnabled"
  /// Kill switch for MCPClientInstaller.repairStaleTokens. Unset → on; only an explicit false disables it.
  static let mcpAutoRepairClientTokens = "mcpAutoRepairClientTokens"
  /// Prefix + `MCPClient.rawValue`: app-scoped security bookmark of the client's config folder.
  static let mcpClientFolderBookmarkPrefix = "mcpClientFolderBookmark."
  /// Prefix + `MCPClient.rawValue`: which token ("read" | "write") Connect wrote into that client.
  static let mcpClientTokenKindPrefix = "mcpClientTokenKind."
  /// How far AI apps connected with the write token may change the configuration:
  /// "read" (default) | "propose" | "apply". See MCPConfigAccessLevel.
  static let mcpConfigAccessLevel = "mcpConfigAccessLevel"
  /// Whether AI apps may read recent dictations (needs `contextLoggingEnabled` as well). Default false.
  static let mcpShareRecentInteractions = "mcpShareRecentInteractions"
  /// MCP clients that have connected to the local server, as JSON. See `MCPClientRegistry`.
  static let mcpConnectedClients = "mcpConnectedClients"
  /// The user closed the "Use WhisperShortcut from Claude" tip in the empty chat. See `ChatMCPTipView`.
  static let chatMCPTipDismissed = "chatMCPTipDismissed"

  // MARK: - Updates
  /// Sparkle channel for the direct build: "stable" (default) or "latest". See UpdateChannel.
  static let updateChannel = "updateChannel"
}
