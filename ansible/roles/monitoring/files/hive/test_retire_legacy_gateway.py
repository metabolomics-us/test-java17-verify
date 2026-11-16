import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import yaml

spec = importlib.util.spec_from_file_location(
    "retirement", Path(__file__).with_name("retire_legacy_gateway.py")
)
retirement = importlib.util.module_from_spec(spec)
spec.loader.exec_module(retirement)

CONFIG = """# keep global settings
global: {scrape_interval: 15s}
scrape_configs:
  - job_name: prometheus
    static_configs: [{targets: ['127.0.0.1:__PORT__']}]
  # Disabled historical fleet
  - job_name: iw-gateway
    metrics_path: /iw/metrics
    authorization: {credentials_file: /existing/private/token}
    file_sd_configs: [{files: [/existing/gateway.json]}]
  # Keep the Rust gateway
  - job_name: iw-gateway-rust
    metrics_path: /internal/autoscale/metrics
  - job_name: iw-workers
    metrics_path: /metrics
remote_write: [{url: https://example.invalid/push}]
"""
DISCOVERY = """#!/bin/bash
emit_once() {
  # --- gateway target, from $L/state/gateway-url (it is a Slurm job too) ---
  local gw_url gw_hostport
  gw_url=$(cat "$L/state/gateway-url")
  if [ -n "$gw_url" ]; then echo "$gw_url" > "$SD/gateway.json"; fi

  # --- the RUST gateway, from $L/state/iw-gateway-url ---
  local rust_url
  rust_url=$(cat "$L/state/iw-gateway-url")
  printf '%s' "$rust_url" > "$SD/gateway-rust.json"
  # workers unchanged
}
"""


class RetirementTests(unittest.TestCase):
    def test_only_named_go_scrape_removed(self):
        result = retirement.retire_scrape(CONFIG)
        parsed = yaml.safe_load(result)
        original = yaml.safe_load(CONFIG)
        original["scrape_configs"] = [
            j for j in original["scrape_configs"] if j["job_name"] != "iw-gateway"
        ]
        self.assertEqual(parsed, original)
        self.assertIn(
            "  - job_name: iw-gateway-rust\n    metrics_path: /internal/autoscale/metrics",
            result,
        )
        self.assertIn("remote_write: [{url: https://example.invalid/push}]", result)
        self.assertEqual(retirement.retire_scrape(result), result)

    def test_last_job_removed_without_remote_write_change(self):
        content = "scrape_configs:\n  - job_name: iw-gateway\n    metrics_path: /iw/metrics\nremote_write: []\n"
        # Removing the only job would turn a sequence into null; reject instead.
        with self.assertRaises(ValueError):
            retirement.retire_scrape(content)

    def test_wrong_path_or_duplicate_rejected(self):
        for content in (
            CONFIG.replace("/iw/metrics", "/unrelated"),
            CONFIG.replace("job_name: iw-workers", "job_name: iw-gateway"),
        ):
            with self.assertRaises(ValueError):
                retirement.retire_scrape(content)

    def test_discovery_keeps_rust_and_workers(self):
        result = retirement.retire_discovery(DISCOVERY)
        suffix = DISCOVERY[DISCOVERY.index("  # --- the RUST gateway,") :]
        self.assertTrue(result.endswith(suffix))
        self.assertNotIn("state/gateway-url", result)
        self.assertEqual(retirement.retire_discovery(result), result)

    def test_unknown_discovery_fails_closed(self):
        with self.assertRaises(ValueError):
            retirement.retire_discovery("# unrecognized\n")

    def test_private_backups_dry_run_and_idempotence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bin").mkdir()
            for name, text in [
                ("prometheus.yml", CONFIG),
                ("prometheus.runtime.yml", CONFIG),
                ("bin/refresh-targets.sh", DISCOVERY),
            ]:
                path = root / name
                path.write_text(text)
                path.chmod(0o700)
            changes, backups = retirement.apply(root)
            self.assertEqual(len(changes), 3)
            self.assertEqual(backups, [])
            self.assertEqual((root / "prometheus.yml").read_text(), CONFIG)
            changes, backups = retirement.apply(root, write=True)
            self.assertEqual(len(backups), 3)
            for path in backups:
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(
                (root / "bin/refresh-targets.sh").stat().st_mode & 0o777, 0o700
            )
            self.assertEqual(retirement.apply(root, write=True), ([], []))

    def test_apply_rolls_back_partial_write_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "bin").mkdir()
            for name, text in [
                ("prometheus.yml", CONFIG),
                ("prometheus.runtime.yml", CONFIG),
                ("bin/refresh-targets.sh", DISCOVERY),
            ]:
                (root / name).write_text(text)
            real = retirement.replace
            failed = False

            def failing(path, content, backup=False):
                nonlocal failed
                if not backup and path.name == "prometheus.runtime.yml" and not failed:
                    failed = True
                    raise OSError("simulated write failure")
                return real(path, content, backup)

            with patch.object(retirement, "replace", side_effect=failing):
                with self.assertRaises(OSError):
                    retirement.apply(root, write=True)
            self.assertEqual((root / "prometheus.yml").read_text(), CONFIG)
            self.assertEqual((root / "prometheus.runtime.yml").read_text(), CONFIG)


if __name__ == "__main__":
    unittest.main()
