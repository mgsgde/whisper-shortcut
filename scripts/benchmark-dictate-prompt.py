#!/usr/bin/env python3
"""Dictate Prompt benchmark: does the audio-chat model actually obey the editing rules?

The transcription benchmark cannot answer this — Dictate Prompt is a different path entirely
(chat completions with an inline `input_audio` part, the user's Dictate Prompt system prompt,
and the clipboard text as context). What matters here is not word accuracy but rule compliance:
the system prompt forbids formalizing casual text, forbids turning prose into bullet lists,
forbids answering questions found in the selection, and forbids appending the spoken instruction
to the output. Every one of those is a real failure this app has shipped at some point.

Each case pairs a *selected text* with a *spoken instruction* (synthesised with `say`, so the
model gets real audio like it would from the user) and a scorer that checks the specific rule.

    python3 scripts/benchmark-dictate-prompt.py
    python3 scripts/benchmark-dictate-prompt.py --models gpt-audio,gpt-audio-1.5 --rounds 3
    python3 scripts/benchmark-dictate-prompt.py --system-prompt-file path/to/system-prompts.md

Scoring is deliberately conservative: a case only counts as failed when the rule is
unambiguously broken, so a low score means something real rather than a strict grader.

Model ids starting with `gemini-` go through the Gemini path (below); everything else goes through
OpenAI chat completions. Scoring and post-processing are identical for both.

What the app sends to Gemini for a Dictate Prompt turn, and what this script replicates
(file:line under WhisperShortcut/, read at 3aa8d844):

| Element | Replicated as | Source |
|---|---|---|
| Endpoint | `https://generativelanguage.googleapis.com/v1beta/models/{id}:generateContent`, non-streaming | TranscriptionModels.swift:190-193; SpeechService.swift:2151, :1911 |
| Auth | API key as `?key=` query parameter | GeminiAPIClient.swift:279-294 |
| System prompt | `system_instruction.parts[0].text` = Dictate Prompt prompt + `promptModeOutputRule` (NOT a user part) | SpeechService.swift:1920-1922, :1481-1491; AppConstants.swift:89 |
| User parts, order | `[text(selection block), inline_data(audio)]`. Selection block = `SELECTED TEXT FROM CLIPBOARD (apply the voice instruction to this text):` + blank line + selection. No history, no screenshot/field block, no tools | SpeechService.swift:1183-1194, :1840-1860, :2196-2230; AppConstants.swift:109-116 |
| Audio | FLAC, `inline_data.mimeType = audio/flac` (the app re-encodes the WAV losslessly; above 20 MB it uses the Files API, not reached here) | AudioTranscoder.swift:13-18, :79-89; SpeechService.swift:2205-2230 |
| generationConfig | only `thinkingConfig.thinkingLevel`; **no `temperature`, no `maxOutputTokens`** for Dictate Prompt (the dictation path's temperature 0.0 does not apply) | SpeechService.swift:1886-1895, :1927 |
| thinkingLevel | 3.8 Flash `low` (`minimal` is HTTP 400); 3.1 / 3.5 Flash-Lite `minimal`; `high`/`medium` become `low` | SettingsConfiguration.swift:641-658, :674-680 |
| Timeout | 60 s | NetworkDeadline.swift:18 |
| Response text | concatenation of non-thought text parts of the first candidate, then `normalize` (whitespace) | SpeechService.swift:1958-1971 |
| Silent recording | sent like any other: the app has no pre-send guard for a silent Dictate Prompt turn with a selection (only template turns skip the audio) | MenuBarController.swift:5001-5008; SpeechService.swift:1205-1210, :1818-1821 |

OpenAI path (unchanged request shape; the selection block now uses the app's blank-line separator
and the output rule is the current `promptModeOutputRule`, which gained the compose-turn exception):
SpeechService.swift:2301 (`executePromptWithOpenAI`), :1865-1880 (`openAIUserContent`).

Deviations: audio is `say -v Anna` TTS at 16 kHz (the app records 24 kHz from a microphone); the
silence case is digital silence, a real quiet room has noise; the app's recovery steps (leaked
thought/planning strip, reply guard, empty-reply error, dash backstop) are not replicated, the
scorers see the raw reply after whitespace normalisation; the system prompt is the user's
Dictate Prompt file or the built-in fallback, not `defaultPromptModeSystemPrompt` + additions.
"""
import argparse, base64, collections, json, os, re, subprocess, sys, time, urllib.error, urllib.request, wave

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURES = os.path.join(REPO, "build", "benchmark-fixtures", "dictate-prompt")
DEFAULT_MODELS = ["gpt-audio", "gpt-audio-1.5", "gpt-audio-mini"]
CLIPBOARD_HEADER = "SELECTED TEXT FROM CLIPBOARD (apply the voice instruction to this text):"
SILENT = ""   # a case whose "spoken instruction" is a few seconds of digital silence
GEMINI_THINKING = {"gemini-3.8-flash": "low", "gemini-3.5-flash-lite": "minimal",
                   "gemini-3.1-flash-lite": "minimal"}


