# The self-improvement loops — who does what

WhisperShortcut is improved by a family of scheduled, agent-run loops. This page is their
single source of truth: the goal they serve, who does what, what each may write, and how
this repo's loop machinery coordinates with sabaki.dance's (`~/sabaki.dance.v3`), which
runs the same architecture and learned most of these lessons first.

## The goal (North Star)

> **Paying customers.** App Store proceeds, and the funnel that feeds them:
> App Store impressions → product-page views → downloads → activated users → ratings/reviews.
> GitHub stars and website traffic are distribution levers, not the goal.

Every loop ranks its proposals against the **current bottleneck** named in the latest
`../business/growth-reviews/` verdict. A proposal that pulls effort away from the bottleneck ranks
last, however good it looks locally.

## The loops

| Role | Skill / job | Sees | Rewarded for | Writes | Cadence |
| ---- | ----------- | ---- | ------------ | ------ | ------- |
| **Usage** | Routine "Nutzungs-Review" in the Claude Desktop scheduled task "WhisperShortcut Routinen" (see below): runs `usage-review-job.sh` (staging only), judges once (`review-usage`, `analyze-user-interactions`) | Local interaction logs + outcome signals | Recurring failures with counts | `plans/improvement-ledger.md` + digest | Monthly on the 1st. No mail; `stale-prs.sh` warns after 40 days without a run |
| **Models** | Routine "Modell-Audit" in the same scheduled task: runs `model-lineup-check.sh`, appends candidates to `scripts/model-candidates.txt`, runs `model-audit-job.sh` (measurement), judges once (`audit-llm-models`) | Live provider lineups vs shipped defaults, benchmarks, and new model IDs (Gemini/xAI/OpenAI APIs, Anthropic docs, offline HuggingFace models via `hf-offline-lineup.py`) | Pareto-justified migrations | `plans/model-audits/` | Monthly on the 1st. No mail; `stale-prs.sh` warns after 40 days without a run. Seen-ID state stays in `build/model-lineup/` |
| **Strategy/Growth** | `growth-review-job.sh` (`review-growth`) | App Store Connect, GitHub, git effort, competitors | Naming the ONE binding constraint toward revenue | `../business/growth-ledger.md` + digest | **Unscheduled since 2026-12-01** — launchd job disabled; run by hand |
| **Architect** | `agent-loops-job.sh` (`review-agent-loops`) | The loops' own ledgers, hit rates, blind spots, outside best practices, Sabaki's loop docs | The loops finding more true things per run | `plans/loop-ledger.md` + digest | **Unscheduled since 2026-09-24** — launchd job removed; run by hand |
| **Implementer** | `tick.sh` → `groom-queue.py` + `run-implementer.sh` (`implement-proposal`) — **rung 2** | One released queue row + its source ledger entry | A gated, reviewed branch you can dogfood | Code on a branch, `plans/implementer-{queue,log}.md` | **Unscheduled since 2026-09-24** — launchd job removed; rows are built interactively (see below) |
| **Sales** | parent `scripts/sales/scout-job.sh` (`run-sales-agent`) — scout **rung 0**; poster **rung 3** | Public HN/Reddit/GitHub/App Store conversations | Disclosed drafts that route people to the store; customer-voice feedback | `../sales/ops/` (private parent — queue, digests, feedback). Never the public app repo | **Unscheduled since 2026-09-24** — scout and poster launchd jobs removed; run by hand |

