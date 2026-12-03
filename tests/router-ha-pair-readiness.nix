{
  self,
  lib,
  pkgs,
  eval,
}:

let
  routerctlSrc = ../pkgs/router-diag/routerctl.py;
in
{
  # Eval check: pair.json metadata, peer-restricted status service, firewall
  # scoping, and non-interference with keepalived VRRP election (router-8gk).
  router-ha-pair-readiness-eval = eval.mkNixosEvalCheck "router-ha-pair-readiness" [
    self.nixosModules.router-ha
    self.nixosModules.router-firewall
    {
      networking.hostName = lib.mkForce "router1";
      services.router-firewall = {
        enable = true;
        lanInterfaces = [ "eth1" ];
        wanInterfaces = [ "eth2" ];
      };
      services.router-ha = {
        enable = true;
        role = "master";
        vrrpInterface = "eth1";
        virtualIp = "10.0.10.1/24";
        vrrpPasswordFile = "/run/secrets/vrrp-password";
        unicastPeers = [ "10.0.10.3" ];
        unicastSrcIp = "10.0.10.2";
        conntrackSync = {
          enable = true;
          interface = "eth3";
          localAddress = "10.99.0.1";
          peerAddress = "10.99.0.2";
        };
      };
    }
    ({ config, ... }:
      let
        pairJson = builtins.fromJSON config.environment.etc."router-ha/pair.json".text;
        fwRules = config.services.router-firewall.extraInputRules;
        keepalivedCfg = config.services.keepalived.vrrpInstances.router_ha or { };
        trackScripts = keepalivedCfg.trackScripts or [ ];
      in
      {
        assertions = [
          {
            assertion = pairJson.node_name == "router1"
              && pairJson.configured_role == "master"
              && pairJson.priority == 100
              && pairJson.peer_address == "10.99.0.2"
              && pairJson.pair_status_port == 9198
              && pairJson.conntrack_sync.enabled == true;
            message = "pair.json must expose non-secret HA pair metadata for routerctl ha --pair.";
          }
          {
            assertion = config.systemd.services ? router-ha-pair-status
              && config.systemd.services.router-ha-pair-status.environment.PAIR_STATUS_BIND == "10.99.0.1"
              && lib.hasInfix "10.99.0.2" config.systemd.services.router-ha-pair-status.environment.PAIR_STATUS_ALLOWED_PEERS
              && config.systemd.services.router-ha-pair-status.serviceConfig.TasksMax == 32
              && config.systemd.services.router-ha-pair-status.serviceConfig.MemoryMax == "128M";
            message = "router-ha-pair-status.service must bind to the sync/local interface, enforce peer allowlist, and set resource limits.";
          }
          {
            assertion = lib.hasInfix ''iifname "eth3" ip saddr 10.99.0.2 tcp dport 9198 accept'' fwRules;
            message = "router-firewall must restrict the HA pair status port to the configured peer address on the sync interface.";
          }
          {
            assertion = !(lib.any (lib.hasInfix "pair-status") trackScripts)
              && !(lib.any (lib.hasInfix "readiness") trackScripts);
            message = "Maintenance pair readiness must never feed keepalived VRRP election.";
          }
        ];
      })
  ];

  # Schema and mutation unit check for `evaluate_pair_readiness` in routerctl.py.
  router-ha-pair-readiness-schema = pkgs.runCommand "router-ha-pair-readiness-schema" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    python3 - ${routerctlSrc} <<'EOF'
    import importlib.util
    import sys

    spec = importlib.util.spec_from_file_location("routerctl", sys.argv[1])
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    def make_node(
        name,
        role,
        prio,
        ct_active=True,
        ct_ext=12,
        ct_int=12,
        ct_age=5,
        kea_state="hot-standby",
        kea_avail=True,
        dns_serial=42,
        dns_type="Primary",
        wan_pinned=False,
    ):
        return {
            "schema_version": 1,
            "node": name,
            "generation": f"/nix/store/aaa-{name}",
            "vrrp": {
                "available": True,
                "reason": None,
                "role": role,
                "role_since": 1795200000,
                "priority": 1 if wan_pinned else prio,
                "configured_priority": prio,
                "keepalived_active": True,
                "wan_health_pinned": wan_pinned,
            },
            "conntrack": {
                "available": ct_active,
                "reason": None if ct_active else "conntrackd.service is not active",
                "configured": True,
                "active": ct_active,
                "external_cache_entries": ct_ext if ct_active else None,
                "internal_cache_entries": ct_int if ct_active else None,
                "packets_sent": 10 if ct_active else None,
                "packets_recv": 10 if ct_active else None,
                "last_sync_age_seconds": ct_age if ct_active else None,
            },
            "kea_ha": {
                "available": kea_avail,
                "reason": None if kea_avail else "control socket missing",
                "state": kea_state if kea_avail else None,
                "scopes": ["router1"] if kea_avail else [],
                "unsent_update_count": 0 if kea_avail else None,
            },
            "dns": {
                "available": True,
                "reason": None,
                "zones": [
                    {
                        "name": "home.example",
                        "type": dns_type,
                        "disabled": False,
                        "soa_serial": dns_serial,
                        "sync_failed": False,
                        "notify_failed": False,
                        "expired": False,
                    }
                ],
            },
        }

    master = make_node("router1", "master", 100, dns_type="Primary")
    backup = make_node("router2", "backup", 90, dns_type="Secondary")

    ok = mod.evaluate_pair_readiness(master, backup, True)
    assert ok["schema_version"] == 1
    assert ok["ready"] is True, ok
    assert ok["reasons"] == []
    assert ok["peer_reachable"] is True

    # Mutation 1: conntrackd stopped on BACKUP -> conntrack_stale
    ct_down = mod.evaluate_pair_readiness(master, make_node("router2", "backup", 90, ct_active=False, dns_type="Secondary"), True)
    assert ct_down["ready"] is False
    assert "conntrack_stale" in ct_down["reasons"], ct_down

    # Mutation 2: Kea partner-down -> kea_partner_down
    kea_down = mod.evaluate_pair_readiness(
        make_node("router1", "master", 100, kea_state="partner-down", dns_type="Primary"),
        make_node("router2", "backup", 90, kea_avail=False, dns_type="Secondary"),
        True,
    )
    assert kea_down["ready"] is False
    assert "kea_partner_down" in kea_down["reasons"], kea_down

    # Mutation 3: DNS serial behind on BACKUP -> dns_lag
    dns_lag = mod.evaluate_pair_readiness(master, make_node("router2", "backup", 90, dns_serial=41, dns_type="Secondary"), True)
    assert dns_lag["ready"] is False
    assert "dns_lag" in dns_lag["reasons"], dns_lag

    # Mutation 4: peer unreachable -> peer_unreachable
    unreach = mod.evaluate_pair_readiness(master, {"available": False, "reason": "timeout"}, False)
    assert unreach["ready"] is False
    assert "peer_unreachable" in unreach["reasons"], unreach

    # Mutation 5: WAN health pinned -> wan_health_pinned
    pinned = mod.evaluate_pair_readiness(make_node("router1", "master", 100, wan_pinned=True), backup, True)
    assert pinned["ready"] is False
    assert "wan_health_pinned" in pinned["reasons"], pinned

    # Regression 1: long-running healthy pair (>300s since startup resync) with active cache stays ready
    long_running = mod.evaluate_pair_readiness(master, make_node("router2", "backup", 90, ct_age=3600, dns_type="Secondary"), True)
    assert long_running["ready"] is True, long_running

    # Regression 2: configured Kea/DNS both unavailable must NOT be skipped
    both_kea_down_m = make_node("router1", "master", 100, kea_avail=False, dns_type="Primary")
    both_kea_down_b = make_node("router2", "backup", 90, kea_avail=False, dns_type="Secondary")
    both_kea_down_m["kea_ha"]["configured"] = True
    both_kea_down_b["kea_ha"]["configured"] = True
    kea_both = mod.evaluate_pair_readiness(both_kea_down_m, both_kea_down_b, True)
    assert kea_both["ready"] is False and "kea_partner_down" in kea_both["reasons"], kea_both

    both_dns_down_m = make_node("router1", "master", 100, dns_type="Primary")
    both_dns_down_b = make_node("router2", "backup", 90, dns_type="Secondary")
    both_dns_down_m["dns"] = {"available": False, "configured": True, "reason": "bootstrap pending", "zones": []}
    both_dns_down_b["dns"] = {"available": False, "configured": True, "reason": "bootstrap pending", "zones": []}
    dns_both = mod.evaluate_pair_readiness(both_dns_down_m, both_dns_down_b, True)
    assert dns_both["ready"] is False and "dns_lag" in dns_both["reasons"], dns_both

    # Pair skew (router-bdw): visible in skew object, never blocks readiness.
    # Different per-node /run/current-system paths with the same shared
    # configuration_revision must NOT report generation skew.
    m_skew = make_node("router1", "master", 100, dns_type="Primary")
    b_skew = make_node("router2", "backup", 90, dns_type="Secondary")
    m_skew["policy_fingerprint"] = "a" * 64
    b_skew["policy_fingerprint"] = "a" * 64
    m_skew["generation"] = "/nix/store/aaa-router1"
    b_skew["generation"] = "/nix/store/bbb-router2"
    m_skew["configuration_revision"] = "rev-1"
    b_skew["configuration_revision"] = "rev-1"
    no_skew = mod.evaluate_pair_readiness(m_skew, b_skew, True)
    assert no_skew["ready"] is True
    assert no_skew["skew"]["detected"] is False
    assert no_skew["skew"]["generation_mismatch"] is False
    assert no_skew["skew"]["policy_mismatch"] is False
    assert no_skew["skew"]["local_generation"] == "/nix/store/aaa-router1"
    assert no_skew["skew"]["peer_generation"] == "/nix/store/bbb-router2"
    assert no_skew["skew"]["local_revision"] == "rev-1"
    assert no_skew["skew"]["peer_revision"] == "rev-1"

    b_skew["configuration_revision"] = "rev-2"
    b_skew["policy_fingerprint"] = "b" * 64
    with_skew = mod.evaluate_pair_readiness(m_skew, b_skew, True)
    assert with_skew["ready"] is True, f"intentional rolling skew must not block: {with_skew}"
    assert with_skew["reasons"] == []
    assert with_skew["skew"]["detected"] is True
    assert with_skew["skew"]["generation_mismatch"] is True
    assert with_skew["skew"]["policy_mismatch"] is True

    # Conntrackd stats parser checks
    i, e = mod.parse_conntrackd_cache_stats("cache:internal\tactive objects:\t\t 93\ncache:external\tactive objects:\t\t 3168\n")
    assert (i, e) == (93, 3168), (i, e)
    s, r = mod.parse_conntrackd_network_stats("  280 Pckts sent  5624 Pckts recv\n")
    assert (s, r) == (280, 5624), (s, r)
    print("router-ha-pair-readiness schema and mutation unit tests passed")
    EOF
    touch "$out"
  '';

  # Eval check (router-bdw): per-node fields leave policyFingerprint equal;
  # any forward-policy change alters it.
  router-ha-policy-fingerprint-eval =
    let
      mkNode =
        {
          hostName,
          role,
          priority,
          wanNic,
          lanNic,
          mgmtNic,
          lanIp,
          peerLanIp,
          syncLocalIp,
          syncPeerIp,
          keaRole,
          peerName,
          extraZonesPolicy ? [ ],
          lanToWan ? true,
          hairpinNatEnable ? false,
          macSecurityPolicy ? "alert",
          keaMaxResponseDelaySec ? 15,
        }:
        (lib.nixosSystem {
          system = pkgs.stdenv.hostPlatform.system;
          modules = [
            self.nixosModules.router-firewall
            self.nixosModules.router-security-hardened
            self.nixosModules.router-wireguard
            self.nixosModules.router-zones
            self.nixosModules.router-kea
            self.nixosModules.router-ha
            {
              nixpkgs.pkgs = pkgs;
              system.stateVersion = "25.05";
              networking.hostName = hostName;
              services.router-firewall = {
                enable = true;
                wanInterfaces = [ wanNic ];
                lanInterfaces = [ lanNic ];
                managementInterfaces = [ mgmtNic ];
                inherit lanToWan;
                hairpinNat.enable = hairpinNatEnable;
              };
              services.router-wireguard = {
                enable = true;
                interfaceName = "wg0";
                ips = [ "10.99.0.1/24" ];
                privateKeyFile = "/run/secrets/wg-key";
                routeToWan = true;
              };
              services.router-security-hardened = {
                enable = true;
                macSecurity = {
                  enable = true;
                  policy = macSecurityPolicy;
                  whitelists = {
                    ${lanNic} = [ "00:11:22:33:44:55" ];
                  };
                };
              };
              services.router-zones = {
                enable = true;
                zones = {
                  wan.interfaces = [ wanNic ];
                  lan.interfaces = [ lanNic ];
                  mgmt.interfaces = [ mgmtNic ];
                };
                policies = [
                  {
                    fromZone = "lan";
                    toZone = "wan";
                    action = "accept";
                  }
                ] ++ extraZonesPolicy;
              };
              services.router-kea = {
                enable = true;
                exporter.enable = false;
                dhcp4 = {
                  interfaces = [ lanNic ];
                  subnet = "10.0.10.0/24";
                  gatewayAddress = "10.0.10.1";
                  poolRanges = [
                    {
                      start = "10.0.10.100";
                      end = "10.0.10.199";
                    }
                  ];
                  ha = {
                    enable = true;
                    thisServerName = hostName;
                    inherit peerName;
                    mode = "hot-standby";
                    role = keaRole;
                    localAddress = lanIp;
                    peerAddress = peerLanIp;
                    maxResponseDelaySec = keaMaxResponseDelaySec;
                  };
                };
              };
              services.router-ha = {
                enable = true;
                inherit role priority;
                vrrpPasswordFile = "/run/secrets/vrrp";
                virtualIp = "10.0.10.1/24";
                vrrpInterface = lanNic;
                unicastSrcIp = lanIp;
                unicastPeers = [ peerLanIp ];
                conntrackSync = {
                  enable = true;
                  interface = mgmtNic;
                  localAddress = syncLocalIp;
                  peerAddress = syncPeerIp;
                };
              };
            }
          ];
        }).config.services.router-ha.policyFingerprint;

      fpA = mkNode {
        hostName = "elitedesk";
        role = "master";
        priority = 110;
        wanNic = "enp1s0f1np1";
        lanNic = "enp1s0f0np0";
        mgmtNic = "eno1";
        lanIp = "10.0.10.2";
        peerLanIp = "10.0.10.3";
        syncLocalIp = "192.168.100.2";
        syncPeerIp = "192.168.100.3";
        keaRole = "primary";
        peerName = "router";
      };

      fpB = mkNode {
        hostName = "router";
        role = "backup";
        priority = 100;
        wanNic = "enp6s17";
        lanNic = "enp6s16";
        mgmtNic = "ens18";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
        keaRole = "secondary";
        peerName = "elitedesk";
      };

      fpZoneForwardChanged = mkNode {
        hostName = "router";
        role = "backup";
        priority = 100;
        wanNic = "enp6s17";
        lanNic = "enp6s16";
        mgmtNic = "ens18";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
        keaRole = "secondary";
        peerName = "elitedesk";
        extraZonesPolicy = [
          {
            fromZone = "mgmt";
            toZone = "wan";
            action = "drop";
          }
        ];
      };

      fpFirewallForwardChanged = mkNode {
        hostName = "router";
        role = "backup";
        priority = 100;
        wanNic = "enp6s17";
        lanNic = "enp6s16";
        mgmtNic = "ens18";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
        keaRole = "secondary";
        peerName = "elitedesk";
        lanToWan = false;
      };

      fpHairpinChanged = mkNode {
        hostName = "router";
        role = "backup";
        priority = 100;
        wanNic = "enp6s17";
        lanNic = "enp6s16";
        mgmtNic = "ens18";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
        keaRole = "secondary";
        peerName = "elitedesk";
        hairpinNatEnable = true;
      };

      fpMacPolicyChanged = mkNode {
        hostName = "router";
        role = "backup";
        priority = 100;
        wanNic = "enp6s17";
        lanNic = "enp6s16";
        mgmtNic = "ens18";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
        keaRole = "secondary";
        peerName = "elitedesk";
        macSecurityPolicy = "enforce";
      };

      fpKeaTakeoverChanged = mkNode {
        hostName = "router";
        role = "backup";
        priority = 100;
        wanNic = "enp6s17";
        lanNic = "enp6s16";
        mgmtNic = "ens18";
        lanIp = "10.0.10.3";
        peerLanIp = "10.0.10.2";
        syncLocalIp = "192.168.100.3";
        syncPeerIp = "192.168.100.2";
        keaRole = "secondary";
        peerName = "elitedesk";
        keaMaxResponseDelaySec = 30;
      };
    in
    assert builtins.stringLength fpA == 64;
    assert fpA == fpB;
    assert fpZoneForwardChanged != fpA;
    assert fpFirewallForwardChanged != fpA;
    assert fpHairpinChanged != fpA;
    assert fpMacPolicyChanged != fpA;
    assert fpKeaTakeoverChanged != fpA;
    pkgs.runCommand "router-ha-policy-fingerprint-eval" { } ''
      echo "fpA=${fpA}" > "$out"
    '';
}
