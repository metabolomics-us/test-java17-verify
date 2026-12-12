import os
import time
import unittest

from test_project_resources import load


class DaemonProbeTests(unittest.TestCase):
    """The readiness probe must treat a hung answer as "not ready", not end the agent."""

    @classmethod
    def setUpClass(cls):
        cls.agent = load('wpci-docker-agent')

    def test_a_probe_that_hangs_past_its_timeout_is_not_ready_rather_than_fatal(self):
        start = time.monotonic()
        result = self.agent.probe_daemon(['sleep', '30'], dict(os.environ), timeout=1)
        self.assertIsNone(result)
        self.assertLess(time.monotonic() - start, 10)

    def test_a_probe_that_answers_returns_the_finished_process(self):
        result = self.agent.probe_daemon(['sh', '-c', 'echo "{}"'], dict(os.environ), timeout=5)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.strip(), '{}')

    def test_a_failing_probe_is_returned_so_the_caller_retries(self):
        result = self.agent.probe_daemon(['sh', '-c', 'exit 1'], dict(os.environ), timeout=5)
        self.assertEqual(result.returncode, 1)


if __name__ == '__main__':
    unittest.main()
