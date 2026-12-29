#!/usr/bin/env python3
"""Tests for the tag build watch in scripts/release-nightly-job.sh. Stdlib only.

Runs the real script in a throwaway repo and HOME, with `gh`, `date +%H`, `osascript` and the
mail sender stubbed. Nothing leaves the temp directory.
"""
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
MARKER = "The job was not acquired by Runner of type hosted even after multiple attempts"
SECONDARY = "Hermetic tests finished with conclusion 'cancelled'; not publishing."

GH_STUB = r'''#!/usr/bin/env python3
import json, os, sys
d = os.environ["STUB_DIR"]
cfg = json.load(open(d + "/cfg.json"))
args = sys.argv[1:]
with open(d + "/gh.log", "a") as f:
    f.write(" ".join(args[:3]) + "\n")
if args[0] == "api":
    path = args[1]
    if "/releases?" in path:
        if cfg.get("releases_error"): sys.exit(1)
        if cfg.get("draft") is not None: print(cfg["draft"])
    elif path.endswith("/annotations"):
        job = path.split("/")[-2]
        print(json.dumps([{"message": m} for m in cfg["annotations"].get(job, [])]))
    elif "/jobs" in path:
        print(json.dumps({"jobs": [{"id": i, "conclusion": c} for i, c in cfg["jobs"]]}))
    else:
        if cfg.get("run_error"): sys.exit(1)
        print(json.dumps({"run_attempt": cfg["attempt"], "status": "completed",
                          "updated_at": cfg["updated_at"]}))
elif args[:2] == ["run", "list"]:
    if "release.yml" in args:
        print(cfg["run"])
    else:
        print("")
elif args[:2] == ["run", "rerun"]:
    open(d + "/reruns", "a").write(" ".join(args[2:]) + "\n")
    sys.exit(cfg.get("rerun_exit", 0))
'''


class Watch(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.repo = self.tmp / "repo"
        self.bin = self.tmp / ".local" / "bin"  # the script puts $HOME/.local/bin first
        self.bin.mkdir(parents=True)
        (self.repo / "scripts" / "merge-train").mkdir(parents=True)
        shutil.copy(SCRIPTS / "release-nightly-job.sh", self.repo / "scripts")
        shutil.copy(SCRIPTS / "merge-train" / "runner_outage.py",
                    self.repo / "scripts" / "merge-train")
        (self.repo / "scripts" / "send-report-mail.py").write_text(
            "import os, sys\nopen(os.environ['STUB_DIR'] + '/mails', 'a').write("
            "sys.argv[sys.argv.index('--subject') + 1] + '\\n')\n")
        self.stub("gh", GH_STUB)
        self.stub("osascript", "#!/bin/sh\nexit 0\n")
        self.stub("date", '#!/bin/sh\n[ "$1" = "+%H" ] && { echo "${STUB_HOUR:-12}"; exit 0; }\n'
                          'exec /bin/date "$@"\n')
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
               "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"]
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "x"], check=True)
        subprocess.run(git + ["tag", "v1.00"], check=True)
        self.state = self.repo / "build" / "release-nightly"
        self.cfg = {"draft": None, "run": "7 completed failure 3600", "attempt": 1,
                    "updated_at": "2020-01-01T00:00:00Z",
                    "jobs": [[1, "cancelled"], [2, "failure"]],
                    "annotations": {"1": [MARKER], "2": [SECONDARY]}}

    def stub(self, name, text):
        path = self.bin / name
        path.write_text(text)
        path.chmod(0o755)

    def run_job(self, *args, hour="12", **cfg):
        self.cfg.update(cfg)
        (self.tmp / "cfg.json").write_text(json.dumps(self.cfg))
        env = {"HOME": str(self.tmp), "STUB_DIR": str(self.tmp), "STUB_HOUR": hour,
               "PATH": os.environ["PATH"]}
        done = subprocess.run(["/bin/bash", str(self.repo / "scripts" / "release-nightly-job.sh"), *args],
                              env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout

    def lines(self, name):
        path = self.tmp / name
        return path.read_text().splitlines() if path.exists() else []

    def state_of(self, name):
        path = self.state / name
        return path.read_text().strip() if path.exists() else None

    def test_published_release_is_remembered(self):
        self.run_job(draft="false")
        self.assertEqual(self.state_of("published-tag"), "v1.00")
        calls = len(self.lines("gh.log"))
        self.run_job()
        self.assertEqual(len(self.lines("gh.log")), calls)

    def test_draft_is_left_alone(self):
        out = self.run_job(draft="true")
        self.assertIn("draft release", out)
        self.assertEqual((self.lines("reruns"), self.lines("mails")), ([], []))
        self.assertIsNone(self.state_of("published-tag"))

    def test_outage_reruns_the_whole_run_outside_the_night_window(self):
        out = self.run_job()
        self.assertEqual(self.lines("reruns"), ["7 --repo mgsgde/whisper-shortcut"])
        self.assertIn("outside the night window", out)
        self.assertEqual(self.lines("mails"), [])

    def test_genuine_failure_mails_once(self):
        cfg = {"jobs": [[1, "success"], [2, "failure"]], "annotations": {}}
        self.run_job(**cfg)
        self.run_job()
        self.assertEqual(self.lines("mails"), ["Release build of v1.00 failed"])
        self.assertEqual(self.lines("reruns"), [])

    def test_api_errors_neither_mail_nor_rerun(self):
        for cfg in ({"releases_error": True}, {"releases_error": False, "run_error": True}):
            self.run_job(**cfg)
        self.assertEqual((self.lines("reruns"), self.lines("mails")), ([], []))
        self.assertIsNone(self.state_of("build-red-mailed"))

    def test_running_build_holds_the_next_release(self):
        out = self.run_job(hour="22", run="7 in_progress - 200000")
        self.assertIn("holding the next release", out)
        self.assertEqual(self.lines("reruns"), [])

    def test_backoff_holds_only_while_the_run_is_young(self):
        recent = subprocess.check_output(["/bin/date", "-u", "+%FT%TZ"], text=True).strip()
        out = self.run_job(hour="22", attempt=3, updated_at=recent)
        self.assertIn("holding the next release", out)
        out = self.run_job(hour="22", run="7 completed failure 50000")
        self.assertNotIn("holding the next release", out)
        self.assertIn("nightly release check started", out)
        self.assertEqual(self.lines("reruns"), [])

    def test_force_neither_waits_nor_reruns(self):
        out = self.run_job("--force")
        self.assertNotIn("holding the next release", out)
        self.assertEqual(self.lines("reruns"), [])

    def test_refused_rerun_is_mailed_after_a_day(self):
        self.run_job(rerun_exit=1)
        self.assertEqual(self.lines("mails"), [])
        self.run_job(run="7 completed failure 90000")
        self.assertEqual(self.lines("mails"), ["Release build of v1.00 failed"])

    def test_hold_file_skips_the_watch(self):
        self.state.mkdir(parents=True)
        (self.state / "hold").write_text("x")
        self.run_job()
        self.assertEqual(self.lines("gh.log"), [])

    def test_dry_run_writes_and_sends_nothing(self):
        out = self.run_job("--dry-run")
        self.assertIn("[dry-run] would run: gh run rerun 7", out)
        self.run_job("--dry-run", draft="false")
        out = self.run_job("--dry-run", draft=None, jobs=[[2, "failure"]], annotations={})
        self.assertIn("[dry-run] would mail", out)
        self.assertEqual((self.lines("reruns"), self.lines("mails")), ([], []))
        self.assertEqual(list(self.state.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
