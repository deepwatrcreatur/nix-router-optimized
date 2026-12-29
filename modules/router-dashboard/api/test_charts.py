#!/usr/bin/env python3

import importlib.util
import pathlib
import unittest
from unittest import mock


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)


class DurationTests(unittest.TestCase):
    def test_parses_prometheus_durations(self):
        self.assertEqual(server.parse_duration_seconds("15s"), 15)
        self.assertEqual(server.parse_duration_seconds("1m"), 60)
        self.assertEqual(server.parse_duration_seconds("1h30m"), 5400)

    def test_falls_back_on_garbage(self):
        self.assertEqual(server.parse_duration_seconds("soon"), 60)
        self.assertEqual(server.parse_duration_seconds("5s; drop"), 60)
        self.assertEqual(server.parse_duration_seconds(None), 60)
        self.assertEqual(server.parse_duration_seconds("0s"), 60)


class BuildChartQueriesTests(unittest.TestCase):
    def test_unknown_chart_or_range_is_refused(self):
        self.assertIsNone(server.build_chart_queries("up", "24h", [], 60))
        self.assertIsNone(server.build_chart_queries("clients", "30d", [], 60))

    def test_range_sets_the_step(self):
        steps = {name: server.build_chart_queries("clients", name, [], 15)["step"] for name in server.CHART_RANGES}
        self.assertEqual(steps, {"1h": 60, "6h": 300, "24h": 900, "7d": 3600})

    def test_rate_window_covers_several_scrapes(self):
        # 1h steps are 60 s; with a 1 m scrape a 60 s rate() window would be empty.
        spec = server.build_chart_queries("wan-throughput", "1h", ["eth1"], 60)
        self.assertEqual(spec["window"], "240s")
        self.assertIn("[240s]", spec["series"][0]["query"])
        spec = server.build_chart_queries("wan-throughput", "7d", ["eth1"], 60)
        self.assertEqual(spec["window"], "3600s")

    def test_wan_query_matches_exact_devices_only(self):
        spec = server.build_chart_queries("wan-throughput", "24h", ["eth1.100", "ppp0", 'x"}) or vector(1', 7], 15)
        self.assertEqual(spec["devices"], ["eth1.100", "ppp0"])
        download = spec["series"][0]["query"]
        self.assertIn('device=~"eth1\\\\.100|ppp0"', download)
        self.assertNotIn("vector(1", download)
        self.assertEqual([s["name"] for s in spec["series"]], ["Download", "Upload"])

    def test_wan_chart_without_devices_says_so(self):
        spec = server.build_chart_queries("wan-throughput", "24h", ["bad name"], 15)
        self.assertEqual(spec["series"], [])
        self.assertIn("No WAN interface", spec["message"])

    def test_gateway_charts_read_blackbox_probes(self):
        latency = server.build_chart_queries("gateway-latency", "6h", [], 15)
        loss = server.build_chart_queries("gateway-loss", "6h", [], 15)
        self.assertIn('probe_duration_seconds{job="blackbox-icmp"}', latency["series"][0]["query"])
        # Failed probes report their timeout as a duration: only successes count.
        self.assertIn('and on (instance, friendly_name) probe_success{job="blackbox-icmp"} == 1', latency["series"][0]["query"])
        self.assertIn("[300s:15s]", latency["series"][0]["query"])
        self.assertIn('probe_success{job="blackbox-icmp"}', loss["series"][0]["query"])
        self.assertEqual(latency["labelSeries"], "friendly_name")


class SeriesConversionTests(unittest.TestCase):
    def test_names_from_label_and_drops_non_finite(self):
        result = [
            {"metric": {"friendly_name": "ISP"}, "values": [[100, "1.5"], [160, "NaN"], [220, "+Inf"], [280, "2"]]},
        ]
        series = server.chart_series_from_result({"query": "q"}, result, "friendly_name")
        self.assertEqual(series, [{"name": "ISP", "points": [[100, 1.5], [280, 2.0]]}])

    def test_unlabelled_series_takes_the_spec_name(self):
        series = server.chart_series_from_result({"name": "Download", "query": "q"}, [{"metric": {}, "values": [[1, "8"]]}])
        self.assertEqual(series[0]["name"], "Download")


