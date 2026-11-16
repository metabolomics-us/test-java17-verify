import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location('collect', Path(__file__).parents[1] / 'files/collect.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class CollectorTests(unittest.TestCase):
    def test_network_fault_does_not_become_healthy(self):
        request = Mock(side_effect=TimeoutError)
        self.assertEqual(m.observe('kvm-node-1', 20, request)[0], 'down')

    def test_identity_mismatch_and_html_rejected(self):
        for body in (b'<html>ok</html>', b'node_uname_info{nodename="other"} 1\n'):
            self.assertEqual(m.observe('kvm-node-3', 22, Mock(return_value=body))[0], 'down')

    def test_expected_identity_is_up(self):
        body = b'node_uname_info{machine="x86_64",nodename="kvm-node-3"} 1\n'
        self.assertEqual(m.observe('kvm-node-3', 22, Mock(return_value=body))[0], 'up')

    def test_delivered_down_is_successful_observation(self):
        request = Mock(side_effect=[TimeoutError(), b'{"ok":true}'])
        self.assertTrue(m.publish((10, 'kvm-node-1', 20), {'10': 'token'}, request))
        self.assertIn('status=down', request.call_args.args[0])

    def test_delivery_failure_is_reported_without_credentials(self):
        request = Mock(side_effect=[b'node_uname_info{nodename="kvm-node-3"} 1', Exception('secret-token')])
        with patch('builtins.print') as log:
            self.assertFalse(m.publish((11, 'kvm-node-3', 22), {'11': 'secret-token'}, request))
        self.assertNotIn('secret-token', str(log.call_args))

    def test_missing_configuration_cannot_fake_observations(self):
        with self.assertRaises(ValueError):
            m.validate_tokens({'10': 'token'})

    def test_inventory_has_eleven_distinct_ids_and_hosts(self):
        self.assertEqual(len({t[0] for t in m.TARGETS}), 11)
        self.assertEqual(len({t[1] for t in m.TARGETS}), 11)


if __name__ == '__main__':
    unittest.main()
