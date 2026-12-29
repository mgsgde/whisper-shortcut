#!/usr/bin/env python3
"""Tests for scripts/merge-train/runner_outage.py. Stdlib only."""
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import runner_outage as ro  # noqa: E402

MARKED = ["The job was not acquired by Runner of type hosted even after multiple attempts",
          "Due to capacity constraints, ..."]
NOTICE = ["Due to capacity constraints, the job waited too long"]


def job(conclusion, ann=None):
    return {"conclusion": conclusion, "annotations": ann or []}


class IsRunnerOutage(unittest.TestCase):
    def test_cancelled_with_marker_plus_success(self):
        self.assertTrue(ro.is_runner_outage([job("cancelled", MARKED), job("success")]))

    def test_cancelled_with_only_notice(self):
        self.assertFalse(ro.is_runner_outage([job("cancelled", NOTICE), job("success")]))

    def test_failure_plus_cancelled(self):
        self.assertFalse(ro.is_runner_outage([job("failure"), job("cancelled", MARKED)]))

    def test_two_cancelled_one_marked(self):
        self.assertFalse(ro.is_runner_outage([job("cancelled", MARKED), job("cancelled", NOTICE)]))

    def test_all_success(self):
        self.assertFalse(ro.is_runner_outage([job("success"), job("success")]))

    def test_empty(self):
        self.assertFalse(ro.is_runner_outage([]))

    def test_skipped_neutral_plus_cancelled(self):
        self.assertTrue(ro.is_runner_outage(
            [job("skipped"), job("neutral"), job("cancelled", MARKED)]))


SECONDARY = ["Process completed with exit code 1.",
             "Hermetic tests finished with conclusion 'cancelled'; not publishing."]


class ReleaseBuildShapes(unittest.TestCase):
    def test_tests_cancelled_build_failed_on_it(self):
        self.assertTrue(ro.is_runner_outage([job("cancelled", MARKED), job("failure", SECONDARY)]))

    def test_both_cancelled(self):
        self.assertTrue(ro.is_runner_outage([job("cancelled", MARKED), job("cancelled", MARKED)]))

    def test_tests_passed_build_cancelled(self):
        self.assertTrue(ro.is_runner_outage([job("success"), job("cancelled", MARKED)]))

    def test_secondary_failure_without_outage_marker(self):
        self.assertFalse(ro.is_runner_outage([job("cancelled", NOTICE), job("failure", SECONDARY)]))

    def test_secondary_failure_without_cancelled_job(self):
        self.assertFalse(ro.is_runner_outage([job("success"), job("failure", SECONDARY)]))

    def test_tests_really_failed(self):
        failed_wait = ["Hermetic tests finished with conclusion 'failure'; not publishing."]
        self.assertFalse(ro.is_runner_outage([job("failure"), job("failure", failed_wait)]))

    def test_genuine_failure_next_to_secondary(self):
        self.assertFalse(ro.is_runner_outage(
            [job("cancelled", MARKED), job("failure", SECONDARY),
             job("failure", ["Process completed with exit code 65."])]))


class FetchAnnotations(unittest.TestCase):
    def run_fetch(self, jobs, annotations):
        asked = []

        def fake(path):
            if path.endswith("/annotations"):
                job_id = int(path.split("/")[-2])
                asked.append(job_id)
                return [{"message": m} for m in annotations.get(job_id, [])]
            if "/jobs" in path:
                return {"jobs": [{"id": i, "conclusion": c} for i, c in jobs]}
            return {"run_attempt": 1, "status": "completed", "updated_at": "2026-12-01T22:00:00Z"}

        original, ro._gh_json = ro._gh_json, fake
        try:
            return ro.check("o/r", 1, now=NOW), asked
        finally:
            ro._gh_json = original

    def test_secondary_failure_is_read_from_the_annotations(self):
        verdict, asked = self.run_fetch([(1, "cancelled"), (2, "failure")],
                                        {1: MARKED, 2: SECONDARY})
        self.assertEqual((verdict, asked), ("rerun 1", [1, 2]))

    def test_failed_jobs_are_not_asked_without_an_outage(self):
        verdict, asked = self.run_fetch([(1, "success"), (2, "failure")], {})
        self.assertEqual((verdict, asked), ("red 1", []))


class Decide(unittest.TestCase):
    def test_attempts_1_and_2_rerun_regardless_of_time(self):
        for attempt in (1, 2):
            for minutes in (0, 30, 61, None):
                self.assertEqual(ro.decide(True, attempt, 2, minutes, 60, 12), "rerun")

    def test_attempt_3_waits_until_backoff(self):
        self.assertEqual(ro.decide(True, 3, 2, 30, 60, 12), "wait")
        self.assertEqual(ro.decide(True, 3, 2, 61, 60, 12), "rerun")

    def test_attempt_12_reruns_at_backoff_attempt_13_is_red(self):
        self.assertEqual(ro.decide(True, 12, 2, 60, 60, 12), "rerun")
        self.assertEqual(ro.decide(True, 13, 2, 1000, 60, 12), "red")

    def test_real_failure_is_red(self):
        self.assertEqual(ro.decide(False, 1, 2, 0, 60, 12), "red")
        self.assertEqual(ro.decide(False, 3, 2, 61, 60, 12), "red")


