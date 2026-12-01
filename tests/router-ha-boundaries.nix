{
  self,
  lib,
  pkgs,
  nixpkgs,
  system,
  eval,
}:

let
  garpSystem =
    (nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        {
          networking.hostName = "router-check";
          system.stateVersion = "25.11";
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          boot.loader.grub.devices = [ "nodev" ];
        }
        self.nixosModules.router-ha
        {
          services.router-ha = {
            enable = true;
            role = "master";
            virtualIp = "10.10.10.1/16";
            vrrpInterface = "eth9";
            vrrpPasswordFile = "/run/keys/vrrp-password";
            preemptDelay = 60;
            garp = {
              masterDelay = 0;
              masterRepeat = 3;
              lowerPrioDelay = 2;
              lowerPrioRepeat = 2;
              masterRefresh = 60;
              masterRefreshRepeat = 2;
            };
          };
        }
      ];
    }).config;
  # WHY: with vrrpPasswordFile, ExecStart reads the rendered /run copy; the
  # store keepalived.conf (password still a $VAR) is named in ExecStartPre.
  keepalivedPreStart = builtins.head garpSystem.systemd.services.keepalived.serviceConfig.ExecStartPre;
  carrierLossCheck =
    name: extra: expect:
    eval.mkNixosEvalCheck name [
      self.nixosModules.router-networking
      self.nixosModules.router-ha
      {
        services.router-networking = {
          enable = true;
          wan = {
            device = "wan0";
            mode = "dhcp";
          };
          routedInterfaces.lan = {
            device = "lan0";
            ipv4Address = "10.10.10.2/24";
          };
        };
        services.router-ha = {
          enable = true;
          role = "master";
          virtualIp = "10.10.10.1/24";
          vrrpInterface = "lan0";
          vrrpPasswordFile = "/run/keys/vrrp-password";
          routerAdvertisements.mode = "vrrp-owner";
          wan = {
            enable = true;
            interface = "wan0";
            healthCheck.enable = true;
          };
          conntrackSync = {
            enable = true;
            interface = "mgmt0";
            localAddress = "192.168.100.2";
            peerAddress = "192.168.100.3";
          };
        };
      }
      extra
      ({ config, ... }:
        let
          v = config.systemd.network.networks.${config.services.router-ha.wan.network}.networkConfig.IgnoreCarrierLoss or null;
        in
        {
          assertions = [
            {
              assertion = expect v;
              message = "${name}: unexpected IgnoreCarrierLoss on the WAN network: ${builtins.toJSON v}";
            }
          ];
        })
    ];
  keaHaPair = extraHa: [
    self.nixosModules.router-ha
    self.nixosModules.router-kea
    self.nixosModules.router-firewall
    {
      services.router-ha = {
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "lan0";
        vrrpPasswordFile = "/run/keys/vrrp-password";
      } // extraHa;

      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "wan0" ];
        lanInterfaces = [ "lan0" ];
      };

      services.router-kea = {
        enable = true;
        dhcp4 = {
          interfaces = [ "lan0" ];
          subnet = "10.10.10.0/24";
          gatewayAddress = "10.10.10.1";
          poolRanges = [
            {
              start = "10.10.10.100";
              end = "10.10.10.199";
            }
          ];
          ha = {
            enable = true;
            thisServerName = "router-a";
            peerName = "router-b";
            role = "primary";
            localAddress = "10.10.10.2";
            peerAddress = "10.10.10.3";
          };
        };
      };
    }
  ];
