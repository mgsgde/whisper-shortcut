# Chat knows the app: settings text in one place, Ask in Chat, always-on index

Status: PR 1 merged (#614), PR 2 merged (#615), PR 3 open (branch `feat/chat-app-index`): ten questions on undocumented settings, Gemini 3.6 Flash, 10/10 right with the index, 4/10 without. Index ~2.4k tokens (head 8.9–9.3k chars), above the 1–1.5k first target; feature digest alone is ~1.1k. PR 4 dropped, see below.

## Why

Magnus (2026-12-02): when he uses the Chat, it should always know everything about the app.
Today it does not:

- Chat learns about the app only through `list_whisper_shortcut_docs` / `read_whisper_shortcut_doc`
  (hand-written `README.md` + `docs/guide.md`), and only when the model decides to call them.
- 23 of 54 settings-section titles are not mentioned in README or guide at all.
- `MCPSettingsCatalog` (the list `app_settings` and MCP read) has titles but no descriptions, and
  the two toggles shipped this week (Clean up dictation, Names from the text field) are missing.
- The best explanation of each setting is its caption in the Settings UI, which Chat never sees.

Consulted Gemini 4 Neon and Fable 5.2 (2026-12-02). Both: one source of truth in code, enforced
by tests, and a compact always-in-context index instead of relying on a tool call. Fable's
corrections adopted: the caption *is* the documentation (no second hand-written "why"); live
values for bool/enum settings only, never strings, lists, paths or accounts; start the index at
~1–1.5k tokens and measure before growing it; German UI names next to English ones; non-setting
sections (How to Use, Support, accounts) need their own kind. Cloud prompt caching is not
guaranteed (OpenRouter none found, Gemini implicit only), so budget the index as uncached.

Deviation from Fable, on a code fact: Settings toggles use at least three layouts with custom
setters (permission prompts, consent alerts), so PR 1 moves only the *text* into one table and
leaves every layout as it is. No generic row renderer.

## PRs

1. **Settings text in one table.** `SettingTexts` holds title + caption per catalog id; the
   Settings views read their strings from it (rendering unchanged); `get_settings` and
   `app_settings review` return the caption as `description`. Catalog gets
   `dictation.field_hint` and `dictation.cleanup`. Tests: every text id exists in the catalog;
   catalog bool/enum ids without text may only shrink (pending list).
   Done: screenshots DE/EN unchanged; both new toggles visible in `app_settings review`.
2. **`SettingSectionID`, `SectionHeader(section:)`, Ask in Chat icon.** Section kinds: setting,
   account, action, info. Click opens Chat with an unsent question; the section's captions and
   bool/enum values are injected. Hidden in Dictation-only mode.
   Done: cloud model and offline Qwen3 4B both name the correct current value.
3. **Cloud index.** Shared builder with `OfflineChatAppContext`; index at the head of the system
   instruction, bool/enum values at the tail; token-budget test; UserDefaults kill switch; cached
   tokens logged per provider. Done: ten questions about today-undocumented features answered.
4. **Slim `guide.md`.** Dropped (2026-12-02). Read in full: the guide is almost all feature and
   workflow prose; the per-setting parts (temperature, thinking effort, microphone, Fn key) have no
   caption in `SettingTexts` yet, so cutting them would make Chat know less. The guide is only read
   on demand, so its size costs nothing per turn. Follow-up instead: give the 33
   `SettingTexts.pendingCatalogIDs` their Settings captions, then decide per caption whether it goes
   into the index head (each adds ~40 tokens to every cloud turn) or only into `get_settings`.