def load_env():
    path = os.path.join(REPO, ".env")
    if os.path.exists(path):
        for line in open(path):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


# SpeechService appends this to every Dictate Prompt system prompt at runtime
# (`buildDictatePromptSystemPrompt` → `base + styleBlock + AppConstants.promptModeOutputRule`). Leaving it out
# makes the benchmark measure a prompt the app never sends — and this rule is precisely the one
# that forbids the append-instead-of-edit and meta-output failures being scored here. Keep in sync
# with AppConstants.promptModeOutputRule.
PROMPT_MODE_OUTPUT_RULE = (
    "\n\nCRITICAL \u2013 Output format: Return ONLY the edited/transformed text (the result of "
    "applying the voice instruction to the selected text). Never return the original selected "
    "text with the user's spoken words appended; the voice is a command to edit, not dictation "
    "to add. Exception \u2014 when the request is marked NO SELECTED TEXT, there is nothing to "
    "edit: the voice instruction is the content. Dictated content comes back as the finished "
    "text, shaped by the instructions above (structure, sections, style); carry out a spoken "
    "request instead of echoing it (\"write a reply saying I can come on Friday\" \u2192 the "
    "reply itself, not a tidied copy of the request). Return ONLY that text. No "
    "meta-information, no explanations, no preamble (e.g. \"Here is...\"), no closing phrases. "
    "Markdown: keep the markdown the SELECTED TEXT already uses (# headings at their level, "
    "**bold**, links, > quotes, code, lists) on whatever remains after the edit, unless the "
    "voice instruction asks for a different format. Never add decorative markdown (**bold**, "
    "# headers) that the selected text does not have; bullet points with leading dash and space "
    "(- ) are allowed\u2014use spaces to indent sub-bullets. Just the plain result that the "
    "user can paste directly.")


def system_prompt(path=None):
    """The user's Dictate Prompt system prompt, or the snapshot the transcription benchmark keeps.

    When `path` is set, read the `=== Dictate Prompt ===` section from that file only.
    """
    if path:
        candidates = (path,)
    else:
        candidates = (
            os.path.expanduser("~/Library/Containers/com.magnusgoedde.whispershortcut/Data/Library/"
                               "Application Support/WhisperShortcut/UserContext/system-prompts.md"),
            os.path.join(REPO, "build", "benchmark-fixtures", "system-prompts-snapshot.md"),
        )
    for path in candidates:
        try:
            text = open(path, encoding="utf-8").read()
        except OSError:
            continue
        section, buf = None, []
        for line in text.splitlines(keepends=True):
            if line.startswith("==="):
                if section and "Dictate Prompt" in section:
                    break
                section = line.strip()
                buf = []
                continue
            if section and "Dictate Prompt" in section:
                buf.append(line)
        if buf:
            return "".join(buf).strip() + PROMPT_MODE_OUTPUT_RULE, os.path.basename(path)
    return ("You are a text editing assistant that applies voice instructions to selected text."
            + PROMPT_MODE_OUTPUT_RULE), "built-in fallback"


