# Merge train

A finished PR with green CI should not wait for someone to click merge. Dependabot PRs sat open
for a week. The merge train is a plain bash script under launchd (every 5 minutes) that merges
open, non-draft PRs against `main` on GitHub once their CI is green, unless the PR is opted out.
Each tick drains the queue: every green, mergeable PR is merged, also when it is behind `main`. The
train never updates branches. Two green PRs that clash semantically are caught by CI on `main`
(`ci.yml` runs on push), a main-CI brake pauses the train while main is red, and the Dev app only
installs `main` commits whose code passed CI: main's own run is green, or the merged PR's run was
green on exactly the same code.

## What qualifies

Trusted (no label needed): the repo owner — the owner part of the GitHub repo, e.g. `mgsgde` in
`mgsgde/whisper-shortcut` — and Dependabot (`app/dependabot`, or `dependabot[bot]`).

Skipped silently, and never failed:

- label `hold` — never merge this PR automatically
- label `needs-device-test` — waiting on a manual test on a device
- label `merge-train-failed` — the train already stopped on it (see failure handling)
- drafts
- a branch whose name starts with `implementer/` (its own merge window,
  `scripts/implementer/release-merges.sh`)
- any other author

An `implementer/` branch or an external author joins the train only with an explicit
`merge-train` label: `bash scripts/merge-train/train.sh --add <pr>`. That label does not
override `hold`, `needs-device-test`, `merge-train-failed`, or a draft.

## The rules, per tick

Main-CI brake first: the newest completed `CI` push run on `main` is looked up. If it failed,
was cancelled or timed out, nothing is merged this tick; the run is recorded as `blocked main-red
<sha>`, a notification fires and ONE mail goes out per red sha (the commits since the last green
run are listed; the mailed sha is kept in `$STATE/main-red-mailed`). No push run yet, or `gh`
failing, does not block.

Then candidates are walked in ascending PR number. There is no limit per tick.

1. Mergeability not computed yet: skip, try next tick.
2. Merge conflict with main: stop on that PR (see failure handling).
3. CI red (any failed, cancelled, timed-out or errored check): stop on that PR.
4. CI pending, or not started: skip, move on to the next PR.
5. CI green and mergeable: `gh pr merge --merge --match-head-commit <sha> --delete-branch`, comment
   the merge commit, continue with the next PR. Behind main does not matter. If the merge fails
   (for example the PR started to conflict after an earlier merge in the same tick), stop on that PR.

## Weekly list of old PRs

Mondays at 08:30, `stale-prs.sh` (same `install.sh`, same state dir) looks at every open PR
against `main`, drafts included. Age is whole days since the PR was opened.

Three days or older: one line on the list (log and `stale-last-list.txt` in the state dir, no mail since 2026-12-01), oldest first. The reason is the first match: device test
(`needs-device-test`), `hold`, the train stopped (`merge-train-failed`, from its comment),
draft, merge conflict, red CI, CI running or not started, external author without `merge-train`,
an `implementer/` branch, or green and waiting for the train.

PRs from outside contributors (anyone but the repo owner and Dependabot) are mailed every Monday
while they are open, whatever their age and drafts included. The
train does not touch them without the `merge-train` label, so this mail is the only signal that
somebody sent one.

Nothing is closed automatically (the 14-day auto-close was removed on 2026-12-26). Empty list when nothing is three days old and the model audit has
run within the last 40 days. If `${MODEL_AUDIT_STATE:-~/.local/state/whispershortcut-model-audit}/last-run`
is missing or older than that, the list also carries one line
(`Modell-Audit seit N Tagen nicht gelaufen … Nachholen: cd whisper-shortcut && bash scripts/model-audit-job.sh`),
and that line triggers its own mail (needs-fix). `--dry-run` prints the line. Both mails go to
`$AUDIT_MAIL_TO` (default `mail@magnus-goedde.de`; `~/.config/whispershortcut-implementer/env`
is read when it exists) and a notification fires with the same subject.

```bash
bash scripts/merge-train/stale-prs.sh --dry-run   # print the list, send nothing
```

## What it never does

Tag, release, submit to the App Store, touch the parent repo's submodule pointer, or touch any
local checkout. Releases are cut by `scripts/release-nightly-job.sh`. It never closes a PR.

## Failure handling

On a stop, the PR gets the `merge-train-failed` label and a comment with the reason, and a macOS
notification fires. The train ignores it from then on. Fix the problem, remove
`merge-train-failed`, and a PR the train is allowed to merge is back on the next tick.

## Operating it

```bash
bash scripts/merge-train/install.sh            # once; refuses until train.sh and stale-prs.sh are on origin/main
bash scripts/merge-train/install.sh --remove
bash scripts/merge-train/train.sh --dry-run    # reads and decides, changes nothing
bash scripts/merge-train/stale-prs.sh --dry-run
touch ~/.local/state/whispershortcut-merge-train/PAUSED   # pause the train; the Monday list still runs
```

State dir (`$MERGE_TRAIN_STATE`, default `~/.local/state/whispershortcut-merge-train`):
`launchd.log`, `runs.tsv` (time, action, PR, detail; one row per train run), `stale-launchd.log`,
`stale-runs.tsv` (time, listed, closed; closed is always 0 since 2026-12-26) and the run lock.

## Runner outages

When GitHub has no hosted runners, jobs get cancelled with the annotation "The job was not
acquired by Runner of type hosted even after multiple attempts" and the run turns `failure`.
Such a job can be cancelled while others are still running, so as long as the run has not finished
and no job has really failed, cancelled checks count as pending, not red.
`runner_outage.py` recognises that (every cancelled job carries a `was not acquired by Runner`
annotation, no job really failed). The train re-runs the failed jobs twice immediately, then
again once the latest attempt is at least `MERGE_TRAIN_OUTAGE_BACKOFF_MIN` minutes old (default
60), up to `MERGE_TRAIN_MAX_OUTAGE_ATTEMPTS` (default 12). A run inside that gap is `wait` (not
red, not merged); past the cap it counts red as before. A PR whose only red checks are cancelled
shows as pending in `stale-prs.sh`.

**Release tag builds.** The train only watches PRs and `main`. The `v*` tag build ("Build and
Release") is watched by `scripts/release-nightly-job.sh` on every tick, with the same helper:
an outage re-runs the whole run (not only the failed jobs, because the build job depends on the
"Hermetic tests" result of the same run), any other failure mails once per tag. The helper also
counts the build job's "Hermetic tests finished with conclusion 'cancelled'" failure as part of
the outage. Details are in that script's header.