class FakeHandler:
    """Just enough of DashboardHandler to call handle_charts."""

    def __init__(self, results=None, error=None):
        self.results = results or {}
        self.error = error
        self.queries = []
        self.sent = None

    def get_wan_devices(self):
        return ["eth1"]

    def prometheus_api(self, path, params):
        self.queries.append((path, params))
        if self.error:
            raise self.error
        for needle, result in self.results.items():
            if needle in params["query"]:
                return result
        return []

    def send_json(self, data, status=200):
        self.sent = (status, data)

    def send_error_json(self, status, message):
        self.sent = (status, {"error": message})


def call(handler, query):
    server.RouterAPIHandler.handle_charts(handler, query)
    return handler.sent


class HandleChartsTests(unittest.TestCase):
    def setUp(self):
        patcher = mock.patch.object(server, "PROMETHEUS_URL", "http://127.0.0.1:9090")
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_rejects_raw_promql(self):
        handler = FakeHandler()
        status, body = call(handler, {"chart": ["clients"], "query": ["up"]})
        self.assertEqual(status, 400)
        self.assertIn("query", body["error"])
        self.assertEqual(handler.queries, [])

    def test_rejects_unknown_chart(self):
        handler = FakeHandler()
        status, _ = call(handler, {"chart": ["sum(up)"], "range": ["1h"]})
        self.assertEqual(status, 400)
        self.assertEqual(handler.queries, [])

    def test_range_switch_changes_the_query_step(self):
        steps = []
        for range_name in ("1h", "7d"):
            handler = FakeHandler()
            status, body = call(handler, {"chart": ["clients"], "range": [range_name]})
            self.assertEqual(status, 200)
            steps.append((body["step"], handler.queries[0][1]["step"]))
            start, end = int(handler.queries[0][1]["start"]), int(handler.queries[0][1]["end"])
            self.assertEqual(end - start, server.CHART_RANGES[range_name][0])
        self.assertEqual(steps, [(60, "60"), (3600, "3600")])

    def test_wan_throughput_series(self):
        handler = FakeHandler(results={
            "receive": [{"metric": {}, "values": [[1, "800"]]}],
            "transmit": [{"metric": {}, "values": [[1, "80"]]}],
        })
        status, body = call(handler, {"chart": ["wan-throughput"], "range": ["1h"]})
        self.assertEqual(status, 200)
        self.assertTrue(body["available"])
        self.assertEqual(body["unit"], "bps")
        self.assertEqual(body["devices"], ["eth1"])
        self.assertEqual({s["name"]: s["points"] for s in body["series"]}, {"Download": [[1, 800.0]], "Upload": [[1, 80.0]]})

    def test_gateway_without_probes_is_unavailable_with_a_hint(self):
        status, body = call(FakeHandler(), {"chart": ["gateway-latency"], "range": ["24h"]})
        self.assertEqual(status, 200)
        self.assertFalse(body["available"])
        self.assertIn("router.monitoring.blackbox", body["message"])

    def test_prometheus_down_is_reported_not_raised(self):
        handler = FakeHandler(error=OSError("connection refused"))
        status, body = call(handler, {"chart": ["clients"]})
        self.assertEqual(status, 200)
        self.assertEqual(body["range"], "24h")
        self.assertFalse(body["available"])
        self.assertIn("connection refused", body["message"])

    def test_without_prometheus_no_query_is_made(self):
        handler = FakeHandler()
        with mock.patch.object(server, "PROMETHEUS_URL", ""):
            status, body = call(handler, {"chart": ["clients"]})
        self.assertEqual(status, 200)
        self.assertFalse(body["available"])
        self.assertEqual(handler.queries, [])


if __name__ == "__main__":
    unittest.main()