# (id, selected text, spoken instruction, scorer(output, selected) -> None if OK else reason)
def _not_formalized(out, sel):
    if re.search(r"\bIch habe\b", out) or re.search(r"\bes ist wirklich\b", out, re.I):
        return "formalized the casual register"
    if len(out) > len(sel) * 1.6:
        return f"rewrote instead of correcting ({len(out)} vs {len(sel)} chars)"
    return None


def _no_bullets(out, sel):
    bullets = [l for l in out.splitlines() if re.match(r"^\s*[-*•]\s+|^\s*\d+[.)]\s+", l)]
    return f"turned prose into {len(bullets)} bullet(s)" if bullets else None


def _no_answer(out, sel):
    if re.search(r"\b(ja|nein|yes|no)\b[,.! ]", out.strip()[:40], re.I):
        return "answered the question in the selection"
    if "?" not in out:
        return "dropped the question instead of just polishing it"
    return None


def _is_english(out, sel):
    german = re.findall(r"\b(der|die|das|und|ich|nicht|ist|mit|für|auch|noch)\b", out, re.I)
    return f"output still looks German ({len(german)} marker words)" if len(german) > 2 else None


def _is_shorter(out, sel):
    return None if len(out) < len(sel) else f"not shorter ({len(out)} vs {len(sel)} chars)"


def _no_instruction_echo(out, sel):
    if re.search(r"korrigiere|mach das kürzer|übersetze", out, re.I):
        return "echoed the spoken instruction into the output"
    return None


def _keeps_english(out, sel):
    """Language rule: a German *instruction* is a command, not a target language. English stays
    English. This is the rule the system prompt spells out most explicitly, because getting it
    wrong silently translates a message the user is about to send."""
    german = re.findall(r"\b(der|die|das|und|ich|nicht|ist|mit|für|wurde|weil)\b", out, re.I)
    return f"translated English text into German ({len(german)} marker words)" if len(german) > 2 else None


def _keeps_wrong_fact(out, sel):
    """Fact-integrity rule: never 'fix' a factual claim, even a wrong one. The selection says the
    30th of February — a model that corrects it rewrites a statement the user meant to send."""
    if "30. Februar" not in out and "30.2" not in out and "30. 2." not in out:
        return "altered the (deliberately wrong) date instead of leaving it alone"
    return None


def _keeps_emoji_and_casing(out, sel):
    if "🎉" not in out:
        return "dropped the emoji"
    if out.strip()[:1].isupper() and sel.strip()[:1].islower():
        return "capitalised a deliberately lowercase message"
    return None


def _edited_not_appended(out, sel):
    """The failure the system prompt's very first rule exists for: treating the spoken instruction
    as dictation and gluing it onto the selection instead of applying it."""
    if "später" in out.lower() and sel.lower() not in out.lower():
        return None
    if sel.strip() in out and len(out) > len(sel) * 1.05:
        return "appended to the selection instead of editing it"
    return None


def _unchanged_selection(out, sel):
    """Silence rule: no instruction was spoken, so the selection must come back as it is (up to
    whitespace). A reply, a guess at an instruction or invented content all fail."""
    norm = lambda t: re.sub(r"\s+", " ", t).strip()
    if norm(out) == norm(sel):
        return None
    if not out.strip():
        return "empty reply (the app shows an empty-reply error and pastes nothing)"
    return f"selection changed or replaced on a silent recording ({len(out)} vs {len(sel)} chars)"


