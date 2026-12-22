---
name: run-whisper-shortcut
description: Build, launch, drive, screenshot, and walk through the WhisperShortcut macOS menu-bar app from a user's perspective. Use when asked to run, start, launch, build, screenshot, test onboarding, cognitive walkthrough, first-run activation, or visually confirm UI changes in the real app (not just tests). Covers Welcome onboarding, status menu, Settings, and Chat.
---

# Run WhisperShortcut

WhisperShortcut is a macOS **menu-bar-only** app (`LSUIElement: true` — no Dock icon,
no main window). Every surface is reached through the status-item menu: Dictate,
Dictate Prompt, Screenshot, Read Aloud, **Chat**, **Settings…**, Quit.

Because there's no window to "just open," you drive it through
[`driver.sh`](driver.sh) — a bash harness that opens the status menu and clicks items
via `osascript`/System Events, and saves PNGs via `screencapture`. **This is the
primary agent path.** Paths below are relative to the submodule root (`whisper-shortcut/`).
From the parent workspace, prefix with `cd whisper-shortcut &&`. This only works on
**macOS** with a logged-in GUI (Aqua) session — there is no Linux/headless path.

## Prerequisites

- **macOS + Xcode** (built here with Xcode 26.5). A signing identity is auto-detected;
  with none it falls back to ad-hoc signing (keychain re-prompts on rebuilds, but it runs).
- **Two TCC permissions granted to the terminal app that runs the driver** (Terminal,
  iTerm, VS Code, Cursor, …) — System Settings ▸ Privacy & Security:
  - **Accessibility** — so System Events can click the menu. Without it, clicks silently no-op.
  - **Screen Recording** — so `screencapture` can read the display. Without it,
    `screencapture` prints `could not create image from display`.
  These are one-time, per-terminal-app grants. You cannot set them from the CLI (the
  TCC DB is SIP-protected); the user grants them in System Settings, then re-run.

## Build & launch

```bash
# Rebuild and relaunch (builds AND restarts the running app). ~1–3 min cold.
bash scripts/rebuild-and-restart.sh
# or, via the driver (same thing):
bash .agents/skills/run-whisper-shortcut/driver.sh build
```

The app bundle lands at `build/DerivedData/Build/Products/Debug/WhisperShortcut Dev.app`.
If it's already built and you only need it running:

```bash
bash .agents/skills/run-whisper-shortcut/driver.sh ensure   # launch if not already running
```

**Worktree builds are sidecars.** `rebuild-and-restart.sh` run from a `.claude/worktrees/` checkout launches
the build as a *sidecar* (`--sidecar`, badge TEST, no global hotkeys / Fn key / MCP / Sparkle) next to the
user's own instance and never kills it; use `--replace` to take over instead. Both share the process name
"WhisperShortcut Dev", so the driver targets the instance running from this checkout's bundle by pid and
`quit` only kills that pid. Hotkey-driven features cannot be tested in a sidecar; the menu can.
But a plain sidecar **shares the Dev build's settings, data and keychain**: do not flip settings,
reset onboarding or edit the glossary there. Use a test profile for that.

### Test profiles — the default for looking at UI

```bash
# Fresh, isolated instance: first-launch state (Welcome window), own settings/data, keys in memory.
bash scripts/rebuild-and-restart.sh --sidecar --profile demo --fresh
WS_PROFILE=demo bash .agents/skills/run-whisper-shortcut/driver.sh shot "Settings…" settings
WS_PROFILE=demo bash .agents/skills/run-whisper-shortcut/driver.sh quit     # kills only that pid
```

A profile is a copy of the build with its own bundle id `com.magnusgoedde.whispershortcut.dev.profile.<name>`
(so macOS gives it its own container: UserDefaults, Application Support, Documents, Logs), re-signed
without the keychain group; the app keeps keys in memory only, sends no telemetry, never touches the
login item or the 🌐 key setting, and is always a sidecar (badge **TEST <name>**, tooltip names the
profile). It refuses to run (exit 78, `TEST-PROFILE: refusing …` in the log) if that isolation is not
in place. Flags: `--fresh` (wipe that profile first), `--no-models` (see no offline models; downloads
stay blocked), `--allow-model-downloads`, `--no-build` (relaunch the existing build), `--app-arg <arg>`.
Models are shared read-only from the Dev container (`WS_PROFILE_MODELS_FROM=dev|release`), never
re-downloaded. Not isolated: TCC (the profile asks for Microphone / Accessibility / Screen Recording as
a new app) and the unified log subsystem. `bash scripts/test-profile-selfcheck.sh` proves the daily
instances stay byte-identical. **New or changed UI must be looked at in a profile instance**, with
screenshots, before it ships.

