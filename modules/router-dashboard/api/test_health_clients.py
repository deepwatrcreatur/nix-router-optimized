#!/usr/bin/env python3

import importlib.util
import json
import pathlib
import tempfile
import unittest
from unittest import mock


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)


def target(name, status, latency=None, host=None):
    return {"name": name, "host": host or name, "status": status, "latency": latency, "loss": 0.0}


HEALTHY_GATEWAY = [
    target("Gateway", "up", 0.4, "198.51.100.1"),
    target("Cloudflare", "up", 9.0),
    target("Google", "up", 11.0),
]
HEALTHY_SERVICES = [
    {"name": "nftables", "systemdUnit": "nftables.service", "status": "active"},
    {"name": "grafana", "systemdUnit": "", "status": "not-found"},
]


class SummarizeHealthTests(unittest.TestCase):
    def test_green_when_everything_answers(self):
        summary = server.summarize_health(HEALTHY_GATEWAY, HEALTHY_SERVICES, [])
        self.assertEqual(summary["state"], "green")
        self.assertEqual(summary["headline"], "All systems nominal")
        self.assertEqual(summary["wan"]["state"], "up")
        self.assertEqual(summary["wan"]["latency"], 9.0)
        # A unit that is not installed is not a fault and is not counted.
        self.assertEqual(summary["services"]["monitored"], 1)

    def test_amber_when_a_service_fails(self):
        services = HEALTHY_SERVICES + [
            {"name": "kea-dhcp4-server", "systemdUnit": "kea-dhcp4-server.service", "status": "failed"},
        ]
        summary = server.summarize_health(HEALTHY_GATEWAY, services, ["kea-dhcp4-server.service"])
        self.assertEqual(summary["state"], "amber")
        self.assertEqual(summary["headline"], "kea-dhcp4-server is failed")
        # The failed unit is already reported through the service; not twice.
        self.assertEqual(len(summary["reasons"]), 1)
        self.assertEqual(summary["services"]["problemCount"], 1)

    def test_amber_for_failed_units_outside_the_service_list(self):
        summary = server.summarize_health(HEALTHY_GATEWAY, HEALTHY_SERVICES, ["foo.service", "bar.timer"])
        self.assertEqual(summary["state"], "amber")
        self.assertEqual(summary["reasons"], ["2 failed units: foo.service, bar.timer"])

    def test_amber_when_some_upstream_targets_are_down(self):
        gateway = [HEALTHY_GATEWAY[0], target("Cloudflare", "down"), HEALTHY_GATEWAY[2]]
        summary = server.summarize_health(gateway, HEALTHY_SERVICES, [])
        self.assertEqual(summary["state"], "amber")
        self.assertEqual(summary["wan"]["state"], "degraded")
        self.assertIn("Cloudflare", summary["headline"])

    def test_amber_when_alerts_fire(self):
        summary = server.summarize_health(HEALTHY_GATEWAY, HEALTHY_SERVICES, [], {"alertsFiring": 2})
        self.assertEqual(summary["state"], "amber")
        self.assertEqual(summary["reasons"], ["2 alerts firing"])

    def test_red_when_the_gateway_does_not_answer(self):
        gateway = [target("Gateway", "down", host="198.51.100.1")] + HEALTHY_GATEWAY[1:]
        services = [{"name": "caddy", "systemdUnit": "caddy.service", "status": "failed"}]
        summary = server.summarize_health(gateway, services, [])
        self.assertEqual(summary["state"], "red")
        # Red reasons come before amber ones.
        self.assertEqual(summary["headline"], "Gateway 198.51.100.1 is not answering")
        self.assertEqual(summary["reasons"][1], "caddy is failed")

    def test_red_when_no_upstream_target_answers(self):
        gateway = [target("Cloudflare", "down"), target("Google", "error")]
        summary = server.summarize_health(gateway, HEALTHY_SERVICES, [])
        self.assertEqual(summary["state"], "red")
        self.assertEqual(summary["wan"]["state"], "down")
        self.assertEqual(summary["wan"]["gateway"], None)


