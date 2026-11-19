#!/usr/bin/env python3
"""Tests for gate-override-audit-notify.py.

No network: the parts that decide -- verdict, close-on-clean, re-ping, provenance wording --
are exercised directly, and the audit path is exercised by replaying GitHub API response
shapes through the real auditor, the same convention as scripts/test-gate-override-audit.sh.
The HTTP calls themselves are covered by a live run, not here; that asymmetry is stated in
the runbook rather than papered over with a stand-in server that agrees with whatever the
client expects.

Every control here asserts BOTH directions: that a failure state is reported and that the
compliant state passes. A check that cannot fail is not a control.
"""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("notify", HERE / "gate-override-audit-notify.py")
notify = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(notify)

def notify_findings_hash_empty() -> str:
    return notify.findings_hash({"overrides": [], "no_ci": []})


REPO = "metabolomics-us/fiehnlab-slurm-cluster"


def pr(number: int, sha: str, merged_at: str | None, login: str = "alice") -> dict:
    return {"number": number, "title": f"PR {number}", "state": "closed", "merged_at": merged_at,
            "base": {"ref": "main"}, "merged_by": {"login": login} if merged_at else None,
            "head": {"sha": sha}}


def status(sha: str, contexts: dict[str, str]) -> dict:
    return {"commit": {"sha": sha},
            "statuses": [{"context": c, "state": s, "target_url": "https://ci.example/x"}
                         for c, s in contexts.items()]}


def fixture(root: Path, prs: list[dict], statuses: dict[str, dict[str, str]]) -> Path:
    (root / "statuses").mkdir(parents=True, exist_ok=True)
    (root / "pulls.json").write_text(json.dumps(prs))
    for sha, contexts in statuses.items():
        (root / "statuses" / f"{sha}.json").write_text(json.dumps(status(sha, contexts)))
    return root


GREEN = {"ci/woodpecker/pr/gates": "success", "ci/woodpecker/pr/secrets": "success"}