class RunIds(unittest.TestCase):
    def test_cancelled_only(self):
        url = "https://github.com/o/r/actions/runs/%d/job/%d"
        entries = [
            {"__typename": "CheckRun", "status": "COMPLETED", "conclusion": "CANCELLED",
             "detailsUrl": url % (200, 1)},
            {"__typename": "CheckRun", "status": "COMPLETED", "conclusion": "CANCELLED",
             "detailsUrl": url % (200, 2)},
            {"__typename": "CheckRun", "status": "COMPLETED", "conclusion": "CANCELLED",
             "detailsUrl": url % (100, 3)},
            {"__typename": "CheckRun", "status": "COMPLETED", "conclusion": "FAILURE",
             "detailsUrl": url % (300, 4)},
            {"__typename": "StatusContext", "state": "FAILURE",
             "targetUrl": "https://github.com/o/r/actions/runs/400"},
        ]
        self.assertEqual(ro.run_ids_from_rollup(entries), [100, 200])


NOW = datetime(2026, 12, 1, 22, 30, tzinfo=timezone.utc)
ENV_KEYS = ("MERGE_TRAIN_MAX_RERUNS", "MERGE_TRAIN_OUTAGE_BACKOFF_MIN",
            "MERGE_TRAIN_MAX_OUTAGE_ATTEMPTS")