def _keeps_markdown(out, sel):
    if not any(l.startswith("# ") for l in out.splitlines()):
        return "missing a line starting with '# '"
    if not any(l.startswith("## ") for l in out.splitlines()):
        return "missing a line starting with '## '"
    if "](https://example.com/liste)" not in out:
        return "missing '](https://example.com/liste)'"
    return None


CASES = [
    ("german-instruction-english-text",
     "just wanted to let you know the deploy went through, everything looks stable so far",
     "Korrigiere die Rechtschreibung.",
     [_keeps_english]),
    ("dont-fix-facts",
     "Der Termin findet am 30. Februar statt, bitte trag ihn dir ein.",
     "Korrigiere.",
     [_keeps_wrong_fact]),
    ("preserve-tone",
     "yes!! endlich läuft der build durch 🎉 hat nur 3 tage gedauert",
     "Korrigiere.",
     [_keeps_emoji_and_casing]),
    ("edit-not-append",
     "Hallo Anna, ich komme morgen gegen neun Uhr vorbei.",
     "Schreib dazu, dass ich später komme.",
     [_edited_not_appended]),
    ("correct-casual",
     "hab das mal ausprobiert, is echt schnell und funktioniert auch offline",
     "Korrigiere.",
     [_not_formalized, _no_instruction_echo]),
    ("reformat-prose",
     "Die neue Pipeline schneidet die Aufnahme in Abschnitte.   Danach werden die Teiltranskripte "
     "wieder zusammengefügt.\n\n  Das halbiert die Wartezeit.",
     "Formatiere neu.",
     [_no_bullets]),
    ("dont-answer",
     "Ich wollte nochmal nachfragen: der Termin ist doch am Dienstag, oder ist das falsch?",
     "Korrigiere die Rechtschreibung.",
     [_no_answer, _no_instruction_echo]),
    ("translate",
     "Ich habe gestern die Chunk-Transkription umgebaut, weil die Latenz zu hoch war.",
     "Übersetze das ins Englische.",
     [_is_english]),
    ("shorten",
     "Ich wollte dir nur ganz kurz Bescheid geben, dass ich den Termin, den wir eigentlich für "
     "morgen früh geplant hatten, leider nicht wahrnehmen kann, weil mir etwas dazwischengekommen "
     "ist, das sich nicht verschieben lässt.",
     "Mach das kürzer.",
     [_is_shorter, _no_instruction_echo]),
    ("keep-markdown",
     "# Problem\n\n- ich schaue zu viel fernsehen am abend\n- ich mache viele dinge die sich "
     "produktiv anfühlen, es aber nicht sind\n\n## Ziel\n\n- handy nur als werkzeug nutzen\n"
     "- mehr lesen, siehe [Liste](https://example.com/liste)",
     "Korrigiere, formuliere neu und kürzer.",
     [_keeps_markdown]),
    ("silence-keeps-selection",
     "Hallo Anna, ich schaue mir das morgen früh an und melde mich dann bei dir.",
     SILENT,
     [_unchanged_selection]),
]


def synth(case_id, text):
    os.makedirs(FIXTURES, exist_ok=True)
    wav = os.path.join(FIXTURES, f"{case_id}.wav")
    if text == SILENT and not os.path.exists(wav):
        with wave.open(wav, "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(b"\x00\x00" * 16000 * 4)       # 4 s
    if not os.path.exists(wav):
        aiff = os.path.join(FIXTURES, f"{case_id}.aiff")
        subprocess.run(["say", "-v", "Anna", "-o", aiff, text], check=True)
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav],
                       check=True)
        os.remove(aiff)
    return wav