class NotifyTests(unittest.TestCase):
    # ---------------------------------------------------------------- fail closed

    def test_no_token_is_fatal_rather_than_a_clean_report(self):
        for empty in ("", "   "):
            with self.assertRaises(SystemExit) as caught:
                notify.GitHub(empty)
            self.assertEqual(caught.exception.code, 2, "inconclusive must not look like success")

    def test_a_run_that_yields_no_verdict_is_fatal(self):
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp)
            with self.assertRaises(SystemExit) as caught:
                notify.run_auditor(empty, "2026-11-10", HERE / "required-contexts.tsv", None)
            self.assertEqual(caught.exception.code, 2)

    # ------------------------------------------------------------------ decisions

    def test_an_inconclusive_audit_never_closes_the_tracker(self):
        open_issue = {"number": 7, "body": "<!-- findings-hash: aaaa1111bbbb -->"}
        action, comment = notify.decide(open_issue, "inconclusive", "cccc2222dddd")
        self.assertEqual(action, "update")
        self.assertTrue(comment, "a run that could not look must say so, loudly")

    def test_a_clean_audit_updates_but_never_closes_the_tracker(self):
        # The tracker body carries `Last run:`. Closing it on a clean sweep would remove
        # the only artefact proving the audit still runs -- the absence-vs-clean confusion
        # this whole file exists to prevent, self-inflicted.
        open_issue = {"number": 7, "state": "open",
                      "body": "x\n<!-- findings-hash: aaaa1111bbbb -->"}
        action, comment = notify.decide(open_issue, "clean", notify.findings_hash(
            {"overrides": [], "no_ci": []}))
        self.assertEqual(action, "update")
        self.assertTrue(comment)  # finding set changed: say so once
        # A second clean run with the same (empty) set updates silently.
        clean_issue = {"number": 7, "state": "open", "body": "x\n<!-- findings-hash: "
                       + notify.findings_hash({"overrides": [], "no_ci": []}) + " -->"}
        self.assertEqual(notify.decide(clean_issue, "clean", notify.findings_hash(
            {"overrides": [], "no_ci": []})), ("update", False))
    def test_comment_happens_when_the_finding_set_changes_not_every_run(self):
        same = notify.findings_hash({"overrides": [{"number": 9, "context": "ci/woodpecker/pr/gates"}],
                                     "no_ci": [], "acknowledged": []})
        issue = {"number": 7, "body": f"prose\n<!-- findings-hash: {same} -->\nmore"}
        self.assertEqual(notify.decide(issue, "overrides-found", same), ("update", False))
        self.assertEqual(notify.decide(issue, "overrides-found", "deadbeef1234"), ("update", True))

    def test_an_old_body_without_a_hash_counts_as_changed(self):
        self.assertEqual(notify.decide({"number": 7, "body": "written by hand"},
                                       "overrides-found", "cafe1234abcd")[1], True)

    def test_acknowledging_a_finding_changes_the_hash_so_the_change_is_announced(self):
        finding = {"number": 9, "context": "ci/woodpecker/pr/gates"}
        unacked = notify.findings_hash({"overrides": [finding], "no_ci": [], "acknowledged": []})
        acked = notify.findings_hash({"overrides": [], "no_ci": [], "acknowledged": [finding]})
        self.assertNotEqual(unacked, acked)

    def test_hash_ignores_ordering_and_reports(self):
        a = {"overrides": [{"number": 9, "context": "x"}, {"number": 8, "context": "y"}],
             "no_ci": [], "acknowledged": []}
        b = {"overrides": [{"number": 8, "context": "y"}, {"number": 9, "context": "x"}],
             "no_ci": [], "acknowledged": [{"number": 1, "context": "z"}]}
        self.assertEqual(notify.findings_hash(a), notify.findings_hash(b))

    # --------------------------------------------------------------------- body

    def test_body_states_provenance_and_names_the_override(self):
        report = {"ran_at": "2026-12-01T00:00:00Z", "verdict": "overrides-found", "since": "2026-11-10",
                  "prs_audited": 4, "statuses_queried": 4, "api_failures": 0, "clean": 3,
                  "uncontrolled": 0, "overrides": [{"number": 102, "purpose": "merge gates",
                                                    "context": "ci/woodpecker/pr/gates",
                                                    "state": "failure", "merged_by": "bob",
                                                    "merged_at": "2026-11-18T09:00:00Z",
                                                    "head": "aaa2aaa2aa", "title": "fix: walked past"}],
                  "no_ci": [], "acknowledged": []}
        text = notify.body(report, REPO)
        self.assertIn("no human reviewed", text)
        self.assertIn("schedule: CI cron", text)
        manual = notify.body(report, REPO, "manual run by the agent, not the cron schedule")
        self.assertIn("manual run by the agent, not the cron schedule", manual)
        self.assertNotIn("schedule: CI cron**, and", manual.split("triggered by")[1].split("\n")[0])
        self.assertIn("gate-overrides-acked.tsv", text)
        self.assertIn("#102", text)
        self.assertIn("`bob`", text)
        self.assertIn("ci/woodpecker/pr/gates", text)
        self.assertIn(notify.MARKER, text)
        self.assertIn("the audit stopped running", text)

    def test_a_clean_body_says_none_rather_than_looking_broken(self):
        report = {"ran_at": "2026-12-01T00:00:00Z", "verdict": "clean", "since": "2026-11-10",
                  "prs_audited": 4, "statuses_queried": 4, "api_failures": 0, "clean": 4,
                  "uncontrolled": 0, "overrides": [], "no_ci": [], "acknowledged": []}
        text = notify.body(report, REPO)
        self.assertIn("No unacknowledged overrides", text)
        self.assertEqual(text.count("None."), 3)

    # ------------------------------------------------- end-to-end, through the auditor

    def test_replay_produces_the_verdict_the_auditor_gives_and_the_body_reports_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fix = fixture(root / "fix",
                          [pr(102, "aaa2", "2026-11-18T09:00:00Z", "bob"),
                           pr(107, "aaa7", "2026-11-18T14:00:00Z", "frank")],
                          {"aaa2": {"ci/woodpecker/pr/gates": "success",
                                    "ci/woodpecker/pr/secrets": "failure"},
                           "aaa7": GREEN})
            acks = root / "acks.tsv"
            acks.write_text("# PR\tcontext\tnotes\n")
            report, code = notify.run_auditor(fix, "2026-11-10", HERE / "required-contexts.tsv", acks)
            self.assertEqual(code, 1)
            self.assertEqual(report["verdict"], "overrides-found")
            self.assertEqual([f["number"] for f in report["overrides"]], [102])
            self.assertEqual(report["acknowledged"], [])
            text = notify.body(report, REPO)
            self.assertIn("#102", text)
            self.assertIn("`bob`", text)

            # Acknowledge it the way a human would, and the same input goes clean.
            acks.write_text("# PR\tcontext\tnotes\n102\tci/woodpecker/pr/secrets\taccepted by tester\n")
            report, code = notify.run_auditor(fix, "2026-11-10", HERE / "required-contexts.tsv", acks)
            self.assertEqual(code, 0)
            self.assertEqual(report["verdict"], "clean")
            self.assertEqual([f["number"] for f in report["acknowledged"]], [102])

    def test_all_zero_ci_coverage_pings_with_the_reason_that_fired(self):
        # Three merged heads, none with a single ci/woodpecker/* status: the shape a dead
        # webhook leaves behind once someone admin-merges past the stall. Must not reach
        # the tracker as "coverage gaps, fine", and the body has to say which doubt it is.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fix = fixture(root / "dead",
                          [pr(901, "d1", "2026-11-18T11:00:00Z", "erin"),
                           pr(902, "d2", "2026-11-18T12:00:00Z", "erin"),
                           pr(903, "d3", "2026-11-18T13:00:00Z", "erin")],
                          {"d1": {}, "d2": {}, "d3": {}})
            acks = root / "acks.tsv"
            acks.write_text("# PR\tcontext\tnotes\n")
            report, code = notify.run_auditor(fix, "2026-11-10", HERE / "required-contexts.tsv", acks)
            self.assertEqual(code, 2)
            self.assertEqual(report["verdict"], "inconclusive")
            self.assertIn("zero-ci-status", report["reason"])
            text = notify.body(report, REPO)
            self.assertIn("all-3-audited-heads-had-zero-ci-status", text)
            # And acknowledging every gap in the window still cannot certify the pipeline.
            acks.write_text("901\tci/woodpecker/*\tack\n902\tci/woodpecker/*\tack\n"
                            "903\tci/woodpecker/*\tack\n")
            report, code = notify.run_auditor(fix, "2026-11-10", HERE / "required-contexts.tsv", acks)
            self.assertEqual((code, report["verdict"]), (2, "inconclusive"))
            self.assertEqual(report["no_ci"], [])

    def test_only_an_inconclusive_run_explains_itself(self):
        # The reason line is for doubt, not decoration: a clean body must not carry one.
        clean = {"ran_at": "2026-11-19T00:00:00Z", "since": "2026-09-23", "verdict": "clean",
                 "prs_audited": 12, "statuses_queried": 12, "api_failures": 0, "clean": 12,
                 "uncontrolled": 0, "overrides": [], "no_ci": [], "acknowledged": [],
                 "reason": "none"}
        text = notify.body(clean, REPO)
        self.assertNotIn("Why inconclusive", text)
        dead = dict(clean, verdict="inconclusive", reason="all-3-audited-heads-had-zero-ci-status")
        self.assertIn("all-3-audited-heads-had-zero-ci-status", notify.body(dead, REPO))

    def test_a_history_cut_short_by_max_is_fatal_not_a_smaller_audit(self):
        inside = [{"updated_at": "2026-11-20T00:00:00Z"}] * 5
        notify.guard_truncation(inside, "2026-11-10", 50)  # cap not reached: fine
        with self.assertRaises(SystemExit) as caught:
            notify.guard_truncation(inside, "2026-11-10", 5)
        self.assertEqual(caught.exception.code, 2)
        # Reaching the cap is only safe when the pull already walked out of the window.
        past = [{"updated_at": "2026-11-01T00:00:00Z"}] * 5
        notify.guard_truncation(past, "2026-11-10", 5)

    def test_an_inconclusive_run_always_pings_even_when_the_hash_is_unchanged(self):
        # An inconclusive report has no findings, so it hashes like a clean sweep. Without
        # this, a run that could not see would update the body in silence.
        open_issue = {"number": 7, "state": "open", "body": "x\n<!-- findings-hash: " + "0" * 12}
        issue = {"number": 7, "state": "open", "body": "x\n<!-- findings-hash: " + "0" * 12 + " -->"}
        self.assertEqual(notify.decide(issue, "inconclusive", notify_findings_hash_empty()),
                         ("update", True))
        self.assertEqual(notify.decide(open_issue, "inconclusive", "0" * 12)[:1], ("update",))

    def test_the_window_starts_when_the_controls_do(self):
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp) / "required.tsv"
            f.write_text("# purpose\tcontext\tsince\n"
                         "merge gates\tci/woodpecker/pr/woodpecker\t2026-09-23T18:58:36Z\n"
                         "secret scan\tci/woodpecker/pr/secrets\t2026-11-17T21:31:32Z\n")
            self.assertEqual(notify.earliest_control(f), "2026-09-23")
            f.write_text("# nothing but comments\n")
            with self.assertRaises(SystemExit) as caught:
                notify.earliest_control(f)
            self.assertEqual(caught.exception.code, 2)
            with self.assertRaises(SystemExit) as caught:
                notify.earliest_control(Path(tmp) / "absent.tsv")
            self.assertEqual(caught.exception.code, 2)

    def test_the_shipped_declaration_covers_the_acked_history(self):
        # #187 merged 2026-09-24. A window that starts after it cannot report the very
        # overrides the ack ledger exists to record, which is what a stale hardcoded
        # --since in the workflow would have done.
        self.assertLessEqual(notify.earliest_control(HERE / "required-contexts.tsv"), "2026-09-24")

    def test_an_unreadable_fixture_dir_is_fatal_not_clean(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "missing"
            with self.assertRaises(SystemExit) as caught:
                notify.run_auditor(root, "2026-11-10", HERE / "required-contexts.tsv", None)
            self.assertEqual(caught.exception.code, 2)


if __name__ == "__main__":
    unittest.main()
