---
name: review-usage
description: Monthly usage review. Turns a month of the operator's real usage (local interaction logs, outcome signals, error logs) into at most three evidence-backed proposals in plans/improvement-ledger.md and a private digest. Followed by the routine Nutzungs-Review of the Claude Desktop scheduled task WhisperShortcut Routinen after `scripts/usage-review-job.sh` has staged the data.
---

# Review usage

You turn one month of the operator's **actual** usage into at most three concrete, evidence-backed
proposals that would make the app better to use. You do not write code in this pass.

Runs as the routine "Nutzungs-Review" of the Claude Desktop scheduled task "WhisperShortcut Routinen" (task id `whispershortcut-modell-audit`),
due monthly on the 1st. The task first runs `bash scripts/usage-review-job.sh`. That script
copies the window from the release and Dev containers into `build/usage-review-staging/`, dedupes
records found in both, enforces the data floor, and prints `STAGING=`, `INTERACTIONS=`, `SIGNALS=`
and `DIGEST=`. Until 2026-12-01 this pass was a headless `claude -p` inside that script.

## Before anything else

1. Read `plans/improvement-ledger.md` in full, including "Rejected — do not re-propose". If your
   best finding is already there under any status, drop it and move to the next one.
2. Read the shared loop rules: `bash scripts/loop-prompt.sh improvement`. They bind this pass
   (no null verdict, escalation test, a deletion candidate, grade before proposing, the three digest
   sections). Where they say "mail", read "this session and its document"; the rule about
   subagents does not apply, because this is not print mode.
3. Read `.agents/skills/analyze-user-interactions/SKILL.md` (schema, procedure, caveats) and
   `plans/active/outcome-signals.md` if it exists.

## Data

Read only the staging directory the script printed. It holds exactly the files in the window:

- `interactions-YYYY-MM-DD.jsonl`: one record per interaction (modes: transcription, prompt,
  geminiChat, readAloud).
- `signals-YYYY-MM-DD.jsonl`: what the user did afterwards. `pasted` = it worked,
  `dictationRestart` = a new dictation within 20 s of an unpasted transcript (it did not work),
  `cancelledWhileProcessing` = killed before a result existed. Fields: ts, kind, refTs, mode, gapMs,
  detail.
- `errors-YYYY-MM-DD.log`: failures that aborted before an interaction record existed, the only
  trace of a dictation that produced nothing.

Do not read `~/Library/Containers/…` directly. The staging copy is complete, and a scheduled run
that touches the container directly can hang on a permission prompt nobody answers.

## How to weigh evidence

Signals outrank prose. A `dictationRestart` is the user saying a transcript was unusable. Your own
reading of whether a transcript "looks good" is an opinion about output from the same family of
model that produced it. Rank candidate problems by signal count first, then read the flagged
interactions to see what actually went wrong.

Bar for a ledger entry: at least 2 occurrences, or one negative signal plus one supporting example.
A single anecdote goes into the digest as "observed, insufficient data", never into the ledger.

Caveats:
- Signals exist since 2026-08-02. Absence of a signal before that date means nothing.
- `dictationRestart` with `detail.autoPasteAvailable: "false"` is unreliable; discount it.
- Live-meeting segments never emit `dictationRestart` by design.
- Never grade a falsifier before the change is live for the population measured (the operator's
  rebuilt Dev app for these logs). Built but not live is TOO EARLY, never NO EFFECT.

## Output, in this order

1. **Digest** at the `DIGEST=` path (private `business/usage-reviews/`). First line exactly
   `VERDICT: <one sentence, max 120 chars>`. Then the numbers (interactions and signals by mode,
   paste rate, restart rate), grading of earlier proposals, the proposals with evidence and
   falsifier, what was observed under the bar, and the three sections `## Self-answered`,
   `## Open questions`, `## Weglassen`. Short quoted transcript fragments are allowed here where
   they are the evidence.
2. **Ledger:** at most 3 new rows in the "Ideas" table of `plans/improvement-ledger.md` (next free
   ID, rules at the top of the file) and one row in its "Run log". Summary level only: no
   transcripts, chat text or selected text in the public repo.
3. **Check** the digest:
   `bash scripts/loop-digest-check.sh <digest> --section '## Self-answered' --section '## Open questions' --section '## Weglassen'`.
   Fix it until the check passes.
4. **Deliver:** `ln -sf <YYYY-MM-DD>-review.md ../business/usage-reviews/LATEST.md`, then commit and
   push with `scripts/loop-commit.sh`: the ledger in this repo, the digest and `LATEST.md` in the
   parent repo (paths relative to each repo):
   `bash scripts/loop-commit.sh --repo "$PWD" --message "usage-review <date>: <verdict short>" -- plans/improvement-ledger.md plans/instrumentation-gaps.md`
   `bash scripts/loop-commit.sh --repo "$(cd .. && pwd)" --message "usage-review <date>: <verdict short>" -- business/usage-reviews/<date>-review.md business/usage-reviews/LATEST.md`
   A failing commit is a line in the report, not a reason to stop.

## Hard constraints

- No code, prompt, default or settings changes in this pass. Building starts only after the
  operator says yes in the conversation.
- No files in `plans/active/` from this pass.
- No user content in the public repo (ledger, commit messages). It stays in the private digest.
