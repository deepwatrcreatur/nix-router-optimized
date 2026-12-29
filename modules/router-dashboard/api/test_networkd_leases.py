#!/usr/bin/env python3

import importlib.util
import pathlib
import unittest
from unittest import mock


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)


def chaddr(mac):
    """networkd prints the full 16-byte chaddr field, padded with zeros."""
    raw = [int(part, 16) for part in mac.split(":")]
    return raw + [0] * (16 - len(raw))


# Shaped like `networkctl --json=short` on systemd 259 (networkd-json.c,
# sd-dhcp-server-lease.c): byte arrays for addresses, realtime expiry in usec.
DESCRIPTION = {
    "Interfaces": [
        {"Index": 1, "Name": "lo"},
        {"Index": 2, "Name": "eth1", "OperationalState": "routable"},
        {
            "Index": 3,
            "Name": "eth2",
            "DHCPServer": {
                "PoolOffset": 50,
                "PoolSize": 50,
                "Leases": [
                    {
                        # A networkd client sends a DUID-based client ID, not its MAC.
                        "ClientId": [255, 1, 2, 3, 4, 0, 2, 0, 0, 171, 17],
                        "Address": [10, 0, 10, 77],
                        "Hostname": "netclient",
                        "HardwareAddressType": 1,
                        "HardwareAddressLength": 6,
                        "HardwareAddress": chaddr("00:11:32:00:00:43"),
                        "ExpirationUSec": 123456789,
                        "ExpirationRealtimeUSec": 1_800_000_000_000_000,
                    },
                    {
                        "ClientId": [1, 0, 17, 50, 0, 0, 153],
                        "Address": [10, 0, 10, 20],
                        "HardwareAddressType": 1,
                        "HardwareAddressLength": 6,
                        "HardwareAddress": chaddr("00:11:32:00:00:99"),
                        "ExpirationUSec": 1,
                        "ExpirationRealtimeUSec": 1_800_000_100_000_000,
                    },
                ],
                "StaticLeases": [
                    {
                        "ClientId": [1, 0, 17, 50, 0, 0, 153],
                        "Address": [10, 0, 10, 20],
                        "HardwareAddressType": 0,
                        "HardwareAddressLength": 0,
                        "HardwareAddress": [0] * 16,
                    },
                    {
                        "ClientId": [1, 0, 17, 50, 0, 0, 88],
                        "Address": [10, 0, 10, 21],
                        "HardwareAddressType": 0,
                        "HardwareAddressLength": 0,
                        "HardwareAddress": [0] * 16,
                    },
                ],
            },
        },
        {
            "Index": 4,
            "Name": "eth3",
            "DHCPServer": {"PoolOffset": 50, "PoolSize": 50},
        },
    ]
}


class ParseNetworkdLeasesTests(unittest.TestCase):
    def setUp(self):
        self.leases = server.parse_networkd_dhcp_server_leases(DESCRIPTION)
        self.by_address = {lease["address"]: lease for lease in self.leases}

    def test_bound_lease_fields(self):
        lease = self.by_address["10.0.10.77"]
        self.assertEqual(lease["hostname"], "netclient")
        self.assertEqual(lease["hardwareAddress"], "00:11:32:00:00:43")
        self.assertEqual(lease["interface"], "eth2")
        self.assertEqual(lease["scope"], "eth2")
        self.assertEqual(lease["expire_epoch"], 1_800_000_000)
        self.assertEqual(lease["leaseExpires"], "2027-01-15T08:00:00Z")
        self.assertFalse(lease["static"])

    def test_taken_static_lease_shows_once_as_bound(self):
        lease = self.by_address["10.0.10.20"]
        self.assertFalse(lease["static"])
        self.assertEqual(lease["expire_epoch"], 1_800_000_100)

    def test_untaken_static_lease_names_the_mac_from_the_client_id(self):
        lease = self.by_address["10.0.10.21"]
        self.assertTrue(lease["static"])
        self.assertEqual(lease["hardwareAddress"], "00:11:32:00:00:58")
        self.assertEqual((lease["expire_epoch"], lease["leaseExpires"], lease["hostname"]), (0, "", ""))

    def test_sorted_by_address_and_empty_servers_add_nothing(self):
        self.assertEqual([lease["address"] for lease in self.leases], ["10.0.10.20", "10.0.10.21", "10.0.10.77"])

    def test_malformed_input_is_ignored(self):
        for bad in (None, [], {"Interfaces": None}, {"Interfaces": [{"Name": "x", "DHCPServer": {"Leases": [
            {"Address": [10, 0, 300, 1]}, {"Address": "10.0.0.1"}, "junk", {"Address": [10, 0, 0]},
        ]}}]}):
            self.assertEqual(server.parse_networkd_dhcp_server_leases(bad), [], bad)


class FakeResult:
    def __init__(self, stdout, returncode=0):
        self.stdout = stdout
        self.returncode = returncode


class GetNetworkdLeasesTests(unittest.TestCase):
    def call(self):
        handler = server.RouterAPIHandler.__new__(server.RouterAPIHandler)
        return handler.get_networkd_dhcp_leases()

    def test_not_queried_without_router_dhcp(self):
        with mock.patch.object(server, "NETWORKD_DHCP_ENABLED", False), \
                mock.patch.object(server.subprocess, "run") as run:
            self.assertEqual(self.call(), [])
        run.assert_not_called()

    def test_reads_networkctl_json(self):
        import json
        with mock.patch.object(server, "NETWORKD_DHCP_ENABLED", True), \
                mock.patch.object(server.subprocess, "run", return_value=FakeResult(json.dumps(DESCRIPTION))) as run:
            leases = self.call()
        self.assertEqual(run.call_args.args[0], ["networkctl", "--json=short"])
        self.assertEqual(len(leases), 3)

    def test_networkctl_failure_gives_no_leases(self):
        with mock.patch.object(server, "NETWORKD_DHCP_ENABLED", True), \
                mock.patch.object(server.subprocess, "run", return_value=FakeResult("", 1)):
            self.assertEqual(self.call(), [])
        with mock.patch.object(server, "NETWORKD_DHCP_ENABLED", True), \
                mock.patch.object(server.subprocess, "run", return_value=FakeResult("not json")):
            self.assertEqual(self.call(), [])


if __name__ == "__main__":
    unittest.main()