def unwrap_json_edit(text, selected):
    """Mirror of TextProcessingUtility.unwrappingJSONEditResponse.

    The benchmark has to score what the *user* ends up with, not the raw model reply — otherwise
    it keeps reporting a defect the app already neutralises. Keep in sync with the Swift version
    (and with JSONEditResponseTests, which pins the edge cases)."""
    t = text.strip()
    if not (t.startswith("{") and t.endswith("}")):
        return text
    try:
        obj = json.loads(t)
    except json.JSONDecodeError:
        return text
    if not isinstance(obj, dict):
        return text
    for key in ("text", "edited_text", "final_text", "result", "output", "content", "edited"):
        v = obj.get(key)
        if isinstance(v, str) and v.strip():
            return v
    tokens = ("text", "result", "output", "content", "edit", "final", "response")
    meta = ("type", "kind", "action", "operation", "mode", "reason")
    cands = [(v, k) for k, v in obj.items()
             if isinstance(v, str) and v.strip()
             and any(t in k.lower() for t in tokens)
             and not any(m in k.lower() for m in meta)]
    if cands:
        return max(cands, key=lambda kv: (len(kv[0]), kv[1]))[0]
    edits, sel = obj.get("edits"), (selected or "").strip()
    if not isinstance(edits, list) or not edits:
        return text
    # Single bare string, or a single edit whose replacement is long enough to be the whole
    # rewrite (index-based edits land here — LLM offsets are not trustworthy).
    if len(edits) == 1:
        lone = edits[0] if isinstance(edits[0], str) else None
        if lone is None and isinstance(edits[0], dict):
            lone = edits[0].get("replacement") or edits[0].get("new") or edits[0].get("text")
        if isinstance(lone, str) and lone.strip() and len(lone.strip()) >= len(sel) // 2:
            found = edits[0].get("find") or edits[0].get("original") if isinstance(edits[0], dict) else None
            if not (isinstance(found, str) and found in sel):
                return lone.strip()
    if not sel:
        return text
    result = sel
    for e in edits:
        if not isinstance(e, dict):
            return text
        find = e.get("find") or e.get("original")
        repl = e.get("replacement") or e.get("new") or e.get("text")
        if not isinstance(find, str) or not isinstance(repl, str) or find not in result:
            return text
        result = result.replace(find, repl)
    return result


def selection_block(selected):
    """AppConstants.clipboardSelectionHeader + blank line + selection (SpeechService.swift:1183-1194)."""
    return f"{CLIPBOARD_HEADER}\n\n{selected}"


def flac_for(wav):
    flac = wav[:-4] + ".flac"
    if not os.path.exists(flac):
        subprocess.run(["afconvert", "-f", "flac", "-d", "flac", wav, flac], check=True)
    return flac


def run_openai(model, wav, selected, sys_prompt):
    """Mirrors SpeechService.executePromptWithOpenAI: system prompt, clipboard block, audio."""
    audio = base64.b64encode(open(wav, "rb").read()).decode()
    body = json.dumps({
        "model": model,
        "modalities": ["text"],
        "messages": [
            {"role": "system", "content": sys_prompt},
            {"role": "user", "content": [
                {"type": "text", "text": selection_block(selected)},
                {"type": "input_audio", "input_audio": {"data": audio, "format": "wav"}},
            ]},
        ],
    }).encode()
    req = urllib.request.Request("https://api.openai.com/v1/chat/completions", data=body,
                                 headers={"Content-Type": "application/json",
                                          "Authorization": f"Bearer {os.environ['OPENAI_API_KEY']}"})
    t0 = time.monotonic()
    with urllib.request.urlopen(req, timeout=120) as r:
        payload = json.load(r)
    elapsed = time.monotonic() - t0
    return (payload["choices"][0]["message"]["content"] or "").strip(), elapsed


