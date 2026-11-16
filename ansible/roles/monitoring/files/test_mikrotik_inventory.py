import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("inventory", Path(__file__).with_name("mikrotik-inventory.py"))
inventory = importlib.util.module_from_spec(spec)
spec.loader.exec_module(inventory)


class InventoryTests(unittest.TestCase):
    def test_terse_rows_and_quoted_hostname(self):
        self.assertEqual(inventory.rows('0 D address=192.0.2.1 host-name="lab machine"\n'),
                         [{"address": "192.0.2.1", "host-name": "lab machine"}])

    def test_empty_success_is_valid_but_command_error_is_not(self):
        self.assertEqual(inventory.rows(""), [])
        with self.assertRaises(ValueError):
            inventory.rows("failure: access denied")

    def test_command_timeout_is_not_a_partial_success(self):
        client, stdout, stderr = Mock(), Mock(), Mock()
        client.exec_command.return_value = (None, stdout, stderr)
        stdout.read.side_effect = TimeoutError()
        with self.assertRaises(TimeoutError):
            inventory.command(client, "/ip neighbor print")
        stdout.channel.close.assert_called_once()

    def test_routeros_failure_with_zero_exit_is_rejected(self):
        client, stdout, stderr = Mock(), Mock(), Mock()
        client.exec_command.return_value = (None, stdout, stderr)
        stdout.read.return_value = b"failure: policy does not permit command\n"
        stderr.read.return_value = b""
        stdout.channel.recv_exit_status.return_value = 0
        with self.assertRaises(RuntimeError):
            inventory.command(client, "/ip neighbor print")

    def test_wrong_router_identity_fails_closed(self):
        with patch.object(inventory, "command", return_value="name: different-router"):
            with self.assertRaises(ValueError):
                inventory.collect(Mock(), "MAIN_ROUTER")

    def test_failed_main_does_not_attempt_tunnel_and_marks_both_unknown(self):
        client = Mock()
        env = dict(ROUTER_HOST="192.0.2.1", ROUTER_PASS="private", ROUTER_KNOWN_HOSTS="known", SAC_HOST="192.0.2.2")
        with patch.object(inventory, "connect", return_value=client), patch.object(inventory, "collect", side_effect=ValueError()):
            self.assertEqual(inventory.gather(env), {"MAIN_ROUTER": None, "SAC-1308": None})
        client.get_transport.assert_not_called()
        client.close.assert_called_once()

    def test_explicit_authorized_username_is_used_with_fixed_inventory_queries(self):
        client = Mock()
        env = dict(ROUTER_HOST="192.0.2.1", ROUTER_PASS="private", ROUTER_KNOWN_HOSTS="known", ROUTER_USER="authorized")
        with patch.object(inventory, "connect", return_value=client) as connect, patch.object(inventory, "collect", return_value={"leases": [], "neighbors": []}) as collect:
            self.assertEqual(inventory.gather(env), {"MAIN_ROUTER": {"leases": [], "neighbors": []}})
        connect.assert_called_once_with("192.0.2.1", "private", "known", username="authorized")
        collect.assert_called_once_with(client, "MAIN_ROUTER")

    def test_pinned_rsa_key_uses_sha2_without_weakening_host_policy(self):
        paramiko = Mock()
        with patch.dict("sys.modules", {"paramiko": paramiko}):
            client = inventory.connect("192.0.2.1", "private", "/pinned", username="authorized")
        client.load_host_keys.assert_called_once_with("/pinned")
        client.set_missing_host_key_policy.assert_called_once_with(paramiko.RejectPolicy.return_value)
        self.assertEqual(client.connect.call_args.kwargs["disabled_algorithms"], {"keys": ["ssh-rsa"]})
        self.assertEqual(client.connect.call_args.kwargs["username"], "authorized")

    def test_partial_failure_publishes_only_observed_inventory(self):
        output = inventory.render({"MAIN_ROUTER": {"leases": [{"address": "192.0.2.8"}], "neighbors": []}, "SAC-1308": None}, 123)
        self.assertIn('mikrotik_up{router="SAC-1308"} 0', output)
        self.assertIn('mikrotik_inventory_collection_timestamp_seconds{router="SAC-1308"} 123', output)
        self.assertNotIn('mikrotik_dhcp_leases{router="SAC-1308"}', output)
        self.assertIn('mikrotik_neighbor_entries{router="MAIN_ROUTER"} 0', output)

    def test_labels_escape_newline_and_duplicate_adjacencies(self):
        row = {"identity": 'quote"\nslash\\'}
        output = inventory.render({"MAIN_ROUTER": {"leases": [], "neighbors": [row, row]}}, 123)
        self.assertEqual(output.count('mikrotik_neighbor{'), 1)
        self.assertIn('identity="quote\\"\\nslash\\\\"', output)

    def test_failed_publish_preserves_previous_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "inventory.prom"
            path.write_text("old\n")
            with patch.object(inventory.os, "replace", side_effect=OSError("failure")):
                with self.assertRaises(OSError):
                    inventory.publish(path, "new\n")
            self.assertEqual(path.read_text(), "old\n")
            self.assertEqual(list(Path(d).iterdir()), [path])

    def test_atomic_publish_readable_by_node_exporter(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "inventory.prom"
            inventory.publish(path, "sample 1\n")
            self.assertEqual(path.read_text(), "sample 1\n")
            self.assertEqual(path.stat().st_mode & 0o777, 0o644)


if __name__ == "__main__":
    unittest.main()
