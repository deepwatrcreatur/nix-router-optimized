#!/usr/bin/env python3

import importlib.util
import json
import pathlib
import tempfile
import unittest


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)

HOUR = 3600
T0 = 1_800_000_000 - 1_800_000_000 % HOUR  # start of an hour


def element(mac, count):
    return {"elem": {"val": mac, "expires": 7190, "counter": {"packets": 1, "bytes": count}}}


def table(up=None, down=None, unattributed_up=0, unattributed_down=0, handle=1):
    """`nft -j list table netdev router-accounting`, in the shape nftables 1.1 prints."""
    up = up or {}
    down = down or {}
    return {"nftables": [
        {"metainfo": {"version": "1.1.6", "json_schema_version": 1}},
        {"table": {"family": "netdev", "name": "router-accounting", "handle": handle}},
        {"set": {"family": "netdev", "name": "up", "table": "router-accounting", "type": "ether_addr",
                 "flags": ["timeout", "dynamic"], "elem": [element(m, c) for m, c in up.items()]}},
        {"set": {"family": "netdev", "name": "down", "table": "router-accounting", "type": "ether_addr",
                 "flags": ["timeout", "dynamic"], "elem": [element(m, c) for m, c in down.items()]}},
        {"counter": {"family": "netdev", "name": "unattributed_up", "table": "router-accounting",
                     "packets": 1, "bytes": unattributed_up}},
        {"counter": {"family": "netdev", "name": "unattributed_down", "table": "router-accounting",
                     "packets": 1, "bytes": unattributed_down}},
        # Any other counter in the table is not a host.
        {"counter": {"family": "netdev", "name": "other", "table": "router-accounting",
                     "packets": 1, "bytes": 999}},
    ]}


A = "02:00:00:00:00:0a"
B = "02:00:00:00:00:0b"


class ParseAccountingTableTest(unittest.TestCase):
    def test_reads_sets_and_unattributed_counters(self):
        sample = server.parse_accounting_table(table(
            up={A: 100}, down={A: 1000, "02:00:00:00:00:0B": 5}, unattributed_up=7, unattributed_down=9))
        self.assertEqual(sample["up"], {A: 100, server.UNATTRIBUTED: 7})
        self.assertEqual(sample["down"], {A: 1000, B: 5, server.UNATTRIBUTED: 9})

    def test_other_counters_are_not_hosts_and_the_handle_is_the_generation(self):
        sample = server.parse_accounting_table(table(handle=7))
        self.assertEqual(sample["up"], {server.UNATTRIBUTED: 0})
        self.assertEqual(sample["generation"], 7)

    def test_ignores_malformed_elements(self):
        document = table()
        document["nftables"][2]["set"]["elem"] = [
            "02:00:00:00:00:0a",                                  # bare value: no counter
            {"elem": {"val": "nonsense", "counter": {"bytes": 5}}},
            {"elem": {"val": A, "counter": {"bytes": True}}},    # bool is not a count
            {"elem": {"val": A, "counter": {"bytes": -1}}},
            {"elem": {"val": B, "counter": {"bytes": 42}}},
        ]
        self.assertEqual(server.parse_accounting_table(document)["up"], {B: 42, server.UNATTRIBUTED: 0})

    def test_empty_document(self):
        self.assertEqual(server.parse_accounting_table({}), {"up": {}, "down": {}, "generation": None})


class AccountingDeltasTest(unittest.TestCase):
    def test_growth_counter_restart_and_new_key(self):
        previous = {"up": {A: 100, B: 500}, "down": {}, "generation": 1}
        sample = {"up": {A: 150, B: 20, "new": 30}, "down": {A: 0}, "generation": 1}
        deltas = server.accounting_deltas(previous, sample)
        self.assertEqual(deltas["up"], {A: 50, B: 20, "new": 30})
        self.assertEqual(deltas["down"], {})