INVENTORY = {
    "subnets": [
        {"id": "routed:lan", "label": "lan", "cidr": "10.0.10.0/24"},
        {"id": "routed:iot", "label": "iot", "cidr": "10.0.20.0/24"},
    ],
    "interfaces": [
        {"id": "routed:lan", "name": "lan", "device": "eth2", "vlanId": None, "subnetRefs": ["routed:lan"]},
        {"id": "routed:iot", "name": "iot", "device": "eth2.20", "vlanId": 20, "subnetRefs": ["routed:iot"]},
    ],
    "hosts": [
        {
            "id": "kea:10.0.10.5",
            "label": "nas",
            "hostname": "nas",
            "ipv4Address": "10.0.10.5",
            "macAddress": "00:11:32:aa:bb:cc",
            "sourceKind": "kea-reservation",
        },
        {
            "id": "kea:10.0.10.6",
            "label": "printer",
            "hostname": "printer",
            "ipv4Address": "10.0.10.6",
            "macAddress": "00:11:32:00:00:06",
            "sourceKind": "kea-reservation",
        },
        {
            "id": "router-dhcp:lan:10.0.10.7",
            "label": "tv",
            "hostname": None,
            "ipv4Address": "10.0.10.7",
            "macAddress": None,
            "sourceKind": "router-dhcp-static-lease",
        },
    ],
}

LEASES = [
    {"address": "10.0.10.5", "hostname": "nas-lease", "hardwareAddress": "00:11:32:AA:BB:CC",
     "leaseExpires": "2026-12-28T12:00:00Z", "scope": "10.0.10.0/24"},
    {"address": "10.0.10.7", "hostname": "", "hardwareAddress": "3c:22:fb:00:00:07",
     "leaseExpires": "2026-12-28T12:00:00Z", "scope": "10.0.10.0/24"},
    {"address": "10.0.20.50", "hostname": "plug", "hardwareAddress": "da:a1:19:00:00:50",
     "leaseExpires": "2026-12-28T12:00:00Z", "scope": "10.0.20.0/24"},
    {"address": "10.0.10.60", "hostname": "", "hardwareAddress": "3c:22:fb:00:00:60",
     "leaseExpires": "", "scope": "10.0.10.0/24"},
]

NEIGHBORS = [
    {"address": "10.0.10.5", "hardwareAddress": "00:11:32:aa:bb:cc", "interface": "eth2", "state": "REACHABLE"},
    {"address": "fe80::211:32ff:feaa:bbcc", "hardwareAddress": "00:11:32:aa:bb:cc", "interface": "eth2", "state": "STALE"},
    {"address": "2001:db8::5", "hardwareAddress": "00:11:32:aa:bb:cc", "interface": "eth2", "state": "STALE"},
    {"address": "10.0.20.50", "hardwareAddress": "da:a1:19:00:00:50", "interface": "eth2.20", "state": "STALE"},
    {"address": "10.0.10.99", "hardwareAddress": "", "interface": "eth2", "state": "FAILED"},
    {"address": "10.0.10.2", "hardwareAddress": "52:54:00:12:34:02", "interface": "eth2", "state": "REACHABLE"},
    {"address": "10.0.10.3", "hardwareAddress": "52:54:00:12:34:03", "interface": "eth2", "state": "REACHABLE"},
]

OUI_LINES = [
    "OUI/MA-L                                                    Organization",
    "00-11-32   (hex)\t\tSynology Incorporated",
    "001132     (base 16)\t\tSynology Incorporated",
    "3C-22-FB   (hex)\t\tApple, Inc.",
]