in
{
  router-ha-kea-ha-eval = eval.mkNixosEvalCheck "router-ha-kea-ha" (
    keaHaPair { keaSync.enable = true; }
    ++ [
      ({ config, ... }:
        let
          inputRules = config.services.router-firewall.extraInputRules;
          haHook = lib.findFirst (h: h ? parameters) null config.services.kea.dhcp4.settings.hooks-libraries;
          peers = (builtins.head haHook.parameters.high-availability).peers;
        in
        {
          assertions = [
            {
              assertion = lib.hasInfix "ip saddr 10.10.10.3 tcp dport 8000 accept" inputRules;
              message = "the Kea HA port must be open to the peer address.";
            }
            {
              assertion =
                !(lib.elem 8000 config.services.router-firewall.trustedTcpPorts)
                && !(lib.hasInfix "Allow Kea HA sync" inputRules);
              message = "the Kea HA port must not be open to every client or interface.";
            }
            {
              assertion = map (p: p.url) peers == [ "http://10.10.10.2:8000/" "http://10.10.10.3:8000/" ];
              message = "Kea HA peer URLs must use the configured addresses.";
            }
            {
              assertion =
                let
                  ha = builtins.head haHook.parameters.high-availability;
                in
                ha.heartbeat-delay == 5000 && ha.max-response-delay == 15000 && ha.max-unacked-clients == 0;
              message = "Kea HA must default to a 5 s heartbeat and 15 s takeover.";
            }
            {
              assertion = lib.any (lib.hasInfix "keaSync is deprecated") config.warnings;
              message = "keaSync must warn that it is deprecated.";
            }
            {
              assertion =
                (builtins.head haHook.parameters.high-availability).mode == "load-balancing"
                && map (p: p.role) peers == [ "primary" "secondary" ];
              message = "Kea HA must default to load-balancing with primary and secondary peers.";
            }
          ];
        })
    ]
  );

  router-kea-ha-hot-standby-eval = eval.mkNixosEvalCheck "router-kea-ha-hot-standby" (
    keaHaPair { }
    ++ [
      { services.router-kea.dhcp4.ha.mode = "hot-standby"; }
      ({ config, ... }:
        let
          haHook = lib.findFirst (h: h ? parameters) null config.services.kea.dhcp4.settings.hooks-libraries;
          ha = builtins.head haHook.parameters.high-availability;
        in
        {
          assertions = [
            {
              assertion = ha.mode == "hot-standby" && map (p: p.role) ha.peers == [ "primary" "standby" ];
              message = "hot-standby mode must render Kea's primary and standby roles.";
            }
          ];
        })
    ]
  );

  router-kea-ha-hot-standby-backup-eval = eval.mkNixosEvalCheck "router-kea-ha-hot-standby-backup" (
    keaHaPair { }
    ++ [
      {
        services.router-kea.dhcp4.ha = {
          mode = "hot-standby";
          role = lib.mkForce "secondary";
        };
      }
      ({ config, ... }:
        let
          haHook = lib.findFirst (h: h ? parameters) null config.services.kea.dhcp4.settings.hooks-libraries;
          ha = builtins.head haHook.parameters.high-availability;
        in
        {
          assertions = [
            {
              assertion = map (p: p.role) ha.peers == [ "standby" "primary" ];
              message = "a hot-standby secondary must render itself as standby and its peer as primary.";
            }
          ];
        })
    ]
  );

  router-kea-ha-timing-fails-eval = eval.mkNixosEvalFailureCheck "router-kea-ha-timing" (
    keaHaPair { }
    ++ [
      {
        services.router-kea.dhcp4.ha = {
          heartbeatDelaySec = 20;
          maxResponseDelaySec = 15;
        };
      }
    ]
  );

  router-ha-kea-ha-single-active-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-ha-single-active" (
    keaHaPair { singleActiveUnits = [ "kea-dhcp4-server.service" ]; }
  );

  router-ha-ntp-boundary-docs-eval = eval.mkNixosEvalCheck "router-ha-ntp-boundary-docs" [
    self.nixosModules.router-ha
    self.nixosModules.router-ntp
    self.nixosModules.router-firewall
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
      };

      services.router-ntp = {
        enable = true;
        lanSubnets = [ "10.10.0.0/16" ];
      };

      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "ens17" ];
        lanInterfaces = [ "ens18" ];
      };
    }
    ({ config, ... }:
      let
        ownershipDoc = builtins.readFile ../docs/router-ha-ownership.md;
      in
      {
        assertions = [
          {
            assertion = config.services.chrony.enable;
            message = "router-ntp should still enable chrony under router-ha.";
          }
          {
            assertion = !(lib.strings.hasInfix "chrony" config.services.keepalived.vrrpInstances.main.extraConfig);
            message = "router-ha should not inject Chrony ownership hooks by default.";
          }
          {
            assertion = builtins.elem 123 (config.services.router-firewall.trustedUdpPorts or [ ]);
            message = "router-ntp should keep opening trusted UDP 123 even when router-ha is enabled.";
          }
          {
            assertion =
              lib.strings.hasInfix "typed `router-ha` adapter for NTP" ownershipDoc
              && lib.strings.hasInfix "Expected policy owner" ownershipDoc;
            message = "router-ha ownership docs should explicitly record the NTP non-support stance.";
          }
        ];
      })
  ];

  router-ha-preempt-delay-eval = eval.mkNixosEvalCheck "router-ha-preempt-delay" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        priority = 110;
        preemptDelay = 300;
      };
    }
    ({ config, ... }:
      let
        instance = config.services.keepalived.vrrpInstances.main;
      in
      {
        assertions = [
          {
            assertion = instance.state == "BACKUP";
            message = "router-ha with preemptDelay must start as BACKUP even for role = master (keepalived ignores preempt_delay on MASTER).";
          }
          {
            assertion = lib.strings.hasInfix "preempt_delay 300" instance.extraConfig;
            message = "router-ha should render preempt_delay from preemptDelay.";
          }
          {
            assertion =
              let
                svc = config.systemd.services.keepalived.serviceConfig;
              in
              config.services.router-ha.peerWaitSec == 60
              && lib.hasInfix "router-ha-peer-wait" (lib.last svc.ExecStartPre)
              && lib.hasPrefix "+" (lib.last svc.ExecStartPre)
              && svc.TimeoutStartSec == 90;
            message = "preemptDelay must gate keepalived's start on hearing the peer (peerWaitSec 60, privileged, last ExecStartPre).";
          }
        ];
      })
  ];

  router-ha-preempt-default-eval = eval.mkNixosEvalCheck "router-ha-preempt-default" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
      };
    }
    ({ config, ... }:
      let
        instance = config.services.keepalived.vrrpInstances.main;
      in
      {
        assertions = [
          {
            assertion =
              instance.state == "MASTER"
              && !(lib.strings.hasInfix "preempt_delay" instance.extraConfig)
              && !(lib.strings.hasInfix "garp_" instance.extraConfig);
            message = "router-ha without preemptDelay or garp must keep the role-based MASTER start and render neither (backwards compatible).";
          }
          {
            assertion = config.services.router-ha.peerWaitSec == 0
              && !(lib.any (lib.hasInfix "router-ha-peer-wait") (config.systemd.services.keepalived.serviceConfig.ExecStartPre or [ ]));
            message = "router-ha without preemptDelay must not wait for a peer (backwards compatible).";
          }
        ];
      })
  ];

  router-ha-unicast-peers-eval = eval.mkNixosEvalCheck "router-ha-unicast-peers" [
    self.nixosModules.router-ha
    self.nixosModules.router-firewall
    {
      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "wan0" ];
        lanInterfaces = [ "ens18" ];
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastPeers = [ "10.10.10.3" ];
        unicastSrcIp = "10.10.10.2";
      };
    }
    ({ config, ... }:
      let
        instance = config.services.keepalived.vrrpInstances.main;
      in
      {
        assertions = [
          {
            assertion = instance.unicastPeers == [ "10.10.10.3" ] && instance.unicastSrcIp == "10.10.10.2";
            message = "router-ha should pass unicastPeers and unicastSrcIp to the keepalived instance.";
          }
          {
            assertion = lib.hasInfix "meta l4proto vrrp accept" config.services.router-firewall.extraInputRules;
            message = "router-ha must accept VRRP in both families (IPv6 VRRP is not 'ip protocol').";
          }
        ];
      })
  ];

  router-ha-unicast-cidr-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-cidr" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastPeers = [ "10.10.10.3/16" ];
      };
    }
  ];

  router-ha-unicast-family-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-family" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastPeers = [ "fd00::3" ];
      };
    }
  ];

  router-ha-unicast-vip-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-vip" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastPeers = [ "10.10.10.1" ];
      };
    }
  ];

  router-ha-unicast-src-without-peers-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-src-without-peers" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastSrcIp = "10.10.10.2";
      };
    }
  ];

  router-ha-unicast-malformed-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-malformed" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastPeers = [ "10.10.10.300" ];
      };
    }
  ];

  router-ha-unicast-leading-zero-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-leading-zero" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        unicastPeers = [ "10.10.10.03" ];
      };
    }
  ];

  router-ha-unicast-ipv6-vip-spelling-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-ipv6-vip-spelling" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "fd00::1/64";
        vrrpInterface = "ens18";
        unicastPeers = [ "FD00:0:0:0:0:0:0:1" ];
        unicastSrcIp = "fd00::2";
      };
    }
  ];

  router-ha-unicast-ipv6-no-src-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-unicast-ipv6-no-src" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "fd00::1/64";
        vrrpInterface = "ens18";
        unicastPeers = [ "fd00::3" ];
      };
    }
  ];

  router-ha-unicast-ipv6-eval = eval.mkNixosEvalCheck "router-ha-unicast-ipv6" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "fd00::1/64";
        vrrpInterface = "ens18";
        unicastPeers = [ "fd00::3" ];
        unicastSrcIp = "fd00::2";
      };
    }
  ];

  router-ha-conntrack-sync-eval = eval.mkNixosEvalCheck "router-ha-conntrack-sync" [
    self.nixosModules.router-ha
    self.nixosModules.router-firewall
    {
      services.router-firewall = {
        enable = true;
        wanInterfaces = [ "wan0" ];
        lanInterfaces = [ "ens18" ];
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        conntrackSync = {
          enable = true;
          interface = "eno1";
          localAddress = "192.168.100.2";
          peerAddress = "192.168.100.3";
        };
      };
    }
    ({ config, ... }:
      let
        ka = config.systemd.services.keepalived;
        ct = config.systemd.services.conntrackd;
      in
      {
        assertions = [
          {
            assertion = lib.hasInfix "/bin/conntrackd -C " ct.serviceConfig.ExecStart
              && builtins.elem "conntrackd.service" ka.after
              && builtins.elem "conntrackd.service" ka.wants;
            message = "conntrackSync must run conntrackd and start keepalived after it (MASTER commits through its socket).";
          }
          {
            assertion = config.boot.kernel.sysctl."net.netfilter.nf_conntrack_tcp_be_liberal" == 1
              && builtins.elem "nf_conntrack" config.boot.kernelModules;
            message = "conntrackSync must enable liberal TCP tracking and load nf_conntrack at boot so the sysctl applies.";
          }
          {
            assertion = builtins.elem "conntrackd.service" config.systemd.services.conntrackd-resync.wantedBy
              && builtins.elem "conntrackd.service" config.systemd.services.conntrackd-resync.bindsTo;
            message = "conntrackSync must repeat the startup resync request after every conntrackd start.";
          }
          {
            assertion = config.environment.etc ? "conntrackd/conntrackd.conf";
            message = "conntrackSync must install the config at conntrackd's default path for operators.";
          }
          {
            assertion = lib.hasInfix ''iifname "eno1" ip saddr 192.168.100.3 udp dport 3780 accept'' config.services.router-firewall.extraInputRules;
            message = "conntrackSync must open the sync port to the peer only, on the sync interface.";
          }
        ];
      })
  ];

  router-ha-conntrack-sync-same-address-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-conntrack-sync-same-address" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        conntrackSync = { enable = true; interface = "eno1"; localAddress = "192.168.100.2"; peerAddress = "192.168.100.2"; };
      };
    }
  ];

  router-ha-conntrack-sync-cidr-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-conntrack-sync-cidr" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        conntrackSync = { enable = true; interface = "eno1"; localAddress = "192.168.100.2/24"; peerAddress = "192.168.100.3"; };
      };
    }
  ];

  router-ha-conntrack-sync-ipv6-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-conntrack-sync-ipv6" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        conntrackSync = { enable = true; interface = "eno1"; localAddress = "fd00::2"; peerAddress = "fd00::3"; };
      };
    }
  ];

  router-ha-conntrack-sync-octet-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-conntrack-sync-octet" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        conntrackSync = { enable = true; interface = "eno1"; localAddress = "999.168.100.2"; peerAddress = "192.168.100.3"; };
      };
    }
  ];

  # WHY: with conntrackSync and the WAN health check, the WAN keeps its
  # address through carrier loss for the check's detection time + 10 s.
  router-ha-carrier-loss-default-eval = carrierLossCheck "router-ha-carrier-loss-default" { } (v: v == "13s");
  router-ha-carrier-loss-timing-eval = carrierLossCheck "router-ha-carrier-loss-timing" {
    services.router-ha.wan.healthCheck = {
      interval = 2;
      failures = 4;
    };
  } (v: v == "18s");
  router-ha-carrier-loss-no-sync-eval = carrierLossCheck "router-ha-carrier-loss-no-sync" {
    services.router-ha.conntrackSync.enable = lib.mkForce false;
  } (v: v == null);
  router-ha-carrier-loss-no-health-eval = carrierLossCheck "router-ha-carrier-loss-no-health" {
    services.router-ha.wan.healthCheck.enable = lib.mkForce false;
  } (v: v == null);
  router-ha-carrier-loss-override-eval = carrierLossCheck "router-ha-carrier-loss-override" {
    systemd.network.networks."10-router-wan-primary".networkConfig.IgnoreCarrierLoss = "5s";
  } (v: v == "5s");

  router-ha-garp-eval = eval.mkNixosEvalCheck "router-ha-garp" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/16";
        vrrpInterface = "ens18";
        vrrpPasswordFile = "/run/keys/vrrp-password";
        garp = {
          masterDelay = 0;
          masterRepeat = 3;
          masterRefresh = 60;
          masterRefreshRepeat = 2;
        };
      };
    }
    ({ config, ... }:
      let
        conf = config.services.keepalived.vrrpInstances.main.extraConfig;
      in
      {
        assertions = [
          {
            assertion =
              lib.all (line: lib.strings.hasInfix line conf) [
                "garp_master_delay 0"
                "garp_master_repeat 3"
                "garp_master_refresh 60"
                "garp_master_refresh_repeat 2"
              ];
            message = "router-ha should render the set GARP options, including an explicit 0.";
          }
          {
            assertion = !(lib.strings.hasInfix "garp_lower_prio" conf);
            message = "unset GARP options must be left to keepalived's defaults.";
          }
        ];
      })
  ];

  # WHY: keepalived logs unknown or malformed keywords and carries on, so
  # run its own parser instead of trusting the rendered text.
  # GOTCHA: the build sandbox has no NIC, so the interface errors (and the
  # exit code they cause) are expected; any other message fails.
  router-ha-keepalived-config-test =
    pkgs.runCommand "router-ha-keepalived-config-test" { } ''
      conf=$(grep -o '/nix/store/[^" ]*keepalived.conf' ${keepalivedPreStart} | head -n1)
      for kw in garp_master_delay garp_master_repeat garp_lower_prio_delay garp_lower_prio_repeat garp_master_refresh garp_master_refresh_repeat preempt_delay; do
        grep -q "^ *$kw " "$conf" || { echo "missing $kw in $conf" >&2; exit 1; }
      done
      ${pkgs.keepalived}/bin/keepalived --config-test="$PWD/test.log" -f "$conf" -l 2> stderr || true
      cat test.log stderr > all.log
      if grep -vE "interface eth9 for vrrp_instance main doesn't exist|Non-existent interface specified|Truncating auth_pass" all.log | grep -q .; then
        echo "unexpected keepalived config messages:" >&2
        cat all.log >&2
        exit 1
      fi
      touch "$out"
    '';

  router-ha-wan-network-auto-eval = eval.mkNixosEvalCheck "router-ha-wan-network-auto" [
    self.nixosModules.router-networking
    self.nixosModules.router-ha
    {
      services.router-networking = {
        enable = true;
        wan.device = "eth0";
        wans.backup.device = "eth1";
        routedInterfaces.lan = {
          device = "eth2";
          ipv4Address = "10.10.10.2/24";
        };
      };
      services.router-ha = {
        enable = true;
        role = "backup";
        vrrpPasswordFile = "/run/keys/vrrp-password";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        routerAdvertisements.mode = "vrrp-owner";
        wan = {
          enable = true;
          interface = "eth1";
        };
      };
    }
    ({ config, ... }:
      let
        nets = config.systemd.network.networks;
      in
      {
        assertions = [
          {
            assertion = config.services.router-ha.wan.network == "10-router-wan-backup";
            message = "router-ha should detect the router-networking WAN whose device is wan.interface.";
          }
          {
            assertion = nets."10-router-wan-backup".linkConfig.ActivationPolicy == "manual";
            message = "the HA-managed WAN must use ActivationPolicy=manual so only VRRP raises it.";
          }
          {
            assertion = !(nets."10-router-wan-primary".linkConfig ? ActivationPolicy);
            message = "router-ha must not touch WANs it does not manage.";
          }
        ];
      })
  ];

  router-ha-wan-network-typo-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-network-typo" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "yes";
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wna";
        };
      };
    }
  ];

  router-ha-wan-network-mac-conflict-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-network-mac-conflict" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "yes";
        linkConfig.MACAddress = "02:00:00:00:00:01";
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          clonedMac = "02:00:00:00:00:b0";
        };
      };
    }
  ];

  router-ha-wan-network-missing-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-network-missing" [
    self.nixosModules.router-ha
    {
      services.router-ha = {
        enable = true;
        role = "master";
        vrrpPasswordFile = "/run/keys/vrrp-password";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
        };
      };
    }
  ];
  router-ha-wan-health-eval = eval.mkNixosEvalCheck "router-ha-wan-health" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "yes";
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        preemptDelay = 300;
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          healthCheck = {
            enable = true;
            targets = [ "192.0.2.1" "2001:db8::1" ];
          };
        };
      };
    }
    ({ config, ... }:
      let
        ka = config.services.keepalived;
        instance = ka.vrrpInstances.main;
      in
      {
        assertions = [
          {
            assertion = lib.elem "router_ha_wan_health" instance.trackScripts
              && lib.elem "router_ha_wan_pin" instance.trackScripts;
            message = "router-ha wan.healthCheck must track both the health (yield) and pin scripts.";
          }
          {
            # INVARIANT: weight 0 makes a failed check FAULT the instance,
            # which is what bypasses the peer's preempt_delay.
            assertion = ka.vrrpScripts.router_ha_wan_health.weight == 0 && ka.vrrpScripts.router_ha_wan_pin.weight == -253;
            message = "router_ha_wan_health must use weight 0 (FAULT) and router_ha_wan_pin weight -253 (priority 1).";
          }
          {
            assertion = lib.strings.hasInfix "-W 0.500" (builtins.readFile ka.vrrpScripts.router_ha_wan_health.script);
            message = "router_ha_wan_health must probe targets with the fractional timeoutMs.";
          }
        ];
      })
  ];

  router-ha-wan-health-default-off-eval = eval.mkNixosEvalCheck "router-ha-wan-health-default-off" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan".matchConfig.Name = "eth1";
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
        };
      };
    }
    ({ config, ... }: {
      assertions = [
        {
          assertion =
            !(lib.elem "router_ha_wan_health" config.services.keepalived.vrrpInstances.main.trackScripts)
            && !(lib.elem "router_ha_wan_pin" config.services.keepalived.vrrpInstances.main.trackScripts)
            && !(config.services.keepalived.vrrpScripts ? router_ha_wan_health)
            && !(config.services.keepalived.vrrpScripts ? router_ha_wan_pin);
          message = "router-ha must not add WAN health tracking unless wan.healthCheck.enable is set.";
        }
      ];
    })
  ];

  router-ha-wan-health-timeout-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-health-timeout" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan".matchConfig.Name = "eth1";
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          healthCheck = {
            enable = true;
            interval = 1;
            timeoutMs = 1000;
          };
        };
      };
    }
  ];

  # The old 800 ms default left too little of a 1 s interval for the
  # script's own start-up; keepalived skipped runs on loaded hosts.
  router-ha-wan-health-no-headroom-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-health-no-headroom" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "yes";
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          healthCheck = {
            enable = true;
            interval = 1;
            timeoutMs = 800;
          };
        };
      };
    }
  ];

  router-ha-wan-health-owner-priority-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-health-owner-priority" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan".matchConfig.Name = "eth1";
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "master";
        priority = 255;
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          healthCheck.enable = true;
        };
      };
    }
  ];

  router-ha-wan-shared-dhcp-identity-eval = eval.mkNixosEvalCheck "router-ha-wan-shared-dhcp-identity" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "yes";
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "backup";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          clonedMac = "02:00:00:00:00:B0";
        };
      };
    }
    ({ config, ... }:
      let
        net = config.systemd.network.networks."10-wan";
        want = {
          DUIDType = "link-layer";
          DUIDRawData = "00:01:02:00:00:00:00:b0";
          IAID = 176;
        };
      in
      {
        assertions = [
          {
            assertion = lib.all (k: net.dhcpV4Config.${k} == want.${k} && net.dhcpV6Config.${k} == want.${k}) (lib.attrNames want);
            message = "router-ha with clonedMac must give DHCPv4 and DHCPv6 a DUID-LL from the cloned MAC and an IAID from its last four bytes, identical on both nodes.";
          }
          {
            assertion = net.networkConfig.IPv6DuplicateAddressDetection == 0;
            message = "router-ha with clonedMac must disable DAD on the WAN (the old master briefly holds the same link-local address).";
          }
          {
            assertion = net.dhcpV4Config.SendRelease == false && net.dhcpV6Config.SendRelease == false;
            message = "router-ha must stop the WAN DHCP clients releasing their leases when networkd reconfigures the link.";
          }
        ];
      })
  ];

  # A consumer may keep the DUID-EN its ISP already knows (the homelab does),
  # so a DHCP identity set on the WAN network must win over sharedDhcpIdentity.
  router-ha-wan-own-dhcp-identity-wins-eval = eval.mkNixosEvalCheck "router-ha-wan-own-dhcp-identity-wins" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan" = {
        matchConfig.Name = "eth1";
        networkConfig.DHCP = "yes";
        dhcpV4Config = {
          DUIDType = "vendor";
          DUIDRawData = "00:00:ab:11:05:d7:c4:8d:af:eb:0b:c9";
          IAID = 227970921;
        };
        dhcpV6Config.SendRelease = true;
      };
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "backup";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          clonedMac = "02:00:00:00:00:B0";
        };
      };
    }
    ({ config, ... }:
      let
        v4 = config.systemd.network.networks."10-wan".dhcpV4Config;
        v6 = config.systemd.network.networks."10-wan".dhcpV6Config;
      in
      {
        assertions = [
          {
            assertion =
              v4.DUIDType == "vendor"
              && v4.DUIDRawData == "00:00:ab:11:05:d7:c4:8d:af:eb:0b:c9"
              && v4.IAID == 227970921;
            message = "a DHCP identity set on the WAN network must win over sharedDhcpIdentity.";
          }
          {
            assertion = v6.SendRelease == true && v4.SendRelease == false;
            message = "an explicit SendRelease on the WAN network must win over router-ha's default.";
          }
        ];
      })
  ];

  router-ha-wan-no-clone-keeps-dhcp-identity-eval = eval.mkNixosEvalCheck "router-ha-wan-no-clone-keeps-dhcp-identity" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan".matchConfig.Name = "eth1";
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "backup";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
        };
      };
    }
    ({ config, ... }:
      let
        net = config.systemd.network.networks."10-wan";
      in
      {
        assertions = [
          {
            assertion = !(net.dhcpV6Config ? DUIDType) && !(net.networkConfig ? IPv6DuplicateAddressDetection);
            message = "router-ha without clonedMac must leave the WAN's DHCP identity and DAD alone.";
          }
        ];
      })
  ];

  router-ha-wan-shared-dhcp-identity-needs-mac-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-wan-shared-dhcp-identity-needs-mac" [
    self.nixosModules.router-ha
    {
      systemd.network.networks."10-wan".matchConfig.Name = "eth1";
      services.router-ha = {
        vrrpPasswordFile = "/run/keys/vrrp-password";
        enable = true;
        role = "backup";
        virtualIp = "10.10.10.1/24";
        vrrpInterface = "eth2";
        wan = {
          enable = true;
          interface = "eth1";
          network = "10-wan";
          sharedDhcpIdentity = true;
        };
      };
    }
  ];
}