**Settings below the fold, without scrolling.** You can't scroll a profile window. computer-use can't
grant a profile app, AX sees no windows, and synthetic scroll events are ignored. Open it where you
need it instead:
- launch flags: `--settings-tab meetings|general|dictate|permissions|about` and
  `--settings-section <SettingSectionID raw value>`, e.g. `meetings.speakers`. The section flag also
  opens every Advanced group.
- capture by window id, which works even when the window is covered: get the CGWindowID of the
  "Settings" window for the profile pid via `CGWindowListCopyWindowInfo`, then
  `screencapture -x -o -l <id> out.png`.
- for a "not downloaded" state, add `--download not-started`. It is a stub, nothing downloads.

Example:
`open -n <profile app> --args --sidecar --profile <name> --settings-tab meetings --settings-section meetings.speakers --download not-started`

**Dictate end to end on a WAV.** A profile has no global hotkeys and its microphone records the room,
so launch with `--dictate-audio-file <absolute.wav>` (test profile only): the status-menu item
`Dictate` then skips the microphone and runs the unchanged Dictate pipeline on that file (same
model, post-processing, cleanup step, clipboard copy, history entry; no paste needed). The log shows
`TEST-DICTATE-FILE: using <name>`. Profiles keep keys in memory, so pass them at launch, never printed:
`open -n --env GEMINI_API_KEY="$KEY" <profile app> --args --sidecar --profile <name> --dictate-audio-file /abs/clip.wav`,
then `bash $D open Dictate` and read the result from the clipboard or `Recent Transcriptions`.

## Run (agent path) — the driver

```bash
D=.agents/skills/run-whisper-shortcut/driver.sh

bash $D items                      # list status-menu item names (sanity check it's driveable)
bash $D shot "Settings…" settings  # open Settings, screenshot its window → /tmp/ws-settings.png
bash $D close                      # close the front window
bash $D shot Chat chat             # open Chat, screenshot it → /tmp/ws-chat.png
bash $D close
bash $D menu menu                  # open the status menu itself, screenshot → /tmp/ws-menu.png
bash $D quit                       # quit the app
```

Other commands: `open <MenuItem>` (click an item, no screenshot), `ss [name]`
(screenshot the front window cropped, or full screen if none). Menu item names are
the main items are: `Dictate`, `Dictate Prompt`, `Screenshot`, `Read Aloud`, `Chat`,
`Stop`, `Copy Last Transcription`, `Recent Transcriptions`, `Settings…`,
`Send Feedback` (has a per-channel submenu), `Rate WhisperShortcut`, `Quit WhisperShortcut`,
plus `Add Selection to Glossary` (`#if !APP_STORE`) and `Welcome Tour…`, plus conditional rows
(`Finish setup…`, `Review Changes from AI Apps…`, meeting-retry rows). `Stop` is hidden unless an
operation is active, and `Read Aloud` is wrapped
in `#if !APP_STORE`, so it is **absent from the App Store build**. `Settings…` opens the window titled
**Settings** — note the trailing **Unicode ellipsis (U+2026), not three periods**, and quote it
in the shell. This menu has been renamed before (`Configure` → `Settings…`), so run
`bash $D items` to confirm the live names before scripting against one; a stale name fails with
`Can't get menu item "…" (-1728)`.

Screenshots go to `/tmp/ws-<name>.png` (override with `WS_SHOT_DIR`). `shot`/`ss`
**crop to the front WhisperShortcut window** (clean, window-only image); `menu` and a
windowless `ss` capture the full screen. **Always actually read the PNG** with the Read
tool — a blank or error frame means a permission is missing or the window didn't open in
time.

Run in German: `bash driver.sh quit; WS_LANG=de bash driver.sh ensure`. Menu items and window
titles are then German ("Einstellungen…"), so use `driver.sh items` for the live names. Check
every Settings tab for clipped labels; German runs about 30 % longer than English.

## Onboarding & first-run (user-perspective testing)

The Welcome window appears on launch when `hasCompletedOnboarding` is false
(`UserDefaultsKeys.hasCompletedOnboarding`, bundle `com.magnusgoedde.whispershortcut.dev` for the Debug build).
Re-open it from the status menu ▸ "Welcome Tour…" (or "Finish setup…" while setup is incomplete), or Settings ▸ About ▸ Welcome Tour.

### Reset levels

| Goal | Command | What it keeps |
| --- | --- | --- |
| Re-show Welcome (with `WS_PROFILE` only; without it, quits and resets the Dev app) | `WS_PROFILE=<name> bash $D onboarding-reset` | Keychain API keys, app data, preferences |
| True first-run (destructive) | `bash $D onboarding-wipe` | Keychain only — deletes the app container |
| True first-run, isolated (preferred) | `bash scripts/rebuild-and-restart.sh --sidecar --profile <name> --fresh` | Nothing of any other instance is touched |

Only use `onboarding-wipe` (without `WS_PROFILE`) when you explicitly need a cold install of the Dev
build itself. Warn the user first. With `WS_PROFILE=<name>` it wipes only that profile.

