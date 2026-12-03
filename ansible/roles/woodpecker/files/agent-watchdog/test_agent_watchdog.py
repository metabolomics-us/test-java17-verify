"""Decision logic of agent_watchdog.py as pure functions over sample text and timestamps.

No mocks: nothing here touches docker or the network. The docker-facing paths are
exercised against real throwaway containers by scripts/test-woodpecker-agent-watchdog.sh.
"""
from __future__ import annotations

import unittest
from datetime import datetime, timedelta, timezone

import agent_watchdog as w

NOW = datetime(2026, 12, 3, 20, 0, 0, tzinfo=timezone.utc)

HEALTHY = """\
{"level":"info","message":"starting Woodpecker agent"}
{"level":"info","message":"workflow 12 finished"}
"""
WEDGED_TASK = '{"level":"error","error":"grpc error: extend(): code: Unknown: queue: task not found","message":"failed"}\n'
WEDGED_LEASE = '{"level":"error","message":"failed to extend workflow lease"}\n'


class AgentVerdict(unittest.TestCase):
    def test_healthy_log_is_ok(self) -> None:
        self.assertIsNone(w.wedge_reason(HEALTHY, agent_present=True))

    def test_empty_log_is_ok(self) -> None:
        self.assertIsNone(w.wedge_reason("", agent_present=True))

    def test_task_not_found_repeated_is_wedged(self) -> None:
        self.assertEqual(w.wedge_reason(HEALTHY + WEDGED_TASK * 5, True), "log: task not found")

    def test_lease_failure_repeated_is_wedged(self) -> None:
        self.assertEqual(w.wedge_reason(WEDGED_LEASE * 5, True), "log: failed to extend workflow lease")

    def test_one_cancelled_pipeline_is_not_a_wedge(self) -> None:
        self.assertIsNone(w.wedge_reason(HEALTHY + WEDGED_TASK + WEDGED_LEASE, True))

    def test_threshold_is_exact(self) -> None:
        self.assertIsNone(w.wedge_reason(WEDGED_TASK * 4, True))
        self.assertIsNotNone(w.wedge_reason(WEDGED_TASK * 4, True, threshold=4))

    def test_missing_agent_is_wedged(self) -> None:
        self.assertEqual(w.wedge_reason("", agent_present=False), "agent container missing")


class Cooldown(unittest.TestCase):
    def test_no_previous_kill_allows(self) -> None:
        self.assertTrue(w.cooldown_elapsed(NOW, None, timedelta(minutes=15)))

    def test_recent_kill_blocks(self) -> None:
        self.assertFalse(w.cooldown_elapsed(NOW, NOW - timedelta(minutes=14, seconds=59), timedelta(minutes=15)))

    def test_exact_boundary_allows(self) -> None:
        self.assertTrue(w.cooldown_elapsed(NOW, NOW - timedelta(minutes=15), timedelta(minutes=15)))


class StaleProjects(unittest.TestCase):
    max_age = timedelta(hours=3)

    def test_old_matching_project_is_stale(self) -> None:
        created = {"agar-e2e-12": [NOW - timedelta(hours=4), NOW - timedelta(minutes=1)]}
        self.assertEqual(w.stale_projects(created, NOW, self.max_age, w.DEFAULT_PROJECT_RE), ["agar-e2e-12"])

    def test_oldest_container_decides(self) -> None:
        created = {"agar-e2e-pi-3": [NOW - timedelta(hours=3, seconds=1), NOW]}
        self.assertEqual(w.stale_projects(created, NOW, self.max_age, w.DEFAULT_PROJECT_RE), ["agar-e2e-pi-3"])

    def test_young_project_is_kept(self) -> None:
        created = {"agar-e2e-7": [NOW - timedelta(hours=2, minutes=59)]}
        self.assertEqual(w.stale_projects(created, NOW, self.max_age, w.DEFAULT_PROJECT_RE), [])

    def test_other_projects_are_never_touched(self) -> None:
        created = {
            "insight": [NOW - timedelta(days=30)],
            "inferweave-benchmark": [NOW - timedelta(days=30)],
            "my-agar-e2e-1": [NOW - timedelta(days=30)],
            "agar-e2e": [NOW - timedelta(days=30)],
        }
        self.assertEqual(w.stale_projects(created, NOW, self.max_age, w.DEFAULT_PROJECT_RE), [])

    def test_result_is_sorted(self) -> None:
        old = [NOW - timedelta(days=1)]
        self.assertEqual(
            w.stale_projects({"agar-e2e-9": old, "agar-e2e-10": old}, NOW, self.max_age, w.DEFAULT_PROJECT_RE),
            ["agar-e2e-10", "agar-e2e-9"],
        )