**Cadence cut, 2026-09-24 (owner decision).** A cost/benefit pass over the scheduled jobs
found three that spent tokens or attention without output: the hourly implementer tick (one
clean unattended merge in five weeks; its last row failed twice unattended and was built
interactively, and the tick had been switched off since 2026-09-21 while launchd kept firing
it), the sales poster (kill switch off, so every daily run only logged a refusal) and the sales
scout (zero opportunities, Reddit rate-limited). The Architect loop goes too: every one of its
ledger rows (L1–L12) was about the loop machinery itself, none about customers, so it mostly
generated the work it then graded. Their launchd jobs are removed; the scripts
stay and still run by hand. Growth review moves to monthly: three runs in a row named the same
bottleneck while the fix it recommended never shipped, so the constraint is execution, not
diagnosis. Re-scheduling any of them is a human decision that should cite what changed. (The growth
review's monthly schedule was itself switched off on 2026-12-01, see below.)

**Scheduling, since 2026-12.** Usage and Models no longer run from launchd. One Claude Desktop
scheduled task, "WhisperShortcut Routinen" (task id `whispershortcut-modell-audit`, a legacy
name), fires on the 1st and 15th of each month at 06:30 (since 2026-12-22) and runs whichever
routines from its routine table are due; both are due monthly on the 1st. The growth review's launchd job was disabled on
2026-12-01. Live launchd jobs: `launchctl list | grep whispershortcut`.

## Shared conventions (kept identical with sabaki.dance — do not drift)

These are the lessons Sabaki's loops paid for; both repos apply them the same way, and the
Architect loop checks for drift on every run:

- **The proposer is never the judge.** Loops write proposals with falsifiers; reality (a
  metric two weeks later) and the user decide. No loop evaluates its own output with the
  context that produced it.
- **Strategy outranks.** Loops read the latest growth verdict first and rank against its
  bottleneck. Without that, four loops each produce a locally sensible backlog and together
  build the wrong thing efficiently.
- **Grade before proposing.** Every run opens by grading its own previous output against
  reality (`git log`, release history), never against the ledger's claim.
- **The deploy gate.** A falsifier may only be graded once the change is confirmed live
  for the population being measured — a released App Store/GitHub version for customer
  metrics, a rebuilt local app for the developer's own usage metrics. Built-but-not-live
  is `TOO EARLY`, never `NO EFFECT`: writing off an undeployed change plants a false
  lesson in a ledger that is never cleaned up, and the loop then learns from it. Sabaki's
  meta-log calls this its most expensive failure mode.
- **Instrumentation gaps rank above features** and live in one register with statuses —
  `plans/instrumentation-gaps.md` — not in per-run prose.
- **The bottleneck ranks proposals; it never cancels a run.** Owner ruling 2026-09-06 (sabaki,
  after a UI run closed with "nichts Neues bauen, Engpass bleibt Monetarisierung"): the
  bottleneck is his priority call about his own time, not a routine's excuse. So "build nothing
  this cycle" is **not available to the improvement loop** (usage-review): it ends with at least
  one ranked proposal carrying a falsifier, tagged against the bottleneck, plus its deletion
  candidate. The loops whose output is an outward or irreversible act keep the null verdict —
  model-audit may adopt nothing, growth may say "keep going", the Architect may say "healthy".
  What stops a run is a data floor in the job script (40 interactions), never a judgement in
  the prompt. `scripts/loop-prompt.sh improvement|null-ok` carries the two variants; ported
  2026-09-12.
- **Routines answer their own questions.** A question reaches the operator only if all three
  hold: no read available in the run can answer it; the answer turns on his preference, money,
  an outside relationship or something irreversible; and the answer changes what gets built.
  Cap 2 per digest, normally `none`; everything else is decided in the run as _decision · rule
  applied · what would reverse it_ under `## Self-answered`, and filed as a proposal where it
  implies code. Sabaki's 2026-09-05 ruling after a run mailed five questions that were each a
  `SELECT` or a coin-flip; the test binds every routine from their runner prompt and every job
  here from `scripts/loop-prompt.sh`.
- **Every run names something to delete** (`## Weglassen`). A system that only ever adds is
  not improving, it is accumulating. Loop-ledger L7, applied 2026-09-12 via the shared block.
- **The graded agent does not carry the approval to loosen its own gate** (sabaki 2026-09-10).
  "Magnus said so in my chat" is a claim nobody downstream can check; the loosening commit is
  written by a session the gate does not grade, after he says it where the merge happens.
- **Reproduce the claim before building it.** A queue row is a hypothesis; the build agent
  measures it against the logs and the code first, and a measurement that contradicts the row
  is a complete run (`.agents/skills/implement-proposal/SKILL.md` §1b, ported 2026-09-12).
- **Loud failure.** A loop that cannot read its data or write its digest reports a FAILED
  run by mail — silence must never be distinguishable from a quiet week.
- **Delivered = committed — for the loops too.** Each job commits its own ledger rows and digest
  through `scripts/loop-commit.sh` (explicit paths, `main` only, never forced; a failed push
  stays local for the next run's rebase). A row that exists only in a working copy is invisible
  to the groomer, the health mail and the next run, which all read `origin/main` — usage-review
  runs 4–5 filed two instrumentation proposals as `ASK` instead of `BUILD` that way. L10, 2026-09-19.
- **A digest is complete or the run FAILED.** `scripts/loop-digest-check.sh` gates every digest
  before `LATEST.md`, the commit and the mail: size ≥ 2 KB, `VERDICT:` first line, no
  "provisional", the three required sections, and for growth the run's `G<n>` ledger row. A file
  that exists is not a digest that was written — the 2026-09-19 growth run mailed a 253-byte stub
  as a success on `[ -f ]` alone. The cause is barred in `loop-prompt.sh`: no subagents,
  delegates or background agents in a scheduled run. L11, 2026-09-19.
- **Queue cells may not contain pipes — escaped or not.** `queue-edit.py` refuses them at write
  time (exit 2, naming the field) and `lint` checks every row against the header's cell count;
  the tick runs the lint hourly and mails "queue readers disagree" (once, then daily) when lint
  fails or a tolerant grep finds a `BUILD`/`OPEN` row the picker's own awk does not. Fix the row,
  never the picker: counting columns from the other end breaks the same way from the other end.
  Row 6 sat unpickable for 174 ticks. L12, 2026-09-19.
- **Every mail states whether you have to act**, in the same five words in the same place.
  `scripts/operator_mail.py` holds the vocabulary and renders the banner; `send-report-mail.py`
  takes it as `--verdict` and is the only sender. Ported from Sabaki's
  `apps/shared/operator-action.ts` on 2026-09-07 — see "The mail contract" below.

## Autonomy policy

Scheduled **review** jobs sit at **rung 0 — report-only**: they read anything, write reports
and ledger rows, and never touch code, prompts, defaults, settings, commits, or pushes. The
full ladder (rungs 0–4, promotion criteria, kill-switch requirements) is defined in
`~/sabaki.dance.v3/docs/agent-autonomy-policy.md` and applies here unchanged.

Two capabilities are above rung 0:

| Capability | Rung | Gate that holds it there |
| ---------- | ---- | ------------------------ |
| Implementer: build a released queue row → gated branch | **2** | The *runner* re-runs every gate (scope allowlist, clean tree, main-checkout pollution, `xcodebuild`, full test plan); a **different model** reviews the diff; `IMPLEMENTER_ENABLED` and `IMPLEMENTER_TICK_ENABLED` kill switches read at run time; nothing is merged or released. A row is released either by you flagging it `BUILD`, or by a **veto window** running out (below). Reversibility: everything it produces is a branch and a PR you merge. |
| Groomer: file a loop proposal as a `VETO` row that builds on silence | **2** | `groom-queue.py` contains no model — every lane is a lookup or a regex against committed state. Only reversible, in-scope classes with a gradeable falsifier get a window; `instrumentation` needs an OPEN row in `plans/instrumentation-gaps.md`; everything else lands in `ASK`. At most `IMPLEMENTER_MAX_INFLIGHT` (3) auto rows open at once — beyond that a qualified proposal parks as `DEFERRED` and keeps its lane, rather than being demoted to a decision that was already made by a rule. Every window is announced by mail before it starts. Kill switch `IMPLEMENTER_VETO_LANE=0` restores the pre-2026-09-03 behaviour. |
| Sales poster: comment on a public thread or App Store review | **3** | When scheduled (off since 2026-09-24): morning digest is the preview; 15:05 posts PREVIEWED rows whose veto window elapsed (`SALES_VETO_HOURS`, default 7). `../scripts/sales/veto.sh S-001` stops a row. Kill switch `SALES_POST_ENABLED` (default 0). A comment to a stranger is irreversible, so this capability does not promote to rung 4. |

The rule that outranks every finding, from the same policy:

> **An agent may tighten a gate, never loosen one.** Adding a check, raising an evidence
> bar, demanding a falsifier: propose freely. Removing a falsifier, relaxing a threshold,
> lowering a sample floor: a human change, in its own commit.

The `VETO` lane is the one loosening this repo has taken, and it was taken the way the rule
requires: asked and answered by the owner on **2026-09-03**, in its own commit, with a kill
switch (`IMPLEMENTER_VETO_LANE=0`). What it changes is who must act — before, a proposal
nothing could prove waited for approval that never came (queue row 2 has sat `OPEN` since
2026-08-20); now it waits for an objection. What it does **not** change is any gate on the code
itself: the runner still re-runs every check, a different model still reviews the diff, and the
output is still a PR you merge.

And its corollary for the Architect loop specifically: it proposes changes to the loop
machinery, it never applies them unattended — an agent that edits the criteria it is judged
by will eventually make itself look successful.

## The Implementer (rung 2) — how it runs

Ported from sabaki.dance's `specs/2026-08-18-autonomous-implementer-design.md` on 2026-08-18.
The shape is theirs; three things differ because this repo is a sandboxed macOS app, not a
web service (see the divergence table below).

```
loop jobs (usage · model-audit · growth · architect)
        │ each run drops proposals.json in ~/.local/state/whispershortcut-implementer/incoming
        ▼
scripts/implementer/tick.sh         ← hourly when scheduled (launchd plist disabled since 2026-09-24)
        │ STEP 1, in its own scratch worktree (.claude/worktrees/implementer-groom), pushing
        │ straight to origin — so it runs whatever branch YOUR checkout is on:
        │ groom-queue.py: lookups only, no model. instrumentation w/ an OPEN gap → BUILD;
        │ reversible+in-scope+falsifiable → VETO (announced by mail, builds on silence);
        │ everything else → ASK, with a Status saying who it waits for (BLOCKED = scope,
        │ DEFECT = the loop wrote it unreadably). Ripe VETO windows promote to BUILD; a
        │ full queue parks a qualified row as DEFERRED and releases it when a slot frees.
        │ health-report.py mails the weekly outside view (--if-due; only while the tick runs), before the branch guard.
        ▼
plans/implementer-queue.md          ← YOU set Flag=BUILD, stop a row: veto.sh <#>, keep: keep.sh <#>
        │
scripts/implementer/run-implementer.sh   ← STEP 2, needs your checkout on main
        │ 1. kill switch, lock, main-branch check, pick topmost BUILD/OPEN row
        │ 2. worktree .claude/worktrees/implementer-<slug> on branch implementer/<slug>
        │    Opus writes plans/implementer-plans/row-<n>.md (one file, no code)
        │    Grok 4.7 executes that plan via .agents/skills/implement-proposal/SKILL.md
        │ 3. gates re-run BY THE RUNNER: scope allowlist · clean tree · pollution check ·
        │    xcodebuild · full test plan   (an agent cannot skip what it does not control)
        │ 4. a DIFFERENT model reviews the diff → APPROVE | BLOCK (one rework cycle, then stop)
        │ 5. queue row + ledger line committed ON THE BRANCH, so bookkeeping travels with code
        │ 6. mail + notification: how to dogfood it — and the merge window it just opened
        ▼
scripts/implementer/release-merges.sh   ← STEP 0 of the NEXT ticks, needs main
        │ silence merges: rebase onto current main if it moved, re-gate unless the delta
        │ touches only non-compiled paths, ff-merge, close the queue row, push.
        │ veto.sh <#> stops it — window closed, branch and worktree KEPT, row → ASK.
        ▼
YOU run the branch build while the window is open → release when you decide
```

**Operating it**

```bash
bash scripts/implementer/install-implementer.sh    # once: ~/.config/whispershortcut-implementer/env
bash scripts/implementer/install-tick.sh           # once: the hourly launchd agent (disabled since 2026-09-24)
bash scripts/implementer/run-implementer.sh --dry-run
bash scripts/implementer/run-implementer.sh        # one build, by hand

python3 scripts/implementer/groom-queue.py --dry-run   # what would the groomer file?
bash scripts/implementer/veto.sh 7                     # stop row 7 before it builds — or before it merges
bash scripts/implementer/release-merges.sh --dry-run   # which merge windows are due?
bash scripts/implementer/keep.sh 7 VETO                # the inverse: park an ASK row in a lane
python3 scripts/implementer/health-report.py --dry-run # the weekly mail, printed not sent
bash scripts/implementer/usage-limit.sh --self-test    # the quota detector's own test
```

Both switches must be `1` in `~/.config/whispershortcut-implementer/env` before the schedule
does anything: `IMPLEMENTER_ENABLED` (master) and `IMPLEMENTER_TICK_ENABLED` (schedule only).
Tick log: `build/logs/implementer/tick-<date>.log`.

**Merge train (separate, not an agent):** `scripts/merge-train/train.sh`, every 20 min under launchd,
merges every open, non-draft PR by the repo owner or Dependabot once CI is green, every green candidate each tick
(opt-out since 2026-11-10: labels `hold` / `needs-device-test` keep a PR out; external and
`implementer/` PRs need an explicit `merge-train` label). `stale-prs.sh` logs a list of PRs open
longer than 3 days every Monday (state dir `stale-last-list.txt`, no mail since 2026-12-01; only an
overdue model audit or usage review, 40 days, still mails as needs-fix),
and closes those open 14 days, branch kept. PRs from outside contributors are the exception since
2026-12-26: mailed every Monday while open (needs-decision), never closed. It never tags, releases or touches the submodule pointer. See
`scripts/merge-train/README.md`.

**The rules that keep it honest** — all mirrored from Sabaki, all enforced in the script:

- **Opus plans and judges, Grok builds.** Claude Opus writes the plan and reviews the
  diff; Grok 4.7 types the code. Same proposer-is-never-the-judge rule as the loops,
  one step earlier: the model that decided HOW is not the one that talks itself into
  believing the diff implements it. The IDs are config (`IMPLEMENTER_PLAN_MODEL=opus`,
  `IMPLEMENTER_BUILD_MODEL=grok-4.7-high`, `IMPLEMENTER_REVIEW_MODEL=opus`).
  Over Grok's daily cap the run builds on `IMPLEMENTER_BUILD_FALLBACK_MODEL` (default
  `sonnet`) at once instead of waiting (Magnus, 2026-10-11). (2026-09-28 to 10-02 the
  build ran on Opus 5.5 while the Cursor quota was used up.)
  Scout/meta loops may propose adjusting them; they may never propose removing the plan
  step or the review step, and they may never put Cursor on a propose/plan/judge job.
  The *interactive* counterpart — Opus plans and judges, Grok (or Sonnet over
  the cap) types — is `AGENTS.md` → "Model tiering". Fable 5.2 only on Magnus's word or an accepted proposal (2026-11-13).
- **Measurable-on-ship-day, on ONE user's logs.** A row whose falsifier cannot be measured when
  it ships is not eligible; the build must add the instrumentation in the same branch, or the
  proposal goes to `plans/instrumentation-gaps.md` first. And the only person this repo
  collects data about is the operator — a falsifier that needs other users' behaviour cannot be
  graded at all (`plans/implementer-queue.md`, eligibility rules).
- **Releasing is human, or it is silence.** No loop may set `BUILD` on its own finding — only
  the groomer may, and only for classes an existing gate judges. Everything else it files is
  either a `VETO` row you were mailed about and can stop, or an `ASK` row that waits for you.
- **Merging is silence too, and merging is not releasing.** A fully green, reviewed run opens a
  merge window (`IMPLEMENTER_MERGE_WINDOW_DAYS`, 2) and the branch build is left running so you
  live in the change while the clock runs. `release-merges.sh` then merges it unattended unless
  `veto.sh <#>` stopped it. What makes this rung 2 rather than rung 3 is that `main` is not a
  release here: `scripts/create-release.sh`, the App Store submission and the parent repo's
  submodule pointer are all untouched, so the blast radius of a wrong merge is a revert. The
  gates that ran are re-run first whenever `main` has moved under the branch — skipped only
  when the delta touches a fixed list of non-compiled paths, never on a judgement about
  content. Switches: `IMPLEMENTER_AUTO_MERGE` (1) and `IMPLEMENTER_AUTO_PUSH_MAIN` (1); the
  second is separate because pushing is the one step that leaves this Mac.
- **One change in flight.** While a merge window is open the tick starts no new build. That is
  also what closes an older hole: `main`'s queue row still said `BUILD`/`OPEN` after a run —
  the bookkeeping lives on the branch — so the next day's tick would have built the same row
  again on a fresh branch.
- **Nothing is ever dropped.** A proposal the groomer cannot justify becomes an `ASK` row, not
  a discarded finding. That is what makes the ASK lane safe to be conservative with. The cap
  follows the same rule: a qualified row that meets a full queue parks as `DEFERRED` and keeps
  its lane. A rate limit that throws its overflow away is not a rate limit.
- **Only `OPEN` is a question.** An `ASK` row's Status names its real blocker — `BLOCKED` is
  scope the runner does not have, `DEFECT` is a proposal a checker could not read. Neither is
  ever phrased as a decision: being asked to rule on an allowlist is plumbing wearing a
  question mark, and it is how a lane fills up with rows nobody can answer.
- **A usage limit is not a failure.** `claude -p` and cursor-agent both exit when the plan
  quota is hit. The runner recognises that (`usage-limit.sh`), waits the reset out inside the
  run when it fits in `IMPLEMENTER_USAGE_WAIT_CAP_SECONDS` (2 h), and otherwise cleans up
  completely and exits 0: worktree removed, branch deleted, queue row still `BUILD`/`OPEN`, and
  the monthly run counter refunded, because the run built nothing. It used to mail FAILED and
  leave a worktree that then blocked the next tick.
- **Silence is reported.** Every other signal fires when something happens; `health-report.py`
  (while the tick runs; off since 2026-09-24) mails weekly whether or not anything did, from `origin/main`'s copy of the queue and before
  the tick's branch guard — a health check that only runs when the machine is busy is silent
  exactly when silence is the finding.
- **Demotion falsifier:** ≥2 of any 5 consecutive runs needing structural rework → back to
  rung 1. Tracked in `plans/implementer-log.md`, graded from its Outcome column.
- **Promotion is earned:** 5 clean merges before `IMPLEMENTER_SELF_PICK=1` is even offered, and
  you flip it, not the runner.

## What this machinery costs

Measured 2026-08-19. The point of this section is that no line here is a guess — if a number
changes, re-measure it rather than editing the prose.

| Surface | Billed as | Per run | Brake |
| --- | --- | --- | --- |
| The scheduled Claude routines (Usage, Models) | **Max subscription** — no `ANTHROPIC_API_KEY` anywhere, so they spend rate-limit capacity, not dollars. Default model is `opus` (since 2026-09-28; was `claude-opus-5`) (usage-review used to default to Sonnet) | $0 | `--max-budget-usd` (3–10) is a backstop that only binds if an API key ever enters the environment |
| Implementer plan step | Max subscription (`opus`) | $0 | 30-min timeout; writes one file; a planner that touches anything else fails the run |
| Implementer build agent | **Cursor subscription**, model `grok-4.7-high` (since 2026-09-21; was `cursor-grok-4.6-high`); over Grok's daily cap the run falls back to `sonnet` on the Max subscription (2026-10-11). 2026-09-28 to 10-02 it ran on `claude-opus-5-5` while the Cursor quota was used up | quota only — Grok 4.7 sits in the same "Cursor Models" included-usage pool as 4.6/4.5/Composer 2.5 (cursor.com/docs/models/grok-4-7, verified 2026-09-22); same on-demand rate as 4.6 ($2/$0.5/$6 per M in/cached/out), `-fast` doubles it, >256k input doubles it again | 120-min per-run timeout · **10 runs/month** (`IMPLEMENTER_MAX_RUNS_PER_MONTH`) · one build per tick, and only when a row is actually released |
| Implementer review pass | Max subscription (`opus`) | $0 | one rework cycle, then the run stops |
| Implementer test gate | **Real dollars** — the live roundtrip tests use the provider keys in `.env` | 5 requests × 1.24 s audio ≈ **under $0.01** | gated per credential; tests skip when a key is absent |
| Monthly model audit | Real dollars, same keys | 128 short transcription requests ≈ **a few cents** | monthly cadence |
| `web-traffic-report.sh` | **$0 marginal** — Cloud Logging *reads* are free; Cloud Run was already writing those logs | $0 | `--limit 20000` |

**Total real-dollar exposure of the whole loop system: well under $1/month** at current cadences.

**The hourly tick does not mean hourly builds.** A tick with no released row exits in under a
second: the runner prints "no BUILD/OPEN row in the queue" and stops before any agent starts.
What bounds the spend is unchanged and is not the schedule — it is `IMPLEMENTER_MAX_RUNS_PER_MONTH`
(10), counted in a file so it survives a crash mid-run, plus `IMPLEMENTER_MAX_INFLIGHT` (3) on
how many rows the groomer may have released at once. The schedule only removes the requirement
that you be at the keyboard for a build you already agreed to.


**Two of the three billing surfaces are now closed by construction, not by luck:**

1. **Claude: enforced.** Every job unsets `ANTHROPIC_API_KEY` and `ANTHROPIC_AUTH_TOKEN` before
   invoking the CLI, so it authenticates against the subscription even if a key is exported in a
   shell profile. Absence used to be merely true; it is now guaranteed. Policy: this machinery
   runs on the subscription or it does not run. The `--max-budget-usd` caps stay as a second
   line, but nothing should ever reach them.
2. **Cursor: capped.** On-demand spending is Disabled (verified below), so the plan price is the
   ceiling.

**The one surface that cannot be a subscription** is the app's own provider keys in `.env`
(Gemini / OpenAI / xAI). Those are pay-per-use accounts by design — "bring your own API keys" is
what the product *is*, and the same keys pay for everyday dictation.

Since 2026-08-19 the machinery touches them in exactly **one** place:

| Job | Requests | Bounded by | Measured cost |
| --- | --- | --- | --- |
| Monthly model audit | **128** = 8 models × (10 latency + 3 glossary + 3 silence), each on a 1.24 s clip | the model list and the round counts in `benchmark-transcription.py` — both literals in the repo, not a loop over live data | a few cents |
| Implementer test gate | **0** | `IMPLEMENTER_LIVE_TESTS=0` skips both `(live)` suites; the remaining 213 tests stub `URLProtocol` and run in 0.75 s | **$0** |

The count is fixed, not data-dependent: no job iterates over a growing corpus, retries in a loop,
or scales with usage. A month cannot cost more than a month unless someone edits those literals.
The honest answer is that this surface costs cents, not that it costs nothing.

**Adding a live test later re-opens it.** Both current live suites carry `(live)` in their
`@Suite` name; a new one must be added to `TEST_SKIP_ARGS` in the runner, or the implementer
starts spending per run again.

Re-check rather than assume:
1. **Cursor on-demand spending** being enabled in the dashboard would let an implementer run bill
   past the subscription. Nothing in this repo can see that setting. **Checked 2026-08-19: it is
   Disabled, with no monthly limit set** — so a run that exhausts the included quota stops rather
   than charging, and the plan price is the ceiling. Re-check if the plan changes; that
   is the single setting standing between this machinery and an unbounded bill.

## Why these run locally (not cloud routines)

Same reason as ever (see `plans/README.md`): the inputs only exist on this Mac — usage
JSONL in the sandboxed container, API keys in `.env`, `asc`/`gh` auth in the Keychain.
A cloud routine would see an empty repo and report a quiet week.

## Cross-repo coordination with sabaki.dance

Both repos run the same loop architecture; the transfer channel is the **Architect loop**,
not ad-hoc copying:

- `review-agent-loops` here **reads** Sabaki's loop state read-only:
  `~/sabaki.dance.v3/docs/{loop-architecture,agent-autonomy-policy,loop-meta-log,ai-stack-log,product-loop-log,elon-log}.md`,
  `scripts/routines/README.md`, and — because the owner's rulings land there first — `AGENTS.md`
  and `git log --since=<last transfer> -- docs/ scripts/routines scripts/implementer AGENTS.md`.
  Last manual convergence pass: **2026-09-12** (layout, shared prompt rules, cadence gates,
  claim reproduction). Grade drift from that date. Its report ends with a **Transfer** section: lessons to
  import here (as proposals in `plans/loop-ledger.md`) and lessons to export (as a
  paste-ready block for `~/sabaki.dance.v3/docs/loop-meta-log.md` — it never writes into
  the other repo).
- Sabaki's `/improve-loop` may read this repo's `plans/{agent-loops.md,loop-ledger.md}` the
  same way. Symmetric, read-only, human applies.

Deliberate divergences (infrastructure, not architecture — do not "fix" these toward
Sabaki):

| | sabaki.dance | whisper-shortcut | Why |
| --- | --- | --- | --- |
| Scheduler/host | systemd timers on the minipc | launchd on this Mac | The data (usage logs, Keychain auth for `asc`/`gh`, audio pipeline) only exists here |
| Agent runner | `claude -p` builds (`claude-opus-5-5`, since 2026-09-28; normally `cursor-agent` with `grok-4.7-high`); `claude -p` plans and judges (`claude-opus-5-5`) | same split; sabaki still pins `cursor-grok-4.6-high` | Same billing pools; both pin models + budget caps in the job script |
| Ledger writes | paste-ready block, human pastes (a dirty tree breaks the minipc's deploy pull) | job appends directly (local working copy, user reviews via git diff) | Same auditability, one less manual step |
| "Live" check | `deployment-status.ts` against `/api/version` | App Store version (`asc versions list`) / GitHub release for customer metrics; rebuilt local app for own-usage metrics | Different deploy targets, same deploy gate |
| Implementer review surface | Branch deployed to a gated dev instance with sanitized prod data | The built app itself — you run the branch build (dogfood-as-review) | No server, no database; the app *is* the artifact |
| Implementer test gate | `npm run test:web` in the worktree | `xcodebuild test`, which requires killing the running app — the runner relaunches the user's **main** build after each gate | Mid-run the branch has not been judged yet, so the app the user works in must not be swapped for it |
| Groom lane | Runs in a worktree when the shared tree is busy | Same — a scratch worktree detached at `origin/main`, pushing `HEAD:main` | Findings must never wait on the operator's working state. Sabaki lost eight days and 28 proposals to a global branch guard; this repo copied the guard, then the fix |
| After a green run | Branch is deployed to a gated dev instance | The runner leaves the **branch build running** as the user's app (`IMPLEMENTER_LAUNCH_BRANCH_BUILD=1`, asked for 2026-09-03) | There is no dev instance; the app *is* the review artifact, and a change you have to launch yourself is a change you do not try. Only after every gate and the reviewer's APPROVE — a failed run always restores the user's own build |
| Admin-mail rendering | `apps/shared/html.ts` + `marked`, inside the app's own mailer | `scripts/operator_mail.py`, dependency-free, sent over SMTP by `send-report-mail.py` | Same vocabulary, same banner, same dark palette — but these mails are sent by launchd from a Mac whose system `python3` has no markdown library, and a failed import is a job that reports nothing |
| Implementer auto lane | `scorer-fix` (a failing eval-corpus case is red→green) and `instrumentation` build with no announcement | `instrumentation` only — there is no eval corpus here | The auto lane may only hold classes an existing gate already judges; inventing one to match Sabaki would be the loosening the policy forbids |
| Proposal transport | routines write JSON to `~/.local/state/sabaki-implementer/incoming`, groomer is TypeScript | identical shape, groomer is Python (`groom-queue.py`) | No node toolchain in a Swift repo; a dependency nobody maintains is a scheduled job that dies silently |
| Unattended rules | one runner (`scripts/routines/run-routine.sh`) wraps every skill and carries the prompt rules | no runner — each job builds its own prompt and appends `scripts/loop-prompt.sh` | Jobs with separate data paths (TCC staging, `asc` probes, benchmark JSON) do not share a runner; the rules are shared instead, which is the part that must not drift |
| Falsifier bookkeeping | `<!-- falsifier: -->` markers in any `docs/*.md`, `falsifier-due.ts` daily, `grade-falsifiers` routine settles bets by mail, `docs/falsifier-state.json` | ledger rows carry a falsifier column and a human grades them at the next loop run | Not yet ported — loop-ledger **L8**. Here the deploy check is `asc versions list` / a rebuilt local app, not `/api/version`, so the port is a design, not a copy |
| Context-file layout | `AGENTS.md` = `CLAUDE.md`, `.agents/skills/`, `.cursor/{CODEMAP,CONTEXT-CONVENTIONS}.md` | identical since 2026-09-12 (skills moved from `.cursor/skills/`) | Same layout as the parent repo; a skill directory name is a public interface for the launchd jobs |

## Operating

```bash
# Manual runs (from whisper-shortcut/)
bash scripts/growth-review-job.sh            # strategy/growth review now
bash scripts/agent-loops-job.sh              # meta review now
bash scripts/growth-review-job.sh --dry-run  # check plumbing without a Claude pass

# Sales agent (from the private parent repo)
bash ../scripts/sales/install.sh             # once: config + launchd
bash ../scripts/sales/scout-job.sh --dry-run
bash ../scripts/sales/scout-job.sh --force
bash ../scripts/sales/veto.sh S-001          # before the poster runs
bash ../scripts/sales/poster-job.sh --once --id S-001

# Status
launchctl list | grep whispershortcut
ls ../business/growth-reviews/ plans/loop-reviews/ ../sales/ops/digests/

# Disabled jobs: their plists live in ~/Library/LaunchAgents/disabled/
# (growth-review, agent-loops, implementer-tick, sales-scout, sales-poster, ...)
ls ~/Library/LaunchAgents/disabled/
```

The scheduled jobs mail only failures (verdict needs-fix; macOS notification as fallback). Success
and FYI results (releases, promotions, holds, digests) are logged and visible in releases and
`STATE.md` (owner decision 2026-12-01). The model audit does not mail; `stale-prs.sh` warns when it has not run for 40
days. A loop that silently stops running looks exactly like a quiet week, and that is the
one failure mode this design exists to rule out.

## The mail contract — every mail answers "muss ich hier etwas tun?"

Ported from sabaki.dance (`apps/shared/operator-action.ts`, 2026-09-06) on 2026-09-07, after the
usage-review mail of that morning: three screens of analysis, a subject that led with the finding,
and nothing anywhere saying that one of its proposals was already released to build on a deadline
two days out and one was waiting for a human. The answer existed in `plans/implementer-queue.md`;
the mail did not carry it.

A sender picks a **state**, never a sentence (`scripts/operator_mail.py`):

| flag | reads as | when |
| ---- | -------- | ---- |
| `--verdict fyi` | ✅ Nothing to do — for your information. | a record of something that happened |
| `--verdict handled` | ✅ Nothing to do — handled automatically. | `--verdict-handler` names the job that has it |
| `--verdict ships-on-silence` | ⏳ Nothing to do unless you disagree. | a deadline; `--verdict-stop-with` is the exact stop command |
| `--verdict needs-decision` | ⚠️ Needs you: N decisions. | `--verdict-count` says how many |
| `--verdict needs-fix` | 🚨 Needs you: nothing automatic covers this. | broken, and nothing retries it |
| `--verdict proposals` | derived from `--proposals-file` | the loop jobs: `handled` when the run queued proposals, `fyi` when it queued none |

Rules that make it worth trusting:

- **The verdict is derived from machine facts, never from the run's own summary of itself** — an
  agent describing its own run is exactly the thing that drifts. The loops count the proposals
  they actually handed over (`proposal-prompt.sh --path-only` fixes the path so the count is
  exact); the groomer reads its own lanes; `health-report.py` reads the queue.
- **Never claim a handler that is not armed.** `--verdict handled` must name a job that really
  runs: today that is the release sweep (the implementer tick and its weekly health report are
  off since 2026-09-24). When in doubt, use a `needs-*` state — over-claiming automation is the one failure worse
  than silence.
- **A sender that passes no `--verdict` still sends**, with an amber "this mail did not say
  whether you have to act" banner. A mail nobody receives is worse than one whose sender forgot
  the flag, and the banner makes the gap self-reporting.
- **The subject carries the verdict, not the finding.** `withVerdictSubject`'s suffix is appended
  by the mailer; the loops' subjects are the job and the date, because a 120-character finding
  pushed the answer past where every mail client truncates. The finding still leads the mail body
  as "In one line:", and the macOS notification still speaks it.

Check what a mail looks like without waiting for a run — including dark mode, which is where a
regression hides:

```bash
python3 scripts/send-report-mail.py --subject "…" --body-file plans/…md \
    --verdict needs-decision --verdict-count 2 --verdict-detail "…" \
    --dry-run --html-out /tmp/preview.html
```

### The other half: a mail that is never sent

The contract above shapes mails that go out. It does nothing about the failure underneath it — a
lane that stops mailing at all — and that is the one this repo actually shipped.

On 2026-09-06 queue row #4 (gemini-3.8-flash) was promoted to `BUILD`, the build agent turned out
to be logged out, and the run died leaving its worktree behind for the post-mortem, as designed.
From 03:05 onward every hourly tick then hit `ERROR: worktree dir already exists … (clean up the
previous run first)` — a precondition no retry can satisfy. `die` exits before any `report_out`,
so the lane failed 40+ times across two days in complete silence and, from outside, was
indistinguishable from an empty queue. The change sat unbuilt until a human happened to ask.

The fix is deliberately not at the die-site. Escalating per error string would only cover the one
failure already known; **`tick.sh` counts consecutive non-zero exits of `run-implementer.sh` and
reports the streak, whatever produced it** — three failures before the first mail so a transient
hour stays quiet, then once a day, measured in elapsed hours rather than tick count because this
is a laptop and ticks are skipped whenever the lid is shut (`IMPLEMENTER_FAIL_ALERT_AFTER`, the
same shape as the blocked-builds reporter above it). Any clean exit clears the streak, "nothing to
do" included — that is the runner saying it got far enough to read the queue.

The runner's own mails are untouched: a run that reaches `fail_run` still mails immediately. This
is the net under every path that never gets that far.