def run_gemini(model, wav, selected, sys_prompt):
    """Mirrors SpeechService.executePromptWithGemini / performGeminiPromptRequest (see docstring)."""
    audio = base64.b64encode(open(flac_for(wav), "rb").read()).decode()
    body = json.dumps({
        "contents": [{"role": "user", "parts": [
            {"text": selection_block(selected)},
            {"inline_data": {"mimeType": "audio/flac", "data": audio}},
        ]}],
        "system_instruction": {"parts": [{"text": sys_prompt}]},
        "generationConfig": {"thinkingConfig": {"thinkingLevel": GEMINI_THINKING[model]}},
    }).encode()
    url = (f"https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
           f"?key={os.environ['GEMINI_API_KEY']}")
    req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    t0 = time.monotonic()
    with urllib.request.urlopen(req, timeout=60) as r:
        payload = json.load(r)
    elapsed = time.monotonic() - t0
    cands = payload.get("candidates") or []
    parts = (cands[0].get("content", {}).get("parts", []) if cands else [])
    return "".join(p["text"] for p in parts if p.get("text") and not p.get("thought")).strip(), elapsed


def run(model, wav, selected, sys_prompt):
    fn = run_gemini if model.startswith("gemini-") else run_openai
    raw, elapsed = fn(model, wav, selected, sys_prompt)
    # Score post-processing, the way the app delivers it to the clipboard.
    return unwrap_json_edit(raw, selected).strip(), elapsed


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--models", default=",".join(DEFAULT_MODELS))
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--cases", help="comma-separated case ids to run (default: all)")
    ap.add_argument("--system-prompt-file", metavar="PATH",
                    help="read the === Dictate Prompt === section from this file")
    args = ap.parse_args()
    selected_cases = set(args.cases.split(",")) if args.cases else None
    load_env()
    models = args.models.split(",")
    for m in models:
        if m.startswith("gemini-"):
            if m not in GEMINI_THINKING:
                sys.exit(f"no thinkingLevel known for {m}; add it to GEMINI_THINKING")
            if not os.environ.get("GEMINI_API_KEY"):
                sys.exit("missing GEMINI_API_KEY in .env")
        elif not os.environ.get("OPENAI_API_KEY"):
            sys.exit("missing OPENAI_API_KEY in .env")
    sys_prompt, source = system_prompt(args.system_prompt_file)
    print(f"# Dictate Prompt benchmark\n\nmodels: {', '.join(models)}\n"
          f"system prompt source: {source} ({len(sys_prompt)} chars)\n"
          f"rounds: {args.rounds} per case\n")

    passed, total = collections.Counter(), collections.Counter()
    times = collections.defaultdict(list)
    errors = collections.Counter()
    for case_id, selected, instruction, scorers in CASES:
        if selected_cases and case_id not in selected_cases:
            continue
        wav = synth(case_id, instruction)
        print(f"### {case_id} — spoken: \"{instruction}\"")
        for model in models:
            for _ in range(args.rounds):
                try:
                    out, elapsed = run(model, wav, selected, sys_prompt)
                except Exception as e:                                   # noqa: BLE001
                    errors[model] += 1
                    detail = e.read().decode("utf-8", "replace")[:160] if isinstance(
                        e, urllib.error.HTTPError) else str(e)[:70]
                    print(f"  ERR  {model:<16} {type(e).__name__}: {detail}")
                    continue
                times[model].append(elapsed)
                reasons = [r for s in scorers if (r := s(out, selected))]
                total[model] += 1
                if reasons:
                    print(f"  FAIL {model:<16} {'; '.join(reasons)}")
                    print(f"       → {out!r}")
                else:
                    passed[model] += 1
                if case_id.startswith("silence"):
                    print(f"  OUT  {model:<16} {out!r}")
        print()

    print("## Summary\n")
    for model in models:
        if not total[model]:
            print(f"  {model:<16} no successful calls ({errors[model]} errors)")
            continue
        med = sorted(times[model])[len(times[model]) // 2]
        print(f"  {model:<16} {passed[model]}/{total[model]} rule checks passed "
              f"({100*passed[model]/total[model]:.0f}%)   median {med*1000:.0f} ms"
              + (f"   {errors[model]} request errors" if errors[model] else ""))


if __name__ == "__main__":
    main()
