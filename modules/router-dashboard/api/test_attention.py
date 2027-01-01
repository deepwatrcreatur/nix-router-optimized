#!/usr/bin/env python3

import importlib.util
import os
import pathlib
import tempfile
import unittest
from types import SimpleNamespace


MODULE_PATH = pathlib.Path(__file__).with_name("server.py")
SPEC = importlib.util.spec_from_file_location("router_dashboard_server", MODULE_PATH)
server = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(server)


def statvfs(blocks, free, avail, frsize=4096):
    return SimpleNamespace(f_blocks=blocks, f_bfree=free, f_bavail=avail, f_frsize=frsize)


class RebootNeededTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = pathlib.Path(self.tmp.name)
        for name in ("kernel-a", "kernel-b", "initrd-a", "modules-a"):
            (root / name).write_text(name)
        self.root = root

    def tearDown(self):
        self.tmp.cleanup()

    def generation(self, name, kernel, initrd="initrd-a", modules="modules-a"):
        gen = self.root / name
        gen.mkdir()
        os.symlink(self.root / kernel, gen / "kernel")
        os.symlink(self.root / initrd, gen / "initrd")
        os.symlink(self.root / modules, gen / "kernel-modules")
        return str(gen)

    def test_same_boot_components_need_no_reboot(self):
        booted = self.generation("booted", "kernel-a")
        current = self.generation("current", "kernel-a")
        self.assertIsNone(server.reboot_needed_banner(booted, current))

    def test_new_kernel_needs_a_reboot(self):
        booted = self.generation("booted", "kernel-a")
        current = self.generation("current", "kernel-b")
        banner = server.reboot_needed_banner(booted, current)
        self.assertEqual(banner["id"], "reboot-needed")
        self.assertIn("kernel", banner["detail"])
        self.assertNotIn("initrd", banner["detail"])
        # A later generation is a new condition, so a dismissal does not hide it.
        self.assertIn(os.path.realpath(current), banner["key"])

    def test_missing_generation_is_not_a_reboot(self):
        current = self.generation("current", "kernel-a")
        self.assertIsNone(server.reboot_needed_banner(str(self.root / "absent"), current))

    def test_missing_link_in_both_is_not_a_change(self):
        booted = self.generation("booted", "kernel-a")
        current = self.generation("current", "kernel-a")
        os.unlink(pathlib.Path(booted) / "initrd")
        self.assertIsNone(server.reboot_needed_banner(booted, current))


class DiskTests(unittest.TestCase):
    def test_usage_excludes_reserved_blocks(self):
        # 100 blocks, 10 free of which 5 are reserved: 90 used of 95 usable.
        self.assertAlmostEqual(server.disk_usage_percent(statvfs(100, 10, 5)), 90 / 95 * 100)

    def test_only_filesystems_over_the_threshold(self):
        stats = {"/": statvfs(100, 50, 50), "/var": statvfs(100, 5, 5)}
        banners = server.disk_banners(["/", "/var"], 90, statvfs=stats.__getitem__, device_of=lambda p: p)
        self.assertEqual([b["id"] for b in banners], ["disk:/var"])
        self.assertEqual(banners[0]["severity"], "warning")
        self.assertIn("95%", banners[0]["title"])

    def test_full_disk_is_critical(self):
        banners = server.disk_banners(["/"], 90, statvfs=lambda p: statvfs(100, 1, 1), device_of=lambda p: 1)
        self.assertEqual(banners[0]["severity"], "critical")

    def test_one_filesystem_is_reported_once(self):
        banners = server.disk_banners(
            ["/", "/var", "/nix"], 90, statvfs=lambda p: statvfs(100, 1, 1), device_of=lambda p: 1)
        self.assertEqual(len(banners), 1)

    def test_missing_path_is_skipped(self):
        def missing(path):
            raise FileNotFoundError(path)
        self.assertEqual(server.disk_banners(["/absent"], 90, statvfs=missing, device_of=missing), [])


class CertificateTests(unittest.TestCase):
    NOW = 1_800_000_000

    def test_far_expiry_is_quiet(self):
        self.assertIsNone(server.certificate_banner("/c.pem", self.NOW + 30 * 86400, self.NOW, 14))

    def test_near_expiry_warns(self):
        banner = server.certificate_banner("/c.pem", self.NOW + 3 * 86400 + 60, self.NOW, 14)
        self.assertEqual(banner["severity"], "warning")
        self.assertEqual(banner["title"], "Certificate expires in 3 days")

    def test_expired_is_critical(self):
        banner = server.certificate_banner("/c.pem", self.NOW - 60, self.NOW, 14)
        self.assertEqual(banner["severity"], "critical")
        self.assertEqual(banner["title"], "Certificate expired")

    def test_renewal_is_a_new_condition(self):
        first = server.certificate_banner("/c.pem", self.NOW + 86400, self.NOW, 14)
        renewed = server.certificate_banner("/c.pem", self.NOW + 2 * 86400, self.NOW, 14)
        self.assertNotEqual(first["key"], renewed["key"])

    def test_unreadable_file_warns(self):
        banner = server.certificate_banner("/c.pem", None, self.NOW, 14)
        self.assertEqual(banner["title"], "Certificate unreadable")


class HaAndOrderTests(unittest.TestCase):
    def test_no_alerts_no_banner(self):
        self.assertIsNone(server.ha_alert_banner([]))
        self.assertIsNone(server.ha_alert_banner([""]))

    def test_alerts_are_named_once(self):
        banner = server.ha_alert_banner(["RouterHaPeerDown", "RouterHaConntrackSyncStale", "RouterHaPeerDown"])
        self.assertEqual(banner["detail"].count("RouterHaPeerDown"), 1)
        self.assertEqual(banner["key"], "ha:RouterHaConntrackSyncStale,RouterHaPeerDown")

    def test_unreadable_alerts_are_a_banner_of_their_own(self):
        banner = server.ha_unavailable_banner("connection refused")
        self.assertEqual(banner["id"], "ha")
        self.assertEqual(banner["severity"], "warning")
        self.assertIn("connection refused", banner["detail"])
        # Dismissing "unknown" must not hide the alerts once they are readable.
        self.assertNotEqual(banner["key"], server.ha_alert_banner(["RouterHaPeerDown"])["key"])

    def test_critical_first_and_none_dropped(self):
        banners = server.sort_banners([
            None,
            {"id": "reboot-needed", "severity": "warning"},
            {"id": "disk:/", "severity": "critical"},
        ])
        self.assertEqual([b["id"] for b in banners], ["disk:/", "reboot-needed"])


if __name__ == "__main__":
    unittest.main()
