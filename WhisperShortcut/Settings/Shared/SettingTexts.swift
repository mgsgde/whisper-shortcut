import Foundation

/// Title and caption of a setting as shown in Settings, keyed by its MCPSettingsCatalog id.
/// The Settings view and the catalog (Chat `app_settings`, MCP `get_settings`) both read
/// these, so what Chat says about a setting is what the user sees under its switch.
struct SettingText {
  let id: String
  let title: LocalizedStringResource
  let caption: LocalizedStringResource
  /// English, for Chat/MCP: the string-catalog key is the English text.
  var englishTitle: String { title.key }
  var englishCaption: String { caption.key }
}

enum SettingTexts {
  static let fieldHint = SettingText(
    id: "dictation.field_hint",
    title: LocalizedStringResource("Use names from the field as spelling hints"),
    caption: LocalizedStringResource("When you dictate into a field that already has text, names written there (a colleague or product in a chat thread, for example) are sent to OpenAI as spelling hints, so they come back spelled the same way. Only capitalised words are sent, never the whole text, and nothing from password fields. The transcript itself stays word for word."))

  static let cleanup = SettingText(
    id: "dictation.cleanup",
    title: LocalizedStringResource("Clean up the transcript before inserting it"),
    caption: LocalizedStringResource("A second, fast text model from the same provider removes filler words, keeps only the corrected version when you correct yourself, and turns spoken punctuation like “comma” into symbols. It adds no content of its own; if it fails or takes too long, the plain transcript is inserted. Adds about a quarter second, up to a second for long dictations. Works best with Gemini 3.5 Transcribe."))

  static let settingsCloseOnFocusLoss = SettingText(
    id: "window.settings_close_on_focus_loss",
    title: LocalizedStringResource("Close Settings when clicking outside"),
    caption: LocalizedStringResource("Closes Settings as soon as another app or window is focused. Turn this off if you follow API-key links — the browser would otherwise dismiss Settings."))

  static let chatCloseOnFocusLoss = SettingText(
    id: "chat.close_on_focus_loss",
    title: LocalizedStringResource("Close Chat when clicking outside"),
    caption: LocalizedStringResource("Closes Chat when another app is focused. Pin the window with /pin if you want it to stay open."))

  static let claudeWebSearch = SettingText(
    id: "chat.claude_web_search",
    title: LocalizedStringResource("Let Claude search the web"),
    caption: LocalizedStringResource("Anthropic bills $10 per 1,000 searches on your API key, plus the tokens of the results. Claude searches at most 5 times per message, and only when a question needs current information."))

  static let dictatePromptTools = SettingText(
    id: "dictate_prompt.tools_enabled",
    title: LocalizedStringResource("Let Dictate Prompt use read-only tools"),
    caption: LocalizedStringResource("Only for Gemini models, and only for what you have connected in Settings → Accounts. Nothing is changed, created or sent. A lookup adds a few seconds to that one request."))

  static let screenshotSave = SettingText(
    id: "screenshot.save_enabled",
    title: LocalizedStringResource("Save screenshots to a folder"),
    caption: LocalizedStringResource("Applies to both the Screenshot shortcut and the in-chat Screenshot button. The clipboard still receives the image as before."))

  static let smartRewrite = SettingText(
    id: "read_aloud.smart_rewrite",
    title: LocalizedStringResource("Rewrite text for speech before reading aloud"),
    caption: LocalizedStringResource("Adds one short model call before reading."))

  static let all: [SettingText] = [
    fieldHint, cleanup, settingsCloseOnFocusLoss, chatCloseOnFocusLoss, claudeWebSearch,
    dictatePromptTools, screenshotSave, smartRewrite,
  ]

  static let byID: [String: SettingText] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

  /// Catalog bool/enum settings whose Settings row has no title+caption pair to move yet
  /// (picker-only rows, consent rows, custom layouts). Shrink-only: SettingTextsTests fails if
  /// it grows. Remove an id once its text lives in this file.
  static let pendingCatalogIDs: Set<String> = [
    "chat.model",
    "clipboard.auto_paste",
    "clipboard.clear_after_auto_paste",
    "clipboard.restore_after_paste",
    "dictate_prompt.field_text_context",
    "dictate_prompt.learned_quick_prompts",
    "dictate_prompt.model",
    "dictate_prompt.screenshot_context",
    "dictation.fn_key",
    "dictation.language",
    "dictation.punctuation",
    "dictation.temperature",
    "dictation.thinking_effort",
    "dictation.transcription_model",
    "general.launch_at_login",
    "improvement.model",
    "meetings.chunk_interval",
    "meetings.safeguard_duration",
    "meetings.summary_model",
    "meetings.transcription_model",
    "notifications.duration",
    "notifications.enabled",
    "notifications.position",
    "privacy.save_usage_data",
    "read_aloud.model",
    "read_aloud.speed",
    "read_aloud.voice.gemini",
    "read_aloud.voice.openai",
    "read_aloud.voice.qwen3",
    "read_aloud.voice.system",
    "read_aloud.voice.xai",
    "recording.confirm_above_duration",
    "writing_style.enabled",
  ]
}
