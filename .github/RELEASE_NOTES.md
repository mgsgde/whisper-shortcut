## Dictation and Dictate Prompt
- Dictate Prompt's read-only tools are now off unless you turn them on. Before, having any connection set up was enough to use them for every request. If you switched them on yourself, your setting is kept.
- Dictate Prompt with Gemini now retries automatically if the connection drops before any text arrives, instead of failing with a network error.
- With Gemini 3.5 Transcribe, a recording that contains only a name from your glossary is no longer discarded.
- Pressing Dictate Prompt no longer starts the speech detection download if no audio will be sent to the cloud.
- Adding to your glossary from a selection no longer takes keyboard focus away from the Dictate Prompt card or the speaking indicator.
- Fixed cases where Dictate Live or Read Aloud could restore the wrong clipboard content.
- The Dictate Prompt card no longer disappears unexpectedly.

## Chat
- Gemini answers recover more reliably after a dropped connection, and cancelling during a retry stops the request.
- When using smaller models, Chat no longer asks for confirmation just to read your app instructions.

## Meetings
- Meeting audio is now kept if saving the transcript or finishing the recording fails.
- If capturing system audio is interrupted, it no longer has to stay off for the rest of the meeting.
- Meeting settings now tell you when the selected model cannot label speakers.

## Welcome Tour, Menu and Settings
- You can press Return to continue or finish the welcome tour, once the current step's main action is done.
- The German medical term lists are only offered if you dictate in German, or use automatic language detection on a German Mac.
- Dictate Live now sits directly below Dictate in the menu bar menu, and double separator lines are gone.

## Updates and Writing Style
- Switching from the Latest to the Stable update channel now cancels a Latest update that was waiting to be installed.
- The app no longer restarts for an automatic update while a Chat answer is still being written.
- Updates to your writing style profile are no longer lost with certain line break formats or after you delete a section heading.

## Installation
Download the DMG from the [releases page](https://github.com/mgsgde/whisper-shortcut/releases), open it, and drag WhisperShortcut to your Applications folder.

**Full changelog:** https://github.com/mgsgde/whisper-shortcut/compare/v9.17...v9.18
