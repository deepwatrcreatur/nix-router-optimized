{
  self,
  lib,
  pkgs,
}:

# Two routers share a WAN segment (vlan 1), a LAN (vlan 2) and a management
# segment (vlan 3). VRRP moves the LAN VIP and WAN ownership between them.
# The test proves that promotion and demotion touch only the WAN link: no
# carrier or static-address change on LAN or management, and no
# systemd-networkd restart, and that the demoted node sends the ISP no DHCP
# RELEASE (its link goes down first), so the binding survives the handover.
let
  mkRouterTest = import ./lib/mk-router-test.nix {
    inherit pkgs lib self;
  };

  inherit (import ./lib/ha-pair.nix { inherit self; }) clonedMac isp mkRouter;
in
mkRouterTest {
  name = "router-ha-wan-failover";

  nodes = {
    inherit isp;

    router1 = mkRouter {
      role = "master";
      lanAddress = "10.0.10.2/24";
      mgmtAddress = "192.168.100.2/24";
    };

    router2 = mkRouter {
      role = "backup";
      lanAddress = "10.0.10.3/24";
      mgmtAddress = "192.168.100.3/24";
    };

    client = { pkgs, ... }: {
      virtualisation.vlans = [ 2 ];
      networking = {
        useNetworkd = true;
        firewall.enable = false;
      };
      systemd.network.networks."10-lan" = {
        matchConfig.Name = "eth1";
        address = [ "10.0.10.100/24" ];
      };
    };
  };

  testScript = ''
    routers = [router1, router2]
    LAN_OK_ADDR = "10.0.10.1"  # the VIP is the only LAN address allowed to move

    def wan_up(r):
        return "UP" in r.succeed("ip -o link show dev eth1").split(">")[0]

    def releases():
        return int(isp.succeed("journalctl -u dnsmasq --no-pager | grep -c DHCPRELEASE || true").strip())

    def releases6():
        return int(isp.succeed("journalctl -u kea-dhcp6-server --no-pager | grep -ci release || true").strip())

    def wait_role(r, role):
        r.wait_until_succeeds(f"grep -qx {role} /run/router-ha/role", timeout=60)

    def wait_wan_lease(r):
        r.wait_until_succeeds("ip -4 addr show dev eth1 | grep -q 'inet 198.51.100.50/'", timeout=60)
        r.succeed("ip link show dev eth1 | grep -q 'link/ether ${clonedMac}'")

    def wait_pd(r):
        try:
            r.wait_until_succeeds(
                "networkctl status --json=short eth1"
                " | jq -e '[.DHCPv6Client.Prefixes // [] | .[]] | length > 0'",
                timeout=90,
            )
        except Exception:
            print(r.succeed("networkctl status eth1 --no-pager || true"))
            print(r.succeed("networkctl status --json=short eth1 | jq -c 'keys, .DHCPv6Client' || true"))
            print(r.succeed("journalctl -u systemd-networkd --no-pager | grep -i -E 'dhcp6|ndisc|eth1' | tail -60 || true"))
            print(isp.succeed("journalctl -u kea-dhcp6-server --no-pager | tail -30 || true"))
            raise

    def delegated(r):
        # The ISP binds PD to the client DUID and IAID; wan.sharedDhcpIdentity
        # makes both identical, so the same prefix must follow the master.
        return r.succeed(
            "networkctl status --json=short eth1"
            " | jq -c '[.DHCPv6Client.Prefixes[] | {Prefix, PrefixLength}] | sort'"
        ).strip()

    def networkd_pid(r):
        return r.succeed("systemctl show -P MainPID systemd-networkd").strip()

    def start_monitors():
        for r in routers:
            r.succeed("rm -f /tmp/link.log /tmp/addr.log")
            r.succeed("systemd-run --unit=mon-link sh -c 'exec ip -o monitor link > /tmp/link.log'")
            r.succeed("systemd-run --unit=mon-addr sh -c 'exec ip -4 -o monitor address > /tmp/addr.log'")

    def check_monitors(phase):
        for r in routers:
            r.succeed("systemctl stop mon-link mon-addr")
            links = r.succeed("cat /tmp/link.log")
            addrs = r.succeed("cat /tmp/addr.log")
            bad_links = [l for l in links.splitlines() if " eth2" in l or " eth3" in l]
            bad_addrs = [
                l for l in addrs.splitlines()
                if (" eth2 " in l or " eth3 " in l) and f"inet {LAN_OK_ADDR}/" not in l
            ]
            assert not bad_links, f"{phase}: {r.name} LAN/mgmt link changed: {bad_links}"
            assert not bad_addrs, f"{phase}: {r.name} LAN/mgmt address changed: {bad_addrs}"
            r.succeed("ip -4 addr show dev eth3 | grep -q 'inet 192.168.100.'")

    start_all()
    isp.wait_for_unit("dnsmasq.service")
    isp.wait_for_unit("kea-dhcp6-server.service")
    isp.wait_for_unit("radvd.service")
    for r in routers:
        r.wait_until_succeeds("systemctl is-active keepalived.service", timeout=60)

    with subtest("initial election: router1 owns VIP and WAN, router2 WAN stays down"):
        wait_role(router1, "master")
        wait_role(router2, "backup")
        wait_wan_lease(router1)
        wait_pd(router1)
        pd = delegated(router1)
        print(f"router1 delegated prefix: {pd}")
        assert not wan_up(router2), "backup must keep its WAN link down"
        client.wait_until_succeeds("ping -c1 -W1 10.0.10.1")
        router1.succeed("ip -4 addr show dev eth2 | grep -q 'inet 10.0.10.1/'")

    with subtest("standby: a networkd restart does not raise the WAN"):
        router2.succeed("systemctl restart systemd-networkd")
        router2.sleep(5)
        assert not wan_up(router2), "ActivationPolicy=manual must keep the standby WAN down"

    pids = {r.name: networkd_pid(r) for r in routers}
    start_monitors()

    with subtest("failover: router2 takes VIP, WAN lease and the same PD; router1 drops WAN"):
        router1.succeed("systemctl stop keepalived")
        wait_role(router2, "master")
        wait_wan_lease(router2)
        wait_pd(router2)
        assert delegated(router2) == pd, f"router2 got {delegated(router2)}, want router1's {pd}"
        router1.wait_until_succeeds("! ip -4 addr show dev eth1 | grep -q inet")
        assert not wan_up(router1), "demoted router must bring its WAN down"
        client.wait_until_succeeds("ping -c1 -W1 10.0.10.1")
        router2.succeed("ip -4 addr show dev eth2 | grep -q 'inet 10.0.10.1/'")

    with subtest("fail-back: router1 preempts, router2 releases WAN"):
        router1.succeed("systemctl start keepalived")
        wait_role(router1, "master")
        wait_role(router2, "backup")
        wait_wan_lease(router1)
        wait_pd(router1)
        assert delegated(router1) == pd, f"fail-back changed the prefix to {delegated(router1)}"
        router2.wait_until_succeeds("! ip -4 addr show dev eth1 | grep -q inet")
        assert not wan_up(router2)
        client.wait_until_succeeds("ping -c1 -W1 10.0.10.1")

    with subtest("restarting router-ha-ra-owner on MASTER keeps the delegated-prefix unreachable route"):
        # WHY: nch-sny.36.10 — restarting router-ha-ra-owner runs two LAN
        # reconfigures (stop removes drop-in + reload; start adds drop-in +
        # reload) while the WAN is already up with a PD lease.
        before_pd_route = router1.wait_until_succeeds(
            "ip -6 route show | grep -E '^unreachable 2001:db8:[0-9a-f:]+/56 dev lo proto dhcp'",
            timeout=30,
        ).strip()
        router1.succeed("systemctl restart router-ha-ra-owner.service")
        router1.wait_until_succeeds("systemctl is-active router-ha-ra-owner.service", timeout=30)
        router1.wait_until_succeeds(
            f"ip -6 route show | grep -qF '{before_pd_route}'",
            timeout=30,
        )
        wait_pd(router1)
        assert delegated(router1) == pd, f"ra-owner restart changed the prefix to {delegated(router1)}"
        assert releases6() == 0, "ra-owner restart released the DHCPv6 lease"
        assert releases() == 0, "ra-owner restart released the DHCPv4 lease"

    with subtest("reapplying the MASTER's WAN config keeps its leases"):
        # A deploy that changes the WAN .network makes networkd reconfigure
        # the link while it is up and restart its DHCP clients.
        router1.succeed("networkctl reconfigure eth1")
        wait_wan_lease(router1)
        wait_pd(router1)
        assert delegated(router1) == pd, f"reconfigure changed the prefix to {delegated(router1)}"
        assert releases6() == 0, "reconfigure released the DHCPv6 lease"
        assert releases() == 0, "reconfigure released the DHCPv4 lease"

    with subtest("no DHCP RELEASE reached the ISP during failover or fail-back"):
        # WHY: some ISPs hold a released address for a cooldown
        # (docs/router-ha-prior-art.md); networkctl down drops the link
        # before networkd's DHCP client could send one.
        isp.succeed("journalctl -u dnsmasq --no-pager | grep -q DHCPACK")
        assert releases() == 0, "a demoted router released the WAN lease"
        assert releases6() == 0, "a router released its DHCPv6 lease or prefix"

    with subtest("LAN and management untouched, systemd-networkd never restarted"):
        check_monitors("failover and fail-back")
        for r in routers:
            assert networkd_pid(r) == pids[r.name], f"{r.name}: systemd-networkd was restarted"
  '';
}
