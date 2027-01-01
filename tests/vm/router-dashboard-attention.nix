{
  self,
  lib,
  pkgs,
}:

# Attention banners against a real system: a booted generation whose kernel
# is not the current one's asks for a reboot, a filling filesystem warns and
# then turns critical, and a certificate near its expiry warns while one far
# from it stays quiet.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };
in
mkRouterTest {
  name = "router-dashboard-attention";

  nodes.router = { pkgs, ... }: {
    imports = [ self.nixosModules.default ];

    virtualisation.vlans = [ 1 ];
    virtualisation.fileSystems."/srv/small" = {
      fsType = "tmpfs";
      options = [ "size=8M" "mode=0755" ];
    };

    systemd.network.enable = true;

    services.router-networking = {
      enable = true;
      wan = {
        device = "eth1";
        mode = "static";
        ipv4Address = "198.51.100.2/24";
        gateway4 = "198.51.100.1";
        dns = [ "198.51.100.1" ];
      };
    };

    services.router-dashboard = {
      enable = true;
      attention = {
        diskPaths = [ "/" "/srv/small" "/srv/small/sub" ];
        certificateFiles = [ "/var/lib/test-certs/soon.pem" "/var/lib/test-certs/later.pem" ];
      };
    };

    environment.systemPackages = [ pkgs.curl pkgs.jq pkgs.openssl ];
  };

  testScript = ''
    import json

    start_all()
    router.wait_for_unit("router-dashboard.service")
    router.wait_for_open_port(8888)

    def banners():
        return json.loads(router.succeed("curl -sf http://127.0.0.1:8888/api/attention"))["banners"]

    def banner(banner_id):
        return next((b for b in banners() if b["id"] == banner_id), None)

    with subtest("at boot only the unissued certificates show, and the page loads the banners"):
        # The certificates are issued later in the test; until then each
        # configured file is reported as unreadable, and nothing else shows.
        assert sorted((b["id"], b["title"]) for b in banners()) == [
            ("cert:/var/lib/test-certs/later.pem", "Certificate unreadable"),
            ("cert:/var/lib/test-certs/soon.pem", "Certificate unreadable"),
        ], banners()
        page = router.succeed("curl -sf http://127.0.0.1:8888/")
        assert 'id="attention-banners"' in page and 'id="poll-health"' in page
        router.succeed("curl -sf http://127.0.0.1:8888/js/poll-health.js | grep -q 'class PollHealth'")
        router.succeed("curl -sf http://127.0.0.1:8888/js/attention-banners.js | grep -q 'class AttentionBanners'")

    with subtest("a generation with another kernel than the booted one asks for a reboot"):
        # GOTCHA: PATH and the test driver's shell run through
        # /run/current-system, so the booted side is the one swapped here;
        # the comparison is the same either way.
        booted = router.succeed("readlink /run/booted-system").strip()
        router.succeed(
            "mkdir -p /var/lib/other-generation",
            "ln -s /etc/hostname /var/lib/other-generation/kernel",
            "ln -s $(readlink -f /run/current-system/initrd) /var/lib/other-generation/initrd",
            "ln -s $(readlink -f /run/current-system/kernel-modules) /var/lib/other-generation/kernel-modules",
            "ln -sfn /var/lib/other-generation /run/booted-system",
        )
        reboot = banner("reboot-needed")
        assert reboot is not None, banners()
        assert reboot["severity"] == "warning", reboot
        assert "new kernel;" in reboot["detail"], reboot
        router.succeed(f"ln -sfn {booted} /run/booted-system")
        assert banner("reboot-needed") is None, banners()

    with subtest("a filling filesystem warns once, then turns critical"):
        router.succeed("mkdir -p /srv/small/sub")
        router.succeed("head -c 7700000 /dev/zero > /srv/small/fill")
        disk = [b for b in banners() if b["id"].startswith("disk:")]
        # /srv/small/sub is on the same filesystem, so it is not repeated.
        assert [b["id"] for b in disk] == ["disk:/srv/small"], disk
        assert disk[0]["severity"] == "warning", disk
        router.succeed("head -c 8388608 /dev/zero > /srv/small/fill || true")
        assert banner("disk:/srv/small")["severity"] == "critical", banners()
        assert banners()[0]["id"] == "disk:/srv/small", "critical banners come first"
        router.succeed("rm /srv/small/fill")
        assert banner("disk:/srv/small") is None, banners()

    with subtest("a certificate near its expiry warns; one far from it is quiet"):
        router.succeed(
            "mkdir -p /var/lib/test-certs",
            "openssl req -x509 -newkey rsa:2048 -nodes -days 3 -subj /CN=soon -keyout /root/soon.key -out /var/lib/test-certs/soon.pem",
            "openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj /CN=later -keyout /root/later.key -out /var/lib/test-certs/later.pem",
            "chmod 0644 /var/lib/test-certs/*.pem",
        )
        soon = banner("cert:/var/lib/test-certs/soon.pem")
        assert soon is not None and soon["severity"] == "warning", banners()
        assert soon["title"] in ("Certificate expires in 2 days", "Certificate expires in 3 days"), soon
        assert banner("cert:/var/lib/test-certs/later.pem") is None, banners()
  '';
}
