#!/usr/bin/env python3

import importlib.util
import pathlib
import unittest
from unittest import mock


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)


def uplink(node, parent=None, own=None):
    return {"node": node, "parentPort": parent or {}, "ownPort": own or {}}


# internet - wan-switch - router - core - {nas, desk - {pc, printer}, ap - phone}
TOPOLOGY = {
    "observer": "router",
    "nodes": {
        "internet": {"address": "1.1.1.1"},
        "wan-switch": {"managed": False, "uplink": uplink("internet")},
        "router": {"uplink": uplink("wan-switch", own={"name": "eth0"})},
        "core": {"address": "10.0.0.2", "uplink": uplink("router", parent={"name": "eth1"})},
        "nas": {"address": "10.0.0.3", "uplink": uplink("core", parent={"ifIndex": 3})},
        "desk": {"managed": False, "uplink": uplink("core", parent={"ifIndex": 4})},
        "pc": {"address": "10.0.0.5", "uplink": uplink("desk")},
        "printer": {"address": "10.0.0.6", "uplink": uplink("desk")},
        "ap": {"address": "10.0.0.7", "uplink": uplink("core", parent={"ifIndex": 5})},
        "phone": {"address": "10.0.0.8", "uplink": uplink("ap")},
    },
    "extraLinks": [],
}
ADDRESSED = [name for name, node in TOPOLOGY["nodes"].items() if node.get("address")]


def judge(silent=(), ports=None, carriers=None, topology=TOPOLOGY):
    probes = {name: name not in silent for name in ADDRESSED}
    ports = {("10.0.0.2", index): {"up": up, "speed": 1000} for index, up in (ports or {}).items()}
    results, links = server.evaluate_topology(topology, probes, ports, carriers or {})
    return results, {(link["a"], link["b"]): link for link in links}


class EvaluateTests(unittest.TestCase):
    def states(self, results):
        return {name: result["state"] for name, result in results.items()}

    def test_all_up_infers_the_unmanaged_switches(self):
        results, links = judge()
        self.assertEqual(set(self.states(results).values()), {"up"})
        self.assertTrue(results["desk"]["inferred"])
        self.assertTrue(results["wan-switch"]["inferred"])
        self.assertFalse(results["core"]["inferred"])
        self.assertEqual({link["state"] for link in links.values()}, {"up"})

    def test_unplugged_device_is_down_and_nothing_else(self):
        results, links = judge(silent=["nas"], ports={3: False, 4: True, 5: True})
        states = self.states(results)
        self.assertEqual(states.pop("nas"), "down")
        self.assertEqual(set(states.values()), {"up"})
        self.assertIn("unplugged", results["nas"]["reason"])
        self.assertEqual(links[("core", "nas")]["state"], "down")
        self.assertEqual(links[("core", "desk")]["speed"], 1000)

    def test_unmanaged_switch_off_cuts_off_what_is_behind(self):
        results, _ = judge(silent=["pc", "printer"], ports={4: False})
        self.assertEqual(results["desk"]["state"], "down")
        self.assertEqual(results["pc"]["state"], "unreachable")
        self.assertIn("desk", results["pc"]["reason"])

    def test_unmanaged_switch_without_port_data(self):
        self.assertEqual(judge(silent=["pc", "printer"])[0]["desk"]["state"], "down")
        self.assertEqual(judge(silent=["pc"])[0]["desk"]["state"], "up")
        # Link on the cable: the switch has power, so its devices are the ones off.
        results, _ = judge(silent=["pc", "printer"], ports={4: True})
        self.assertNotEqual(results["desk"]["state"], "down")
        self.assertEqual(results["pc"]["state"], "down")

    def test_one_silent_device_does_not_condemn_its_switch(self):
        results, _ = judge(silent=["internet"])
        self.assertEqual(results["internet"]["state"], "down")
        self.assertNotEqual(results["wan-switch"]["state"], "down")

    def test_wan_carrier_loss_points_at_the_nearest_device(self):
        results, links = judge(silent=["internet"], carriers={"eth0": False, "eth1": True})
        self.assertEqual(results["wan-switch"]["state"], "down")
        self.assertEqual(results["internet"]["state"], "unreachable")
        self.assertEqual(links[("wan-switch", "router")]["state"], "down")

    def test_core_failure_names_the_first_failure_only(self):
        behind = ["core", "nas", "pc", "printer", "ap", "phone"]
        results, _ = judge(silent=behind)
        self.assertEqual(results["core"]["state"], "down")
        for name in ("nas", "desk", "pc", "ap", "phone"):
            self.assertEqual(results[name]["state"], "unreachable", name)
            self.assertIn("core", results[name]["reason"])

    def test_silent_management_address_with_traffic_behind_is_up(self):
        results, _ = judge(silent=["ap"])
        self.assertEqual(results["ap"]["state"], "up")
        self.assertIn("own address is silent", results["ap"]["reason"])

    def test_powered_but_silent_device_is_down_with_that_reason(self):
        results, _ = judge(silent=["nas"], ports={3: True})
        self.assertEqual(results["nas"]["state"], "down")
        self.assertIn("cable has link", results["nas"]["reason"])

    def test_redundant_path_keeps_devices_reachable(self):
        topology = {**TOPOLOGY, "extraLinks": [{"a": "router", "b": "nas", "label": "backup"}]}
        silent = ["core", "pc", "printer", "ap", "phone"]
        results, links = judge(silent=silent, topology=topology)
        self.assertEqual(results["core"]["state"], "down")
        self.assertEqual(results["nas"]["state"], "up")
        # No port tells whether the extra cable itself works.
        self.assertEqual(links[("router", "nas")]["state"], "unknown")


    def test_dead_spare_cable_is_no_second_path(self):
        spare = {"a": "router", "b": "nas", "aPort": {"name": "eth2"}}
        topology = {**TOPOLOGY, "extraLinks": [spare]}
        silent = ["core", "nas", "pc", "printer", "ap", "phone"]
        results, links = judge(silent=silent, topology=topology, carriers={"eth2": False})
        self.assertEqual(results["nas"]["state"], "unreachable")
        self.assertEqual(links[("router", "nas")]["state"], "down")

    def test_unconnected_devices_prove_nothing(self):
        island = {"island": {"address": "10.9.0.1"}, "leaf": {"address": "10.9.0.2", "uplink": uplink("island")}}
        topology = {**TOPOLOGY, "nodes": {**TOPOLOGY["nodes"], **island}}
        probes = {name: name != "nas" for name in [*ADDRESSED, *island]}
        results, _ = server.evaluate_topology(topology, probes, {}, {})
        self.assertEqual(results["nas"]["state"], "down")
        self.assertEqual(results["island"]["state"], "up")
        # And an unrelated failure is not what cut them off.
        behind = ["core", "nas", "pc", "printer", "ap", "phone", "island", "leaf"]
        results, _ = server.evaluate_topology(
            topology, {name: name not in behind for name in [*ADDRESSED, *island]}, {}, {})
        self.assertEqual(results["island"]["state"], "down")