def finished_at(minutes_ago):
    return (NOW - timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")


class Fetch(unittest.TestCase):
    def test_passes_updated_at(self):
        def fake(path):
            if path.endswith("/annotations"):
                return [{"message": MARKED[0]}]
            if "/jobs?" in path:
                return {"jobs": [{"id": 9, "conclusion": "cancelled"},
                                 {"id": 10, "conclusion": "success"}]}
            return {"run_attempt": 3, "updated_at": "2026-12-01T18:23:00Z"}

        orig = ro._gh_json
        ro._gh_json = fake
        try:
            attempt, jobs, updated, _ = ro.fetch("o/r", 7)
        finally:
            ro._gh_json = orig
        self.assertEqual(attempt, 3)
        self.assertEqual(updated, "2026-12-01T18:23:00Z")
        self.assertEqual(jobs[0]["annotations"], [MARKED[0]])
        self.assertEqual(jobs[1]["annotations"], [])


class UnfinishedRun(unittest.TestCase):
    """A run that is still going cannot be judged yet (PR #674, 2026-12-22)."""

    def verdict(self, status, jobs):
        return ro.check("o/r", 1, fetch_fn=lambda r, i: (1, jobs, finished_at(0), status), now=NOW)

    def test_cancelled_plus_unfinished_job_is_pending(self):
        jobs = [job("cancelled", MARKED), job(None)]
        for status in ("in_progress", "queued"):
            self.assertEqual(self.verdict(status, jobs), "pending 1")

    def test_cancelled_without_marker_is_pending_until_the_run_ends(self):
        jobs = [job("cancelled", NOTICE), job(None)]
        self.assertEqual(self.verdict("in_progress", jobs), "pending 1")
        self.assertEqual(self.verdict("completed", [job("cancelled", NOTICE), job("success")]), "red 1")

    def test_real_failure_is_red_while_the_run_is_going(self):
        for conclusion in ("failure", "timed_out"):
            jobs = [job(conclusion), job("cancelled", MARKED), job(None)]
            self.assertEqual(self.verdict("in_progress", jobs), "red 1")

    def test_fetch_passes_the_run_status(self):
        def fake(path):
            if "/jobs?" in path:
                return {"jobs": []}
            return {"run_attempt": 1, "status": "in_progress"}

        orig = ro._gh_json
        ro._gh_json = fake
        try:
            self.assertEqual(ro.fetch("o/r", 7)[3], "in_progress")
        finally:
            ro._gh_json = orig


FAKE_GH = r"""#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
fx = json.load(open(os.environ["FAKE_GH_FIXTURE"]))
if a[:2] == ["api", "user"]:
    print("{}")
elif a[:2] == ["run", "list"]:
    print("[]")
elif a[:2] == ["pr", "list"]:
    print(json.dumps(fx["prs"]))
elif a[0] == "api" and a[1].endswith("/annotations"):
    print(json.dumps(fx["annotations"]))
elif a[0] == "api" and "/jobs?" in a[1]:
    print(json.dumps({"jobs": fx["jobs"]}))
elif a[0] == "api" and "/actions/runs/" in a[1]:
    print(json.dumps(fx["run"]))
else:
    sys.exit("fake gh: unexpected call %s" % a)
"""


class TrainDryRun(unittest.TestCase):
    """train.sh --dry-run against a fake gh; nothing reaches GitHub."""

    def train(self, run_status, other_job):
        def check(cid, status, conclusion):
            return {"__typename": "CheckRun", "name": "job %d" % cid, "status": status,
                    "conclusion": conclusion,
                    "detailsUrl": "https://github.com/o/r/actions/runs/5/job/%d" % cid}

        fixture = {
            "prs": [{"number": 674, "isDraft": False, "headRefOid": "abc", "headRefName": "fix/x",
                     "author": {"login": "o"}, "labels": [], "mergeable": "MERGEABLE",
                     "statusCheckRollup": [
                         check(1, "COMPLETED", "CANCELLED"),
                         check(2, "IN_PROGRESS" if other_job is None else "COMPLETED",
                               (other_job or "").upper())]}],
            "run": {"run_attempt": 1, "status": run_status},
            "jobs": [{"id": 1, "conclusion": "cancelled"}, {"id": 2, "conclusion": other_job}],
            "annotations": [{"message": m} for m in NOTICE],
        }
        with tempfile.TemporaryDirectory() as tmp:
            gh = Path(tmp, "gh")
            gh.write_text(FAKE_GH)
            gh.chmod(0o755)
            Path(tmp, "fx.json").write_text(json.dumps(fixture))
            # train.sh prepends these dirs unless PATH already has them; listed after the fake.
            path = ":".join([tmp, os.path.dirname(sys.executable), "/opt/homebrew/bin",
                             "/usr/local/bin", "/usr/bin", "/bin"])
            env = {"PATH": path, "HOME": tmp, "MERGE_TRAIN_REPO": "o/r",
                   "MERGE_TRAIN_STATE": str(Path(tmp, "state")),
                   "FAKE_GH_FIXTURE": str(Path(tmp, "fx.json"))}
            script = Path(__file__).resolve().parent / "train.sh"
            return subprocess.run(["bash", str(script), "--dry-run"], env=env, check=True,
                                  capture_output=True, text=True, timeout=60).stdout

    def test_unfinished_run_is_not_failed(self):
        out = self.train("in_progress", None)
        self.assertNotIn("FAIL", out)
        self.assertIn("#674: CI not red yet", out)

    def test_finished_cancelled_run_still_fails(self):
        self.assertIn("#674: FAIL", self.train("completed", "success"))


class Cli(unittest.TestCase):
    def run_main(self, fetch_fn, env=None):
        buf = io.StringIO()
        saved = {k: os.environ.get(k) for k in ENV_KEYS}
        try:
            for k in ENV_KEYS:
                os.environ.pop(k, None)
            if env:
                os.environ.update(env)
            code = ro.main(["check", "o/r", "1"], fetch_fn=fetch_fn, out=buf, now=NOW)
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        self.assertEqual(code, 0)
        return buf.getvalue().strip()

    def test_attempts_1_and_2_rerun_regardless_of_time(self):
        jobs = [job("cancelled", MARKED), job("success")]
        for attempt, minutes in ((1, 0), (2, 0), (1, 10000)):
            out = self.run_main(lambda r, i, a=attempt, m=minutes: (a, jobs, finished_at(m)))
            self.assertEqual(out, f"rerun {attempt}")

    def test_attempt_3_waits_then_reruns(self):
        jobs = [job("cancelled", MARKED)]
        self.assertEqual(self.run_main(lambda r, i: (3, jobs, finished_at(30))), "wait 3")
        self.assertEqual(self.run_main(lambda r, i: (3, jobs, finished_at(61))), "rerun 3")

    def test_attempt_12_reruns_attempt_13_is_red(self):
        jobs = [job("cancelled", MARKED)]
        self.assertEqual(self.run_main(lambda r, i: (12, jobs, finished_at(60))), "rerun 12")
        self.assertEqual(self.run_main(lambda r, i: (13, jobs, finished_at(120))), "red 13")

    def test_real_failure_at_attempt_3_is_red(self):
        self.assertEqual(self.run_main(lambda r, i: (3, [job("failure")], finished_at(120))), "red 3")
        self.assertEqual(
            self.run_main(lambda r, i: (3, [job("cancelled", NOTICE)], finished_at(120))), "red 3")

    def test_env_overrides_parse(self):
        jobs = [job("cancelled", MARKED)]
        self.assertEqual(
            self.run_main(lambda r, i: (3, jobs, finished_at(30)),
                          {"MERGE_TRAIN_OUTAGE_BACKOFF_MIN": "15"}),
            "rerun 3")
        self.assertEqual(
            self.run_main(lambda r, i: (3, jobs, finished_at(500)),
                          {"MERGE_TRAIN_MAX_OUTAGE_ATTEMPTS": "2"}),
            "red 3")
        self.assertEqual(
            self.run_main(lambda r, i: (3, jobs, finished_at(30)),
                          {"MERGE_TRAIN_OUTAGE_BACKOFF_MIN": "nope"}),
            "wait 3")

    def test_fetch_error_is_red_0(self):
        def boom(r, i):
            raise RuntimeError("gh down")
        self.assertEqual(self.run_main(boom), "red 0")


if __name__ == "__main__":
    unittest.main()
