## Diktat-Prompt
- Der Diktat-Prompt überspringt jetzt das KI-Modell komplett, wenn er keine Sprache in Ihrer Aufnahme erkennt, statt auf eine Antwort zur Stille zu warten.
- Eine kurze Verzögerung bei der ersten Nutzung des Diktat-Prompts behoben, die dadurch entstand, dass die Spracherkennung erst beim ersten Einsatz geladen wurde.

## Diktat
- Einen optionalen Aufräumschritt für das Diktat hinzugefügt: Nach der Transkription kann ein leichtgewichtiges Textmodell Füllwörter und Formatierung glätten. Zu finden unter „Diktat aufräumen" in den Einstellungen.
- Gemini 3.8 Flash wurde beim Diktat abgelöst: Falls Sie es ausgewählt hatten, wurden Sie auf Gemini 3.1 Flash-Lite umgestellt, und das eingebaute Gemini-Fallback-Modell ist jetzt Gemini 3.5 Transcribe.
- Ergebnisse von GPT Transcribe durchlaufen jetzt denselben Füllwörter-Aufräumschritt wie andere Modelle.

## Chat
- Einen Fehler behoben, bei dem der Gemini-Chat nach mehreren parallelen Tool-Aufrufen des Modells fehlschlagen konnte.

## Fehlerbehebungen und interne Verbesserungen
- Ein Problem behoben, bei dem die Verbindung zu Claude Desktop oder Codex nach dem Wechsel zwischen App-Builds veraltete Tokens zurücklassen konnte.

## Installation
Laden Sie das DMG von der [Release-Seite](https://github.com/mgsgde/whisper-shortcut/releases), öffnen Sie es und ziehen Sie WhisperShortcut in den Ordner „Programme".

**Alle Änderungen:** https://github.com/mgsgde/whisper-shortcut/compare/v9.13...v9.14
