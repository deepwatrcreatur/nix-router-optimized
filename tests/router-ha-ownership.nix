{
  self,
  lib,
  eval,
}:

# Typed VRRP ownership for RAs, DDNS (inadyn and Kea D2) and UPnP: what each
# option renders, and which unowned combinations fail evaluation.
let
  pair =
    {
      ha ? { },
      extra ? { },
    }:
    [
      self.nixosModules.router-networking
      self.nixosModules.router-ha
      self.nixosModules.router-ddns
      self.nixosModules.router-upnp
      self.nixosModules.router-kea
      (lib.recursiveUpdate {
        services.router-networking = {
          enable = true;
          wan.device = "wan0";
          routedInterfaces.lan = {
            device = "lan0";
            ipv4Address = "10.10.10.2/24";
          };
        };
        services.router-ha = lib.recursiveUpdate {
          enable = true;
          role = "master";
          vrrpPasswordFile = "/run/keys/vrrp-password";
          virtualIp = "10.10.10.1/24";
          vrrpInterface = "lan0";
        } ha;
      } extra)
    ];

  ddns = {
    services.router-ddns = {
      enable = true;
      cloudflare = {
        zoneName = "example.net";
        labels = [ "home" ];
        apiTokenFile = "/run/keys/cloudflare";
      };
    };
  };

  upnp.services.router-upnp = {
    enable = true;
    internalIPs = [ "lan0" ];
  };

  kea = d2: {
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
      };
      ddns = lib.recursiveUpdate {
        enable = true;
        tsigKeyFile = "/run/keys/kea-ddns";
        forwardZone = "example.net";
      } d2;
    };
  };

  keaHa = {
    services.router-kea.dhcp4.ha = {
      enable = true;
      thisServerName = "router-a";
      peerName = "router-b";
      role = "primary";
      localAddress = "10.10.10.2";
      peerAddress = "10.10.10.3";
    };
  };

  raOwner.routerAdvertisements.mode = "vrrp-owner";

  # Technitium on the same host; listenEndPoints needs a token source.
  technitium = endPoints: [
    self.nixosModules.router-technitium
    {
      options.age.secrets = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule { options.path = lib.mkOption { type = lib.types.str; }; });
        default = { };
      };
    }
    {
      age.secrets.technitium-admin-password.path = "/run/agenix/technitium-admin-password";
      services.router-technitium = {
        enable = true;
        bootstrapPasswordSecretName = "technitium-admin-password";
        listenEndPoints = endPoints;
      };
    }
  ];

  # A consumer unit of each type that masterOnlyUnits accepts, all started at
  # boot as their modules would.
  masterOnlyFixture = { pkgs, ... }: {
    systemd.services.ha-owned = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
    };
    systemd.sockets.ha-owned = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/run/ha-owned.sock" ];
    };
    systemd.timers.ha-owned-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig.OnCalendar = "hourly";
    };
    systemd.services.ha-owned-refresh.script = "true";
  };
  masterOnly = units: pair { ha = raOwner // { masterOnlyUnits = units; }; } ++ [ masterOnlyFixture ];

  check = name: modules: assertions: eval.mkNixosEvalCheck name (modules ++ [ ({ config, ... }: { assertions = assertions config; }) ]);
in
{
  router-ha-ownership-eval =
    check "router-ha-ownership"
      (pair {
        ha = raOwner;
        extra = lib.foldl' lib.recursiveUpdate { } [
          ddns
          upnp
          (kea { ha.mode = "single-active"; })
          {
            services.router-ddns.ha.singleActiveOwner = true;
            services.router-upnp.ha.singleActiveOwner = true;
          }
        ];
      })
      (
        config:
        let
          units = config.services.router-ha.singleActiveUnits;
          svc = config.systemd.services;
        in
        [
          {
            assertion = config.services.router-ha.vrrpNetwork == "20-router-lan"
              && config.systemd.network.networks."20-router-lan".networkConfig.KeepConfiguration == "static";
            message = "the VRRP network must keep the VIP across networkd reconfigures (KeepConfiguration=static).";
          }
          {
            assertion =
              let
                lan = config.systemd.network.networks."20-router-lan";
              in
              lan.networkConfig.IPv6SendRA == true && lan.ipv6SendRAConfig.RouterLifetimeSec == 0;
            message = "vrrp-owner must keep RAs on with router lifetime 0 in the static LAN config.";
          }
          {
            assertion =
              let
                start = svc.router-ha-ra-owner.serviceConfig.ExecStart.text;
                stop = svc.router-ha-ra-owner.serviceConfig.ExecStop.text;
                before = a: b: text: lib.hasInfix a text && lib.hasInfix b text
                  && lib.stringLength (lib.head (lib.splitString a text)) < lib.stringLength (lib.head (lib.splitString b text));
              in
              before "link show dev lan0" "ip -6 addr replace fe80::1/64 dev \"$ifname\" nodad" start
              && before "ip -6 addr replace fe80::1/64 dev \"$ifname\" nodad" "networkctl reload" start
              && before "ip -6 addr del fe80::1/64 dev lan0" "networkctl reload" stop
              && lib.hasInfix "conf/$ifname/ndisc_notify" start
              && lib.hasInfix "Address=%s/64\\nDuplicateAddressDetection=none" start;
            message = "the MASTER must hold the virtual link-local before advertising and drop it before its final RA.";
          }
          {
            assertion = lib.all (u: lib.elem u units) [
              "router-ddns-ha-owner.service"
              "router-ha-ra-owner.service"
              "inadyn.timer"
              "inadyn.service"
              "miniupnpd.service"
              "kea-dhcp-ddns-server.service"
            ];
            message = "typed owners must register their units with router-ha (got ${toString units}).";
          }
          {
            assertion =
              config.systemd.timers.inadyn.wantedBy == [ ]
              && svc.inadyn.wantedBy == [ ]
              && svc.miniupnpd.wantedBy == [ ]
              && svc.kea-dhcp-ddns-server.wantedBy == [ ];
            message = "single-active units must not start at boot.";
          }
          {
            assertion = lib.elem "router-ddns-ha-owner.service" svc.inadyn.after;
            message = "inadyn must run after the promotion cache reset.";
          }
          {
            assertion = svc.kea-dhcp4-server.wantedBy != [ ];
            message = "D2 ownership must leave kea-dhcp4-server alone.";
          }
          {
            assertion =
              let
                scripts = config.services.router-ha.transitionScripts;
                # GOTCHA: hasInfix builds a regex, which may not carry store-path context.
                plain = builtins.unsafeDiscardStringContext;
                reader = builtins.readFile scripts.reader;
              in
              lib.hasInfix (plain "vrrp_notify_fifo_script \"${scripts.reader}\"") (plain config.services.keepalived.extraGlobalDefs)
              && lib.all (state: lib.hasInfix (plain "${state}) ${scripts.${lib.toLower state}} </dev/null") reader) [ "MASTER" "BACKUP" "FAULT" ]
              && !(lib.hasInfix "notify_master" config.services.keepalived.vrrpInstances.main.extraConfig);
            message = "owned units need the ordered notify FIFO reader, not concurrent notify_* scripts.";
          }
          {
            assertion = config.warnings == [ ] || lib.all (w: !(lib.hasInfix "singleActiveUnits" w)) config.warnings;
            message = "typed ownership must not warn about hand-listed units.";
          }
        ]
      );

  # Builds keepalived's config (every notify and transition script) and the
  # router-ha units with most features on, so their shellcheck runs in CI.
  router-ha-scripts-build = eval.mkNixosUnitsBuildCheck "router-ha-scripts" [
    "keepalived"
    "router-ha"
    "conntrackd"
    "inadyn"
    "miniupnpd"
    "router-ddns"
  ] ([ self.nixosModules.router-bgp ] ++ pair {
    ha = {
      unicastPeers = [ "10.10.10.3" ];
      peerWaitSec = 60;
      routerAdvertisements.mode = "vrrp-owner";
      wan = {
        enable = true;
        interface = "wan0";
        clonedMac = "02:00:00:00:00:01";
        # One target: the probe loop is a single-item loop (SC2043), which
        # must not fail the build.
        healthCheck = {
          enable = true;
          targets = [ "1.1.1.1" ];
        };
      };
      conntrackSync = {
        enable = true;
        interface = "lan0";
        localAddress = "10.10.10.2";
        peerAddress = "10.10.10.3";
      };
      singleActiveUnits = [ "example-owned.service" ];
    };
    extra = lib.recursiveUpdate (lib.recursiveUpdate ddns upnp) {
      services.router-ddns.ha.singleActiveOwner = true;
      services.router-upnp.ha.singleActiveOwner = true;
      services.router-bgp = {
        enable = true;
        asn = 65001;
        neighbors."10.10.10.9".remoteAs = 65002;
        ha.singleActiveOwner = true;
      };
      systemd.services.example-owned.script = "true";
    };
  });

  router-ha-ra-unset-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-unset" (pair { });

  router-ha-ra-unknown-network-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-unknown-network" (pair {
    ha.routerAdvertisements = {
      mode = "vrrp-owner";
      networks = [ "20-router-lna" ];
    };
  });

  router-ha-vrrp-network-mismatch-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-vrrp-network-mismatch" (pair {
    ha = raOwner // { vrrpNetwork = "20-router-lna"; };
  });

  router-ha-ra-owner-needs-vrrp-network-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-owner-needs-vrrp-network" (pair {
    ha = raOwner // { vrrpNetwork = null; };
  });

  router-ha-ra-silent-network-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-silent-network" (
    pair {
      ha.routerAdvertisements = {
        mode = "vrrp-owner";
        networks = [ "20-router-lan" ];
      };
    }
    ++ [ { services.router-networking.routedInterfaces.lan.ipv6SendRA = false; } ]
  );

  router-ha-ra-custom-lifetime-eval = check "router-ha-ra-custom-lifetime" (pair {
    ha.routerAdvertisements = {
      mode = "vrrp-owner";
      masterRouterLifetimeSec."20-router-lan" = 600;
    };
  }) (config: [
    {
      assertion = lib.hasInfix "RouterLifetimeSec=%s\\n' 600 >" config.systemd.services.router-ha-ra-owner.serviceConfig.ExecStart.text;
      message = "masterRouterLifetimeSec must reach the MASTER drop-in.";
    }
  ]);

  router-ha-ra-own-link-local-eval = check "router-ha-ra-own-link-local" (pair {
    ha.routerAdvertisements = {
      mode = "vrrp-owner";
      virtualLinkLocal = null;
    };
  }) (config: [
    {
      assertion = !(lib.hasInfix "fe80::" config.systemd.services.router-ha-ra-owner.serviceConfig.ExecStart.text);
      message = "virtualLinkLocal = null must advertise from the node's own link-local address.";
    }
  ]);

  router-ha-ra-virtual-link-local-glob-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-virtual-link-local-glob" (
    pair { ha = raOwner; }
    ++ [
      {
        systemd.network.networks."30-guest" = {
          matchConfig.Name = "guest*";
          networkConfig.IPv6SendRA = true;
        };
        services.router-ha.routerAdvertisements.networks = [ "20-router-lan" "30-guest" ];
      }
    ]
  );

  router-ha-ra-virtual-link-local-keep-no-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-virtual-link-local-keep-no" (
    pair { ha = raOwner; }
    ++ [
      {
        systemd.network.networks."30-guest" = {
          matchConfig.Name = "guest0";
          networkConfig = {
            IPv6SendRA = true;
            KeepConfiguration = "no";
          };
        };
        services.router-ha.routerAdvertisements.networks = [ "20-router-lan" "30-guest" ];
      }
    ]
  );

  router-ha-ra-virtual-link-local-malformed-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ra-virtual-link-local-malformed" (pair {
    ha.routerAdvertisements = {
      mode = "vrrp-owner";
      virtualLinkLocal = "fe80:::1";
    };
  });

  router-ha-vrrp-keep-configuration-no-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-vrrp-keep-configuration-no" (
    pair { ha = raOwner; }
    ++ [ { systemd.network.networks."20-router-lan".networkConfig.KeepConfiguration = lib.mkForce "no"; } ]
  );

  router-ha-ra-both-nodes-eval = check "router-ha-ra-both-nodes" (pair {
    ha.routerAdvertisements.mode = "both-nodes";
  }) (config: [
    {
      assertion = config.systemd.network.networks."20-router-lan".networkConfig.IPv6SendRA == true;
      message = "both-nodes must leave RAs as configured.";
    }
    {
      assertion = !(config.systemd.services ? router-ha-ra-owner);
      message = "both-nodes must not add the RA owner unit.";
    }
  ]);

  router-ha-ddns-unowned-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ddns-unowned" (pair {
    ha = raOwner;
    extra = ddns;
  });

  router-ha-ddns-manual-units-eval = check "router-ha-ddns-manual-units" (pair {
    ha = raOwner // {
      singleActiveUnits = [
        "inadyn.service"
        "inadyn.timer"
      ];
    };
    extra = ddns;
  }) (config: [
    {
      assertion = lib.any (lib.hasInfix "router-ddns.ha.singleActiveOwner") config.warnings;
      message = "hand-listed inadyn units should still evaluate, with a migration warning.";
    }
  ]);

  router-ha-ddns-service-only-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-ddns-service-only" (pair {
    # The old documented pattern: without the timer the backup keeps updating.
    ha = raOwner // { singleActiveUnits = [ "inadyn.service" ]; };
    extra = ddns;
  });

  # WHY: promotion starts inadyn before the WAN lease; it must wait for a
  # default route on the WAN instead of hanging until demotion kills it.
  router-ddns-waits-for-wan-eval = check "router-ddns-waits-for-wan" (pair {
    ha = raOwner // {
      wan = {
        enable = true;
        interface = "wan0";
      };
    };
    extra = lib.recursiveUpdate ddns { services.router-ddns.ha.singleActiveOwner = true; };
  }) (config: [
    {
      assertion = lib.any (x: lib.hasInfix "router-ddns-wait-for-wan" (toString x)) config.systemd.services.inadyn.serviceConfig.ExecStartPre;
      message = "router-ddns under router-ha.wan must make inadyn wait for a default route on the WAN.";
    }
  ]);

  router-ddns-owner-without-ha-fails-eval = eval.mkNixosEvalFailureCheck "router-ddns-owner-without-ha" [
    self.nixosModules.router-ha
    self.nixosModules.router-ddns
    (lib.recursiveUpdate ddns { services.router-ddns.ha.singleActiveOwner = true; })
  ];

  router-ha-upnp-unowned-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-upnp-unowned" (pair {
    ha = raOwner;
    extra = upnp;
  });

  router-ha-kea-d2-unowned-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-d2-unowned" (pair {
    ha = raOwner;
    extra = kea { };
  });

  router-ha-kea-d2-follow-vip-eval = check "router-ha-kea-d2-follow-vip" (pair {
    ha = raOwner;
    extra = lib.recursiveUpdate (kea { ha.mode = "follow-vip"; }) keaHa;
  }) (config: [
    {
      assertion = config.services.router-kea.ddns.serverAddress == "10.10.10.1";
      message = "follow-vip must send D2 updates to the VIP address.";
    }
    {
      assertion = config.systemd.services.kea-dhcp-ddns-server.wantedBy != [ ];
      message = "follow-vip must run D2 on both nodes.";
    }
    {
      assertion = !(lib.elem "kea-dhcp-ddns-server.service" config.services.router-ha.singleActiveUnits);
      message = "follow-vip must not make D2 single-active.";
    }
  ]);

  router-ha-kea-ha-d2-single-active-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-ha-d2-single-active" (pair {
    ha = raOwner;
    extra = lib.recursiveUpdate (kea { ha.mode = "single-active"; }) keaHa;
  });

  router-ha-kea-d2-follow-vip-node-address-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-d2-follow-vip-node-address" (pair {
    ha = raOwner;
    extra = kea {
      ha.mode = "follow-vip";
      serverAddress = "10.10.10.2";
    };
  });

  router-ha-kea-d2-follow-vip-manual-unit-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-d2-follow-vip-manual-unit" (pair {
    # A bare name still reaches systemctl stop as kea-dhcp-ddns-server.service.
    ha = raOwner // { singleActiveUnits = [ "kea-dhcp-ddns-server" ]; };
    extra = kea { ha.mode = "follow-vip"; };
  });

  router-ha-kea-d2-follow-vip-technitium-wildcard-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-d2-follow-vip-technitium-wildcard" (
    pair {
      ha = raOwner;
      extra = kea { ha.mode = "follow-vip"; };
    }
    ++ technitium [ "127.0.0.1:53" ]
  );

  router-ha-kea-d2-follow-vip-technitium-vip-eval = check "router-ha-kea-d2-follow-vip-technitium-vip" (
    pair {
      ha = raOwner;
      extra = kea { ha.mode = "follow-vip"; };
    }
    ++ technitium [ "127.0.0.1:53" "10.10.10.1:53" ]
  ) (config: [
    {
      assertion = config.services.router-kea.ddns.serverAddress == "10.10.10.1";
      message = "follow-vip with Technitium on the VIP must evaluate.";
    }
  ]);

  router-ha-kea-d2-follow-vip-loopback-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-kea-d2-follow-vip-loopback" (pair {
    ha = raOwner;
    extra = kea {
      ha.mode = "follow-vip";
      serverAddress = "127.0.0.1";
    };
  });

  router-ha-master-only-units-eval =
    check "router-ha-master-only-units"
      (masterOnly [
        "ha-owned.service"
        "ha-owned.socket"
        "ha-owned-refresh.timer"
      ])
      (config: [
        {
          assertion =
            config.systemd.services.ha-owned.wantedBy == [ ]
            && config.systemd.sockets.ha-owned.wantedBy == [ ]
            && config.systemd.timers.ha-owned-refresh.wantedBy == [ ];
          message = "masterOnlyUnits must remove each unit from boot.";
        }
        {
          assertion = lib.all (u: lib.elem u config.services.router-ha.singleActiveUnits) [
            "ha-owned.service"
            "ha-owned.socket"
            "ha-owned-refresh.timer"
          ];
          message = "masterOnlyUnits must hand each unit to router-ha's start/stop on transitions.";
        }
        {
          # Only the listed unit: its timer's service keeps its own wiring.
          assertion = !(config.systemd.services ? ha-owned-refresh) || config.systemd.services.ha-owned-refresh.wantedBy == [ ];
          message = "masterOnlyUnits must not touch units it does not list.";
        }
      ]);

  # GOTCHA: an override alone would create a bare unit file.
  router-ha-master-only-undefined-unit-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-master-only-undefined-unit" (
    masterOnly [ "not-defined.service" ]
  );

  router-ha-master-only-target-fails-eval = eval.mkNixosEvalFailureCheck "router-ha-master-only-target" (
    masterOnly [ "multi-user.target" ]
  );
}