class SampleTests(unittest.TestCase):
    def test_device_known_only_by_mac_is_probed_where_it_is(self):
        topology = {"observer": "router", "nodes": {
            "router": {},
            "phone": {"macAddress": "aa:bb:cc:00:00:01", "uplink": uplink("router")},
            "gone": {"macAddress": "aa:bb:cc:00:00:02", "uplink": uplink("router")},
        }}
        handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)
        neighbors = [{"address": "10.0.0.70", "hardwareAddress": "aa:bb:cc:00:00:01", "state": "STALE"}]
        with mock.patch.object(server, "TOPOLOGY", topology), \
                mock.patch.object(server, "TOPOLOGY_MONITOR", server.TopologyMonitor(topology)), \
                mock.patch.object(handler, "get_runtime_neighbors", return_value=neighbors), \
                mock.patch.object(handler, "get_runtime_dhcp_leases", return_value=[]), \
                mock.patch.object(handler, "get_switch_ports", return_value=({}, False)), \
                mock.patch.object(handler, "ping_once", side_effect=lambda _cmd, address: address == "10.0.0.70"):
            handler.sample_topology("ping")
            data = handler.sample_topology("ping")
        nodes = {node["id"]: node for node in data["nodes"]}
        self.assertEqual((nodes["phone"]["state"], nodes["phone"]["currentAddress"]), ("up", "10.0.0.70"))
        self.assertEqual(nodes["gone"]["state"], "down")


class MonitorTests(unittest.TestCase):
    def sample(self, monitor, now, silent=()):
        answers = {name: name not in silent for name in ADDRESSED}
        data = monitor.update(answers, {}, {}, False, now=now)
        return {node["id"]: node for node in data["nodes"]}

    def test_one_missed_ping_is_not_an_outage(self):
        monitor = server.TopologyMonitor(TOPOLOGY)
        self.sample(monitor, 1000)
        self.assertEqual(self.sample(monitor, 1015, ["nas"])["nas"]["state"], "up")
        down = self.sample(monitor, 1030, ["nas"])["nas"]
        self.assertEqual((down["state"], down["since"]), ("down", "1970-01-01T00:17:10Z"))
        self.assertEqual(self.sample(monitor, 1045, ["nas"])["nas"]["since"], down["since"])
        self.assertEqual(self.sample(monitor, 1060)["nas"]["state"], "up")

    def test_first_miss_after_start_is_unknown(self):
        monitor = server.TopologyMonitor(TOPOLOGY)
        self.assertEqual(self.sample(monitor, 1000, ["nas"])["nas"]["state"], "unknown")
        self.assertEqual(self.sample(monitor, 1015, ["nas"])["nas"]["state"], "down")


