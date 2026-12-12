"""Step containers must reach what they start: published ports at their gateway, and bridge IPs.

Testcontainers (and compose/`docker run -p` tests) inside a step container
connect to <gateway>:<published port>. With RootlessKit's default "builtin"
port driver Docker binds that port only on the namespace's 127.0.0.1, so the
connection was refused (lowcarbconsultant pipelines 848/849, 2026-12-11).
InferWeave's web-e2e fetches http://<bridge IP>:3180 of a container it ran
with plain `docker run`, i.e. on the default bridge, not the step's network.
"""
import json
import unittest
from pathlib import Path

from test_project_resources import load


class PublishedPortTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.agent = load('wpci-docker-agent')

    def test_daemon_uses_the_slirp4netns_port_driver_so_ports_bind_on_tap0(self):
        env = self.agent.daemon_environment({'PATH': '/bin'}, Path('/run/x'))
        self.assertEqual(env['DOCKERD_ROOTLESS_ROOTLESSKIT_NET'], 'slirp4netns')
        self.assertEqual(env['DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER'], 'slirp4netns')

    def test_rules_send_every_other_local_address_to_the_child_address_after_docker(self):
        rules = self.agent.published_port_rules('10.0.2.100')
        self.assertEqual([r[r.index('-p') + 1] for r in rules], ['tcp', 'udp'])
        for rule in rules:
            # Appended, so Docker's own `-j DOCKER` jump at the top of PREROUTING runs first.
            self.assertEqual(rule[:4], ['-t', 'nat', '-A', 'PREROUTING'])
            self.assertIn('LOCAL', rule)
            self.assertEqual(rule[rule.index('!') + 1:rule.index('!') + 3], ['-d', '10.0.2.100/32'])
            self.assertEqual(rule[-3:], ['DNAT', '--to-destination', '10.0.2.100'])

    def test_rules_refuse_addresses_that_are_not_a_private_ipv4_child_address(self):
        for bad in ['127.0.0.1', '8.8.8.8', 'fd00::100', '10.0.2.100; reboot', '']:
            with self.assertRaises(ValueError):
                self.agent.published_port_rules(bad)

    def test_cross_network_rule_accepts_only_bridge_to_bridge_traffic_before_isolation(self):
        rule = self.agent.cross_network_rule()
        # Inserted into DOCKER-USER: FORWARD jumps there before Docker's isolation chains.
        self.assertEqual(rule[:4], ['-t', 'filter', '-I', 'DOCKER-USER'])
        self.assertEqual(rule[4:], ['!', '-i', 'tap0', '!', '-o', 'tap0', '-j', 'ACCEPT'])

    def test_daemon_config_allows_direct_routing_to_container_ips(self):
        self.assertEqual(self.agent.DAEMON_CONFIG, {'allow-direct-routing': True})
        source = (Path(__file__).resolve().parents[1] / 'wpci-docker-agent').read_text()
        self.assertIn("write_text(json.dumps(DAEMON_CONFIG))", source)

    def test_child_address_reads_the_single_ipv4_address_of_tap0(self):
        # Output shape of `ip -j -4 addr show dev tap0` (iproute2) in the namespace.
        live = json.dumps([{'ifindex': 2, 'ifname': 'tap0', 'addr_info': [
            {'family': 'inet', 'local': '10.0.2.100', 'prefixlen': 24, 'scope': 'global'}]}])
        self.assertEqual(self.agent.child_address(live), '10.0.2.100')
        for broken in ['[]', json.dumps([{'ifname': 'tap0', 'addr_info': []}]),
                       json.dumps([{'addr_info': [{'family': 'inet', 'local': '10.0.2.100'},
                                                  {'family': 'inet', 'local': '10.0.3.100'}]}])]:
            with self.assertRaises(ValueError):
                self.agent.child_address(broken)

    def test_ports_are_routed_after_the_socket_remap_and_before_the_agent_registers(self):
        source = (Path(__file__).resolve().parents[1] / 'wpci-docker-agent').read_text()
        main = source[source.index('def main():'):]
        self.assertLess(main.index('remap_socket('), main.index('route_step_traffic('))
        self.assertLess(main.index('route_step_traffic('), main.index("cfg['WPCI_DOCKER_AGENT_BINARY']"))


if __name__ == '__main__':
    unittest.main()
