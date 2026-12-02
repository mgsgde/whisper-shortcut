## Dictate Prompt
- Dictate Prompt now skips calling the AI model entirely when it detects no speech in your recording, instead of waiting on a response to silence.
- Fixed a brief delay the first time you used Dictate Prompt, caused by the speech detector only loading on that first use.

## Dictation
- Added an optional cleanup step for Dictate: after transcription, a lightweight text model can tidy up filler words and formatting. Look for "Clean up dictation" in Settings.
- Gemini 3.8 Flash has been retired from dictation: if you had it selected, you've been moved to Gemini 3.1 Flash-Lite, and the built-in Gemini fallback is now Gemini 3.5 Transcribe.
- GPT Transcribe results now go through the same filler-word cleanup as other models.

## Chat
- Fixed a bug where Gemini chat could fail with an error after the model made several tool calls in parallel.

## Fixes and internal improvements
- Fixed an issue where connecting to Claude Desktop or Codex could leave behind stale tokens after switching between app builds.

## Installation
Download the DMG from the [releases page](https://github.com/mgsgde/whisper-shortcut/releases), open it, and drag WhisperShortcut to your Applications folder.

**Full changelog:** https://github.com/mgsgde/whisper-shortcut/compare/v9.13...v9.14