class TopTalkersTrackerTest(unittest.TestCase):
    def setUp(self):
        self.tracker = server.TopTalkersTracker("")

    def sample(self, up=None, down=None, unattributed_up=0):
        return server.parse_accounting_table(table(up=up, down=down, unattributed_up=unattributed_up))

    def test_first_sample_is_a_baseline(self):
        self.tracker.record(self.sample(up={A: 10_000}), now=T0 + 10)
        totals, since = self.tracker.totals(24, now=T0 + 20)
        self.assertEqual(totals, {})
        self.assertEqual(since, T0 + 10)

    def test_accumulates_into_hourly_buckets(self):
        self.tracker.record(self.sample(up={A: 100}, down={A: 1000}), now=T0 + 10)
        self.tracker.record(self.sample(up={A: 300}, down={A: 4000}), now=T0 + 70)
        self.tracker.record(self.sample(up={A: 400, B: 50}, down={A: 4500}, unattributed_up=8), now=T0 + HOUR + 10)
        self.assertEqual(sorted(self.tracker.state["buckets"]), [str(T0), str(T0 + HOUR)])
        totals, _ = self.tracker.totals(24, now=T0 + HOUR + 20)
        self.assertEqual(totals[A], [300, 3500])
        self.assertEqual(totals[B], [50, 0])
        self.assertEqual(totals[server.UNATTRIBUTED], [8, 0])
        # Only the current hour.
        totals, _ = self.tracker.totals(1, now=T0 + HOUR + 20)
        self.assertEqual(totals[A], [100, 500])

    def test_table_reload_counts_from_zero(self):
        self.tracker.record(self.sample(up={A: 5000}), now=T0 + 10)
        self.tracker.record(self.sample(up={A: 120}), now=T0 + 70)
        totals, _ = self.tracker.totals(24, now=T0 + 80)
        self.assertEqual(totals[A], [120, 0])

    def test_reload_with_a_higher_count_is_still_all_new(self):
        # The table was recreated between samples and the host sent more than
        # it had before: only the new handle shows the reset.
        self.tracker.record(self.sample(up={A: 100}), now=T0 + 10)
        self.tracker.record(self.sample(up={A: 300}), now=T0 + 70)
        reloaded = server.parse_accounting_table(table(up={A: 450}, handle=2))
        self.tracker.record(reloaded, now=T0 + 130)
        totals, _ = self.tracker.totals(24, now=T0 + 140)
        self.assertEqual(totals[A], [200 + 450, 0])

    def test_host_that_expires_and_returns_counts_from_zero(self):
        self.tracker.record(self.sample(up={A: 100}), now=T0 + 10)
        self.tracker.record(self.sample(up={}), now=T0 + 70)
        # Back with a bigger count than before it expired: still all new.
        self.tracker.record(self.sample(up={A: 300}), now=T0 + 130)
        totals, _ = self.tracker.totals(24, now=T0 + 140)
        self.assertEqual(totals[A], [300, 0])

    def test_drops_buckets_older_than_the_window(self):
        self.tracker.record(self.sample(up={A: 0}), now=T0 + 10)
        self.tracker.record(self.sample(up={A: 100}), now=T0 + 70)
        self.tracker.record(self.sample(up={A: 200}), now=T0 + 25 * HOUR + 10)
        self.assertEqual(list(self.tracker.state["buckets"]), [str(T0 + 25 * HOUR)])

    def test_persists_and_reloads(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "top-talkers.json"
            tracker = server.TopTalkersTracker(str(path))
            tracker.record(self.sample(up={A: 0}), now=T0 + 10)
            tracker.record(self.sample(up={A: 64}), now=T0 + 400)
            reloaded = server.TopTalkersTracker(str(path))
            totals, since = reloaded.totals(24, now=T0 + 500)
            self.assertEqual(totals[A], [64, 0])
            self.assertEqual(since, T0 + 10)
            # The reloaded "last" keeps counting on from where it was.
            reloaded.record(self.sample(up={A: 100}), now=T0 + 600)
            self.assertEqual(reloaded.totals(24, now=T0 + 700)[0][A], [100, 0])

    def test_ignores_a_corrupt_state_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "top-talkers.json"
            path.write_text(json.dumps(["not", "a", "store"]))
            tracker = server.TopTalkersTracker(str(path))
            self.assertEqual(tracker.state["buckets"], {})


class RankTopTalkersTest(unittest.TestCase):
    def test_ranks_by_total_and_names_from_clients(self):
        totals = {A: [10, 90], B: [500, 500], server.UNATTRIBUTED: [9999, 9999], "02:00:00:00:00:0c": [1, 0]}
        clients = [{"mac": B, "name": "nas", "ipv4": ["10.0.10.5"], "network": "lan", "vendor": "Acme"}]
        hosts, count = server.rank_top_talkers(totals, clients, 2)
        self.assertEqual(count, 3)
        self.assertEqual([h["mac"] for h in hosts], [B, A])
        self.assertEqual(hosts[0]["name"], "nas")
        self.assertEqual(hosts[0]["ipv4"], "10.0.10.5")
        self.assertEqual(hosts[0]["total"], 1000)
        self.assertIsNone(hosts[1]["name"])


if __name__ == "__main__":
    unittest.main()
