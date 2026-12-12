"""Published ports of the per-job rootless daemon must answer at a step container's gateway.

Testcontainers (and compose/`docker run -p` tests) inside a step container
connect to <gateway>:<published port>. RootlessKit's "builtin" port driver
made Docker bind that port only on the namespace's 127.0.0.1, so the
connection was refused (lowcarbconsultant pipelines 848/849, 2026-12-11).
Every port driver also binds the port on the node, where parallel jobs
collide (slirp_add_hostfwd failed, repro jobs 16352/16353).
"""
import unittest
from pathlib import Path

from test_project_resources import load


class PublishedPortTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.agent = load('wpci-docker-agent')

    def test_daemon_runs_without_a_port_driver_so_ports_publish_inside_the_job_namespace(self):
        env = self.agent.daemon_environment({'PATH': '/bin'}, Path('/run/x'))
        self.assertEqual(env['DOCKERD_ROOTLESS_ROOTLESSKIT_NET'], 'slirp4netns')
        self.assertEqual(env['DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER'], 'none')

    def test_a_caller_cannot_bring_back_a_port_driver_through_its_environment(self):
        env = self.agent.daemon_environment({'PATH': '/bin', 'DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER': 'builtin'},
                                            Path('/run/x'))
        self.assertEqual(env['DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER'], 'none')

    def test_the_agent_no_longer_rewrites_namespace_firewall_rules(self):
        # #371 added nat/DOCKER-USER rules through nsenter; joining the daemon
        # PID's netns failed with EPERM under --detach-netns (job 16347).
        source = (Path(__file__).resolve().parents[1] / 'wpci-docker-agent').read_text()
        self.assertNotIn('iptables', source)
        self.assertNotIn("'--net'", source)


if __name__ == '__main__':
    unittest.main()
