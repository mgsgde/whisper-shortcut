import Foundation

/// Title and caption of a setting as shown in Settings, keyed by its MCPSettingsCatalog id.
/// The Settings view and the catalog (Chat `app_settings`, MCP `get_settings`) both read
/// these, so what Chat says about a setting is what the user sees under its switch.
struct SettingText {
  let id: String
  let title: LocalizedStringResource
  let caption: LocalizedStringResource
  /// Caption also goes into the always-on cloud Chat index (ChatAppIndex head). Each one
  /// costs ~40 tokens on every cloud chat turn, so only settings whose effect the title does not
  /// tell. `get_settings` returns every caption regardless.
  let inIndex: Bool
  /// English, for Chat/MCP: the string-catalog key is the English text.
  var englishTitle: String { title.key }
  var englishCaption: String { caption.key }
}

enum SettingTexts {
  static let fieldHint = SettingText(
    id: "dictation.field_hint",
    title: LocalizedStringResource("Use names from the field as spelling hints"),
    caption: LocalizedStringResource("When you dictate into a field that already has text, names written there (a colleague or product in a chat thread, for example) are sent to OpenAI as spelling hints, so they come back spelled the same way. Only capitalised words are sent, never the whole text, and nothing from password fields. The transcript itself stays word for word."),
    inIndex: true)

  static let cleanup = SettingText(
    id: "dictation.cleanup",
    title: LocalizedStringResource("Clean up the transcript before inserting it"),
    caption: LocalizedStringResource("A second, fast text model from the same provider removes filler words, keeps only the corrected version when you correct yourself, and turns spoken punctuation like “comma” into symbols. It adds no content of its own; if it fails or takes too long, the plain transcript is inserted. Adds about a quarter second, up to a second for long dictations. Works best with Gemini 3.5 Transcribe."),
    inIndex: true)

  static let settingsCloseOnFocusLoss = SettingText(
    id: "window.settings_close_on_focus_loss",
    title: LocalizedStringResource("Close Settings when clicking outside"),
    caption: LocalizedStringResource("Closes Settings as soon as another app or window is focused. Turn this off if you follow API-key links — the browser would otherwise dismiss Settings."),
    inIndex: false)

  static let chatCloseOnFocusLoss = SettingText(
    id: "chat.close_on_focus_loss",
    title: LocalizedStringResource("Close Chat when clicking outside"),
    caption: LocalizedStringResource("Closes Chat when another app is focused. Pin the window with /pin if you want it to stay open."),
    inIndex: false)

  static let claudeWebSearch = SettingText(
    id: "chat.claude_web_search",
    title: LocalizedStringResource("Let Claude search the web"),
    caption: LocalizedStringResource("Anthropic bills $10 per 1,000 searches on your API key, plus the tokens of the results. Claude searches at most 5 times per message, and only when a question needs current information."),
    inIndex: true)

  static let dictatePromptTools = SettingText(
    id: "dictate_prompt.tools_enabled",
    title: LocalizedStringResource("Let Dictate Prompt use read-only tools"),
    caption: LocalizedStringResource("Only for Gemini models, and only for what you have connected in Settings → Accounts. Nothing is changed, created or sent. A lookup adds a few seconds to that one request."),
    inIndex: true)

  static let screenshotSave = SettingText(
    id: "screenshot.save_enabled",
    title: LocalizedStringResource("Save screenshots to a folder"),
    caption: LocalizedStringResource("Applies to both the Screenshot shortcut and the in-chat Screenshot button. The clipboard still receives the image as before."),
    inIndex: false)

  static let smartRewrite = SettingText(
    id: "read_aloud.smart_rewrite",
    title: LocalizedStringResource("Rewrite text for speech before reading aloud"),
    caption: LocalizedStringResource("Adds one short model call before reading."),
    inIndex: true)

  static let chatModel = SettingText(
    id: "chat.model",
    title: LocalizedStringResource("Chat Model"),
    caption: LocalizedStringResource("Which model answers in the chat. Keys and accounts live under Accounts."),
    inIndex: false)

  static let autoPaste = SettingText(
    id: "clipboard.auto_paste",
    title: LocalizedStringResource("Auto-paste:"),
    caption: LocalizedStringResource("Pastes the result at the cursor (⌘V). Needs Accessibility permission."),
    inIndex: false)

  static let restoreClipboard = SettingText(
    id: "clipboard.restore_after_paste",
    title: LocalizedStringResource("Restore previous"),
    caption: LocalizedStringResource("Puts back what you had copied before, right after pasting."),
    inIndex: true)

  static let clearClipboard = SettingText(
    id: "clipboard.clear_after_auto_paste",
    title: LocalizedStringResource("Empty it"),
    caption: LocalizedStringResource("Empties the clipboard after pasting, so a later ⌘V cannot paste an earlier dictation. Copy Last Transcription still works."),
    inIndex: false)

  static let fieldTextContext = SettingText(
    id: "dictate_prompt.field_text_context",
    title: LocalizedStringResource("Text around cursor:"),
    caption: LocalizedStringResource("When nothing is selected, sends the text of the field you are writing in, up to 3,000 characters before the cursor and 1,000 after, so the result fits what is already there. Never from password fields or password managers."),
    inIndex: true)

  static let dictatePromptModel = SettingText(
    id: "dictate_prompt.model",
    title: LocalizedStringResource("Dictate Prompt Model"),
    caption: LocalizedStringResource("Choose the model that hears your spoken instruction and applies it to the selected text"),
    inIndex: false)

