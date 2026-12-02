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

  static let learnedQuickPrompts = SettingText(
    id: "dictate_prompt.learned_quick_prompts",
    title: LocalizedStringResource("Also show often-used prompts"),
    caption: LocalizedStringResource("While you record a Dictate Prompt, instructions you gave often in the last 30 days are offered as quick prompts too, below your own."),
    inIndex: true)

  static let fnKey = SettingText(
    id: "dictation.fn_key",
    title: LocalizedStringResource("Dictate with the Fn key"),
    caption: LocalizedStringResource("Pressing the 🌐 Fn key once starts dictation and pressing it again stops, in addition to the Dictate shortcut. Direct-download build only, and it needs the Accessibility permission."),
    inIndex: true)

  static let dictationLanguage = SettingText(
    id: "dictation.language",
    title: LocalizedStringResource("Dictation language"),
    caption: LocalizedStringResource("The language you dictate in. Auto-detect lets the model decide; pick a fixed language if short dictations come back in the wrong one."),
    inIndex: false)

  static let punctuation = SettingText(
    id: "dictation.punctuation",
    title: LocalizedStringResource("Punctuation (offline models)"),
    caption: LocalizedStringResource("Offline dictation models only. Automatic: the model sets punctuation itself. Only when spoken: nothing is added unless you say it („Punkt“, „Komma“, German only). Cloud models and meetings always keep the model's punctuation."),
    inIndex: true)

  static let dictationModel = SettingText(
    id: "dictation.transcription_model",
    title: LocalizedStringResource("Dictation model"),
    caption: LocalizedStringResource("The speech-to-text model for the Dictate shortcut. Cloud models need an API key or Google sign-in in Settings → Accounts; offline models run on this Mac after a one-time download."),
    inIndex: false)

  static let launchAtLogin = SettingText(
    id: "general.launch_at_login",
    title: LocalizedStringResource("Launch at login"),
    caption: LocalizedStringResource("Starts WhisperShortcut when you log in to your Mac, so the shortcuts work right away."),
    inIndex: false)

  static let meetingModel = SettingText(
    id: "meetings.transcription_model",
    title: LocalizedStringResource("Meeting transcription model"),
    caption: LocalizedStringResource("The speech-to-text model for meeting recordings. When none is set, meetings use the dictation model."),
    inIndex: false)

  static let notificationDuration = SettingText(
    id: "notifications.duration",
    title: LocalizedStringResource("Notification duration"),
    caption: LocalizedStringResource("How many seconds the status notification stays on screen."),
    inIndex: false)

  static let notificationPosition = SettingText(
    id: "notifications.position",
    title: LocalizedStringResource("Notification position"),
    caption: LocalizedStringResource("Where the status notification appears: one of the four corners, or centred at the top or bottom of the screen."),
    inIndex: false)

  static let geminiVoice = SettingText(
    id: "read_aloud.voice.gemini",
    title: LocalizedStringResource("Gemini voice"),
    caption: LocalizedStringResource("The voice Read Aloud uses with Gemini models. “Provider default” keeps Gemini's standard voice."),
    inIndex: false)

  static let openAIVoice = SettingText(
    id: "read_aloud.voice.openai",
    title: LocalizedStringResource("OpenAI voice"),
    caption: LocalizedStringResource("The voice Read Aloud uses with OpenAI models. “Provider default” keeps OpenAI's standard voice."),
    inIndex: false)

  static let xAIVoice = SettingText(
    id: "read_aloud.voice.xai",
    title: LocalizedStringResource("xAI voice"),
    caption: LocalizedStringResource("The voice Read Aloud uses with xAI models. “Provider default” keeps xAI's standard voice."),
    inIndex: false)

  static let systemVoice = SettingText(
    id: "read_aloud.voice.system",
    title: LocalizedStringResource("macOS voice"),
    caption: LocalizedStringResource("The voice Read Aloud uses with the built-in macOS speech, offline and free. More voices can be downloaded in macOS System Settings → Accessibility → Spoken Content."),
    inIndex: false)

  static let qwen3Voice = SettingText(
    id: "read_aloud.voice.qwen3",
    title: LocalizedStringResource("Qwen3 voice"),
    caption: LocalizedStringResource("The speaker Read Aloud uses with the on-device Qwen3 models. Which speakers you can pick depends on the selected Qwen3 model."),
    inIndex: false)

  static let all: [SettingText] = [
    fieldHint, cleanup, settingsCloseOnFocusLoss, chatCloseOnFocusLoss, claudeWebSearch,
    dictatePromptTools, screenshotSave, smartRewrite,
    chatModel, autoPaste, restoreClipboard, clearClipboard, fieldTextContext, dictatePromptModel,
    screenshotContext, temperature, thinkingEffort, improvementModel, chunkInterval, meetingSafeguard,
    meetingSummaryModel, notificationsEnabled, saveUsageData, readAloudModel, readAloudSpeed,
    recordingConfirm, writingStyleEnabled,
    learnedQuickPrompts, fnKey, dictationLanguage, punctuation, dictationModel,
    launchAtLogin, meetingModel, notificationDuration, notificationPosition, geminiVoice,
    openAIVoice, xAIVoice, systemVoice, qwen3Voice,
  ]

  static let byID: [String: SettingText] = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

  /// Catalog ids without a SettingText yet. Keep empty: a new setting gets its entry here.
  static let pendingCatalogIDs: Set<String> = []
}