class BuildClientsTests(unittest.TestCase):
    def setUp(self):
        self.handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)
        server.OUI_CACHE["vendors"] = server.parse_oui_text(OUI_LINES)

    def tearDown(self):
        server.OUI_CACHE["vendors"] = None

    def build(self, router_macs=None, hidden_macs=None):
        clients = self.handler.build_clients(
            LEASES, NEIGHBORS, INVENTORY,
            router_macs or {"52:54:00:12:34:02"},
            hidden_macs or {"52:54:00:12:34:03"},
        )
        return clients, {client["mac"]: client for client in clients}

    def test_joins_lease_neighbours_and_reservation_by_mac(self):
        _, by_mac = self.build()
        nas = by_mac["00:11:32:aa:bb:cc"]
        self.assertEqual(nas["name"], "nas")
        self.assertEqual(nas["nameSource"], "inventory")
        self.assertEqual(nas["leaseHostname"], "nas-lease")
        self.assertEqual(nas["ipv4"], ["10.0.10.5"])
        self.assertEqual(nas["ipv6"], ["2001:db8::5", "fe80::211:32ff:feaa:bbcc"])
        self.assertEqual(nas["presence"], "online")
        self.assertEqual(nas["vendor"], "Synology Incorporated")
        self.assertEqual(nas["network"], "lan")
        self.assertEqual(nas["subnet"], "10.0.10.0/24")
        self.assertEqual(nas["reservation"]["source"], "kea-reservation")
        self.assertEqual(nas["lease"]["expires"], "2026-12-28T12:00:00Z")

    def test_name_falls_back_from_inventory_to_lease_to_none(self):
        _, by_mac = self.build()
        # Declared without a MAC: matched to the lease by address.
        self.assertEqual(by_mac["3c:22:fb:00:00:07"]["name"], "tv")
        self.assertEqual(by_mac["3c:22:fb:00:00:07"]["nameSource"], "inventory")
        self.assertEqual(by_mac["da:a1:19:00:00:50"]["name"], "plug")
        self.assertEqual(by_mac["da:a1:19:00:00:50"]["nameSource"], "lease")
        self.assertIsNone(by_mac["3c:22:fb:00:00:60"]["name"])

    def test_reserved_device_that_is_absent_is_listed_offline(self):
        _, by_mac = self.build()
        printer = by_mac["00:11:32:00:00:06"]
        self.assertEqual(printer["presence"], "offline")
        self.assertEqual(printer["ipv4"], ["10.0.10.6"])
        self.assertIsNone(printer["lease"])

    def test_vlan_and_idle_presence(self):
        _, by_mac = self.build()
        plug = by_mac["da:a1:19:00:00:50"]
        self.assertEqual(plug["network"], "iot")
        self.assertEqual(plug["vlanId"], 20)
        self.assertEqual(plug["device"], "eth2.20")
        self.assertEqual(plug["presence"], "idle")

    def test_randomised_mac_is_not_looked_up(self):
        _, by_mac = self.build()
        self.assertEqual(by_mac["da:a1:19:00:00:50"]["vendor"], "Private (randomised MAC)")
        self.assertEqual(by_mac["3c:22:fb:00:00:60"]["vendor"], "Apple, Inc.")

    def test_router_and_infrastructure_macs_are_hidden(self):
        _, by_mac = self.build()
        self.assertEqual(by_mac["52:54:00:12:34:02"]["role"], "router")
        self.assertTrue(by_mac["52:54:00:12:34:02"]["hidden"])
        self.assertEqual(by_mac["52:54:00:12:34:03"]["role"], "infrastructure")
        self.assertTrue(by_mac["52:54:00:12:34:03"]["hidden"])
        self.assertFalse(by_mac["00:11:32:aa:bb:cc"]["hidden"])

    def test_failed_neighbours_without_mac_are_skipped(self):
        clients, _ = self.build()
        self.assertFalse(any("10.0.10.99" in client["ipv4"] for client in clients))
        self.assertEqual(len(clients), 7)

    def test_online_clients_sort_first(self):
        clients, _ = self.build()
        presences = [client["presence"] for client in clients]
        self.assertEqual(presences, sorted(presences, key=["online", "idle", "offline"].index))

    def test_handle_clients_reports_seen_times_and_summary(self):
        clients, _ = self.build()
        self.handler.collect_clients = lambda: [dict(client) for client in clients]
        sent = {}
        self.handler.send_json = lambda data, status=200: sent.update(data=data, status=status)
        seen = {"00:11:32:aa:bb:cc": {"firstSeen": 1766000000, "lastSeen": 1766900000}}
        with mock.patch.object(server.CLIENTS_SEEN, "snapshot", return_value=seen):
            self.handler.handle_clients()
        data = sent["data"]
        self.assertEqual(data["summary"], {"total": 5, "online": 1, "idle": 1, "offline": 3, "hidden": 2})
        self.assertEqual(data["networks"], ["iot", "lan"])
        nas = next(c for c in data["clients"] if c["mac"] == "00:11:32:aa:bb:cc")
        self.assertEqual(nas["firstSeen"], "2025-12-17T19:33:20Z")
        self.assertIsNone(next(c for c in data["clients"] if c["mac"] == "00:11:32:00:00:06")["lastSeen"])


