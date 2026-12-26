#!/usr/bin/env python3
"""Tests for scripts/merge-train/stale-prs.sh with a stub `gh`. Stdlib only, sends no mail."""
import json
import os
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "stale-prs.sh"

GH = """#!/bin/bash
echo "$*" >>"$STUB/gh.log"
case "$1 $2" in
  "pr list") cat "$STUB/prs.json" ;;
esac
"""
# Stands in for scripts/send-report-mail.py: keeps the arguments and the body.
MAILER = """import os, sys
a = sys.argv[1:]
with open(os.path.join(os.environ["STUB"], "mail.log"), "a", encoding="utf-8") as f:
    f.write(" ".join(a) + "\\n")
    f.write(open(a[a.index("--body-file") + 1], encoding="utf-8").read())
"""


def pr(number, login, age, draft=False):
    created = datetime.now(timezone.utc) - timedelta(days=age, hours=1)
    return {"number": number, "title": f"PR {number}", "isDraft": draft,
            "createdAt": created.strftime("%Y-%m-%dT%H:%M:%SZ"), "headRefName": "x",
            "author": {"login": login}, "labels": [], "mergeable": "MERGEABLE",
            "statusCheckRollup": []}


class StalePrs(unittest.TestCase):
    def run_script(self, prs, *args):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "bin").mkdir()
        (root / "repo/scripts").mkdir(parents=True)
        (root / "prs.json").write_text(json.dumps(prs))
        for name, text in (("gh", GH), ("osascript", "#!/bin/bash\n")):
            (root / "bin" / name).write_text(text)
            (root / "bin" / name).chmod(0o755)
        (root / "repo/scripts/send-report-mail.py").write_text(MAILER)
        env = {**os.environ, "HOME": str(root), "STUB": str(root), "MERGE_TRAIN_REPO": "o/r",
               "MERGE_TRAIN_REPO_ROOT": str(root / "repo"), "MERGE_TRAIN_STATE": str(root / "state"),
               "PATH": f"{root / 'bin'}:{os.environ['PATH']}"}
        env.pop("AUDIT_MAIL_TO", None)
        out = subprocess.run(["/bin/bash", str(SCRIPT), *args], env=env, text=True,
                             capture_output=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        read = lambda n: (root / n).read_text() if (root / n).exists() else ""
        return out.stdout, read("gh.log"), read("mail.log")

    def test_outside_pr_is_mailed_and_nothing_is_closed(self):
        out, gh, mail = self.run_script([pr(1, "guest", 20, draft=True), pr(2, "o", 20)])
        self.assertNotIn("pr close", gh)
        self.assertIn("Offene PRs: 2 älter als 3 Tage", out)
        self.assertIn("#2 (20 T) PR 2", out)
        self.assertIn("--subject 1 offener PR von anderen", mail)
        self.assertIn("#1 (20 T) PR 1 — Draft — https://github.com/o/r/pull/1 — von guest", mail)
        self.assertNotIn("#2 ", mail)

    def test_new_outside_pr_is_mailed_before_it_is_listed(self):
        out, _, mail = self.run_script([pr(1, "guest", 0)])
        self.assertIn("#1 (0 T)", mail)
        self.assertIn("no open PR older than 3 days", out)

    def test_own_and_dependabot_prs_do_not_mail(self):
        _, gh, mail = self.run_script([pr(1, "o", 5), pr(2, "app/dependabot", 15)])
        self.assertNotIn("von anderen", mail)
        self.assertNotIn("pr close", gh)

    def test_dry_run_changes_nothing(self):
        out, gh, mail = self.run_script([pr(1, "guest", 20), pr(2, "o", 20)], "--dry-run")
        self.assertIn("Mail: 1 offener PR von anderen", out)
        self.assertNotIn("pr close", gh)
        self.assertEqual(mail, "")


if __name__ == "__main__":
    unittest.main()
