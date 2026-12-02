#!/usr/bin/env python3
"""Tests for scripts/merge-train/runner_outage.py. Stdlib only."""
import io
import os
import sys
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
            attempt, jobs, updated = ro.fetch("o/r", 7)
        finally:
            ro._gh_json = orig
        self.assertEqual(attempt, 3)
        self.assertEqual(updated, "2026-12-01T18:23:00Z")
        self.assertEqual(jobs[0]["annotations"], [MARKED[0]])
        self.assertEqual(jobs[1]["annotations"], [])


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