class Timestamps(unittest.TestCase):
    def test_docker_nanosecond_timestamp(self) -> None:
        self.assertEqual(
            w.parse_docker_time("2026-12-03T16:23:41.123456789Z"),
            datetime(2026, 12, 3, 16, 23, 41, 123456, tzinfo=timezone.utc),
        )

    def test_no_fraction(self) -> None:
        self.assertEqual(w.parse_docker_time("2026-12-03T16:23:41Z"), datetime(2026, 12, 3, 16, 23, 41, tzinfo=timezone.utc))


class State(unittest.TestCase):
    def test_roundtrip_and_record_kill(self) -> None:
        s = w.State.from_json("")
        self.assertEqual((s.kill_count, s.last_kill), (0, None))
        s2 = w.State.from_json(s.record_kill(NOW).to_json())
        self.assertEqual((s2.kill_count, s2.last_kill), (1, NOW))

    def test_corrupt_state_starts_fresh(self) -> None:
        self.assertEqual(w.State.from_json("{not json").kill_count, 0)


class EnvFile(unittest.TestCase):
    def test_placeholder_file_enables_nothing(self) -> None:
        text = "# note\n#AGAR_ALERT_TOKEN=\n#AGAR_ALERT_ROOM=\n"
        self.assertEqual(w.parse_env_file(text), {})

    def test_values_and_quotes(self) -> None:
        text = "AGAR_ALERT_TOKEN=abc\nAGAR_ALERT_ROOM='private/g/m'\n\nJUNK\n"
        self.assertEqual(w.parse_env_file(text), {"AGAR_ALERT_TOKEN": "abc", "AGAR_ALERT_ROOM": "private/g/m"})

    def test_value_may_contain_equals(self) -> None:
        self.assertEqual(w.parse_env_file("K=a=b"), {"K": "a=b"})


class Alert(unittest.TestCase):
    def test_absent_variables_mean_no_alert(self) -> None:
        self.assertIsNone(w.alert_config({}))
        self.assertIsNone(w.alert_config({"AGAR_ALERT_TOKEN": "t"}))
        self.assertIsNone(w.alert_config({"AGAR_ALERT_ROOM": "r"}))
        self.assertIsNone(w.alert_config({"AGAR_ALERT_TOKEN": " ", "AGAR_ALERT_ROOM": "r"}))

    def test_present_variables(self) -> None:
        cfg = w.alert_config({"AGAR_ALERT_TOKEN": "t", "AGAR_ALERT_ROOM": "private/x/y"})
        assert cfg is not None
        self.assertEqual(cfg.url, "https://agar.metabolomics.us/api/v1/room/messages")
        self.assertEqual(cfg.room, "private/x/y")

    def test_payload_never_contains_token(self) -> None:
        cfg = w.alert_config({"AGAR_ALERT_TOKEN": "sekrit", "AGAR_ALERT_ROOM": "r"})
        assert cfg is not None
        self.assertNotIn("sekrit", w.alert_payload(cfg, "hello", "key-1"))
        self.assertNotIn("sekrit", repr(cfg))


if __name__ == "__main__":
    unittest.main()
