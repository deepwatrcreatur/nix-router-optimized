#!/usr/bin/env python3

import importlib.util
import json
import pathlib
import socket
import tempfile
import unittest
from unittest import mock


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)


def entry(seconds, message, cursor=None, **fields):
    """A journal entry as journalctl -o json prints it."""
    record = {"__REALTIME_TIMESTAMP": str(int(seconds * 1_000_000)), "MESSAGE": message}
    if cursor:
        record["__CURSOR"] = cursor
    record.update({key: str(value) for key, value in fields.items()})
    return record


# Shapes copied from real journals (PID 1 catalog messages, networkd, nixos).
FIXTURE = [
    entry(1000, "eth1: Lost carrier", "c1", SYSLOG_IDENTIFIER="systemd-networkd"),
    entry(1010, "eth1: Gained carrier", "c2", SYSLOG_IDENTIFIER="systemd-networkd"),
    entry(1020, "eth1: DHCPv4 address 198.51.100.2/24", "c3", SYSLOG_IDENTIFIER="systemd-networkd"),
    entry(1030, "kea-dhcp4-server.service: Failed with result 'exit-code'.", "c4",
          MESSAGE_ID=server.MESSAGE_ID_UNIT_FAILED, _PID=1, UNIT="kea-dhcp4-server.service", UNIT_RESULT="exit-code"),
    entry(1040, "kea-dhcp4-server.service: Scheduled restart job, restart counter is at 2.", "c5",
          MESSAGE_ID=server.MESSAGE_ID_UNIT_RESTART, _PID=1, UNIT="kea-dhcp4-server.service", N_RESTARTS=2),
    # A user manager logs the same IDs; those are not router units.
    entry(1045, "app.service: Failed with result 'exit-code'.", "c6",
          MESSAGE_ID=server.MESSAGE_ID_UNIT_FAILED, _PID=4242, USER_UNIT="app.service"),
    entry(1050, "fail2ban.actions        [811]: NOTICE  [sshd] Ban 203.0.113.9", "c7", _SYSTEMD_UNIT="fail2ban.service"),
    entry(1060, "switching to system configuration /nix/store/kv2xsiwsy76qhylacc38jnz8j8didznh-nixos-system-router-26.05.20261216.5d67bbb",
          "c8", SYSLOG_IDENTIFIER="nixos"),
    entry(1061, "finished switching to system configuration /nix/store/kv2xsiwsy76qhylacc38jnz8j8didznh-nixos-system-router-26.05",
          "c9", SYSLOG_IDENTIFIER="nixos"),
    entry(1070, json.dumps({"event": "vrrp_transition", "role": "backup", "reason": "wan_yield"}), "c10",
          SYSLOG_IDENTIFIER=server.HA_EVENT_SYSLOG_TAG),
    entry(1080, json.dumps({"event": "wan_yield", "interface": "eth1", "reason": "ipv4_loss"}), "c11",
          SYSLOG_IDENTIFIER=server.HA_EVENT_SYSLOG_TAG),
    entry(1090, "(VI_1) Entering MASTER STATE", "c12", SYSLOG_IDENTIFIER="Keepalived_vrrp"),
    entry(1100, json.dumps({"event": "new_client", "mac": "00:11:32:00:00:42", "ipv4": ["10.0.10.100"], "name": "nas"}), "c13",
          SYSLOG_IDENTIFIER=server.EVENT_SYSLOG_TAG),
]


