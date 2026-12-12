import Foundation

/// What a Settings section is, so Ask in Chat is only offered where there is something to explain.
enum SettingSectionKind { case setting, account, action, info }

/// Stable id of one Settings section (a `SectionHeader`). Every header must pass one, so a new
/// section cannot be added without deciding what Chat may say about it.
enum SettingSectionID: String, CaseIterable {
  case dictationModel = "dictation.model"
  case dictationLanguage = "dictation.language"
  case dictationMicrophone = "dictation.microphone"
  case dictationPunctuation = "dictation.punctuation"
  case dictationMode = "dictation.mode"
  case dictationTuning = "dictation.tuning"
  case dictationHallucinations = "dictation.hallucinations"
  case dictationCleanup = "dictation.cleanup"
  case dictationFieldHint = "dictation.field_hint"
  case dictationOfflineModels = "dictation.offline_models"
  case dictationOpenRouter = "dictation.openrouter"
  case dictationInstructions = "dictation.instructions"
  case dictationGlossary = "dictation.glossary"
  case howtoDictation = "howto.dictation"

  case dictatePromptModel = "dictate_prompt.model"
  case dictatePromptLocalServer = "dictate_prompt.local_server"
  case dictatePromptScreenContext = "dictate_prompt.screen_context"
  case dictatePromptQuickPrompts = "dictate_prompt.quick_prompts"
  case dictatePromptInstructions = "dictate_prompt.instructions"
  case writingStyle = "writing_style"
  case howtoDictatePrompt = "howto.dictate_prompt"

  case screenshotSave = "screenshot.save"
  case howtoScreenshot = "howto.screenshot"

  case readAloudModel = "read_aloud.model"
  case readAloudVoice = "read_aloud.voice"
  case readAloudSpeed = "read_aloud.speed"
  case readAloudSmartRewrite = "read_aloud.smart_rewrite"
  case readAloudRewritePrompt = "read_aloud.rewrite_prompt"
  case howtoReadAloud = "howto.read_aloud"

  case meetingsOverview = "meetings.overview"
  case meetingsTranscriptionModel = "meetings.transcription_model"
  case meetingsSummaryModel = "meetings.summary_model"
  case meetingsClaude = "meetings.claude"
  case meetingsChunkInterval = "meetings.chunk_interval"
  case meetingsSpeakers = "meetings.speakers"
  case meetingsSafeguard = "meetings.safeguard"

  case chatModel = "chat.model"
  case chatAppearance = "chat.appearance"
  case chatOpenRouter = "chat.openrouter"
  case chatChatGPTPlan = "chat.chatgpt_plan"
  case chatWebSearch = "chat.web_search"
  case chatSystemPrompt = "chat.system_prompt"
  case chatCommands = "chat.commands"
  case chatMemory = "chat.memory"
  case chatFolders = "chat.folders"
  case chatFolderMap = "chat.folder_map"
  case chatWindow = "chat.window"
  case chatAlwaysAllowed = "chat.always_allowed"
  case chatOfflineModels = "chat.offline_models"
  case howtoChat = "howto.chat"

  case generalWindow = "general.window"
  case generalShortcuts = "general.shortcuts"
  case generalClipboard = "general.clipboard"
  case generalStartup = "general.startup"
  case generalLanguage = "general.language"
  case notificationsPopup = "notifications.popup"
  case notificationsPlacement = "notifications.placement"
  case generalRecordingSafeguards = "general.recording_safeguards"
  case generalWelcomeTour = "general.welcome_tour"
  case generalSupport = "general.support"
  case generalReset = "general.reset"
  case generalUpdates = "general.updates"

  case accountChatGPT = "account.chatgpt"
  case accountOpenRouter = "account.openrouter"
  case accountGoogleKey = "account.google_key"
  case accountOpenAIKey = "account.openai_key"
  case accountAnthropicKey = "account.anthropic_key"
  case accountXAIKey = "account.xai_key"
  case accountOwnServer = "account.own_server"
  case accountGoogle = "account.google"
  case accountTrello = "account.trello"
  case accountMail = "account.mail"

  case privacyPermissions = "privacy.permissions"
  case privacyUsageData = "privacy.usage_data"
  case privacyPromise = "privacy.promise"
  case aiApps = "ai_apps.connect"
  case templates = "templates"
  case modelsImport = "models.import"

  var kind: SettingSectionKind {
    switch self {
    case .dictationModel, .dictationLanguage, .dictationMicrophone, .dictationPunctuation,
      .dictationMode, .dictationTuning, .dictationHallucinations, .dictationCleanup,
      .dictationFieldHint, .dictationOfflineModels, .dictationOpenRouter, .dictationInstructions,
      .dictationGlossary, .dictatePromptModel, .dictatePromptScreenContext,
      .dictatePromptQuickPrompts, .dictatePromptInstructions, .writingStyle,
      .screenshotSave, .readAloudModel, .readAloudVoice, .readAloudSpeed, .readAloudSmartRewrite,
      .readAloudRewritePrompt, .meetingsTranscriptionModel, .meetingsSummaryModel,
      .meetingsChunkInterval, .meetingsSpeakers, .meetingsSafeguard, .chatModel, .chatAppearance, .chatOpenRouter,
      .chatChatGPTPlan, .chatWebSearch, .chatSystemPrompt, .chatCommands, .chatMemory, .chatFolders,
      .chatFolderMap, .chatWindow, .chatAlwaysAllowed, .chatOfflineModels, .generalWindow,
      .generalShortcuts, .generalClipboard, .generalStartup, .notificationsPopup,
      .notificationsPlacement, .generalRecordingSafeguards, .generalUpdates, .privacyPermissions,
      .privacyUsageData, .aiApps, .templates:
      return .setting
    case .dictatePromptLocalServer, .accountChatGPT, .accountOpenRouter, .accountGoogleKey,
      .accountOpenAIKey, .accountAnthropicKey, .accountXAIKey, .accountOwnServer, .accountGoogle,
      .accountTrello, .accountMail:
      return .account
    case .meetingsClaude, .generalWelcomeTour, .generalReset, .modelsImport:
      return .action
    case .howtoDictation, .howtoDictatePrompt, .howtoScreenshot, .howtoReadAloud, .howtoChat,
      .meetingsOverview, .generalLanguage, .generalSupport, .privacyPromise:
      return .info
    }
  }

