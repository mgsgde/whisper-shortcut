#!/usr/bin/env python3
"""Detect CI runs whose jobs were cancelled by a GitHub hosted-runner outage.

On 2026-11-20 GitHub had no macOS hosted runners. Jobs were cancelled with a check-run annotation
"The job was not acquired by Runner of type hosted even after multiple attempts"; the run's
conclusion became "failure" and the merge train read main as red. The train asks this helper
whether a run lost its runner (then it re-runs the failed jobs) or really failed.

    runner_outage.py check <repo> <run_id>
        prints "rerun <attempt>", "wait <attempt>", "pending <attempt>", or "red <attempt>"

"pending" means the run has not finished and no job has really failed so far: a hosted-runner
outage cancels one job while others still run, so the run cannot be judged yet.

Attempts 1 and 2 re-run immediately. Later outage attempts re-run once the latest attempt is at
least MERGE_TRAIN_OUTAGE_BACKOFF_MIN minutes old (default 60), up to MERGE_TRAIN_MAX_OUTAGE_ATTEMPTS
(default 12). Inside that gap the verdict is "wait". Any gh or JSON error prints "red 0" and
exits 0 (the old behaviour). Stdlib only.
"""
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone

OUTAGE_MARKER = "was not acquired by Runner"
# release.yml's build job fails on purpose when the outage cancelled "Hermetic tests" next to it.
SECONDARY_MARKER = "Hermetic tests finished with conclusion 'cancelled'; not publishing."
MAX_RERUNS = 2
BACKOFF_MIN = 60
MAX_OUTAGE_ATTEMPTS = 12
NON_RED = {"success", "skipped", "neutral", "cancelled"}
RUN_ID_RE = re.compile(r"/actions/runs/(\d+)")


def _annotated(job, marker):
    return any(marker in (m or "") for m in (job.get("annotations") or []))


def is_runner_outage(jobs):
    """jobs: list of {"conclusion": str|None, "annotations": [messages]}.

    Every cancelled job must carry the outage marker. The only failure tolerated next to them is
    the release build's "my test job was cancelled" one (SECONDARY_MARKER).
    """
    if not jobs:
        return False
    cancelled = [j for j in jobs if j.get("conclusion") == "cancelled"]
    if not cancelled:
        return False
    if any(j.get("conclusion") not in NON_RED
           and not (j.get("conclusion") == "failure" and _annotated(j, SECONDARY_MARKER))
           for j in jobs):
        return False
    return all(_annotated(j, OUTAGE_MARKER) for j in cancelled)


def is_undecided(status, jobs):
    """True while the run is unfinished and no job has really failed."""
    if not status or status == "completed":
        return False
    return all(j.get("conclusion") is None or j.get("conclusion") in NON_RED for j in jobs)


def decide(outage, attempt, max_reruns, minutes_since, backoff_min, max_attempts):
    """Pure. attempt 1 is the original run, so max_reruns=2 re-runs attempts 1 and 2 immediately.

    A later outage attempt re-runs when minutes_since >= backoff_min and attempt <= max_attempts.
    Outage but too soon is "wait". Anything else, including past the attempt cap, is "red".
    """
    if not outage:
        return "red"
    if attempt <= max_reruns:
        return "rerun"
    if attempt > max_attempts:
        return "red"
    if minutes_since is None or minutes_since < backoff_min:
        return "wait"
    return "rerun"


def minutes_since(updated_at, now):
    """Minutes between now and a GitHub ISO-8601 timestamp. None if it cannot be parsed."""
    if not updated_at or now is None:
        return None
    text = str(updated_at).replace("Z", "+00:00")
    try:
        then = datetime.fromisoformat(text)
    except ValueError:
        return None
    if then.tzinfo is None:
        then = then.replace(tzinfo=timezone.utc)
    return (now - then).total_seconds() / 60


def run_ids_from_rollup(entries):
    ids = set()
    for e in entries or []:
        if e.get("__typename") == "StatusContext":
            continue
        if e.get("status") != "COMPLETED" or e.get("conclusion") != "CANCELLED":
            continue
        m = RUN_ID_RE.search(e.get("detailsUrl") or "")
        if m:
            ids.add(int(m.group(1)))
    return sorted(ids)


def _gh_json(path):
    out = subprocess.run(["gh", "api", path], check=True, capture_output=True,
                         text=True, timeout=60)
    return json.loads(out.stdout)


def fetch(repo, run_id):
    """Returns (run_attempt, jobs, updated_at, status) for the latest attempt.

    updated_at is the run's finish time and moves forward with each attempt. Annotations are
    fetched for cancelled jobs, and for failed jobs only if a cancelled one lost its runner.
    """
    run = _gh_json(f"repos/{repo}/actions/runs/{run_id}")
    attempt = int(run.get("run_attempt") or 0)
    updated_at = run.get("updated_at")
    data = _gh_json(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")
    raw = data.get("jobs") or []
    jobs = [{"conclusion": j.get("conclusion"), "annotations": []} for j in raw]

    def annotate(conclusion):
        for j, out in zip(raw, jobs):
            if out["conclusion"] == conclusion:
                ann = _gh_json(f"repos/{repo}/check-runs/{j['id']}/annotations")
                out["annotations"] = [a.get("message") or "" for a in ann or []]

    annotate("cancelled")
    if any(_annotated(j, OUTAGE_MARKER) for j in jobs):
        annotate("failure")
    return attempt, jobs, updated_at, run.get("status")


def check(repo, run_id, max_reruns=MAX_RERUNS, fetch_fn=fetch,
          backoff_min=BACKOFF_MIN, max_attempts=MAX_OUTAGE_ATTEMPTS, now=None):
    try:
        attempt, jobs, updated_at, *status = fetch_fn(repo, run_id)
    except Exception:
        return "red 0"
    if status and is_undecided(status[0], jobs):
        return f"pending {attempt}"
    if now is None:
        now = datetime.now(timezone.utc)
    try:
        elapsed = minutes_since(updated_at, now)
    except Exception:
        elapsed = None
    verdict = decide(is_runner_outage(jobs), attempt, max_reruns, elapsed, backoff_min, max_attempts)
    return f"{verdict} {attempt}"


def _env_int(name, default):
    try:
        return int(os.environ.get(name, default))
    except (TypeError, ValueError):
        return default


def main(argv=None, fetch_fn=fetch, out=None, now=None):
    argv = sys.argv[1:] if argv is None else argv
    out = out or sys.stdout
    if len(argv) != 3 or argv[0] != "check":
        print("usage: runner_outage.py check <repo> <run_id>", file=sys.stderr)
        return 2
    print(check(argv[1], argv[2],
                _env_int("MERGE_TRAIN_MAX_RERUNS", MAX_RERUNS), fetch_fn,
                _env_int("MERGE_TRAIN_OUTAGE_BACKOFF_MIN", BACKOFF_MIN),
                _env_int("MERGE_TRAIN_MAX_OUTAGE_ATTEMPTS", MAX_OUTAGE_ATTEMPTS),
                now), file=out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