class ParseJournalEventTests(unittest.TestCase):
    def kinds(self, ha_enabled):
        return [(e["kind"], e["severity"]) for e in server.build_events(FIXTURE, ha_enabled)]

    def test_typed_events_newest_first_with_router_ha(self):
        events = server.build_events(FIXTURE, ha_enabled=True)
        self.assertEqual([(e["kind"], e["severity"]) for e in events], [
            ("new-client", "I"),
            ("wan-yield", "E"),
            ("vrrp", "W"),
            ("deploy", "I"),
            ("fail2ban-ban", "W"),
            ("unit-restart", "W"),
            ("unit-failed", "E"),
            ("link-up", "I"),
            ("link-down", "W"),
        ])
        by_kind = {e["kind"]: e for e in events}
        self.assertEqual(by_kind["link-down"]["title"], "eth1 link down")
        self.assertEqual(by_kind["link-down"]["interface"], "eth1")
        self.assertEqual(by_kind["unit-failed"]["title"], "kea-dhcp4-server.service failed")
        self.assertEqual(by_kind["unit-failed"]["detail"], "result: exit-code")
        self.assertEqual(by_kind["unit-restart"]["detail"], "restart 2")
        self.assertEqual(by_kind["fail2ban-ban"]["title"], "Banned 203.0.113.9")
        self.assertEqual(by_kind["fail2ban-ban"]["detail"], "jail sshd")
        self.assertEqual(by_kind["deploy"]["detail"], "nixos-system-router-26.05.20261216.5d67bbb")
        self.assertEqual(by_kind["vrrp"]["detail"], "wan_yield")
        self.assertEqual(by_kind["wan-yield"]["title"], "WAN eth1 failed: yielding to the peer")
        self.assertEqual(by_kind["new-client"]["title"], "New client nas")
        self.assertEqual(by_kind["new-client"]["detail"], "00:11:32:00:00:42 10.0.10.100")
        self.assertEqual(events[0]["ts"], 1100)
        self.assertEqual(events[0]["id"], "c13")

    def test_keepalived_is_the_fallback_without_router_ha(self):
        kinds = self.kinds(ha_enabled=False)
        self.assertIn(("vrrp", "I"), kinds)
        self.assertNotIn(("wan-yield", "E"), kinds)
        self.assertEqual(sum(1 for kind, _ in kinds if kind == "vrrp"), 1)

    def test_vrrp_fault_is_an_error(self):
        event = server.parse_journal_event(
            entry(1, json.dumps({"event": "vrrp_transition", "role": "fault"}), SYSLOG_IDENTIFIER=server.HA_EVENT_SYSLOG_TAG),
            ha_enabled=True,
        )
        self.assertEqual((event["severity"], event["title"]), ("E", "VRRP: now fault"))

    def test_unrelated_and_malformed_entries_are_dropped(self):
        for bad in [
            entry(1, "Started Something.", SYSLOG_IDENTIFIER="systemd"),
            entry(1, "not json", SYSLOG_IDENTIFIER=server.HA_EVENT_SYSLOG_TAG),
            entry(1, json.dumps({"event": "other"}), SYSLOG_IDENTIFIER=server.EVENT_SYSLOG_TAG),
            {"MESSAGE": "eth1: Lost carrier", "SYSLOG_IDENTIFIER": "systemd-networkd"},  # no timestamp
            entry(1, "fail2ban.filter [1]: INFO [sshd] Found 203.0.113.9", _SYSTEMD_UNIT="fail2ban.service"),
        ]:
            self.assertIsNone(server.parse_journal_event(bad, ha_enabled=True), bad)

    def test_byte_array_messages_are_decoded(self):
        raw = entry(5, "", SYSLOG_IDENTIFIER="systemd-networkd")
        raw["MESSAGE"] = list(b"eth2: Lost carrier")
        self.assertEqual(server.parse_journal_event(raw)["kind"], "link-down")

    def test_restart_loops_collapse_per_unit(self):
        loop = [
            entry(2000 + i, f"x.service: Scheduled restart job, restart counter is at {i}.", f"r{i}",
                  MESSAGE_ID=server.MESSAGE_ID_UNIT_RESTART, _PID=1, UNIT="x.service", N_RESTARTS=i)
            for i in range(1, 6)
        ]
        events = server.build_events(FIXTURE + loop, ha_enabled=True)
        restarts = [e for e in events if e["kind"] == "unit-restart"]
        self.assertEqual(len(restarts), 2)
        x = next(e for e in restarts if e["unit"] == "x.service")
        self.assertEqual((x["count"], x["ts"], x["firstTs"]), (5, 2005, 2001))
        self.assertEqual(x["detail"], "5 restarts; latest: restart 5")
        kea = next(e for e in restarts if e["unit"] == "kea-dhcp4-server.service")
        self.assertEqual((kea["count"], kea["detail"]), (1, "restart 2"))

    def test_duplicates_from_two_queries_collapse_and_limit_applies(self):
        events = server.build_events(FIXTURE + FIXTURE, ha_enabled=True, limit=3)
        self.assertEqual(len(events), 3)
        self.assertEqual(len({e["id"] for e in events}), 3)


class JournalQueryTests(unittest.TestCase):
    def test_sources_are_a_fixed_allowlist(self):
        queries = server.journal_event_queries(ha_enabled=True)
        quiet, units, networkd = queries
        self.assertIn(f"SYSLOG_IDENTIFIER={server.HA_EVENT_SYSLOG_TAG}", quiet["matches"])
        self.assertNotIn("SYSLOG_IDENTIFIER=Keepalived_vrrp", quiet["matches"])
        # Unit messages are limited to PID 1: one group, so ANDed with the IDs.
        self.assertNotIn("+", units["matches"])
        self.assertEqual(sorted(units["matches"]), sorted([
            f"MESSAGE_ID={server.MESSAGE_ID_UNIT_FAILED}", f"MESSAGE_ID={server.MESSAGE_ID_UNIT_RESTART}", "_PID=1",
        ]))
        self.assertEqual(networkd["matches"], ["SYSLOG_IDENTIFIER=systemd-networkd"])
        self.assertIsNotNone(networkd["grep"])

    def test_keepalived_without_router_ha(self):
        quiet = server.journal_event_queries(ha_enabled=False)[0]
        self.assertIn("SYSLOG_IDENTIFIER=Keepalived_vrrp", quiet["matches"])
        self.assertNotIn(f"SYSLOG_IDENTIFIER={server.HA_EVENT_SYSLOG_TAG}", quiet["matches"])