  /// `MCPSettingsCatalog` ids of the settings this section shows. Empty when none of its
  /// controls is in the catalog yet.
  var settingIDs: [String] {
    switch self {
    case .dictationModel:
      return ["dictation.transcription_model"]
    case .dictationLanguage:
      return ["dictation.language"]
    case .dictationPunctuation:
      return ["dictation.punctuation"]
    case .dictationTuning:
      return ["dictation.temperature", "dictation.thinking_effort"]
    case .dictationCleanup:
      return ["dictation.cleanup"]
    case .dictationFieldHint:
      return ["dictation.field_hint"]
    case .dictationOpenRouter:
      return ["dictation.openrouter_model_id"]
    case .dictatePromptModel:
      return ["dictate_prompt.model"]
    case .dictatePromptLocalServer:
      return ["dictate_prompt.local_model_id"]
    case .dictatePromptScreenContext:
      return ["dictate_prompt.field_text_context", "dictate_prompt.screenshot_context"]
    case .dictatePromptQuickPrompts:
      return ["dictate_prompt.quick_prompts", "dictate_prompt.learned_quick_prompts"]
    case .writingStyle:
      return ["writing_style.enabled", "improvement.model"]
    case .screenshotSave:
      return ["screenshot.save_enabled"]
    case .readAloudModel:
      return ["read_aloud.model"]
    case .readAloudVoice:
      return [
        "read_aloud.voice.gemini", "read_aloud.voice.openai", "read_aloud.voice.xai",
        "read_aloud.voice.system", "read_aloud.voice.qwen3",
      ]
    case .readAloudSpeed:
      return ["read_aloud.speed"]
    case .readAloudSmartRewrite:
      return ["read_aloud.smart_rewrite"]
    case .meetingsTranscriptionModel:
      return ["meetings.transcription_model"]
    case .meetingsSummaryModel:
      return ["meetings.summary_model"]
    case .meetingsChunkInterval:
      return ["meetings.chunk_interval"]
    case .meetingsSpeakers:
      return ["meetings.recognize_speakers"]
    case .meetingsSafeguard:
      return ["meetings.safeguard_duration"]
    case .chatModel:
      return ["chat.model"]
    case .chatOpenRouter:
      return ["chat.openrouter_model_id"]
    case .chatChatGPTPlan:
      return ["chat.chatgpt_plan_model_id"]
    case .chatWebSearch:
      return ["chat.claude_web_search"]
    case .chatWindow:
      return ["chat.close_on_focus_loss"]
    case .generalWindow:
      return ["window.settings_close_on_focus_loss"]
    case .generalShortcuts:
      return [
        "shortcuts.dictate", "shortcuts.dictate_prompt", "shortcuts.screenshot",
        "shortcuts.read_aloud", "shortcuts.read_aloud_prompt", "shortcuts.add_to_glossary",
        "shortcuts.live_dictate", "shortcuts.paste_last_dictation", "shortcuts.open_chat", "shortcuts.open_settings",
        "dictation.fn_key",
      ]
    case .generalClipboard:
      return [
        "clipboard.auto_paste", "clipboard.restore_after_paste", "clipboard.clear_after_auto_paste",
      ]
    case .generalStartup:
      return ["general.launch_at_login"]
    case .notificationsPopup:
      return ["notifications.enabled"]
    case .notificationsPlacement:
      return ["notifications.position", "notifications.duration"]
    case .generalRecordingSafeguards:
      return ["recording.confirm_above_duration"]
    case .accountOwnServer:
      return ["chat.custom_endpoint_model_id"]
    case .privacyUsageData:
      return ["privacy.save_usage_data"]
    case .dictationMicrophone, .dictationMode, .dictationHallucinations, .dictationOfflineModels,
      .dictationInstructions, .dictationGlossary, .dictatePromptInstructions, .howtoDictation,
      .howtoDictatePrompt, .howtoScreenshot, .readAloudRewritePrompt, .howtoReadAloud,
      .meetingsOverview, .meetingsClaude, .chatAppearance, .chatSystemPrompt, .chatCommands,
      .chatMemory, .chatFolders, .chatFolderMap, .chatAlwaysAllowed, .chatOfflineModels, .howtoChat,
      .generalLanguage, .generalWelcomeTour, .generalSupport, .generalReset, .generalUpdates,
      .accountChatGPT, .accountOpenRouter, .accountGoogleKey, .accountOpenAIKey,
      .accountAnthropicKey, .accountXAIKey, .accountGoogle, .accountTrello, .accountMail,
      .privacyPermissions, .privacyPromise, .aiApps, .templates, .modelsImport:
      return []
    }
  }
}