  static let screenshotContext = SettingText(
    id: "dictate_prompt.screenshot_context",
    title: LocalizedStringResource("Front window picture:"),
    caption: LocalizedStringResource("When nothing is selected, sends a picture of the front window, never the whole screen, unless the text around the cursor already gives enough to go on. Never for password fields or password managers."),
    inIndex: true)

  static let temperature = SettingText(
    id: "dictation.temperature",
    title: LocalizedStringResource("Temperature:"),
    caption: LocalizedStringResource("Lower means more literal. WhisperShortcut uses 0.0, which reproduces what was said. Sending no value at all — as versions before 7.96 did — leaves the AI model on its own setting of 1.0, the most likely source of invented or swapped words."),
    inIndex: true)

  static let thinkingEffort = SettingText(
    id: "dictation.thinking_effort",
    title: LocalizedStringResource("Thinking effort:"),
    caption: LocalizedStringResource("More thinking can help on hard audio, accents, and unusual vocabulary, at the cost of latency — on Flash-Lite the cost is close to zero, on Pro it roughly doubles. Only Flash-Lite can run at Minimal; the other Gemini models are clamped to Low."),
    inIndex: true)

  static let improvementModel = SettingText(
    id: "improvement.model",
    title: LocalizedStringResource("Writing Style Model"),
    caption: LocalizedStringResource("The model that drafts your writing style profile from your messages."),
    inIndex: false)

  static let chunkInterval = SettingText(
    id: "meetings.chunk_interval",
    title: LocalizedStringResource("Interval:"),
    caption: LocalizedStringResource("Shorter intervals provide more responsive updates but use more API calls."),
    inIndex: true)

  static let meetingSafeguard = SettingText(
    id: "meetings.safeguard_duration",
    title: LocalizedStringResource("Ask when meeting longer than:"),
    caption: LocalizedStringResource("Choose \"Never\" to disable."),
    inIndex: true)

  static let meetingSummaryModel = SettingText(
    id: "meetings.summary_model",
    title: LocalizedStringResource("Meeting Summary Model"),
    caption: LocalizedStringResource("Model used for the rolling summary during the meeting and the final summary when it ends"),
    inIndex: false)

  static let notificationsEnabled = SettingText(
    id: "notifications.enabled",
    title: LocalizedStringResource("Show Notifications:"),
    caption: LocalizedStringResource("A small window shows the transcribed text and AI replies."),
    inIndex: false)

  static let saveUsageData = SettingText(
    id: "privacy.save_usage_data",
    title: LocalizedStringResource("Save usage data"),
    caption: LocalizedStringResource("Keeps your dictations, prompts and chats on this Mac so you can ask the Chat or a connected AI app why something went wrong and let it fix a term or a rule. Nothing reads it on its own."),
    inIndex: true)

  static let readAloudModel = SettingText(
    id: "read_aloud.model",
    title: LocalizedStringResource("Voice Model"),
    caption: LocalizedStringResource("Which provider generates the spoken audio. Pick the specific voice below."),
    inIndex: false)

  static let readAloudSpeed = SettingText(
    id: "read_aloud.speed",
    title: LocalizedStringResource("Speed:"),
    caption: LocalizedStringResource("How fast the audio is played back. Pitch is preserved."),
    inIndex: false)

  static let recordingConfirm = SettingText(
    id: "recording.confirm_above_duration",
    title: LocalizedStringResource("Ask when recording longer than:"),
    caption: LocalizedStringResource("Ask before processing long recordings to avoid accidental API usage"),
    inIndex: true)

  static let writingStyleEnabled = SettingText(
    id: "writing_style.enabled",
    title: LocalizedStringResource("Use my writing style in Dictate Prompt"),
    caption: LocalizedStringResource("Only Dictate Prompt uses it, so messages come out the way you write. Plain Dictate, Templates and Chat stay as they are. The app learns by itself from your sent Gmail and from what you dictate with Dictate into mail and chat apps such as Outlook, Mail, WhatsApp, Teams or Slack, not in the browser."),
    inIndex: true)

  static let all: [SettingText] = [
    fieldHint, cleanup, settingsCloseOnFocusLoss, chatCloseOnFocusLoss, claudeWebSearch,
    dictatePromptTools, screenshotSave, smartRewrite,
    chatModel, autoPaste, restoreClipboard, clearClipboard, fieldTextContext, dictatePromptModel,
    screenshotContext, temperature, thinkingEffort, improvementModel, chunkInterval, meetingSafeguard,
    meetingSummaryModel, notificationsEnabled, saveUsageData, readAloudModel, readAloudSpeed,
    recordingConfirm, writingStyleEnabled,
  ]

  static let byID: [String: SettingText] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

  /// Catalog bool/enum settings whose Settings row has no single static title+caption pair yet
  /// (the caption is interpolated, depends on mode, or the row has no caption). Shrink-only:
  /// SettingTextsTests fails if it grows. Remove an id once its text lives in this file.
  static let pendingCatalogIDs: Set<String> = [
    "dictate_prompt.learned_quick_prompts",
    "dictation.fn_key",
    "dictation.language",
    "dictation.punctuation",
    "dictation.transcription_model",
    "general.launch_at_login",
    "meetings.transcription_model",
    "notifications.duration",
    "notifications.position",
    "read_aloud.voice.gemini",
    "read_aloud.voice.openai",
    "read_aloud.voice.qwen3",
    "read_aloud.voice.system",
    "read_aloud.voice.xai",
  ]
}