class AddressTests(unittest.TestCase):
    NODE = {"address": "10.0.0.9", "macAddress": "AA:BB:CC:00:00:01"}

    def neighbor(self, address, state="REACHABLE", mac="aa:bb:cc:00:00:01"):
        return {"address": address, "hardwareAddress": mac, "state": state}

    def test_follows_the_mac_until_the_declared_address_is_in_use(self):
        old = self.neighbor("10.0.0.70")
        self.assertEqual(server.topology_address(self.NODE, [old]), "10.0.0.70")
        self.assertEqual(server.topology_address(self.NODE, [old, self.neighbor("10.0.0.9", "STALE")]), "10.0.0.9")
        self.assertEqual(server.topology_address({"address": "10.0.0.9"}, [old]), "10.0.0.9")

    def test_uses_the_lease_when_the_neighbour_entry_is_gone(self):
        leases = [
            {"address": "10.0.0.80", "hardwareAddress": "aa:bb:cc:00:00:02"},
            {"address": "10.0.0.81", "hardwareAddress": "AA:BB:CC:00:00:01"},
        ]
        self.assertEqual(server.topology_address(self.NODE, [], leases), "10.0.0.81")
        self.assertEqual(server.topology_address(self.NODE, [self.neighbor("10.0.0.9")], leases), "10.0.0.9")

    def test_ignores_failed_ipv6_and_other_devices(self):
        others = [
            self.neighbor("10.0.0.70", "FAILED"),
            self.neighbor("fe80::1"),
            self.neighbor("10.0.0.71", mac="aa:bb:cc:00:00:02"),
        ]
        self.assertEqual(server.topology_address(self.NODE, others), "10.0.0.9")
        self.assertEqual(
            server.topology_address(self.NODE, [self.neighbor("10.0.0.72", "STALE"), self.neighbor("10.0.0.73")]),
            "10.0.0.73")


class SwitchPortTests(unittest.TestCase):
    def setUp(self):
        self.handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)

    def test_reads_ports_by_instance_and_index(self):
        def api(_path, params):
            value = {"ifOperStatus": ["2", "1"], "ifHighSpeed": ["0", "10000"]}[params["query"]]
            return [
                {"metric": {"instance": "10.0.0.2", "ifIndex": str(index + 1)}, "value": [0, value[index]]}
                for index in range(2)
            ] + [{"metric": {"instance": "x"}, "value": [0, "1"]}]
        with mock.patch.object(server, "PROMETHEUS_URL", "http://p"), \
                mock.patch.object(self.handler, "prometheus_api", side_effect=api):
            ports, available = self.handler.get_switch_ports()
        self.assertTrue(available)
        self.assertEqual(ports, {
            ("10.0.0.2", 1): {"up": False, "speed": None},
            ("10.0.0.2", 2): {"up": True, "speed": 10000},
        })

    def test_prometheus_failure_is_reported(self):
        with mock.patch.object(server, "PROMETHEUS_URL", "http://p"), \
                mock.patch.object(self.handler, "prometheus_api", side_effect=OSError("refused")):
            self.assertEqual(self.handler.get_switch_ports(), ({}, False))


class EndpointTests(unittest.TestCase):
    def call(self, topology, data, now):
        handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)
        sent = []
        handler.send_json = sent.append
        with mock.patch.object(server, "TOPOLOGY", topology), \
                mock.patch.object(server.TOPOLOGY_MONITOR, "snapshot", return_value=data), \
                mock.patch.object(server.time, "time", return_value=now):
            handler.handle_topology()
        return sent[0]

    def test_undeclared_pending_fresh_and_stale(self):
        data = {"available": True, "generatedAt": "1970-01-01T00:16:40Z"}
        self.assertFalse(self.call({}, None, 1000)["available"])
        self.assertFalse(self.call(TOPOLOGY, None, 1000)["available"])
        self.assertFalse(self.call(TOPOLOGY, data, 1010)["stale"])
        self.assertTrue(self.call(TOPOLOGY, data, 2000)["stale"])


if __name__ == "__main__":
    unittest.main()