class NewClientEventTests(unittest.TestCase):
    def clients(self, *macs):
        return [{"mac": mac, "presence": "online", "role": "client", "ipv4": ["10.0.10.5"], "name": mac} for mac in macs]

    def test_first_sample_is_a_baseline_then_new_devices_are_reported(self):
        tracker = server.ClientsSeenTracker("")
        reported = []
        tracker.record(self.clients("aa:aa:aa:aa:aa:01"), now=100, on_new_client=reported.append)
        self.assertEqual(reported, [])
        tracker.record(self.clients("aa:aa:aa:aa:aa:01", "aa:aa:aa:aa:aa:02"), now=160, on_new_client=reported.append)
        self.assertEqual([c["mac"] for c in reported], ["aa:aa:aa:aa:aa:02"])
        tracker.record(self.clients("aa:aa:aa:aa:aa:01", "aa:aa:aa:aa:aa:02"), now=220, on_new_client=reported.append)
        self.assertEqual(len(reported), 1)

    def test_infrastructure_is_not_reported(self):
        tracker = server.ClientsSeenTracker("")
        reported = []
        tracker.record(self.clients("aa:aa:aa:aa:aa:01"), now=100, on_new_client=reported.append)
        switch = dict(self.clients("aa:aa:aa:aa:aa:09")[0], role="infrastructure")
        tracker.record(self.clients("aa:aa:aa:aa:aa:01") + [switch], now=160, on_new_client=reported.append)
        self.assertEqual(reported, [])

    def test_emit_writes_native_journal_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = str(pathlib.Path(tmp) / "journal.sock")
            receiver = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            receiver.bind(path)
            try:
                server.emit_journal_event({"event": "new_client", "mac": "aa:aa:aa:aa:aa:02"}, socket_path=path)
                payload = receiver.recv(4096).decode()
            finally:
                receiver.close()
        fields = dict(line.split("=", 1) for line in payload.strip().split("\n"))
        self.assertEqual(fields["SYSLOG_IDENTIFIER"], server.EVENT_SYSLOG_TAG)
        self.assertEqual(json.loads(fields["MESSAGE"]), {"event": "new_client", "mac": "aa:aa:aa:aa:aa:02"})
        # The line it writes is the line the feed reads back.
        event = server.parse_journal_event(entry(1, fields["MESSAGE"], SYSLOG_IDENTIFIER=fields["SYSLOG_IDENTIFIER"]))
        self.assertEqual(event["kind"], "new-client")


class FakeHandler:
    def __init__(self, entries=None, error=None):
        self.entries = entries or []
        self.error = error
        self.calls = []
        self.sent = None

    def read_journal_events(self, since, scan=1000):
        self.calls.append(since)
        if self.error:
            raise self.error
        return self.entries

    def send_json(self, data, status=200):
        self.sent = (status, data)

    def send_error_json(self, status, message):
        self.sent = (status, {"error": message})


def call(handler, query):
    server.RouterAPIHandler.handle_events(handler, query)
    return handler.sent


class HandleEventsTests(unittest.TestCase):
    def test_returns_typed_events_and_counts(self):
        with mock.patch.object(server, "HA_EVENTS_ENABLED", True):
            status, body = call(FakeHandler(FIXTURE), {})
        self.assertEqual(status, 200)
        self.assertTrue(body["available"])
        self.assertEqual(body["counts"], {"E": 2, "W": 4, "I": 3})
        self.assertEqual(body["hours"], 24)

    def test_rejects_journal_matches_from_the_request(self):
        handler = FakeHandler(FIXTURE)
        status, body = call(handler, {"match": ["_SYSTEMD_UNIT=sshd.service"]})
        self.assertEqual(status, 400)
        self.assertEqual(handler.calls, [])

    def test_bounds_limit_and_hours(self):
        for query in ({"limit": ["0"]}, {"limit": ["501"]}, {"hours": ["169"]}, {"hours": ["x"]}):
            handler = FakeHandler(FIXTURE)
            status, _ = call(handler, query)
            self.assertEqual(status, 400, query)
            self.assertEqual(handler.calls, [])

    def test_journal_failure_is_reported(self):
        status, body = call(FakeHandler(error=RuntimeError("No journal files")), {})
        self.assertEqual(status, 200)
        self.assertFalse(body["available"])
        self.assertIn("No journal files", body["message"])


if __name__ == "__main__":
    unittest.main()