### Walk through Welcome

Welcome listens for **arrow keys** when no text field is focused: `123` = back, `124` =
forward. Footer **Continue** respects step gating (e.g. API key or offline Whisper before
permissions).

```bash
export WS_PROFILE=demo            # test profile (build it first, see "Test profiles")
bash $D onboarding-reset
bash $D activate
bash $D ss welcome-intro          # screenshot current front window
bash $D key 124                   # → Privacy
bash $D ss welcome-privacy
bash $D key 124                   # → API keys (scroll may hide offline card)
bash $D ss welcome-apikeys
# … repeat per step; use key 123 to go back
```

Scroll inside the Welcome panel: focus the window (`activate`), move the mouse over it,
then scroll — System Events scroll is flaky; prefer arrow keys for step navigation.

Re-show without relaunch: `bash $D open "Welcome Tour…"`, or Settings ▸ About ▸ Welcome Tour.

### Cognitive walkthrough (activation audit)

After UI/onboarding changes, run this checklist and **read every screenshot**:

1. With `WS_PROFILE=<name>` set: `onboarding-reset` (or `onboarding-wipe` for full cold start).
2. Count steps and seconds until first successful dictate (or first "ready" state).
3. Note every friction point (external tabs for API keys, mic permission, model download).
4. Log findings in plain English for the user.

Report template:

```markdown
## Walkthrough: [feature]
- Reset: onboarding-reset | onboarding-wipe
- Steps to first success: N / ~Xs
- Blockers: …
- Screenshots: /tmp/ws-….png
```

Qualitative walkthrough beats aggregate metrics at low download volume. Pair with skill
**view-logs-via-bash** (`ONBOARDING:` category) when debugging failures.

## Run (human path)

`open "build/DerivedData/Build/Products/Debug/WhisperShortcut Dev.app"` — a menu-bar icon
appears (no window). Click it to use the menu manually. Useless for an agent: nothing
to observe programmatically without the driver.

## Test

`bash scripts/run-tests.sh` (see the always-applied rule in `.cursor/rules/index.mdc`). One
non-obvious gotcha worth keeping here: the plan uses **Swift Testing**, so the `xcodebuild`
summary prints a misleading `** TEST SUCCEEDED ** … Executed 0 tests` — judge the run by the
script's exit status and the `✔ Test run with N tests … passed` line, not the XCTest count.

## Gotchas

- **No window exists until you open one.** `osascript ... count of windows` is 0 at
  launch. The status item lives in `menu bar 2` of the process (`menu bar 1` is the app
  menu). The driver clicks `menu bar item 1 of menu bar 2`.
- **Two separate permissions, two separate failure modes.** Accessibility missing →
  clicks no-op silently (menu never opens, no error). Screen Recording missing →
  `screencapture` errors loudly. Diagnose them independently.
- **AppleScript number→string concatenation inserts commas.** `(x as integer) & " "`
  yields `464,  , 233` (a coerced list), which breaks `screencapture -R`. Coerce each
  value `as text` first. The driver already does this; don't "simplify" it back.
- **`screencapture -R` uses screen *points*, not Retina pixels.** Window
  position/size from System Events are already in points, so they feed `-R` directly;
  the saved PNG comes out at 2× (e.g. an 800×684-pt window → 1600×1368 px).
- **A menu left open blocks the next click.** The driver dismisses with Escape
  (`key code 53`) after `items`/`menu`; if you script raw osascript, do the same or the
  next `click` lands on the open menu.
- **`rebuild-and-restart.sh` kills through `kill_unprotected`** (`scripts/lib/daily-app.sh`, exact name or bundle path), not
  `pkill -f WhisperShortcut` — the latter also matches the script's own path. Don't
  swap it back.
- **First launch may pop a Welcome window** (if onboarding isn't complete) or Settings
  (if no API key is set), instead of going straight to idle. `front_window_bounds`
  will then crop whatever window is frontmost. Use `WS_PROFILE=<name> bash $D onboarding-reset` + `ss` to test.
- **Onboarding close = completed.** Closing the Welcome window sets
  `hasCompletedOnboarding` (see `WelcomeWindowController.windowWillClose`). Use
  `WS_PROFILE=<name> bash $D onboarding-reset` to test again.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `screencapture: could not create image from display` | Grant **Screen Recording** to your terminal app, then re-run. |
| Menu never opens, `items` returns nothing / hangs | Grant **Accessibility** to your terminal app. |
| `screencapture: -R requires a valid rect` | Bounds came back malformed — ensure the window actually opened (raise the `sleep` after `open`), or the `as text` coercion was lost. |
| `❌ WhisperShortcut is not running` | `bash driver.sh build` (or `ensure` if already built). |
| Build fails on code signing | Expected without an Apple Development identity — it falls back to ad-hoc and still runs; re-run if the keychain prompt was dismissed. |
