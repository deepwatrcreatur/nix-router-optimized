# Static type checking and non-VM parser unit tests for routerctl.py
# (follow-up to discussion 25 / router-edj).
{ pkgs }:
let
  routerctlSrc = ../pkgs/router-diag/routerctl.py;
in
{
  routerctl-mypy =
    pkgs.runCommand "routerctl-mypy"
      {
        nativeBuildInputs = [ pkgs.mypy ];
      }
      ''
        mypy \
          --no-incremental \
          --cache-dir=/dev/null \
          --check-untyped-defs \
          --warn-redundant-casts \
          --warn-unused-ignores \
          ${routerctlSrc}
        touch "$out"
      '';

  routerctl-parsers-unit =
    pkgs.runCommand "routerctl-parsers-unit"
      {
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 - ${routerctlSrc} <<'PY'
        import importlib.util
        import sys
        import tempfile
        import unittest
        from pathlib import Path

        spec = importlib.util.spec_from_file_location("routerctl", sys.argv[1])
        assert spec is not None and spec.loader is not None
        rc = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rc)


        class ParseMemfileLeasesTests(unittest.TestCase):
            def test_active_expired_deleted_state_and_later_row_wins(self):
                now = 1000
                header = "address,hwaddr,client_id,valid_lifetime,expire,subnet_id,fqdn_fwd,fqdn_rev,hostname,state,user_context\n"
                old_csv = header + (
                    # Active lease later renewed in new_csv
                    "10.10.11.10,aa:bb:cc:dd:ee:01,,3600,1500,1,0,0,old-host,0,\n"
                    # Active lease later deleted (valid_lifetime=0) in new_csv
                    "10.10.11.11,aa:bb:cc:dd:ee:02,,3600,1800,1,0,0,deleted-host,0,\n"
                    # Expired lease (expire <= now)
                    "10.10.11.12,aa:bb:cc:dd:ee:03,,3600,999,1,0,0,expired-host,0,\n"
                    # Non-default state (declined=1)
                    "10.10.11.13,aa:bb:cc:dd:ee:04,,3600,2000,1,0,0,declined-host,1,\n"
                )
                new_csv = header + (
                    # Renewal wins over old_csv
                    "10.10.11.10,aa:bb:cc:dd:ee:01,,3600,2500,2,0,0,new-host,0,\n"
                    # Deletion (valid_lifetime=0) removes lease
                    "10.10.11.11,aa:bb:cc:dd:ee:02,,0,1800,1,0,0,deleted-host,0,\n"
                    # Malformed numeric fields are skipped cleanly
                    "10.10.11.14,aa:bb:cc:dd:ee:05,,bad,2000,1,0,0,bad-row,0,\n"
                    # Active lease with empty optional fields
                    "10.10.11.15,,,3600,2200,,0,0,,0,\n"
                )

                with tempfile.TemporaryDirectory() as tmp:
                    p1 = Path(tmp) / "kea-leases4.csv.2"
                    p2 = Path(tmp) / "kea-leases4.csv"
                    missing = Path(tmp) / "missing.csv"
                    p1.write_text(old_csv, encoding="utf-8")
                    p2.write_text(new_csv, encoding="utf-8")

                    leases = rc.parse_memfile_leases([str(missing), str(p1), str(p2)], now)
                    by_addr = {l["address"]: l for l in leases}

                    self.assertEqual(set(by_addr.keys()), {"10.10.11.10", "10.10.11.15"})
                    self.assertEqual(by_addr["10.10.11.10"], {
                        "address": "10.10.11.10",
                        "hwaddr": "aa:bb:cc:dd:ee:01",
                        "hostname": "new-host",
                        "subnet_id": 2,
                        "expires": 2500,
                    })
                    self.assertEqual(by_addr["10.10.11.15"], {
                        "address": "10.10.11.15",
                        "hwaddr": None,
                        "hostname": None,
                        "subnet_id": None,
                        "expires": 2200,
                    })


        class HaHistoryAndMetricsTests(unittest.TestCase):
            def test_parse_ha_history_lines_filters_and_limits(self):
                lines = [
                    "not json",
                    '{"ts":"2026-12-02T19:00:00Z","event":"vrrp_transition","role":"master","reason":"vrrp_election"}',
                    '{"ts":"2026-12-02T19:00:05Z","event":"wan_yield","reason":"wan_ipv6_loss"}',
                    '{"ts":"2026-12-02T19:00:06Z","event":"vrrp_transition","role":"fault","reason":"wan_ipv6_loss"}',
                ]
                all_events = rc.parse_ha_history_lines(lines, limit=2)
                self.assertEqual(len(all_events), 2)
                self.assertEqual(all_events[0]["event"], "wan_yield")
                self.assertEqual(all_events[1]["reason"], "wan_ipv6_loss")

                only_yield = rc.parse_ha_history_lines(lines, event_filter="wan_yield", limit=10)
                self.assertEqual(len(only_yield), 1)
                self.assertEqual(only_yield[0]["reason"], "wan_ipv6_loss")

            def test_format_ha_prometheus_metrics_dual_master_and_wan_probe(self):
                text = rc.format_ha_prometheus_metrics(
                    {
                        "vrrp": {"available": True, "role": "master", "wan_health_pinned": False, "partition_guard_active": False},
                        "wan_probe": {"targets": [{"target": "2001:db8:1::1", "family": "ipv6", "loss": 1, "rtt_seconds": None}]},
                    },
                    peer_data={"vrrp": {"available": True, "role": "master"}},
                    peer_reachable=True,
                )
                self.assertIn('router_ha_vrrp_role{role="master"} 1', text)
                self.assertIn("router_ha_dual_master 1", text)
                self.assertIn("router_ha_peer_reachable 1", text)
                self.assertIn('router_ha_wan_probe_loss_ratio{target="2001:db8:1::1",family="ipv6"} 1', text)


        suite = unittest.TestSuite([
            unittest.defaultTestLoader.loadTestsFromTestCase(ParseMemfileLeasesTests),
            unittest.defaultTestLoader.loadTestsFromTestCase(HaHistoryAndMetricsTests),
        ])
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        sys.exit(0 if result.wasSuccessful() else 1)
        PY
        touch "$out"
      '';
}