class SeenStoreTests(unittest.TestCase):
    def test_present_clients_update_and_old_entries_are_pruned(self):
        now = 2_000_000_000
        seen = {
            "aa:aa:aa:aa:aa:01": {"firstSeen": now - 1000, "lastSeen": now - 500},
            "aa:aa:aa:aa:aa:02": {"firstSeen": now - 10, "lastSeen": now - server.CLIENTS_SEEN_RETENTION - 1},
        }
        clients = [
            {"mac": "aa:aa:aa:aa:aa:01", "presence": "idle"},
            {"mac": "aa:aa:aa:aa:aa:03", "presence": "online"},
            {"mac": "aa:aa:aa:aa:aa:04", "presence": "offline"},
        ]
        updated = server.update_seen_store(seen, clients, now)
        self.assertEqual(updated["aa:aa:aa:aa:aa:01"], {"firstSeen": now - 1000, "lastSeen": now})
        self.assertEqual(updated["aa:aa:aa:aa:aa:03"], {"firstSeen": now, "lastSeen": now})
        self.assertNotIn("aa:aa:aa:aa:aa:02", updated)
        self.assertNotIn("aa:aa:aa:aa:aa:04", updated)

    def test_tracker_persists_new_devices(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "clients-seen.json"
            tracker = server.ClientsSeenTracker(str(path))
            tracker.record([{"mac": "aa:aa:aa:aa:aa:01", "presence": "online"}], now=100)
            self.assertEqual(json.loads(path.read_text()), {"aa:aa:aa:aa:aa:01": {"firstSeen": 100, "lastSeen": 100}})
            # A reload starts from what was written.
            self.assertIn("aa:aa:aa:aa:aa:01", server.ClientsSeenTracker(str(path)).snapshot())

    def test_tracker_tolerates_a_corrupt_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "clients-seen.json"
            path.write_text("{not json")
            self.assertEqual(server.ClientsSeenTracker(str(path)).snapshot(), {})


class PrometheusHealthTests(unittest.TestCase):
    def setUp(self):
        self.handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)

    def test_not_configured(self):
        with mock.patch.object(server, "PROMETHEUS_URL", ""):
            self.assertFalse(self.handler.get_prometheus_health()["available"])

    def test_figures_from_queries(self):
        now = 2_000_000_000.0
        scalars = {
            'count_over_time((max(up{job="node"}) == 1)[30d:5m])': 2876.0,
            'min_over_time(timestamp(max(up{job="node"}))[30d:5m])': now - 10 * 86400,
            'changes(max(node_boot_time_seconds{job="node"})[30d:5m])': 1.0,
            'count(max_over_time(ALERTS{alertstate="firing"}[24h]))': 3.0,
            'count(ALERTS{alertstate="firing"})': None,
        }

        def api(path, params):
            if path == "query_range":
                self.assertEqual(params["query"], "sum(node_arp_entries)")
                return [{"values": [[now - 900, "4"], [now, "6"]]}]
            value = scalars[params["query"]]
            return [] if value is None else [{"value": [now, str(value)]}]

        self.handler.prometheus_api = api
        with mock.patch.object(server, "PROMETHEUS_URL", "http://127.0.0.1:9090"), \
                mock.patch.object(server.time, "time", return_value=now):
            health = self.handler.get_prometheus_health()
        self.assertTrue(health["available"])
        self.assertEqual(health["clientTrend"], [[int(now - 900), 4.0], [int(now), 6.0]])
        # 10 days of 5-minute steps is 2881 expected; 2876 present.
        self.assertEqual(health["availability30d"], 99.83)
        self.assertEqual(health["availabilityWindowDays"], 10.0)
        self.assertEqual(health["reboots30d"], 1)
        self.assertEqual(health["alerts24h"], 3)
        self.assertEqual(health["alertsFiring"], 0)

    def test_unreachable_prometheus_is_reported_not_raised(self):
        def api(path, params):
            raise server.urllib.error.URLError("connection refused")

        self.handler.prometheus_api = api
        with mock.patch.object(server, "PROMETHEUS_URL", "http://127.0.0.1:9090"):
            health = self.handler.get_prometheus_health()
        self.assertFalse(health["available"])
        self.assertIn("connection refused", health["message"])


class HealthSummaryEndpointTests(unittest.TestCase):
    def test_combines_sources_and_counts_visible_active_clients(self):
        handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)
        handler.get_gateway_health_data = lambda: HEALTHY_GATEWAY
        handler.get_services_status_data = lambda: ("systemctl", HEALTHY_SERVICES)
        handler.get_failed_units = lambda systemctl: []
        handler.get_prometheus_health = lambda: {"available": True, "clientTrend": [[1, 2.0]], "alertsFiring": 0}
        handler.collect_clients = lambda: [
            {"mac": "a", "presence": "online", "hidden": False},
            {"mac": "b", "presence": "idle", "hidden": False},
            {"mac": "c", "presence": "offline", "hidden": False},
            {"mac": "d", "presence": "online", "hidden": True},
        ]
        sent = {}
        handler.send_json = lambda data, status=200: sent.update(data=data)
        handler.handle_health_summary()
        data = sent["data"]
        self.assertEqual(data["state"], "green")
        self.assertEqual(data["clients"], {"active": 2, "online": 1, "known": 3, "trend": [[1, 2.0]]})


if __name__ == "__main__":
    unittest.main()
