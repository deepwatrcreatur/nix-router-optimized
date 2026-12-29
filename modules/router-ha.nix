{ config, options, lib, pkgs, ... }:

with lib;

let
  cfg = config.services.router-ha;
  # WHY: these scripts run as root in every VRRP transition; shellcheck them
  # at build time (modules/lib/shell.nix).
  inherit (import ./lib/shell.nix { inherit pkgs lib; }) writeCheckedShellScript;
  haState = import ./lib/ha-state.nix;
  haMetrics = import ./lib/ha-metrics.nix;
  runtimeDir = haState.runtimeDir;
  masterPendingFile = haState.files.masterPending;
  roleStateFile = haState.files.role;
  partitionGuardFile = haState.files.partitionGuard;
  wanYieldReasonFile = haState.files.wanYieldReason;
  wanProbeJsonFile = haState.files.wanProbeJson;
  recoveryJsonFile = haState.files.recoveryJson;
  transitionsJsonFile = haState.files.transitionsJson;
  # SECURITY: the abort fence (docs/router-ha-pair-guide.md#abort-fence).
  # Persistent, so a fenced node stays out of the election across reboots;
  # routerctl ha fence/unfence write it at this fixed path.
  fenceFile = haState.fenceFile;
  # WHY: each guard gets its own deadline; keepalived's script timeout covers
  # the whole chain, so healthy guards never add up to a refusal.
  fenceGuardTimeoutSec = 5;
  fenceScript = writeCheckedShellScript "router-ha-fence" ''
    if [ -e ${escapeShellArg fenceFile} ]; then
      exit 1
    fi
    ${concatMapStrings (guard: ''
      ${pkgs.coreutils}/bin/timeout ${toString fenceGuardTimeoutSec} ${escapeShellArg guard} || exit 1
    '') cfg.fence.guards}
    exit 0
  '';
  # masterOnlyUnits split by unit type: { service = [ "pangolin" ]; ... }.
  masterOnlyTypes = [ "service" "socket" "timer" "path" ];
  masterOnlyOf = type: map (removeSuffix ".${type}") (filter (hasSuffix ".${type}") cfg.masterOnlyUnits);
  # A unit some other module defines, as opposed to the bare unit file our
  # wantedBy override alone would create.
  unitDefined = {
    service = u: u.script != "" || u.serviceConfig ? ExecStart;
    socket = u: u.listenStreams != [ ] || u.listenDatagrams != [ ] || u.socketConfig != { };
    timer = u: u.timerConfig != { };
    path = u: u.pathConfig != { };
  };
  undefinedMasterOnlyUnits = concatMap (
    type: map (n: "${n}.${type}") (filter (n: !(unitDefined.${type} config.systemd."${type}s".${n})) (masterOnlyOf type))
  ) masterOnlyTypes;
  # Created by keepalived; read by notifyFifoReader.
  notifyFifo = haState.files.notifyFifo;
  pg = cfg.partitionGuard;
  effectivePeerAddr =
    if cfg.pairStatus.peerAddress != null then cfg.pairStatus.peerAddress
    else if cts.enable then cts.peerAddress
    else if cfg.unicastPeers != [ ] then head cfg.unicastPeers
    else null;
  partitionPeerUrl =
    if pg.peerUrl != null then pg.peerUrl
    else if effectivePeerAddr != null then
      "http://${if hasInfix ":" effectivePeerAddr then "[${effectivePeerAddr}]" else effectivePeerAddr}:${toString cfg.pairStatus.port}/v1/ha/role"
    else
      null;
  partitionGuardCheckScript = writeCheckedShellScript "router-ha-partition-guard-check" ''
    set -u
    ${optionalString (partitionPeerUrl != null) ''
      check_peer_role() {
        local json
        json=$(${pkgs.curl}/bin/curl -fsS --max-time ${toString pg.timeoutSec} ${escapeShellArg partitionPeerUrl} 2>/dev/null || true)
        if [ -n "$json" ]; then
          printf '%s' "$json" | ${pkgs.jq}/bin/jq -r '.vrrp.role // ""' 2>/dev/null || true
        fi
      }
      peer_role=$(check_peer_role)
      if [ "$peer_role" = "master" ]; then
        # WHY: During a graceful peer shutdown or handover, keepalived sends a
        # priority-0 advert before its stop/demote hook finishes updating
        # /run/router-ha/role. Confirm once after 1s before latching FAULT.
        ${pkgs.coreutils}/bin/sleep 1
        peer_role=$(check_peer_role)
      fi
      if [ "$peer_role" = "master" ]; then
        ${pkgs.coreutils}/bin/install -d -m 0755 ${escapeShellArg runtimeDir}
        tmp="${partitionGuardFile}.tmp.$$"
        # INVARIANT: Start in "pending" so router_ha_partition_guard returns 1
        # at least once (forcing keepalived into FAULT) before it may clear.
        ${pkgs.coreutils}/bin/printf 'pending\n' > "$tmp"
        ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
        ${pkgs.coreutils}/bin/mv -f "$tmp" ${escapeShellArg partitionGuardFile}
        ${pkgs.util-linux}/bin/logger -t router-ha -p daemon.err \
          "PARTITION GUARD: peer (${toString partitionPeerUrl}) is still MASTER over out-of-band link; refusing WAN/service takeover and entering FAULT safe mode"
        exit 1
      fi
    ''}
    ${pkgs.coreutils}/bin/rm -f ${escapeShellArg partitionGuardFile}
    exit 0
  '';

  # Structured HA event logger (router-se3): writes one compact JSON line per
  # event to journald under SYSLOG_IDENTIFIER=${haMetrics.eventSyslogTag} and
  # maintains cumulative VRRP transition counters in ${transitionsJsonFile}.
  emitHaEventScript = pkgs.writers.writePython3 "router-ha-emit-event" { flakeIgnore = [ "E501" ]; } ''
    import argparse
    import datetime
    import json
    import os
    import subprocess
    import time

    SYSLOG_TAG = "${haMetrics.eventSyslogTag}"
    RUNTIME_DIR = "${runtimeDir}"
    TRANSITIONS_FILE = "${transitionsJsonFile}"


    def write_atomic_json(path, payload):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(payload, f, separators=(",", ":"))
            f.write("\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)


    def main():
        p = argparse.ArgumentParser()
        p.add_argument("event")
        p.add_argument("--role", default=None)
        p.add_argument("--reason", default=None)
        p.add_argument("--family", default=None)
        p.add_argument("--interface", default=None)
        p.add_argument("--details", default=None)
        p.add_argument("--details-file", default=None)
        args = p.parse_args()

        now = time.time()
        ts = datetime.datetime.fromtimestamp(now, tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
        details = {}
        if args.details:
            try:
                details = json.loads(args.details)
            except ValueError:
                details = {"raw": args.details}
        elif args.details_file and os.path.exists(args.details_file):
            try:
                with open(args.details_file, encoding="utf-8") as f:
                    details = json.load(f)
            except (OSError, ValueError):
                details = {}

        record = {"ts": ts, "epoch": round(now, 3), "event": args.event}
        if args.role:
            record["role"] = args.role
        if args.reason:
            record["reason"] = args.reason
        if args.family:
            record["family"] = args.family
        if args.interface:
            record["interface"] = args.interface
        if details:
            record["details"] = details

        line = json.dumps(record, separators=(",", ":"), sort_keys=True)
        subprocess.run(["${pkgs.util-linux}/bin/logger", "-t", SYSLOG_TAG, "--", line], check=False)

        if args.event == "vrrp_transition" and args.role:
            state = {"counts": {}, "last_timestamp": {}}
            if os.path.exists(TRANSITIONS_FILE):
                try:
                    with open(TRANSITIONS_FILE, encoding="utf-8") as f:
                        loaded = json.load(f)
                    if isinstance(loaded, dict):
                        state["counts"] = dict(loaded.get("counts") or {})
                        state["last_timestamp"] = dict(loaded.get("last_timestamp") or {})
                except (OSError, ValueError):
                    pass
            key = f"{args.role}:{args.reason or 'vrrp_election'}"
            state["counts"][key] = int(state["counts"].get(key, 0)) + 1
            state["last_timestamp"][key] = round(now, 3)
            write_atomic_json(TRANSITIONS_FILE, state)


    if __name__ == "__main__":
        main()
  '';

  # Watches a newly promoted WAN interface until IPv4 lease and IPv6 PD/route
  # recover, emitting structured wan_lease / wan_pd / forwarding_recovered
  # events and updating ${recoveryJsonFile} for Prometheus metrics.
  wanRecoveryWatchScript = pkgs.writers.writePython3 "router-ha-recovery-watch" { flakeIgnore = [ "E501" ]; } ''
    import json
    import os
    import subprocess
    import sys
    import time

    ROLE_FILE = "${roleStateFile}"
    RECOVERY_FILE = "${recoveryJsonFile}"
    EMIT_BIN = "${emitHaEventScript}"


    def run(cmd):
        r = subprocess.run(cmd, capture_output=True, text=True, check=False)
        return r.returncode, r.stdout


    def read_role():
        try:
            with open(ROLE_FILE, encoding="utf-8") as f:
                return f.read().strip()
        except OSError:
            return ""


    def write_atomic_json(path, payload):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(payload, f, separators=(",", ":"))
            f.write("\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)


    def emit(event, family=None, iface=None, details=None):
        cmd = [EMIT_BIN, event]
        if family:
            cmd.extend(["--family", family])
        if iface:
            cmd.extend(["--interface", iface])
        if details is not None:
            cmd.extend(["--details", json.dumps(details, separators=(",", ":"))])
        subprocess.run(cmd, check=False)


    def main():
        if len(sys.argv) < 2:
            return
        iface = sys.argv[1]
        promoted_at = time.time()
        state = {"promoted_at": round(promoted_at, 3), "ipv4": {}, "ipv6": {}, "pd_prefix_count": 0}
        v4_done = False
        v6_done = False
        deadline = time.monotonic() + 60.0

        while time.monotonic() < deadline and not (v4_done and v6_done):
            if read_role() != "master":
                return
            now = time.time()
            elapsed = round(max(0.0, now - promoted_at), 3)

            if not v4_done:
                rc_a, out_a = run(["${pkgs.iproute2}/bin/ip", "-4", "-j", "addr", "show", "dev", iface, "scope", "global"])
                rc_r, out_r = run(["${pkgs.iproute2}/bin/ip", "-4", "route", "show", "default", "dev", iface])
                addrs = []
                if rc_a == 0 and out_a.strip():
                    try:
                        for link in json.loads(out_a):
                            for info in link.get("addr_info", []):
                                if info.get("local"):
                                    addrs.append(f"{info['local']}/{info.get('prefixlen', 32)}")
                    except ValueError:
                        pass
                if addrs and rc_r == 0 and out_r.strip():
                    v4_done = True
                    state["ipv4"] = {
                        "addresses": addrs,
                        "lease_timestamp": round(now, 3),
                        "forwarding_recovered_timestamp": round(now, 3),
                        "forwarding_recovery_duration_seconds": elapsed,
                    }
                    write_atomic_json(RECOVERY_FILE, state)
                    emit("wan_lease", family="ipv4", iface=iface, details={"addresses": addrs})
                    emit("forwarding_recovered", family="ipv4", iface=iface, details={"elapsed_sec": elapsed, "addresses": addrs})

            if not v6_done:
                rc_n, out_n = run(["${pkgs.systemd}/bin/networkctl", "status", "--json=short", iface])
                prefixes = []
                if rc_n == 0 and out_n.strip():
                    try:
                        st = json.loads(out_n)
                        for p in (st.get("DHCPv6Client") or {}).get("Prefixes") or []:
                            pfx = p.get("Prefix")
                            plen = p.get("PrefixLength")
                            if isinstance(pfx, list) and len(pfx) == 16 and plen is not None:
                                import ipaddress
                                prefixes.append(f"{ipaddress.IPv6Address(bytes(pfx))}/{plen}")
                    except ValueError:
                        pass
                rc_a6, out_a6 = run(["${pkgs.iproute2}/bin/ip", "-6", "-j", "addr", "show", "dev", iface, "scope", "global"])
                addrs6 = []
                if rc_a6 == 0 and out_a6.strip():
                    try:
                        for link in json.loads(out_a6):
                            for info in link.get("addr_info", []):
                                if info.get("local"):
                                    addrs6.append(f"{info['local']}/{info.get('prefixlen', 128)}")
                    except ValueError:
                        pass
                rc_r6, out_r6 = run(["${pkgs.iproute2}/bin/ip", "-6", "route", "show", "default", "dev", iface])
                if (prefixes or addrs6) and rc_r6 == 0 and out_r6.strip():
                    v6_done = True
                    state["pd_prefix_count"] = len(prefixes)
                    state["ipv6"] = {
                        "addresses": addrs6,
                        "prefixes": prefixes,
                        "lease_timestamp": round(now, 3),
                        "forwarding_recovered_timestamp": round(now, 3),
                        "forwarding_recovery_duration_seconds": elapsed,
                    }
                    write_atomic_json(RECOVERY_FILE, state)
                    if prefixes:
                        emit("wan_pd", family="ipv6", iface=iface, details={"prefixes": prefixes})
                    elif addrs6:
                        emit("wan_lease", family="ipv6", iface=iface, details={"addresses": addrs6})
                    emit("forwarding_recovered", family="ipv6", iface=iface, details={"elapsed_sec": elapsed, "prefixes": prefixes, "addresses": addrs6})

            if not (v4_done and v6_done):
                time.sleep(0.5)


    if __name__ == "__main__":
        main()
  '';
  hasRouterFirewall = hasAttrByPath [ "services" "router-firewall" "enable" ] options;
  hasRouterBgp = hasAttrByPath [ "services" "router-bgp" "enable" ] options;
  hasRouterNdpProxy = hasAttrByPath [ "services" "router-ndp-proxy" "enable" ] options;
  hasRouterKea = hasAttrByPath [ "services" "router-kea" "enable" ] options;
  hasRouterPangolin = hasAttrByPath [ "services" "router-pangolin" "enable" ] options;
  pangolinEnabled = hasRouterPangolin && (config.services.router-pangolin.enable or false);
  normalizeUnitName = u: if hasSuffix ".service" u then u else "${u}.service";
  serviceClassUnits = mapAttrsToList (_: sc: {
    unit = normalizeUnitName sc.unit;
    inherit (sc) haClass;
  }) cfg.serviceClasses;
  unclassifiedSingleActiveUnits = filter (
    u:
    let
      norm = normalizeUnitName u;
    in
    !(any (sc: sc.unit == norm && sc.haClass == "single-active") serviceClassUnits)
  ) cfg.singleActiveUnits;
  invalidPreferredNodeServices = attrNames (
    filterAttrs (_: sc: sc.haClass == "preferred-node-only" && (sc.preferredNode == null || sc.preferredNode == "")) cfg.serviceClasses
  );
  keaHaEnabled =
    hasRouterKea
    && (config.services.router-kea.enable or false)
    && (config.services.router-kea.dhcp4.ha.enable or false);
  bgpSingleActiveOwner =
    hasRouterBgp
    && (config.services.router-bgp.enable or false)
    && (config.services.router-bgp.ha.singleActiveOwner or false);
  ndpProxySingleActiveOwner =
    hasRouterNdpProxy
    && (config.services.router-ndp-proxy.enable or false)
    && (config.services.router-ndp-proxy.ha.singleActiveOwner or false);
  bgpAsn = if bgpSingleActiveOwner then config.services.router-bgp.asn else 0;
  bgpNeighborIps = if bgpSingleActiveOwner then attrNames (config.services.router-bgp.neighbors or { }) else [ ];

  bgpPromoteScript = writeCheckedShellScript "keepalived-bgp-promote" ''
    echo "BGP: Promoting — activating neighbors..."
    ${concatMapStringsSep "\n" (ip: ''
      ${pkgs.frr}/bin/vtysh -c "configure terminal" -c "router bgp ${toString bgpAsn}" -c "no neighbor ${ip} shutdown"
    '') bgpNeighborIps}
  '';

  bgpDemoteScript = writeCheckedShellScript "keepalived-bgp-demote" ''
    echo "BGP: Demoting — shutting down neighbors..."
    ${concatMapStringsSep "\n" (ip: ''
      ${pkgs.frr}/bin/vtysh -c "configure terminal" -c "router bgp ${toString bgpAsn}" -c "neighbor ${ip} shutdown"
    '') bgpNeighborIps}
  '';

  writeRoleState =
    role:
    writeCheckedShellScript "router-ha-mark-${role}" ''
      set -euo pipefail
      ${pkgs.coreutils}/bin/install -d -m 0755 ${escapeShellArg runtimeDir}
      tmp="${roleStateFile}.tmp.$$"
      ${pkgs.coreutils}/bin/printf '%s\n' ${escapeShellArg role} > "$tmp"
      ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
      ${pkgs.coreutils}/bin/mv -f "$tmp" ${escapeShellArg roleStateFile}
    '';

  masterRoleScript = writeRoleState "master";
  backupRoleScript = writeRoleState "backup";
  faultRoleScript = writeRoleState "fault";

  startSingleActiveUnits = writeCheckedShellScript "router-ha-start-single-active-units" ''
    set -euo pipefail
    rc=0
    ${concatMapStringsSep "\n" (unit: ''
      if ! ${pkgs.systemd}/bin/systemctl --no-block start ${escapeShellArg unit}; then
        rc=1
      fi
    '') cfg.singleActiveUnits}
    exit "$rc"
  '';

  stopSingleActiveUnits = writeCheckedShellScript "router-ha-stop-single-active-units" ''
    set -euo pipefail
    rc=0
    ${concatMapStringsSep "\n" (unit: ''
      if ! ${pkgs.systemd}/bin/systemctl --no-block stop ${escapeShellArg unit}; then
        rc=1
      fi
    '') cfg.singleActiveUnits}
    exit "$rc"
  '';

  cts = cfg.conntrackSync;
  # GOTCHA: a bulk resync copies the MASTER's kernel table, so cached flows
  # that were in the nftables flowtable carry IPS_OFFLOAD. conntrack-tools
  # 1.4.8 commits them unchanged; current kernels ignore status bits userspace
  # may not set, so the commit succeeds (vm-router-ha-conntrack-sync proves it).
  conntrackdSocket = "/run/conntrackd/conntrackd.ctl";
  conntrackdConf = pkgs.writeText "conntrackd.conf" ''
    Sync {
      Mode FTFW {
        DisableExternalCache Off
        CommitTimeout 1800
        PurgeTimeout 5
        # A restarted conntrackd fetches the peer's whole table; without it
        # the external cache stays empty until the next transition.
        StartupResync on
      }
      UDP {
        IPv4_address ${cts.localAddress}
        IPv4_Destination_Address ${cts.peerAddress}
        Port ${toString cts.port}
        Interface ${cts.interface}
        SndSocketBuffer 1249280
        RcvSocketBuffer 1249280
        Checksum on
      }
    }
    General {
      HashSize 32768
      HashLimit 131072
      LogFile off
      Syslog on
      LockFile /run/conntrackd/conntrackd.lock
      UNIX {
        Path ${conntrackdSocket}
      }
      NetlinkBufferSize 2097152
      NetlinkBufferSizeMaxGrowth 8388608
      Filter From Userspace {
        Protocol Accept {
          TCP
          UDP
          ICMP
          IPv6-ICMP
        }
        Address Ignore {
          ${concatMapStringsSep "\n      " (a: (if hasInfix ":" a then "IPv6_address " else "IPv4_address ") + a) ([
            "127.0.0.1"
            "::1"
            cts.localAddress
            cts.peerAddress
          ] ++ cts.ignoreAddresses)}
        }
      }
    }
  '';
  # Never fails or blocks a transition: conntrackd may be down, and a slow
  # commit must not hold the WAN back for long.
  conntrackdCtl =
    args:
    "${pkgs.coreutils}/bin/timeout 10 ${cts.package}/bin/conntrackd -C ${conntrackdConf} ${args} || echo \"router-ha: conntrackd ${args} failed\" >&2";

  # GOTCHA: a bulk resync of an nftables flowtable [OFFLOAD] TCP flow omits the
  # TCP state, so conntrackd -c commits it as NONE. Linux nf_conntrack marks
  # reply-direction ACKs on a NONE entry as INVALID before reverse-NAT, dropping
  # the stream. Bound both flow count and wall-clock time (~1-2 ms/flow; capped
  # at 500 flows and 5 s hard timeout) so promotion never stalls WAN-up.
  conntrackPromoteNoneScript = writeCheckedShellScript "router-ha-promote-none" ''
    max_flows="''${ROUTER_HA_PROMOTE_MAX_FLOWS:-500}"
    promoted=0
    total=0
    while read -r s d sp dp; do
      [ -n "$s" ] || continue
      total=$((total + 1))
      if [ "$promoted" -ge "$max_flows" ]; then
        continue
      fi
      fam_arg="-f ipv4"
      case "$s" in
        *:*) fam_arg="-f ipv6" ;;
      esac
      # shellcheck disable=SC2086
      if ${cts.package}/bin/conntrack -U $fam_arg -p tcp -s "$s" -d "$d" --sport "$sp" --dport "$dp" --state ESTABLISHED >/dev/null 2>&1; then
        promoted=$((promoted + 1))
      fi
    done < <(
      ${cts.package}/bin/conntrack -L -p tcp 2>/dev/null \
        | ${pkgs.gawk}/bin/awk '/ NONE / && /\[ASSURED\]/ {
            src=""; dst=""; sport=""; dport="";
            for (i=1; i<=NF; i++) {
              if (!src && $i ~ /^src=/) src=substr($i, 5);
              else if (!dst && $i ~ /^dst=/) dst=substr($i, 5);
              else if (!sport && $i ~ /^sport=/) sport=substr($i, 7);
              else if (!dport && $i ~ /^dport=/) dport=substr($i, 7);
            }
            if (src && dst && sport && dport) print src, dst, sport, dport;
          }'
    )
    if [ "$total" -gt 0 ]; then
      if [ "$total" -gt "$max_flows" ]; then
        echo "router-ha: promoted $promoted/$total committed NONE TCP flows to ESTABLISHED (capped at $max_flows)" >&2
      else
        echo "router-ha: promoted $promoted/$total committed NONE TCP flows to ESTABLISHED"
      fi
    fi
  '';

  notifyMasterScript = writeCheckedShellScript "keepalived-master" ''
    ${optionalString pg.enable ''
      # SECURITY/INVARIANT: Partition guard (router-yhk). If VRRP on LAN was
      # cut while the peer is still healthy and MASTER over the out-of-band
      # management/sync link, refuse WAN and single-active service takeover so
      # the pair never raises the cloned WAN MAC on both nodes simultaneously.
      if ! ${partitionGuardCheckScript}; then
        ${faultRoleScript}
        ${pkgs.coreutils}/bin/rm -f ${escapeShellArg masterPendingFile}
        exit 0
      fi
    ''}
    ${masterRoleScript}
    ${emitHaEventScript} vrrp_transition --role master --reason vrrp_election || true
    # INVARIANT: present only while a promotion runs; the FIFO reader
    # finishes an interrupted one (see notifyFifoReader).
    ${pkgs.coreutils}/bin/touch ${escapeShellArg masterPendingFile}
    ${optionalString cts.enable ''
      # INVARIANT: commit the peer's flows into the kernel before the WAN
      # comes up, so the first returning packets find their NAT entries.
      # Only the commit runs first; the rest waits until the WAN is up.
      ${conntrackdCtl "-c"}
      ${pkgs.coreutils}/bin/timeout 5 ${conntrackPromoteNoneScript} \
        || echo "router-ha: conntrack NONE->ESTABLISHED promotion timed out (5s budget)" >&2
    ''}
    ${optionalString cfg.wan.enable ''
      echo "Transitioning to MASTER: Bringing up WAN ${cfg.wan.interface}..."
      ${optionalString (cfg.wan.clonedMac != null) ''
        ${pkgs.iproute2}/bin/ip link set dev ${escapeShellArg cfg.wan.interface} down
        ${pkgs.iproute2}/bin/ip link set dev ${escapeShellArg cfg.wan.interface} address ${escapeShellArg cfg.wan.clonedMac}
      ''}
      # WHY: only the WAN link changes; restarting systemd-networkd here
      # bounced LAN and management at the moment of failover.
      ${pkgs.systemd}/bin/networkctl up ${escapeShellArg cfg.wan.interface}
      # Fresh DHCPv4/DHCPv6/PD with the (possibly cloned) MAC.
      ${pkgs.systemd}/bin/networkctl reconfigure ${escapeShellArg cfg.wan.interface}
      ${optionalString wanHealthEnabled "${pkgs.coreutils}/bin/touch ${escapeShellArg wanUpSinceFile}"}
      # Record per-family (IPv4/IPv6) lease, PD, and forwarding-recovered timestamps asynchronously.
      ${wanRecoveryWatchScript} ${escapeShellArg cfg.wan.interface} >/dev/null 2>&1 &
    ''}
    ${optionalString cts.enable ''
      ${conntrackdCtl "-f"}
      ${conntrackdCtl "-R"}
      ${conntrackdCtl "-B"}
    ''}
    ${optionalString bgpSingleActiveOwner ''
      ${bgpPromoteScript}
    ''}
    ${optionalString ndpProxySingleActiveOwner ''
      ${pkgs.systemd}/bin/systemctl start router-ndp-proxy.service
    ''}
    ${optionalString (cfg.singleActiveUnits != [ ]) ''
      ${startSingleActiveUnits}
    ''}
    ${pkgs.coreutils}/bin/rm -f ${escapeShellArg masterPendingFile}
  '';

  demoteActiveOwnership = role: roleScript: writeCheckedShellScript "router-ha-demote-${role}" ''
    prev_role=$(${pkgs.coreutils}/bin/cat /run/router-ha/role 2>/dev/null || true)
    ${roleScript}
    ${pkgs.coreutils}/bin/rm -f ${escapeShellArg masterPendingFile}
    transition_reason="vrrp_election"
    if [ "${role}" = "stop" ]; then
      transition_reason="keepalived_stop"
    elif [ -f ${escapeShellArg handoverYieldFile} ] || [ -f ${escapeShellArg handoverUntilFile} ]; then
      transition_reason="handover_yield"
    elif [ "$(${pkgs.coreutils}/bin/cat ${escapeShellArg wanPenaltyFile} 2>/dev/null || echo 0)" = "1" ]; then
      transition_reason=$(${pkgs.coreutils}/bin/cat ${escapeShellArg wanYieldReasonFile} 2>/dev/null || echo wan_health_yield)
      [ -n "$transition_reason" ] || transition_reason="wan_health_yield"
    fi
    ${emitHaEventScript} vrrp_transition --role ${escapeShellArg role} --reason "$transition_reason" || true
    # WHY: FAULT already downed the WAN and restarted conntrackd; on the
    # subsequent FAULT -> BACKUP transition (e.g. planned handover yield
    # clearing), keep conntrackd running so its freshly synced external cache
    # is not wiped right after the peer took over.
    if [ "${role}" = "backup" ] && [ "$prev_role" = "fault" ]; then
      exit 0
    fi
    ${optionalString (cts.enable && cfg.wan.enable) ''
      # GOTCHA: taking the WAN down makes the kernel delete its masquerade
      # entries, and a running conntrackd would send those deletes to the
      # peer that is taking over and needs them. Stop it until the WAN is down.
      # `systemctl stop` would deadlock inside keepalived's own stop (conntrackd
      # is ordered before keepalived, so its stop job waits for keepalived's);
      # signal the process instead and wait for it to exit.
      ${pkgs.systemd}/bin/systemctl kill --signal=SIGTERM conntrackd.service 2>/dev/null || true
      for _ in $(${pkgs.coreutils}/bin/seq 50); do
        ${pkgs.systemd}/bin/systemctl is-active --quiet conntrackd.service || break
        ${pkgs.coreutils}/bin/sleep 0.1
      done
    ''}
    ${optionalString cfg.wan.enable ''
      echo "Transitioning away from MASTER: Bringing down WAN ${cfg.wan.interface}..."
      ${pkgs.systemd}/bin/networkctl down ${escapeShellArg cfg.wan.interface} \
        || ${pkgs.iproute2}/bin/ip link set dev ${escapeShellArg cfg.wan.interface} down
      ${optionalString keepWanThroughCarrierLoss ''
        # INVARIANT: a demoted WAN holds no address. IgnoreCarrierLoss would
        # keep it after this networkctl down; a stale address removed later
        # deletes every masquerade entry bound to it. Flush it while
        # conntrackd is stopped.
        ${pkgs.iproute2}/bin/ip -4 addr flush dev ${escapeShellArg cfg.wan.interface} scope global || true
      ''}
    ''}
    ${optionalString cts.enable ''
      ${optionalString cfg.wan.enable ''
        # Restarted, conntrackd fetches the new MASTER's table (StartupResync).
        # GOTCHA: --no-block inside keepalived's stop, or the start job would
        # wait for keepalived's stop job (the same ordering as above).
        ${pkgs.coreutils}/bin/timeout 10 ${pkgs.systemd}/bin/systemctl ${optionalString (role == "stop") "--no-block "}start conntrackd.service || true
        for _ in $(${pkgs.coreutils}/bin/seq 50); do
          [ -S ${conntrackdSocket} ] && break
          ${pkgs.coreutils}/bin/sleep 0.1
        done
      ''}
      ${optionalString (role != "stop") ''
        # Expire the flows this node forwarded as MASTER.
        ${conntrackdCtl "-t"}
      ''}
      ${optionalString (role == "backup" && !cfg.wan.enable) (conntrackdCtl "-n")}
    ''}
    ${optionalString bgpSingleActiveOwner ''
      ${bgpDemoteScript}
    ''}
    ${optionalString ndpProxySingleActiveOwner ''
      ${pkgs.systemd}/bin/systemctl stop router-ndp-proxy.service
    ''}
    ${optionalString (cfg.singleActiveUnits != [ ]) ''
      ${stopSingleActiveUnits}
    ''}
  '';

  notifyBackupScript = demoteActiveOwnership "backup" backupRoleScript;
  notifyFaultScript = demoteActiveOwnership "fault" faultRoleScript;
  keepalivedStopScript = demoteActiveOwnership "stop" backupRoleScript;

  keepWanThroughCarrierLoss = cts.enable && wanHealthEnabled && cfg.wan.network != null;
  hasNotifyHooks = cfg.wan.enable || cts.enable || bgpSingleActiveOwner || ndpProxySingleActiveOwner || cfg.singleActiveUnits != [ ];

  # INVARIANT: one reader applies transitions one at a time, in the order
  # keepalived sent them. Separate notify_* scripts run concurrently, so a
  # MASTER quickly followed by FAULT could raise the WAN after the FAULT
  # script took it down (docs/router-ha-prior-art.md#adopted-from-this-review).
  notifyFifoReader = writeCheckedShellScript "router-ha-notify-fifo" ''
    fifo="''${!#}"
    while :; do
      # GOTCHA: a reload kills the reader, possibly mid-promotion, and
      # keepalived 2.3.4 replays only non-MASTER states. Finish the promotion
      # if this node still holds the VIP; otherwise the replayed state demotes.
      if [ -e ${escapeShellArg masterPendingFile} ] \
        && ${pkgs.iproute2}/bin/ip -o addr show dev ${escapeShellArg cfg.vrrpInterface} \
          | ${pkgs.gnugrep}/bin/grep -qF ${escapeShellArg " ${virtualIpAddress}/"}; then
        echo "router-ha: finishing an interrupted MASTER promotion"
        ${notifyMasterScript} </dev/null
      fi
      # Lines look like: INSTANCE "main" MASTER 100
      while read -r kind name state _priority; do
        # GOTCHA: the FIFO carries every instance's events; act on ours only.
        [ "$kind" = INSTANCE ] && [ "$name" = '"main"' ] || continue
        echo "router-ha: applying $state"
        # GOTCHA: stdin is the FIFO; a script reading it would eat later events.
        case "$state" in
          MASTER) ${notifyMasterScript} </dev/null ;;
          BACKUP) ${notifyBackupScript} </dev/null ;;
          FAULT) ${notifyFaultScript} </dev/null ;;
          STOP | DELETED) ${keepalivedStopScript} </dev/null ;;
          *) ;;
        esac
      done <"$fifo"
      # GOTCHA: EOF only means keepalived closed its end (reload); reopen.
      ${pkgs.coreutils}/bin/sleep 0.1
    done
  '';

  hc = cfg.wan.healthCheck;
  wanHealthEnabled = cfg.wan.enable && hc.enable;
  # INVARIANT: "1" pins the node's priority to 1 (router_ha_wan_pin fails,
  # weight -253), "0" restores it. Only the health check writes it.
  wanPenaltyFile = "${runtimeDir}/wan-penalty";
  wanFailCountFile = "${runtimeDir}/wan-health-failures";
  # Planned maintenance handover files (router-23p). Written only by explicit
  # operator `routerctl ha handover`; never written by automatic readiness checks.
  handoverUntilFile = "${runtimeDir}/handover-until";
  handoverYieldFile = "${runtimeDir}/handover-yield-until";
  # Written by notify_master after the WAN is raised; the startup grace
  # counts from here so slow link setup does not eat into it.
  wanUpSinceFile = "${runtimeDir}/wan-up-since";
  # Seconds as a decimal string for timeout(1) and ping -W, e.g. 800 -> "0.800".
  probeTimeout =
    let
      ms = hc.timeoutMs;
      frac = toString (mod ms 1000);
    in
    "${toString (ms / 1000)}.${fixedWidthString 3 "0" frac}";

  # WHY: a priority drop alone is not enough. A backup that sees a
  # lower-priority master waits preempt_delay before taking over, so with
  # preemptDelay = 300 a dead WAN would stay master for five minutes. The
  # check therefore yields once (exit 1 -> FAULT -> priority-0 advert, the
  # peer takes over at once) and pins the priority to 1 so this node does not
  # preempt straight back. A node that is already pinned never yields again:
  # if the peer is also pinned (the ISP itself is down) or absent, the LAN
  # VIP stays up somewhere instead of both nodes sitting in FAULT.
  wanHealthScript = writeCheckedShellScript "router-ha-wan-health" ''
    set -u
    PATH=${makeBinPath [ pkgs.coreutils pkgs.gawk pkgs.iproute2 pkgs.iputils pkgs.jq pkgs.util-linux ]}
    wan=${escapeShellArg cfg.wan.interface}
    role=$(cat ${escapeShellArg roleStateFile} 2>/dev/null || echo backup)
    penalty=$(cat ${escapeShellArg wanPenaltyFile} 2>/dev/null || echo 0)
    now=$(date +%s)

    set_penalty() {
      printf '%s\n' "$1" > ${escapeShellArg wanPenaltyFile}.tmp
      mv ${escapeShellArg wanPenaltyFile}.tmp ${escapeShellArg wanPenaltyFile}
    }

    set_yield_reason() {
      printf '%s\n' "$1" > ${escapeShellArg wanYieldReasonFile}.tmp
      mv ${escapeShellArg wanYieldReasonFile}.tmp ${escapeShellArg wanYieldReasonFile}
    }

    if [ "$role" = fault ] && [ "$penalty" = 1 ]; then
      # Stay in FAULT until router_ha_wan_pin has seen the pin; leaving it
      # earlier at full priority could preempt the peer straight back.
      since=$(stat -c %Y ${escapeShellArg wanPenaltyFile} 2>/dev/null || echo 0)
      if [ $((now - since)) -lt 3 ]; then
        exit 1
      fi
    fi

    if [ "$role" != master ]; then
      rm -f ${escapeShellArg wanFailCountFile}
      ${optionalString (hc.retryAfterSec != null) ''
        # The WAN is down on a backup, so it cannot be re-checked here; after
        # retryAfterSec the pin is lifted and the node may preempt (still
        # subject to preemptDelay) to try again.
        if [ "$penalty" = 1 ]; then
          since=$(stat -c %Y ${escapeShellArg wanPenaltyFile} 2>/dev/null || echo "$now")
          if [ $((now - since)) -ge ${toString hc.retryAfterSec} ]; then
            logger -t router-ha "WAN health retry: lifting the priority pin"
            set_penalty 0
            rm -f ${escapeShellArg wanYieldReasonFile}
          fi
        fi
      ''}
      exit 0
    fi

    # The master has just brought the WAN up; give DHCP time to finish.
    since=$(stat -c %Y ${escapeShellArg roleStateFile} 2>/dev/null || echo 0)
    up=$(stat -c %Y ${escapeShellArg wanUpSinceFile} 2>/dev/null || echo 0)
    [ "$up" -gt "$since" ] && since=$up
    if [ $((now - since)) -lt ${toString hc.startupGraceSec} ]; then
      exit 0
    fi

    healthy=0
    yield_reason="wan_health_loss"
    ${if hc.targets == [ ] then ''
      yield_reason="wan_gateway_unreachable"
      gw=$(ip -4 route show default dev "$wan" | awk '$2 == "via" { print $3; exit }')
      if [ -n "$gw" ]; then
        if timeout ${probeTimeout} arping -q -c 1 -w ${toString ((hc.timeoutMs + 999) / 1000)} -I "$wan" "$gw"; then
          healthy=1
          probe_loss=0
        else
          probe_loss=1
        fi
        jq -n --arg target "$gw" --argjson loss "$probe_loss" --argjson ts "$now" \
          '{timestamp: $ts, targets: [{target: $target, family: "ipv4", loss: $loss, rtt_seconds: null}]}' \
          > ${escapeShellArg wanProbeJsonFile}.tmp \
          && mv ${escapeShellArg wanProbeJsonFile}.tmp ${escapeShellArg wanProbeJsonFile}
      elif [ -n "$(ip -4 route show default dev "$wan")" ]; then
        # GOTCHA: point-to-point WANs (PPPoE) have no gateway to ARP for.
        healthy=1
      fi
    '' else ''
      # Probe all targets in parallel so the check fits in one interval, while
      # capturing per-target RTT and packet loss for Prometheus and timeline events.
      probe_dir=$(mktemp -d /tmp/router-ha-probe.XXXXXX)
      trap 'rm -rf "$probe_dir"' EXIT
      idx=0
      pids=""
      for t in ${escapeShellArgs hc.targets}; do
        idx=$((idx + 1))
        printf '%s\n' "$t" > "$probe_dir/$idx.target"
        (
          if ping -n -c 1 -W ${probeTimeout} -I "$wan" "$t" > "$probe_dir/$idx.out" 2>/dev/null; then
            echo 0 > "$probe_dir/$idx.rc"
          else
            echo 1 > "$probe_dir/$idx.rc"
          fi
        ) &
        pids="$pids $!"
      done
      for p in $pids; do
        wait "$p" || true
      done

      v4_total=0
      v4_ok=0
      v6_total=0
      v6_ok=0
      targets_json=""
      i=1
      while [ "$i" -le "$idx" ]; do
        t=$(cat "$probe_dir/$i.target")
        rc=$(cat "$probe_dir/$i.rc" 2>/dev/null || echo 1)
        case "$t" in
          *:*) fam="ipv6"; v6_total=$((v6_total + 1)) ;;
          *) fam="ipv4"; v4_total=$((v4_total + 1)) ;;
        esac
        rtt_json="null"
        if [ "$rc" = "0" ]; then
          if [ "$fam" = "ipv6" ]; then
            v6_ok=$((v6_ok + 1))
          else
            v4_ok=$((v4_ok + 1))
          fi
          rtt_ms=$(awk 'match($0, /time=[0-9.]+/) { print substr($0, RSTART + 5, RLENGTH - 5); exit }' "$probe_dir/$i.out" 2>/dev/null || true)
          if [ -n "$rtt_ms" ]; then
            rtt_json=$(awk -v ms="$rtt_ms" 'BEGIN { printf "%.6f", ms / 1000.0 }')
          fi
        fi
        entry=$(jq -n --arg target "$t" --arg family "$fam" --argjson loss "$rc" --argjson rtt "$rtt_json" \
          '{target: $target, family: $family, loss: $loss, rtt_seconds: $rtt}')
        if [ -z "$targets_json" ]; then
          targets_json="$entry"
        else
          targets_json="$targets_json,$entry"
        fi
        i=$((i + 1))
      done
      printf '{"timestamp":%s,"targets":[%s]}\n' "$now" "$targets_json" > ${escapeShellArg wanProbeJsonFile}.tmp
      mv ${escapeShellArg wanProbeJsonFile}.tmp ${escapeShellArg wanProbeJsonFile}

      ${if hc.requireAllFamilies then ''
        v4_pass=1
        v6_pass=1
        [ "$v4_total" -gt 0 ] && [ "$v4_ok" -eq 0 ] && v4_pass=0
        [ "$v6_total" -gt 0 ] && [ "$v6_ok" -eq 0 ] && v6_pass=0
        if [ "$v4_pass" = 1 ] && [ "$v6_pass" = 1 ]; then
          healthy=1
        elif [ "$v6_pass" = 0 ] && [ "$v4_pass" = 1 ]; then
          yield_reason="wan_ipv6_loss"
        elif [ "$v4_pass" = 0 ] && [ "$v6_pass" = 1 ]; then
          yield_reason="wan_ipv4_loss"
        else
          yield_reason="wan_health_loss"
        fi
      '' else ''
        if [ $((v4_ok + v6_ok)) -gt 0 ]; then
          healthy=1
        elif [ "$v6_total" -gt 0 ] && [ "$v4_total" -eq 0 ]; then
          yield_reason="wan_ipv6_loss"
        elif [ "$v4_total" -gt 0 ] && [ "$v6_total" -eq 0 ]; then
          yield_reason="wan_ipv4_loss"
        fi
      ''}
    ''}

    if [ "$healthy" = 1 ]; then
      rm -f ${escapeShellArg wanFailCountFile}
      if [ "$penalty" != 0 ]; then
        logger -t router-ha "WAN ${cfg.wan.interface} healthy again: restoring priority"
        set_penalty 0
        rm -f ${escapeShellArg wanYieldReasonFile}
      fi
      exit 0
    fi

    fails=$(( $(cat ${escapeShellArg wanFailCountFile} 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$fails" > ${escapeShellArg wanFailCountFile}
    if [ "$fails" -lt ${toString hc.failures} ] || [ "$penalty" = 1 ]; then
      exit 0
    fi
    logger -t router-ha "WAN ${cfg.wan.interface} failed $fails checks ($yield_reason): yielding to the peer"
    set_yield_reason "$yield_reason"
    ${emitHaEventScript} wan_yield --reason "$yield_reason" --interface "$wan" --details-file ${escapeShellArg wanProbeJsonFile} || true
    set_penalty 1
    exit 1
  '';

  usePasswordFile = cfg.vrrpPasswordFile != null;
  # INVARIANT: router-ha-vrrp-secret writes "$dir/vrrp-secret.env".
  vrrpSecretEnv = "${runtimeDir}/vrrp-secret.env";
  # Mirrors the runtime check in router-ha-vrrp-secret so the inline password
  # cannot break keepalived.conf parsing either. INVARIANT: no `"` or `\`, so
  # the value cannot escape the quoted auth_pass (braces stay literal there).
  vrrpPasswordCharsOk = pw: builtins.match "[!-~]+" pw != null && builtins.match ".*[\"'\\\\$#!].*" pw == null;

  garpKeywords = {
    masterDelay = "garp_master_delay";
    masterRepeat = "garp_master_repeat";
    lowerPrioDelay = "garp_lower_prio_delay";
    lowerPrioRepeat = "garp_lower_prio_repeat";
    masterRefresh = "garp_master_refresh";
    masterRefreshRepeat = "garp_master_refresh_repeat";
  };
  # WHY: keepalived already sends GARP/unsolicited NA on promotion; tune it
  # here rather than adding arping/ndisc6 notify scripts (discussion 21 Q3).
  garpConfig = concatStringsSep "\n" (
    mapAttrsToList (name: keyword: "${keyword} ${toString cfg.garp.${name}}") (
      filterAttrs (name: _: cfg.garp.${name} != null) garpKeywords
    )
  );

  hasRouterNetworking = hasAttrByPath [ "services" "router-networking" "enable" ] options;
  autoWanNetwork =
    if hasRouterNetworking && config.services.router-networking.enable then
      let
        rn = config.services.router-networking;
        matching = filterAttrs (_: w: w.device == cfg.wan.interface && w.manageWithNetworkd) (
          { primary = rn.wan; } // rn.wans
        );
      in
      if matching != { } then rn.networkNames.wan.${head (attrNames matching)} else null
    else
      null;

  virtualIpAddress = builtins.head (lib.splitString "/" cfg.virtualIp);
  virtualIpIsIpv6 = hasInfix ":" virtualIpAddress;
  # Canonical text of a bare address in the VIP's family, or null if it is
  # not one (prefix length, other family, malformed).
  canonicalVrrpAddress =
    addr:
    if hasInfix "/" addr then
      null
    else if virtualIpIsIpv6 then
      let
        parsed = builtins.tryEval (toLower (lib.network.ipv6.fromString addr).address);
      in
      if hasInfix ":" addr && parsed.success then parsed.value else null
    else
      let
        octets = builtins.match "(0|[1-9][0-9]{0,2})\\.(0|[1-9][0-9]{0,2})\\.(0|[1-9][0-9]{0,2})\\.(0|[1-9][0-9]{0,2})" addr;
      in
      if octets != null && all (o: toInt o <= 255) octets then
        concatMapStringsSep "." (o: toString (toInt o)) octets
      else
        null;

  autoVrrpNetwork =
    if hasRouterNetworking && config.services.router-networking.enable then
      let
        rn = config.services.router-networking;
        matching = filterAttrs (_: iface: iface.device == cfg.vrrpInterface) rn.routedInterfaces;
      in
      if matching != { } then rn.networkNames.routed.${head (attrNames matching)} else null
    else
      null;
  vrrpNet = if cfg.vrrpNetwork == null then { } else config.systemd.network.networks.${cfg.vrrpNetwork} or { };

  ra = cfg.routerAdvertisements;
  # WHY: docs/router-ha-pair-guide.md#peer-wait. Holds keepalived until the peer is
  # audible, so the master-down timer cannot bypass preempt_delay while the
  # LAN port is not forwarding yet. Never fails: a silent peer may be dead.
  peerWaitScript = writeCheckedShellScript "router-ha-peer-wait" ''
    set -u
    deadline=$(( $(${pkgs.coreutils}/bin/date +%s) + ${toString cfg.peerWaitSec} ))
    # VRRP's VRID is the second byte after the IP header. keepalived sends
    # in the VIP's family; IPv6 VRRP (v3) carries no extension headers.
    filter='${
      if virtualIpIsIpv6 then
        "ip6 and ip6[6] = 112 and ip6[41] = ${toString cfg.vrrpId}"
      else
        "ip proto 112 and ip[((ip[0] & 0xf) << 2) + 1] = ${toString cfg.vrrpId}"
    }'
    while :; do
      left=$(( deadline - $(${pkgs.coreutils}/bin/date +%s) ))
      if [ "$left" -le 0 ]; then
        echo "router-ha: no VRRP advert for VRID ${toString cfg.vrrpId} on ${cfg.vrrpInterface} in ${toString cfg.peerWaitSec} s; starting keepalived"
        exit 0
      fi
      # GOTCHA: promiscuous (no -p): the NIC drops the VRRP group until
      # something joins the group, and keepalived has not started yet.
      if ${pkgs.coreutils}/bin/timeout "$left" ${pkgs.tcpdump}/bin/tcpdump -i ${escapeShellArg cfg.vrrpInterface} -c 1 -n "$filter" >/dev/null 2>&1; then
        echo "router-ha: heard a VRRP advert on ${cfg.vrrpInterface}; starting keepalived"
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
  '';
  raOwner = ra.mode == "vrrp-owner";
  raOwnerUnit = "router-ha-ra-owner.service";
  autoRaNetworks =
    if hasRouterNetworking && config.services.router-networking.enable then
      let
        rn = config.services.router-networking;
      in
      mapAttrsToList (name: _: rn.networkNames.routed.${name}) (
        filterAttrs (_: iface: iface.ipv6SendRA) rn.routedInterfaces
      )
    else
      [ ];
  isTrue = v: v == true || elem v [ "yes" "true" "on" "1" ];
  raSendsRa = n: isTrue (config.systemd.network.networks.${n}.networkConfig.IPv6SendRA or false);
  raSenders = filter (n: !(raOwner && elem n ra.networks)) (
    attrNames (filterAttrs (n: _: raSendsRa n) config.systemd.network.networks)
  );
  unknownRaNetworks = filter (
    n: (config.systemd.network.networks.${n}.matchConfig or { }) == { }
  ) ra.networks;
  silentRaNetworks = filter (n: !raSendsRa n) ra.networks;
  # The MASTER's router lifetime: router-networking's routerLifetimeSec, else
  # empty, which resets networkd to its default (1800 s).
  masterRouterLifetime =
    n:
    let
      routed = config.services.router-networking.routedInterfaces or { };
      name = removePrefix "20-router-" n;
      lifetime = if hasPrefix "20-router-" n && routed ? ${name} then routed.${name}.routerLifetimeSec else null;
      lifetime' = ra.masterRouterLifetimeSec.${n} or lifetime;
    in
    if lifetime' == null then "" else toString lifetime';
  vll = ra.virtualLinkLocal;
  # The interface each RA network configures: router-networking's device,
  # else a literal (glob-free) matchConfig.Name.
  raDevice =
    n:
    let
      routed = config.services.router-networking.routedInterfaces or { };
      name = removePrefix "20-router-" n;
      match = config.systemd.network.networks.${n}.matchConfig.Name or null;
    in
    if hasPrefix "20-router-" n && routed ? ${name} then
      routed.${name}.device
    else if isString match && builtins.match ".*[][*? ].*" match == null then
      match
    else
      null;
  unresolvedRaNetworks = filter (n: raDevice n == null) ra.networks;
  badKeepRaNetworks = filter (
    n: !elem (config.systemd.network.networks.${n}.networkConfig.KeepConfiguration or "static") [ "static" "yes" true ]
  ) ra.networks;
  raDevices = unique (filter (d: d != null) (map raDevice ra.networks));
  # WHY: docs/router-ha-ownership.md#virtual-link-local. Clients learn one
  # default router, the shared link-local, and keep it across failovers;
  # a MASTER that dies cannot send the lifetime-0 RA that would retract its
  # own address. Added before networkd advertises and removed before the
  # final RA, so the MASTER advertises from it (the kernel picks the newest
  # link-local) and the final RA retracts the node's own address, not it.
  # GOTCHA: best effort per interface. An absent secondary LAN must not
  # stop promotion before the reload that turns on the MASTER's RAs; its
  # drop-in's Address= adds the address when the link appears.
  vllScript =
    enable:
    concatMapStringsSep "\n" (
      dev:
      if enable then
        ''
          # WHY: Name= may be an alternative name; procfs knows only the
          # primary one.
          if ifname=$(${pkgs.iproute2}/bin/ip -j link show dev ${escapeShellArg dev} 2>/dev/null | ${pkgs.jq}/bin/jq -er '.[0].ifname'); then
            # WHY: unsolicited NA when the address lands, so clients move
            # the shared router to this MAC at once instead of after NUD.
            echo 1 > "/proc/sys/net/ipv6/conf/$ifname/ndisc_notify" || true
            ${pkgs.iproute2}/bin/ip -6 addr replace ${vll}/64 dev "$ifname" nodad \
              || echo "router-ha: cannot add ${vll} to $ifname" >&2
          else
            echo "router-ha: ${dev} is absent; networkd adds ${vll} when it appears" >&2
          fi
        ''
      else
        "${pkgs.iproute2}/bin/ip -6 addr del ${vll}/64 dev ${escapeShellArg dev} 2>/dev/null || true"
    ) raDevices;
  # WHY: the static config advertises router lifetime 0 ("not a default
  # router"); only the MASTER's runtime drop-in restores the real lifetime.
  # A node whose LAN link died could not send its final RA, so its BACKUP
  # adverts clear stale client routes once the link returns. `networkctl
  # reload` reconfigures only the matching links, and networkd advertises at
  # once when RA restarts (sd-radv), so clients switch within seconds.
  raOwnerScript =
    enable:
    writeCheckedShellScript "router-ha-ra-${if enable then "start" else "stop"}" ''
      # Stop is best effort: demotion must finish even if networkd is gone.
      set -u${optionalString enable "e"}
      ${optionalString (vll != null && !enable) (vllScript false)}
      ${concatMapStringsSep "\n" (
        n:
        let
          dir = "/run/systemd/network/${n}.network.d";
          file = "${dir}/90-router-ha-ra.conf";
        in
        if enable then
          ''
            ${pkgs.coreutils}/bin/install -d -m 0755 ${escapeShellArg dir}
            ${pkgs.coreutils}/bin/printf '[IPv6SendRA]\nRouterLifetimeSec=%s\n' ${escapeShellArg (masterRouterLifetime n)} > ${escapeShellArg file}
            ${optionalString (vll != null) ''
              # WHY: the kernel drops link-local addresses with the carrier;
              # networkd restores this one when a secondary LAN comes back.
              ${pkgs.coreutils}/bin/printf '[Address]\nAddress=%s/64\nDuplicateAddressDetection=none\n' ${vll} >> ${escapeShellArg file}
            ''}
          ''
        else
          "${pkgs.coreutils}/bin/rm -f ${escapeShellArg file}"
      ) ra.networks}
      ${optionalString (vll != null && enable) (vllScript true)}
      ${pkgs.systemd}/bin/networkctl reload ${optionalString (!enable) "|| true"}
      ${optionalString (enable && cfg.wan.enable) ''
        # WHY: nch-sny.36.10 — systemd-networkd drops the WAN's DHCPv6-PD
        # `unreachable <prefix>/<len> dev lo proto dhcp` route when a downstream
        # LAN link is reconfigured by `networkctl reload`. If the WAN already
        # holds a delegated prefix and its unreachable route is missing,
        # reconfigure the WAN so networkd re-installs and tracks the route
        # (SendRelease=no keeps the existing IPv4 and PD leases intact).
        if ${pkgs.systemd}/bin/networkctl status --json=short ${escapeShellArg cfg.wan.interface} 2>/dev/null \
          | ${pkgs.jq}/bin/jq -e '(.DHCPv6Client.Prefixes // []) | length > 0' >/dev/null 2>&1; then
          if ! ${pkgs.iproute2}/bin/ip -6 route show proto dhcp | ${pkgs.gnugrep}/bin/grep -q '^unreachable '; then
            ${pkgs.systemd}/bin/networkctl reconfigure ${escapeShellArg cfg.wan.interface}
          fi
        fi
      ''}
    '';
in
{
  options.services.router-ha = {
    enable = mkEnableOption "High Availability using VRRP (Keepalived)";

    role = mkOption {
      type = types.enum [ "master" "backup" ];
      description = "The VRRP role of this node.";
    };

    virtualIp = mkOption {
      type = types.str;
      example = "10.10.10.1/16";
      description = "The virtual IP (VIP) shared between master and backup.";
    };

    vrrpInterface = mkOption {
      type = types.str;
      example = "enp6s18";
      description = "The interface on which to run VRRP.";
    };

    vrrpId = mkOption {
      type = types.int;
      default = 51;
      description = "The VRRP Virtual Router ID (VRID). Must be same on both nodes.";
    };

    vrrpPasswordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = "/run/agenix/router-vrrp-password";
      description = ''
        Runtime path (a string such as `/run/agenix/...`, not a Nix path
        literal, which would place it in the store) of a file holding the VRRP authentication password (one line). It is loaded
        as a systemd credential and substituted into keepalived's runtime config,
        so it never enters the Nix store. Keepalived uses only the first 8
        characters (VRRPv2 `auth_type PASS`). Allowed characters: printable
        ASCII without whitespace, quotes, backslash, `$`, `#` or `!`.

        PASS authentication is sent in clear text on the VRRP link. It stops
        accidental cross-talk between VRRP groups, not an attacker on the LAN.
        Run VRRP only on a trusted segment.
      '';
    };

    vrrpPassword = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Deprecated: the password is written into keepalived.conf in the
        world-readable Nix store. Use `vrrpPasswordFile`. There is no default;
        pairs that relied on the old default `nix-router-ha` must set
        `vrrpPasswordFile` (or, temporarily, this option) on both nodes.
      '';
    };

    priority = mkOption {
      type = types.int;
      default = if cfg.role == "master" then 100 else 50;
      description = "The VRRP priority (higher wins). Defaults based on role.";
    };

    preemptDelay = mkOption {
      type = types.nullOr (types.ints.between 0 1000);
      default = null;
      example = 300;
      description = ''
        Seconds a recovered higher-priority node waits as BACKUP before taking
        the VIP back (keepalived `preempt_delay`, max 1000). Setting it makes
        every node start as BACKUP so priority alone decides; keepalived
        ignores `preempt_delay` on an instance that starts as MASTER. `null`
        keeps the role-based initial state and immediate preemption.
      '';
    };

    peerWaitSec = mkOption {
      type = types.ints.between 0 600;
      default = if cfg.preemptDelay != null then 60 else 0;
      defaultText = literalExpression "if preemptDelay != null then 60 else 0";
      example = 0;
      description = ''
        Seconds keepalived's start waits for a VRRP advert (this `vrrpId`)
        on `vrrpInterface` before it starts anyway. keepalived only applies
        `preemptDelay` while it hears a MASTER; one that hears nothing for
        three advert intervals becomes MASTER at once. A switch port that
        is still in spanning-tree listening/learning after boot hides the
        peer for longer than that, and a rebooted higher-priority node then
        takes the gateway without the hold. The wait ends at the first
        advert, so a node with a live peer starts at once; a node whose
        peer is down waits the full time. Set 0 on a node without a peer.
      '';
    };

    unicastPeers = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "10.10.10.3" ];
      description = ''
        The peer's address on `vrrpInterface`, in the VIP's family and
        without a prefix length. When set, keepalived sends adverts to
        these addresses instead of the VRRP multicast group (224.0.0.18,
        ff02::12). Use it when the LAN does not deliver VRRP multicast
        between the two routers: some switches (IGMP snooping, multicast
        filtering) drop it on one port while UDP multicast and unicast
        still pass. A node that cannot hear its peer becomes MASTER three
        advert intervals after start, which bypasses `preemptDelay` and
        `peerWaitSec`. Set it on both nodes, each listing the other.
      '';
    };

    unicastSrcIp = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "10.10.10.2";
      description = ''
        Source address for unicast adverts (keepalived `unicast_src_ip`).
        `null` uses the primary address of `vrrpInterface`. Only used with
        `unicastPeers`. Required with an IPv6 VIP: keepalived otherwise
        binds to a link-local address and never receives adverts sent to
        the address the peer lists.
      '';
    };

    conntrackSync = {
      enable = mkEnableOption ''
        conntrackd state sync (FTFW) with the peer, so established flows,
        NAT included, survive a failover. Commits the peer's flows on MASTER
        before the WAN comes up (docs/router-ha-pair-guide.md#connection-state-sync)
      '';

      interface = mkOption {
        type = types.str;
        example = "eno1";
        description = ''
          Interface of the sync link. SECURITY: conntrackd does not
          authenticate the peer; use a segment only the two routers share.
        '';
      };

      localAddress = mkOption {
        type = types.str;
        example = "192.168.100.2";
        description = "This node's IPv4 address on `interface`; it must be the interface's primary address (conntrackd sends from the route's preferred source).";
      };

      peerAddress = mkOption {
        type = types.str;
        example = "192.168.100.3";
        description = "The peer's IPv4 address on `interface`; sync uses unicast UDP to it.";
      };

      port = mkOption {
        type = types.port;
        default = 3780;
        description = "UDP port of the sync link.";
      };

      ignoreAddresses = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "10.10.10.2" ];
        description = ''
          Addresses whose flows are not synced, typically this node's own LAN
          and WAN addresses (flows that end on the router itself). Loopback and
          the sync addresses are always ignored.
        '';
      };

      package = mkOption {
        type = types.package;
        default = pkgs.conntrack-tools;
        defaultText = literalExpression "pkgs.conntrack-tools";
        description = "conntrack-tools providing conntrackd.";
      };
    };

    pairStatus = {
      enable = mkOption {
        type = types.bool;
        default = cfg.unicastPeers != [ ] || cfg.conntrackSync.enable;
        defaultText = literalExpression "config.services.router-ha.unicastPeers != [ ] || config.services.router-ha.conntrackSync.enable";
        description = ''
          Run a read-only HTTP status endpoint (`GET /v1/ha`) for `routerctl ha --pair --json`.
          INVARIANT: Strictly read-only; never feeds VRRP election or exposes secrets.
        '';
      };

      port = mkOption {
        type = types.port;
        default = 9198;
        description = "TCP port for the peer-restricted HA status endpoint.";
      };

      interface = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Interface on which the peer reaches the status endpoint (defaults to conntrackSync.interface, else vrrpInterface).";
      };

      peerAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Peer IP allowed to query the status endpoint (defaults to conntrackSync.peerAddress, else first unicastPeers entry).";
      };

      bindAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Local address to bind the status endpoint to (defaults to 0.0.0.0 / ::, restricted by firewall to peerAddress).";
      };
    };

    garp =
      let
        garpOption =
          keyword: description:
          mkOption {
            type = types.nullOr types.ints.unsigned;
            default = null;
            description = "${description} Keepalived `${keyword}`; `null` keeps keepalived's default.";
          };
      in
      {
        masterDelay = garpOption "garp_master_delay" "Seconds after becoming MASTER before the second burst of gratuitous ARP/unsolicited NA (0 disables the second burst; keepalived default 5).";
        masterRepeat = garpOption "garp_master_repeat" "Gratuitous ARP/NA messages per burst on becoming MASTER (keepalived default 5).";
        lowerPrioDelay = garpOption "garp_lower_prio_delay" "Delay for the second burst after a lower-priority advert is seen while MASTER (defaults to masterDelay).";
        lowerPrioRepeat = garpOption "garp_lower_prio_repeat" "Messages per burst after a lower-priority advert is seen while MASTER (defaults to masterRepeat).";
        masterRefresh = garpOption "garp_master_refresh" "Seconds between periodic gratuitous ARP/NA refreshes while MASTER (keepalived default 0, no refresh). Useful when a switch or bridge ages out the VIP's MAC entry.";
        masterRefreshRepeat = garpOption "garp_master_refresh_repeat" "Messages per periodic refresh (keepalived default 1).";
      };

    singleActiveUnits = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "inadyn.service" ];
      description = ''
        Consumer-owned systemd units that should only run on the active router.
        `router-ha` starts them on master promotion and stops them on backup or
        fault transitions. This is intentionally generic and does not claim a
        typed ownership model for every LAN-facing service.
      '';
    };

    serviceClasses = mkOption {
      type = types.attrsOf (types.submodule ({ name, ... }: {
        options = {
          haClass = mkOption {
            type = types.enum [ "gateway-ha" "single-active" "preferred-node-only" ];
            description = ''
              HA ownership class for this service:
              - `gateway-ha`: active/replicated on both nodes (keepalived, conntrackd, Kea HA).
              - `single-active`: runs only on the current VRRP MASTER (`singleActiveUnits`).
              - `preferred-node-only`: pinned to one node that holds local state (e.g. Pangolin/gerbil DB and WireGuard key).
            '';
          };
          unit = mkOption {
            type = types.str;
            default = normalizeUnitName name;
            defaultText = literalExpression ''if lib.hasSuffix ".service" name then name else "''${name}.service"'';
            description = "Systemd unit name for this service.";
          };
          preferredNode = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Required for `preferred-node-only` services: hostname of the node owning the service.";
          };
          description = mkOption {
            type = types.str;
            default = "";
            description = "Optional operator note describing the service's HA behavior.";
          };
        };
      }));
      default = { };
      description = ''
        HA ownership classification for enabled services on this router pair.
        Built-in HA services and `singleActiveUnits` are classified
        automatically; consumers can declare additional `preferred-node-only`
        services so `routerctl ha --pair` and Prometheus alert when their
        preferred node goes down.
      '';
    };

    fence.guards = mkOption {
      type = types.listOf types.path;
      default = [ ];
      example = literalExpression ''
        [ (pkgs.writeShellScript "peer-is-static-primary" "! ping -c1 -W1 192.168.100.98") ]
      '';
      description = ''
        Executables that may refuse promotion. keepalived runs them about
        once a second; while any exits non-zero, or while the abort fence
        marker `/var/lib/router-ha/fenced` exists, this node goes to FAULT:
        it gives up MASTER, sends no adverts and never takes the VIP. Each
        must finish within 5 seconds, or it counts as a refusal.

        The marker is the operator's switch (`routerctl ha fence` /
        `unfence`); guards are the consumer's own conditions. keepalived
        does not start while the marker exists, so a fenced node stays out
        of the election across reboots. A guard takes effect from its first
        run, about a second after keepalived starts.
      '';
    };

    policyFingerprint = mkOption {
      type = types.str;
      internal = true;
      default = "";
      description = ''
        SHA-256 hex digest of the shared-policy derivation (firewall, zones,
        Kea, and VRRP policy excluding per-node fields such as hostnames,
        interface names, roles, priorities, and peer addresses). Exposed in
        `/etc/router-ha/pair.json` and `routerctl ha --pair --json` to make
        pair skew visible without blocking intentional rolling upgrades.
      '';
    };

    sharedPolicyFile = mkOption {
      type = types.nullOr types.path;
      internal = true;
      default = null;
      description = ''
        Store path to the canonical JSON shared-policy derivation hashed by
        `services.router-ha.policyFingerprint`.
      '';
    };
    masterOnlyUnits = mkOption {
      type = types.listOf (types.strMatching ".+\\.(service|socket|timer|path)");
      default = [ ];
      example = [ "pangolin.service" "avahi-daemon.socket" "avahi-daemon.service" ];
      description = ''
        Systemd units that run on the VRRP MASTER only. Like
        `singleActiveUnits`, router-ha starts them on promotion and stops
        them on backup or fault; it also removes them from boot
        (`wantedBy` and `requiredBy`), so a node that boots as BACKUP never
        starts them. Use this for consumer units with no typed owner, such
        as `services.router-ddns.ha.singleActiveOwner`.

        Each unit must be defined by another module. A unit that another
        unit pulls in through `Wants=`, `Requires=` or `Upholds=` still
        starts with that unit; remove those links too.
      '';
    };

    vrrpNetwork = mkOption {
      type = types.nullOr types.str;
      default = autoVrrpNetwork;
      defaultText = literalExpression ''"20-router-<name>" of the router-networking routed interface whose device is vrrpInterface, else null'';
      example = "20-lan";
      description = ''
        Attribute name under `systemd.network.networks` of the VRRP
        interface's `.network`. router-ha sets `KeepConfiguration=static` on
        it: otherwise systemd-networkd removes the VIP (an address it did not
        configure) whenever it reconfigures the link or restarts, and
        keepalived drops to BACKUP. Detected automatically for
        `router-networking` routed interfaces.
      '';
    };

    routerAdvertisements = {
      mode = mkOption {
        type = types.nullOr (types.enum [ "vrrp-owner" "both-nodes" ]);
        default = null;
        description = ''
          Who sends IPv6 Router Advertisements on the shared LANs. Required
          when any systemd-networkd network has `IPv6SendRA` enabled.

          - `"vrrp-owner"`: only the VRRP MASTER advertises itself as a
            default router. `networks` advertise router lifetime 0 in their
            static config ("not a default router"); router-ha adds a runtime
            drop-in with the real lifetime on promotion and removes it on
            demotion, so clients switch routers within seconds.
          - `"both-nodes"`: both nodes advertise, as before. Clients then use
            either node as their IPv6 default router, including a backup
            whose WAN is down; only choose this if each node has its own
            working IPv6 uplink.
        '';
      };

      networks = mkOption {
        type = types.listOf types.str;
        default = autoRaNetworks;
        defaultText = literalExpression ''
          [ "20-router-<name>" for each services.router-networking.routedInterfaces.<name> with ipv6SendRA ]
        '';
        example = [ "20-router-lan" ];
        description = "systemd-networkd network names whose RAs follow the VRRP MASTER in `\"vrrp-owner\"` mode.";
      };

      virtualLinkLocal = mkOption {
        type = types.nullOr (types.strMatching "fe80::[0-9a-fA-F]{1,4}(:[0-9a-fA-F]{1,4}){0,3}");
        default = "fe80::1";
        example = "fe80::53";
        description = ''
          Link-local address the MASTER holds on every network in
          `networks` and sends its RAs from (`"vrrp-owner"` only). Clients
          then know a single IPv6 default router that moves with VRRP, so a
          MASTER that dies without a final RA leaves no stale route behind;
          an unsolicited NA moves it to the new MASTER's MAC. Pick an address
          no other host on those links uses. `null` advertises from each
          node's own link-local address: clients then keep a dead MASTER's
          route until its router lifetime expires.
        '';
      };

      masterRouterLifetimeSec = mkOption {
        type = types.attrsOf (types.ints.between 0 9000);
        default = { };
        example = {
          "20-lan" = 600;
        };
        description = ''
          Router lifetime the MASTER advertises, per network in `networks`.
          `"vrrp-owner"` forces the static `RouterLifetimeSec` to 0, so a value
          set on the network itself is not seen. Unset networks use
          router-networking's `routerLifetimeSec`, else networkd's default
          (1800 s).
        '';
      };
    };

    wan = {
      enable = mkEnableOption "WAN High Availability (MAC cloning and interface toggle)";
      interface = mkOption {
        type = types.str;
        example = "enp2s0";
        description = "The WAN interface to manage.";
      };
      clonedMac = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "00:11:22:33:44:55";
        description = "The Golden MAC address to clone when this node is Master.";
      };
      sharedDhcpIdentity = mkOption {
        type = types.bool;
        default = cfg.wan.clonedMac != null;
        defaultText = literalExpression "wan.clonedMac != null";
        description = ''
          Give the WAN's DHCPv4 and DHCPv6 clients the same identity on both
          nodes: a link-layer DUID built from `clonedMac` and an IAID from its
          last four bytes. Without it each node sends its own machine-id
          DUID, so an ISP that binds the lease or the delegated prefix to the
          DUID hands the new master a different prefix and LAN clients
          renumber. Turning it on changes the DUID once, which can move the
          delegated prefix at the next renewal.
        '';
      };
      network = mkOption {
        type = types.nullOr types.str;
        default = autoWanNetwork;
        defaultText = literalExpression ''"10-router-wan-<name>" of the router-networking WAN whose device is wan.interface, else null'';
        example = "10-wan";
        description = ''
          Attribute name under `systemd.network.networks` of the WAN's
          `.network`. router-ha sets `ActivationPolicy=manual` on it, so
          systemd-networkd never brings the WAN up by itself (at boot or on a
          networkd restart); only VRRP promotion runs `networkctl up`.
          Detected automatically for WANs managed by `router-networking`.
        '';
      };


      healthCheck = {
        enable = mkEnableOption ''
          the WAN health check. While this node is master, it checks the WAN
          every `interval` seconds; after `failures` failed checks in a row it
          hands the VIP and WAN to the peer immediately (regardless of
          `preemptDelay`) and pins its own priority to 1. A pinned node never
          yields again, so if both WANs are bad (an ISP outage) or the peer is
          missing, one node stays master. See docs/router-ha-pair-guide.md'';

        targets = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "1.1.1.1" "9.9.9.9" ];
          description = ''
            Addresses pinged out of the WAN interface; the WAN is healthy if
            any one answers (or at least one per configured address family when
            `requireAllFamilies = true`). Empty (the default) ARPs the IPv4
            default gateway learned on the WAN instead, which catches a dead
            link, NIC or lease without depending on remote hosts. With targets,
            an outage beyond the ISP gateway also triggers failover, although
            the peer usually shares that upstream.
          '';
        };

        requireAllFamilies = mkOption {
          type = types.bool;
          default = false;
          description = ''
            When both IPv4 and IPv6 addresses are listed in `targets`, require
            at least one target in each configured address family to answer.
            If IPv6-only upstream loss occurs while IPv4 still responds, the
            node yields and records `wan_ipv6_loss` as the yield reason.
          '';
        };

        interval = mkOption {
          type = types.ints.between 1 60;
          default = 1;
          description = "Seconds between checks.";
        };

        timeoutMs = mkOption {
          type = types.ints.between 100 10000;
          default = 500;
          description = ''
            Milliseconds to wait for an ARP or ping reply. A healthy WAN
            answers in milliseconds. The whole check (probe plus process
            start-up) must fit in `interval`, so this must leave at least
            300 ms of it free; otherwise keepalived skips overlapping runs
            and detection takes twice as long.
          '';
        };

        failures = mkOption {
          type = types.ints.between 1 100;
          default = 3;
          description = "Consecutive failed checks before this node yields.";
        };

        startupGraceSec = mkOption {
          type = types.ints.unsigned;
          default = 30;
          description = ''
            Seconds after becoming master before checks count, so DHCP can
            finish on the freshly raised WAN.
          '';
        };

        retryAfterSec = mkOption {
          type = types.nullOr types.ints.positive;
          default = 900;
          description = ''
            Seconds after a yield before the pin is lifted. The node can then
            preempt again (after `preemptDelay`) and re-test its WAN; if it is
            still bad it yields again. A backup's WAN is down, so this is the
            only way it can notice a repair. During an ISP outage that affects
            both nodes, each retry moves the VIP twice. `null` never lifts the
            pin; restart keepalived to clear it.
          '';
        };
      };
    };

    transitionScripts = mkOption {
      type = types.attrsOf types.package;
      internal = true;
      readOnly = true;
      description = "Scripts the notify FIFO reader runs per VRRP state (for checks).";
    };

    partitionGuard = {
      enable = mkEnableOption ''
        out-of-band split-brain partition guard (router-yhk). Before raising
        WAN or starting single-active services on a MASTER transition, queries
        the peer's pairStatus endpoint; if the peer still reports MASTER, this
        node refuses takeover, logs a daemon.err alert, and enters keepalived
        FAULT safe mode until VRRP adverts resume or the peer is no longer MASTER'';

      timeoutSec = mkOption {
        type = types.ints.positive;
        default = 2;
        description = "HTTP timeout in seconds when querying the peer's pairStatus endpoint.";
      };

      peerUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional explicit peer status URL (defaults to pairStatus endpoint on the peer's management/sync address).";
      };
    };

    keaSync = {
      enable = mkOption {
        type = types.bool;
        default = false;
        visible = false;
        description = ''
          Deprecated and has no effect. It only opened TCP 8000 on every
          interface. Use `services.router-kea.dhcp4.ha`, which configures Kea
          HA and opens the port to the peer only.
        '';
      };
      peerAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        visible = false;
        description = "Deprecated and has no effect. See `services.router-kea.dhcp4.ha.peerAddress`.";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    # WHY: MASTER-only ownership for consumer units (router-4gf). Keyed by
    # the option's list, never by systemd's own unit names, which would recurse.
    {
      services.router-ha.singleActiveUnits = cfg.masterOnlyUnits;
      systemd = genAttrs (map (type: "${type}s") masterOnlyTypes) (
        types': genAttrs (masterOnlyOf (removeSuffix "s" types')) (_: {
          wantedBy = mkForce [ ];
          requiredBy = mkForce [ ];
        })
      );
      assertions = [
        {
          # GOTCHA: our override alone would create a bare unit file, and
          # switching then fails with "bad unit file setting".
          assertion = undefinedMasterOnlyUnits == [ ];
          message = "services.router-ha.masterOnlyUnits names units no module defines: ${concatStringsSep ", " undefinedMasterOnlyUnits}.";
        }
      ];
    }
    {
      assertions = [
        {
          assertion = !pg.enable || partitionPeerUrl != null;
          message = "services.router-ha.partitionGuard requires partitionGuard.peerUrl or a peer address (via pairStatus.peerAddress, conntrackSync.peerAddress, or unicastPeers).";
        }
        {
          # WHY: keepalived skips an address it cannot parse and falls back
          # to multicast when no peer is left, on a LAN where multicast is
          # what fails. Compare canonical forms so another spelling of the
          # VIP cannot pass.
          assertion = all (p: canonicalVrrpAddress p != null && canonicalVrrpAddress p != canonicalVrrpAddress virtualIpAddress) cfg.unicastPeers;
          message = "services.router-ha.unicastPeers: list the peer's own address on vrrpInterface as a valid ${if virtualIpIsIpv6 then "IPv6" else "IPv4"} address (the VIP's family, ${cfg.virtualIp}), without a prefix length, and not the VIP.";
        }
        {
          assertion = cfg.unicastSrcIp == null || (cfg.unicastPeers != [ ] && canonicalVrrpAddress cfg.unicastSrcIp != null && canonicalVrrpAddress cfg.unicastSrcIp != canonicalVrrpAddress virtualIpAddress);
          message = "services.router-ha.unicastSrcIp needs unicastPeers and this node's own address on vrrpInterface (valid, the VIP's family, no prefix length, not the VIP).";
        }
        {
          # WHY: with an IPv6 VIP keepalived binds its receive socket to a
          # link-local source by default, so adverts the peer sends to this
          # node's global or ULA address never arrive and both become MASTER.
          assertion = !(virtualIpIsIpv6 && cfg.unicastPeers != [ ] && cfg.unicastSrcIp == null);
          message = "services.router-ha.unicastPeers with an IPv6 VIP needs unicastSrcIp: this node's address on vrrpInterface that the peer lists in its unicastPeers.";
        }
        {
          assertion =
            !cts.enable
            || (
              let
                v4 =
                  a:
                  let
                    o = builtins.match "(0|[1-9][0-9]{0,2})\\.(0|[1-9][0-9]{0,2})\\.(0|[1-9][0-9]{0,2})\\.(0|[1-9][0-9]{0,2})" a;
                  in
                  o != null && all (x: toInt x <= 255) o;
              in
              v4 cts.localAddress && v4 cts.peerAddress && cts.localAddress != cts.peerAddress
            );
          message = "services.router-ha.conntrackSync needs distinct IPv4 localAddress and peerAddress (no prefix length) on the sync interface.";
        }
        {
          # WHY: no default password. A rolling upgrade where one node has auth
          # and the other has none makes both nodes MASTER, so make the choice
          # explicit instead of silently changing the wire format.
          assertion = (cfg.vrrpPasswordFile != null) != (cfg.vrrpPassword != null);
          message = "services.router-ha: set exactly one of vrrpPasswordFile (recommended) or the deprecated vrrpPassword. The old default \"nix-router-ha\" was removed; see docs/router-ha-pair-guide.md#vrrp-authentication.";
        }
        {
          # SECURITY: a path literal such as ./vrrp-password resolves into the
          # world-readable store (flake sources live there).
          assertion = cfg.vrrpPasswordFile == null || !(hasPrefix builtins.storeDir (toString cfg.vrrpPasswordFile));
          message = "services.router-ha.vrrpPasswordFile must be a runtime path (e.g. /run/agenix/...), not a file in the Nix store; use a string path, not a path literal.";
        }
        {
          assertion = cfg.vrrpPassword == null || vrrpPasswordCharsOk cfg.vrrpPassword;
          message = "services.router-ha.vrrpPassword must be printable ASCII without whitespace, quotes, backslash, $, # or !.";
        }
        {
          assertion =
            let
              vipIp = head (splitString "/" cfg.virtualIp);
              routedIfaces = config.services.router-networking.routedInterfaces or { };
              wanIfaces = config.services.router-networking.wanInterfaces or { };
              allStaticIps =
                (map (i: head (splitString "/" i.ipv4Address)) (attrValues routedIfaces))
                ++ (map (i: head (splitString "/" i.ipv4Address)) (filter (w: w.mode == "static" && w.ipv4Address != null) (attrValues wanIfaces)));
            in
              !elem vipIp allStaticIps;
          message = "services.router-ha: VRRP virtual IP (${cfg.virtualIp}) collides with a static interface IP address.";
        }
        {
          assertion =
            let
              routedIfaces = config.services.router-networking.routedInterfaces or { };
              matching = filter (i: i.device == cfg.vrrpInterface) (attrValues routedIfaces);
            in
              if matching == [ ] then true
              else
                let
                  targetIface = head matching;
                  ipLib = import ./lib/ip.nix { inherit lib; };
                in
                  ipLib.cidrContains targetIface.ipv4Address cfg.virtualIp;
          message = "services.router-ha: VRRP virtual IP (${cfg.virtualIp}) must be in the same subnet as vrrpInterface ${cfg.vrrpInterface}.";
        }
        {
          # WHY: keepalived never lowers address-owner priority 255, so the
          # pin would not hold and a node with a dead WAN would preempt back.
          assertion = !wanHealthEnabled || cfg.priority < 255;
          message = "services.router-ha.wan.healthCheck needs priority below 255; keepalived does not lower address-owner priority, so the WAN pin could not hold.";
        }
        {
          # WHY: with 800 ms of a 1 s interval the script's own start-up
          # overran on a loaded host; keepalived then skipped every other
          # run and a 3-failure yield took ~6 s instead of ~3 s.
          assertion = !wanHealthEnabled || hc.timeoutMs + 300 <= hc.interval * 1000;
          message = "services.router-ha.wan.healthCheck.timeoutMs must leave at least 300 ms of interval free (timeoutMs <= interval*1000 - 300).";
        }
        {
          # WHY: a backup advertising itself as default router black-holes
          # IPv6 for the clients that pick it, since its WAN is down.
          assertion = raSenders == [ ] || ra.mode == "both-nodes";
          message =
            if ra.mode == "vrrp-owner" then
              "services.router-ha.routerAdvertisements: networks ${concatStringsSep ", " raSenders} send RAs but are not in routerAdvertisements.networks."
            else
              ''
                services.router-ha: networks ${concatStringsSep ", " raSenders} send IPv6 Router
                Advertisements on both nodes. Set services.router-ha.routerAdvertisements.mode
                to "vrrp-owner" (only the MASTER advertises) or "both-nodes".
              '';
        }
        {
          # WHY: anything else lets networkd delete the VIP on reconfigure.
          assertion = cfg.vrrpNetwork == null || elem (vrrpNet.networkConfig.KeepConfiguration or "static") [ "static" "yes" true ];
          message = "services.router-ha: ${toString cfg.vrrpNetwork} sets KeepConfiguration=${toString (vrrpNet.networkConfig.KeepConfiguration or "")}; the VRRP network needs \"static\" or \"yes\" so networkd keeps the VIP.";
        }
        {
          # WHY: anything else lets the MASTER's reload delete the address.
          assertion = !raOwner || vll == null || badKeepRaNetworks == [ ];
          message = "services.router-ha.routerAdvertisements.virtualLinkLocal: ${concatStringsSep ", " badKeepRaNetworks} set KeepConfiguration to something other than \"static\" or \"yes\"; networkd would delete the virtual link-local on reload.";
        }
        {
          assertion = !raOwner || vll == null || unresolvedRaNetworks == [ ];
          message = "services.router-ha.routerAdvertisements.virtualLinkLocal needs each network's interface; ${concatStringsSep ", " unresolvedRaNetworks} match no single interface name (set matchConfig.Name to one interface, or virtualLinkLocal = null).";
        }
        {
          assertion = !raOwner || all (n: elem n ra.networks) (attrNames ra.masterRouterLifetimeSec);
          message = "services.router-ha.routerAdvertisements.masterRouterLifetimeSec names networks that are not in routerAdvertisements.networks.";
        }
        {
          assertion = cfg.vrrpNetwork == null || (vrrpNet.matchConfig.Name or null) == cfg.vrrpInterface;
          message = "services.router-ha.vrrpNetwork \"${toString cfg.vrrpNetwork}\" must name the systemd.network.networks attribute whose matchConfig.Name is ${cfg.vrrpInterface}.";
        }
        {
          # WHY: the RA drop-in reconfigures links; without KeepConfiguration
          # the MASTER would delete its own VIP and flap.
          assertion = !raOwner || cfg.vrrpNetwork != null;
          message = "services.router-ha.routerAdvertisements.mode = \"vrrp-owner\" needs services.router-ha.vrrpNetwork (none detected for ${cfg.vrrpInterface}).";
        }
        {
          assertion = !raOwner || (ra.networks != [ ] && unknownRaNetworks == [ ] && silentRaNetworks == [ ]);
          message =
            if ra.networks == [ ] then
              "services.router-ha.routerAdvertisements.mode = \"vrrp-owner\" needs at least one network in routerAdvertisements.networks."
            else if unknownRaNetworks != [ ] then
              "services.router-ha.routerAdvertisements.networks names unknown systemd-networkd networks: ${concatStringsSep ", " unknownRaNetworks}."
            else
              "services.router-ha.routerAdvertisements.networks ${concatStringsSep ", " silentRaNetworks} do not send RAs (IPv6SendRA); remove them from the list.";
        }
        {
          # WHY: Kea HA needs both servers running; stopping the backup's Kea
          # on every VRRP transition would force partner-down on the master.
          assertion = keaHaEnabled -> !(elem "kea-dhcp4-server.service" cfg.singleActiveUnits || elem "kea-dhcp4-server" cfg.singleActiveUnits);
          message = ''
            services.router-ha: kea-dhcp4-server is in singleActiveUnits while
            services.router-kea.dhcp4.ha is enabled. Kea HA runs on both nodes;
            choose one DHCP model (see docs/router-dhcp-single-active.md).
          '';
        }
        {
          assertion = unclassifiedSingleActiveUnits == [ ];
          message = "services.router-ha.singleActiveUnits contains units without a matching single-active entry in services.router-ha.serviceClasses: ${concatStringsSep ", " unclassifiedSingleActiveUnits}.";
        }
        {
          assertion = invalidPreferredNodeServices == [ ];
          message = "services.router-ha.serviceClasses preferred-node-only services must set preferredNode: ${concatStringsSep ", " invalidPreferredNodeServices}.";
        }
      ];

      # Automatically classify built-in HA services and singleActiveUnits (mkDefault
      # so consumers can override descriptions or declare preferred-node-only units).
      services.router-ha.serviceClasses =
        {
          keepalived = {
            haClass = mkDefault "gateway-ha";
            unit = mkDefault "keepalived.service";
            description = mkDefault "VRRP election and virtual IP ownership";
          };
        }
        // optionalAttrs cts.enable {
          conntrackd = {
            haClass = mkDefault "gateway-ha";
            unit = mkDefault "conntrackd.service";
            description = mkDefault "Stateful connection tracking replication";
          };
        }
        // optionalAttrs keaHaEnabled {
          kea-dhcp4 = {
            haClass = mkDefault "gateway-ha";
            unit = mkDefault "kea-dhcp4-server.service";
            description = mkDefault "Kea DHCPv4 hot-standby HA";
          };
        }
        // optionalAttrs ndpProxySingleActiveOwner {
          router-ndp-proxy = {
            haClass = mkDefault "single-active";
            unit = mkDefault "router-ndp-proxy.service";
            description = mkDefault "NDP proxy active only on VRRP MASTER";
          };
        }
        // optionalAttrs pangolinEnabled {
          pangolin = {
            haClass = mkDefault "preferred-node-only";
            unit = mkDefault "pangolin.service";
            preferredNode = mkDefault config.networking.hostName;
            description = mkDefault "Pangolin/gerbil state and WireGuard key pinned to preferred node";
          };
        }
        // listToAttrs (map (u:
          let
            norm = normalizeUnitName u;
            key = removeSuffix ".service" norm;
          in
          nameValuePair key {
            haClass = mkDefault "single-active";
            unit = mkDefault norm;
            description = mkDefault "Single-active unit managed by VRRP MASTER";
          }
        ) cfg.singleActiveUnits);

      warnings =
        optional (cfg.vrrpPassword != null)
          "services.router-ha.vrrpPassword puts the VRRP password in the Nix store; use vrrpPasswordFile instead."
        ++ optional (cfg.keaSync.enable || cfg.keaSync.peerAddress != null) ''
          services.router-ha.keaSync is deprecated and has no effect. It used to
          open TCP 8000 on every interface. Configure services.router-kea.dhcp4.ha
          instead; it opens the HA port to the peer only.
        '';

      boot.kernel.sysctl = {
        "net.ipv4.ip_nonlocal_bind" = mkIf (!virtualIpIsIpv6) 1;
        "net.ipv6.ip_nonlocal_bind" = mkIf virtualIpIsIpv6 1;
      };

      systemd.services.router-ha-initial-role-state = {
        description = "Seed router HA runtime role state";
        wantedBy = [ "multi-user.target" ];
        before = [ "keepalived.service" ];
        enableStrictShellChecks = true;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ${backupRoleScript}
        '';
      };

      services.router-ha.transitionScripts = {
        master = notifyMasterScript;
        backup = notifyBackupScript;
        fault = notifyFaultScript;
        stop = keepalivedStopScript;
        reader = notifyFifoReader;
      };

      # Keepalived for VRRP
      services.keepalived = {
        enable = true;
        enableScriptSecurity = true;
        extraGlobalDefs = ''
          script_user root
          ${optionalString hasNotifyHooks ''
            vrrp_notify_fifo ${notifyFifo}
            vrrp_notify_fifo_script "${notifyFifoReader}"
            # WHY: a reload replaces the reader and can drop a queued event;
            # replaying the current state lets the new reader re-apply it.
            fifo_write_vrrp_states_on_reload
          ''}
        '';
        vrrpInstances.main = {
          # INVARIANT: with preemptDelay every node starts BACKUP; keepalived
          # ignores preempt_delay on a MASTER-start instance.
          state = if cfg.role == "master" && cfg.preemptDelay == null then "MASTER" else "BACKUP";
          interface = cfg.vrrpInterface;
          virtualRouterId = cfg.vrrpId;
          priority = cfg.priority;
          # WHY: docs/router-ha-pair-guide.md#unicast-peers (LANs that drop VRRP multicast).
          inherit (cfg) unicastPeers unicastSrcIp;
          virtualIps = [
            { addr = cfg.virtualIp; }
          ];
          trackScripts =
            [
              "router_ha_fence"
              "router_ha_handover_yield"
              "router_ha_handover_pin"
            ]
            ++ optionals wanHealthEnabled [
              "router_ha_wan_health"
              "router_ha_wan_pin"
            ]
            ++ optionals pg.enable [
              "router_ha_partition_guard"
            ];
          extraConfig = ''
            ${optionalString (cfg.preemptDelay != null) "preempt_delay ${toString cfg.preemptDelay}"}
            ${garpConfig}
            authentication {
              auth_type PASS
              auth_pass "${if usePasswordFile then "$ROUTER_HA_VRRP_PASS" else cfg.vrrpPassword}"
            }
          '';
        };
      };

      services.keepalived.vrrpScripts =
        {
          # SECURITY: no weight, so a refusal is FAULT, not a lower priority:
          # a fenced node never wins the election, whatever the peer's state.
          router_ha_fence = {
            script = "${fenceScript}";
            interval = 1;
            timeout = fenceGuardTimeoutSec * length cfg.fence.guards + 2;
            fall = 1;
            rise = 1;
            user = "root";
          };
          # WHY: Planned handover (router-23p) yields briefly (FAULT -> priority-0
          # advert) so the peer promotes immediately without waiting for preempt_delay,
          # while keepalived stays running the whole time.
          router_ha_handover_yield = {
            script = "${writeCheckedShellScript "router-ha-handover-yield" ''
              until=$(${pkgs.coreutils}/bin/cat ${escapeShellArg handoverYieldFile} 2>/dev/null || echo 0)
              now=$(${pkgs.coreutils}/bin/date +%s)
              if [ -n "$until" ] && [ "$until" -gt "$now" ] 2>/dev/null; then
                exit 1
              fi
              if [ -f ${escapeShellArg handoverYieldFile} ]; then
                ${pkgs.coreutils}/bin/rm -f ${escapeShellArg handoverYieldFile}
              fi
              exit 0
            ''}";
            interval = 1;
            fall = 1;
            rise = 1;
            user = "root";
          };
          # WHY: Suppresses preemption back for the handover hold duration by
          # pinning priority to 1; once the timestamp expires (or --cancel deletes
          # the file), normal priority returns automatically for hand-back.
          router_ha_handover_pin = {
            script = "${writeCheckedShellScript "router-ha-handover-pin" ''
              until=$(${pkgs.coreutils}/bin/cat ${escapeShellArg handoverUntilFile} 2>/dev/null || echo 0)
              now=$(${pkgs.coreutils}/bin/date +%s)
              if [ -n "$until" ] && [ "$until" -gt "$now" ] 2>/dev/null; then
                exit 1
              fi
              if [ -f ${escapeShellArg handoverUntilFile} ]; then
                ${pkgs.coreutils}/bin/rm -f ${escapeShellArg handoverUntilFile}
              fi
              exit 0
            ''}";
            interval = 1;
            weight = -253;
            fall = 1;
            rise = 1;
            user = "root";
          };
        }
        // optionalAttrs pg.enable {
          # WHY: While partitionGuardFile is present, hold keepalived in FAULT
          # (no weight -> FAULT drops VIP immediately) until VRRP adverts resume
          # on vrrpInterface or the peer stops reporting MASTER over pairStatus.
          router_ha_partition_guard = {
            script = "${writeCheckedShellScript "router-ha-partition-guard-track" ''
              set -u
              if [ ! -f ${escapeShellArg partitionGuardFile} ]; then
                exit 0
              fi
              state=$(${pkgs.coreutils}/bin/cat ${escapeShellArg partitionGuardFile} 2>/dev/null || true)
              if [ "$state" != "latched" ]; then
                # INVARIANT: Return 1 at least once so keepalived transitions
                # MASTER -> FAULT (withdrawing the VIP) before the guard can
                # clear and trigger a fresh FAULT -> BACKUP/MASTER election.
                tmp="${partitionGuardFile}.tmp.$$"
                ${pkgs.coreutils}/bin/printf 'latched\n' > "$tmp"
                ${pkgs.coreutils}/bin/chmod 0644 "$tmp"
                ${pkgs.coreutils}/bin/mv -f "$tmp" ${escapeShellArg partitionGuardFile}
                exit 1
              fi
              filter='${
                if virtualIpIsIpv6 then
                  "ip6 and ip6[6] = 112 and ip6[41] = ${toString cfg.vrrpId}"
                else
                  "ip proto 112 and ip[((ip[0] & 0xf) << 2) + 1] = ${toString cfg.vrrpId}"
              }'
              if ${pkgs.coreutils}/bin/timeout 2 ${pkgs.tcpdump}/bin/tcpdump -i ${escapeShellArg cfg.vrrpInterface} -Q in --immediate-mode -p -c 1 -n "$filter" >/dev/null 2>&1; then
                ${pkgs.coreutils}/bin/rm -f ${escapeShellArg partitionGuardFile}
                ${pkgs.util-linux}/bin/logger -t router-ha -p daemon.notice \
                  "PARTITION GUARD: cleared (VRRP adverts resumed on ${cfg.vrrpInterface})"
                exit 0
              fi
              ${optionalString (partitionPeerUrl != null) ''
                peer_json=$(${pkgs.curl}/bin/curl -fsS --max-time ${toString pg.timeoutSec} ${escapeShellArg partitionPeerUrl} 2>/dev/null || true)
                peer_role=""
                if [ -n "$peer_json" ]; then
                  peer_role=$(printf '%s' "$peer_json" | ${pkgs.jq}/bin/jq -r '.vrrp.role // ""' 2>/dev/null || true)
                fi
                if [ "$peer_role" != "master" ]; then
                  ${pkgs.coreutils}/bin/rm -f ${escapeShellArg partitionGuardFile}
                  ${pkgs.util-linux}/bin/logger -t router-ha -p daemon.notice \
                    "PARTITION GUARD: cleared (peer no longer reports MASTER)"
                  exit 0
                fi
              ''}
              exit 1
            ''}";
            # WHY: Size timeout to cover the 2s tcpdump window + pg.timeoutSec HTTP
            # probe + shell overhead so keepalived never kills the script before it
            # can clear the latch when the peer is unreachable.
            interval = pg.timeoutSec + 3;
            timeout = pg.timeoutSec + 5;
            fall = 1;
            rise = 1;
            user = "root";
          };
        }
        // optionalAttrs wanHealthEnabled {
          router_ha_wan_health = {
            script = "${wanHealthScript}";
            inherit (hc) interval;
            # The script counts failures itself; keepalived acts on each result.
            timeout = hc.interval + 5;
            fall = 1;
            rise = 1;
            user = "root";
          };
          # GOTCHA: a track_file would react faster, but the nixpkgs module
          # renders extraConfig after the instances, and keepalived ignores a
          # track_file referenced before it is declared.
          router_ha_wan_pin = {
            script = "${writeCheckedShellScript "router-ha-wan-pin" ''
              [ "$(${pkgs.coreutils}/bin/cat ${escapeShellArg wanPenaltyFile} 2>/dev/null)" != 1 ]
            ''}";
            interval = 1;
            weight = -253;
            fall = 1;
            rise = 1;
            user = "root";
          };
        };

      # INVARIANT: a keepalived (re)start clears handover, WAN, and partition
      # pins, so a restart is always a fresh start and a manual way to lift any hold early.
      # Ordered between nixpkgs's keepalived-pre-start (1000) and peerWaitScript (mkAfter 1500).
      systemd.services.keepalived.serviceConfig.ExecStartPre = mkOrder 1200 (
        [ "+${pkgs.coreutils}/bin/rm -f ${handoverUntilFile} ${handoverYieldFile} ${partitionGuardFile}" ]
        ++ optionals wanHealthEnabled [
          "+${pkgs.coreutils}/bin/rm -f ${wanPenaltyFile} ${wanFailCountFile}"
        ]
      );

      # SECURITY: a node fenced before a reboot must not elect itself before
      # the track script's first run; keepalived waits for `unfence`.
      systemd.services.keepalived.unitConfig.ConditionPathExists = [ "!${fenceFile}" ];
      systemd.tmpfiles.rules = [ "d ${dirOf fenceFile} 0755 root root -" ];

      systemd.services.keepalived.serviceConfig.ExecStopPost = [
        "+${keepalivedStopScript}"
      ];
    }

    (mkIf (cfg.peerWaitSec > 0) {
      systemd.services.keepalived.serviceConfig = {
        ExecStartPre = mkAfter [ "+${peerWaitScript}" ];
        TimeoutStartSec = mkDefault (max 90 (cfg.peerWaitSec + 30));
      };
    })

    (mkIf (raOwner && vll != null) {
      # WHY: the drop-in's reload must not delete the virtual link-local
      # (a foreign address) on the MASTER.
      systemd.network.networks = genAttrs ra.networks (_: {
        networkConfig.KeepConfiguration = mkDefault "static";
      });
    })

    (mkIf (cfg.vrrpNetwork != null) {
      # WHY: keeps keepalived's VIP (a permanent foreign address) across
      # networkd reconfigures and restarts; see the vrrpNetwork option.
      systemd.network.networks.${cfg.vrrpNetwork}.networkConfig.KeepConfiguration = mkDefault "static";
    })

    (mkIf raOwner {
      systemd.network.networks = genAttrs ra.networks (_: {
        ipv6SendRAConfig.RouterLifetimeSec = mkForce 0;
      });

      services.router-ha.singleActiveUnits = [ raOwnerUnit ];

      # Started by router-ha on MASTER, stopped on BACKUP/FAULT.
      systemd.services.router-ha-ra-owner = {
        description = "IPv6 Router Advertisements for the VRRP MASTER";
        after = [ "systemd-networkd.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = raOwnerScript true;
          ExecStop = raOwnerScript false;
        };
      };
    })

    (mkIf cts.enable {
      # WHY: a committed TCP entry starts without the old MASTER's window
      # tracking, so in-flight segments can be judged out of window and
      # dropped as invalid by the new MASTER's firewall; the VM test caught
      # it on a fail-back. Liberal tracking accepts them (the usual setting
      # for conntrackd pairs); the trade-off is in the pair guide.
      boot.kernel.sysctl."net.netfilter.nf_conntrack_tcp_be_liberal" = mkDefault 1;
      # GOTCHA: the sysctl exists only once nf_conntrack is loaded;
      # systemd-sysctl otherwise skips it at boot.
      boot.kernelModules = [ "nf_conntrack" ];
      environment.systemPackages = [ cts.package ];
      # conntrackd's default path, so `conntrackd -s`, `-i` and `-e` work by hand.
      environment.etc."conntrackd/conntrackd.conf".source = conntrackdConf;

      systemd.services.conntrackd = {
        description = "conntrackd connection-state sync with the VRRP peer";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        before = [ "keepalived.service" ];
        serviceConfig = {
          ExecStart = "${cts.package}/bin/conntrackd -C ${conntrackdConf}";
          RuntimeDirectory = "conntrackd";
          Restart = "on-failure";
          RestartSec = 2;
        };
      };
      # WHY: StartupResync sends one request. Right after boot (or a restart
      # during a transition) the sync port can still be learning on the
      # switch, and the request is lost: on 2026-11-28 a rebooted BACKUP
      # missed the MASTER's long-running, flowtable-offloaded flows. Ask
      # again a few times; a duplicate only makes the peer resend its table.
      systemd.services.conntrackd-resync = {
        description = "Repeat conntrackd's resync request while the sync link settles";
        after = [ "conntrackd.service" ];
        bindsTo = [ "conntrackd.service" ];
        wantedBy = [ "conntrackd.service" ];
        enableStrictShellChecks = true;
        serviceConfig.Type = "oneshot";
        script = ''
          for delay in 5 10 15 30; do
            ${pkgs.coreutils}/bin/sleep "$delay"
            if ${pkgs.coreutils}/bin/timeout 10 ${cts.package}/bin/conntrackd -C ${conntrackdConf} -n; then
              ${pkgs.coreutils}/bin/install -d -m 0755 ${escapeShellArg runtimeDir}
              ${pkgs.coreutils}/bin/date +%s > ${escapeShellArg "${runtimeDir}/conntrack-last-sync"}
            else
              echo "router-ha: conntrackd -n failed" >&2
            fi
          done
        '';
      };

      # WHY: conntrackd-resync only runs 4 times at boot. Continuously refresh
      # /run/router-ha/conntrack-last-sync from live replication traffic (with a
      # lightweight `conntrackd -n` probe on idle links) so staleness alerts only
      # fire when peer replication genuinely stops.
      systemd.services.conntrackd-sync-heartbeat = {
        description = "Refresh conntrackd last-sync timestamp from live replication evidence";
        after = [ "conntrackd.service" ];
        bindsTo = [ "conntrackd.service" ];
        enableStrictShellChecks = true;
        serviceConfig.Type = "oneshot";
        script = ''
          set -u
          pkt_file=${escapeShellArg "${runtimeDir}/conntrack-pkt-count"}
          sync_file=${escapeShellArg "${runtimeDir}/conntrack-last-sync"}
          # GOTCHA: the line is "<n> Pckts sent  <m> Pckts recv", so the count is
          # two fields before the end. No match skips the refresh silently.
          read_recv() {
            ${cts.package}/bin/conntrackd -C ${conntrackdConf} -s network 2>/dev/null \
              | ${pkgs.gawk}/bin/awk '/Pckts recv/ { print $(NF-2); exit }'
          }
          prev_recv=$(${pkgs.coreutils}/bin/cat "$pkt_file" 2>/dev/null || echo 0)
          cur_recv=$(read_recv || true)
          [ -n "$cur_recv" ] || exit 0
          if [ "$cur_recv" -le "$prev_recv" ]; then
            ${pkgs.coreutils}/bin/timeout 10 ${cts.package}/bin/conntrackd -C ${conntrackdConf} -n >/dev/null 2>&1 || true
            ${pkgs.coreutils}/bin/sleep 1
            cur_recv=$(read_recv || true)
            [ -n "$cur_recv" ] || exit 0
          fi
          ${pkgs.coreutils}/bin/install -d -m 0755 ${escapeShellArg runtimeDir}
          if [ "$cur_recv" -gt "$prev_recv" ]; then
            ${pkgs.coreutils}/bin/date +%s > "$sync_file.tmp"
            ${pkgs.coreutils}/bin/mv -f "$sync_file.tmp" "$sync_file"
          fi
          ${pkgs.coreutils}/bin/printf '%s\n' "$cur_recv" > "$pkt_file.tmp"
          ${pkgs.coreutils}/bin/mv -f "$pkt_file.tmp" "$pkt_file"
        '';
      };

      systemd.timers.conntrackd-sync-heartbeat = {
        description = "Periodically verify conntrackd peer replication";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "45s";
          OnUnitActiveSec = "30s";
          Unit = "conntrackd-sync-heartbeat.service";
        };
      };

      # WHY: keepalived's MASTER transition commits through conntrackd's socket.
      systemd.services.keepalived.wants = [ "conntrackd.service" ];
      systemd.services.keepalived.after = [ "conntrackd.service" ];
    })

    (mkIf keepWanThroughCarrierLoss {
      # WHY: on carrier loss networkd drops the WAN's DHCP address, and the
      # kernel then deletes the masquerade entries for it while this node is
      # still MASTER; conntrackd syncs those deletes to the peer before the
      # WAN health check yields, so NATed flows were lost on a cable pull.
      # Keeping the configuration for the check's detection time (plus a
      # margin) leaves the entries until the demotion, which stops conntrackd
      # before taking the WAN down. Bounded, because networkctl down on
      # demotion counts as carrier loss too: the address lingers that long.
      systemd.network.networks.${cfg.wan.network}.networkConfig.IgnoreCarrierLoss =
        mkDefault "${toString (hc.interval * hc.failures + 10)}s";
    })

    (mkIf usePasswordFile {
      # SECURITY: the upstream module envsubsts secretFile into
      # /run/keepalived/keepalived.conf (umask 077). systemd reads
      # EnvironmentFile before ExecStartPre, so a separate unit renders it.
      services.keepalived.secretFile = vrrpSecretEnv;

      systemd.services.router-ha-vrrp-secret = {
        description = "Render the router HA VRRP password for keepalived";
        before = [ "keepalived.service" ];
        requiredBy = [ "keepalived.service" ];
        # WHY: PartOf re-renders the secret whenever keepalived restarts, so a
        # rotated password file is picked up without a reboot.
        partOf = [ "keepalived.service" ];
        enableStrictShellChecks = true;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          LoadCredential = [ "vrrp-password:${toString cfg.vrrpPasswordFile}" ];
          UMask = "0077";
        };
        script = ''
          set -euo pipefail
          dir=${escapeShellArg runtimeDir}
          pw=$(${pkgs.coreutils}/bin/head -n1 "$CREDENTIALS_DIRECTORY/vrrp-password" | ${pkgs.coreutils}/bin/tr -d '\r')
          if [ -z "$pw" ]; then
            echo "router-ha: VRRP password file is empty" >&2
            exit 1
          fi
          case "$pw" in
            *[!!-~]* | *[\"\'\\\$\#\!]*)
              echo "router-ha: VRRP password must be printable ASCII without whitespace, quotes, backslash, \$, # or !" >&2
              exit 1
              ;;
          esac
          if [ "''${#pw}" -gt 8 ]; then
            echo "router-ha: keepalived uses only the first 8 characters of the VRRP password" >&2
          fi
          ${pkgs.coreutils}/bin/install -d -m 0755 "$dir"
          ${pkgs.coreutils}/bin/printf 'ROUTER_HA_VRRP_PASS=%s\n' "$pw" > "$dir/vrrp-secret.env.tmp"
          ${pkgs.coreutils}/bin/chmod 0600 "$dir/vrrp-secret.env.tmp"
          ${pkgs.coreutils}/bin/mv "$dir/vrrp-secret.env.tmp" "$dir/vrrp-secret.env"
        '';
      };

      systemd.services.keepalived.after = [ "router-ha-vrrp-secret.service" ];
    })

    (mkIf cfg.wan.enable (
      let
        wanNet = if cfg.wan.network == null then { } else config.systemd.network.networks.${cfg.wan.network} or { };
        matchName = wanNet.matchConfig.Name or null;
        # GOTCHA: router-ha's own ActivationPolicy assignment creates the
        # entry, so existence proves nothing; require it to match the WAN.
        matchesWan =
          if isList matchName then elem cfg.wan.interface matchName
          else if isString matchName then elem cfg.wan.interface (splitString " " matchName)
          else false;
        networkMac = wanNet.linkConfig.MACAddress or null;
      in
      {
        assertions = [
          {
            assertion = matchesWan;
            message = "services.router-ha.wan: set wan.network to the systemd.network.networks attribute whose matchConfig.Name is ${cfg.wan.interface}, so router-ha can give it ActivationPolicy=manual (${if cfg.wan.network == null then "none detected" else "\"${cfg.wan.network}\" does not match ${cfg.wan.interface}"}).";
          }
          {
            # WHY: networkctl reconfigure re-applies [Link] MACAddress, which
            # would undo the cloned MAC before DHCP starts.
            assertion = cfg.wan.clonedMac == null || networkMac == null || networkMac == cfg.wan.clonedMac;
            message = "services.router-ha.wan: network \"${toString cfg.wan.network}\" sets MACAddress=${toString networkMac}, which overrides clonedMac ${toString cfg.wan.clonedMac} on promotion. Remove it (e.g. router-networking wan.macAddress) or make them equal.";
          }
        ];
      }
    ))
    (mkIf (cfg.wan.enable && cfg.wan.sharedDhcpIdentity) {
      assertions = [
        {
          assertion = cfg.wan.clonedMac != null && builtins.match "([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}" cfg.wan.clonedMac != null;
          message = "services.router-ha.wan.sharedDhcpIdentity derives the DUID from wan.clonedMac, which must be set to a MAC such as 02:00:00:00:00:01.";
        }
      ];
    })
    (mkIf (cfg.wan.enable && cfg.wan.sharedDhcpIdentity && cfg.wan.clonedMac != null && cfg.wan.network != null) (
      let
        mac = toLower cfg.wan.clonedMac;
        # DUID-LL (RFC 8415 11.4): hardware type 1 (Ethernet), then the MAC.
        # WHY: explicit raw data, not the link's current address, so the
        # DUID cannot depend on whether the clone was applied yet.
        identity = {
          DUIDType = mkDefault "link-layer";
          DUIDRawData = mkDefault "00:01:${mac}";
          # INVARIANT: same on both nodes; the default IAID hashes the
          # interface name, which can differ between the two machines.
          IAID = mkDefault (fromHexString (concatStrings (drop 2 (splitString ":" mac))));
        };
      in
      {
        systemd.network.networks.${cfg.wan.network} = {
          dhcpV4Config = identity;
          dhcpV6Config = identity;
        };
      }
    ))
    (mkIf (cfg.wan.enable && cfg.wan.network != null) {
      # INVARIANT: manual, not always-down: networkctl up/reconfigure are
      # refused for always-down links, and "up" would re-raise the WAN on
      # the standby whenever networkd restarts.
      systemd.network.networks.${cfg.wan.network} = {
        linkConfig.ActivationPolicy = "manual";
        # WHY: networkd restarts the DHCP clients whenever it reconfigures an
        # up link (a deploy changing this .network does). With SendRelease
        # they release the lease first, and an ISP may then hand out a new
        # address or /56 (docs/router-ha-prior-art.md#adopted-from-this-review).
        dhcpV4Config.SendRelease = mkDefault false;
        dhcpV6Config.SendRelease = mkDefault false;
      };
    })
    (mkIf (cfg.wan.enable && cfg.wan.network != null && cfg.wan.clonedMac != null) {
      # WHY: on a planned handover the old master still holds the cloned
      # MAC's link-local address for a moment. DAD on the new master then
      # marks fe80::...:<mac> dadfailed for good, and DHCPv6/PD never start
      # (seen in vm-router-ha-wan-failover). VRRP already makes the clone
      # exclusive, so duplicate detection only adds that failure.
      systemd.network.networks.${cfg.wan.network}.networkConfig.IPv6DuplicateAddressDetection = mkDefault 0;
      warnings =
        let
          dad = config.systemd.network.networks.${cfg.wan.network}.networkConfig.IPv6DuplicateAddressDetection or 0;
        in
        optional (dad != 0) ''
          services.router-ha.wan: network "${cfg.wan.network}" sets
          IPv6DuplicateAddressDetection=${toString dad} on the cloned-MAC WAN.
          On a planned handover the new master can then mark the shared
          link-local address dadfailed, and DHCPv6/PD never start.
        '';
    })

    # Non-secret HA pair metadata for `routerctl ha --pair --json` (router-8gk).
    (
      let
        ps = cfg.pairStatus;
        effectivePairIface =
          if ps.interface != null then ps.interface
          else if cts.enable then cts.interface
          else cfg.vrrpInterface;
        peerIsIpv6 = effectivePeerAddr != null && hasInfix ":" effectivePeerAddr;
        bindAddr =
          if ps.bindAddress != null then ps.bindAddress
          else if cts.enable then cts.localAddress
          else if cfg.unicastSrcIp != null then cfg.unicastSrcIp
          else if peerIsIpv6 then "::1"
          else "127.0.0.1";
        pairStatusServer = pkgs.writers.writePython3Bin "router-ha-pair-status" {
          flakeIgnore = [ "E501" ];
        } ''
          import http.server
          import importlib.util
          import ipaddress
          import json
          import os
          import socket
          import threading
          import time


          def load_routerctl(path):
              spec = importlib.util.spec_from_file_location("routerctl", path)
              mod = importlib.util.module_from_spec(spec)
              spec.loader.exec_module(mod)
              return mod


          ROUTERCTL = load_routerctl("${../pkgs/router-diag/routerctl.py}")
          CACHE_TTL = float(os.environ.get("PAIR_STATUS_CACHE_TTL", "1.5"))
          ALLOWED_PEERS = set()
          for raw in os.environ.get("PAIR_STATUS_ALLOWED_PEERS", "").split(","):
              raw = raw.strip()
              if raw:
                  try:
                      ALLOWED_PEERS.add(ipaddress.ip_address(raw))
                  except ValueError:
                      pass

          _cache_lock = threading.Lock()
          _cache_ts = 0.0
          _cache_body = None


          def get_cached_ha_json(fresh=False):
              global _cache_ts, _cache_body
              now = time.monotonic()
              with _cache_lock:
                  if not fresh and _cache_body is not None and (now - _cache_ts) < CACHE_TTL:
                      return 200, _cache_body
                  try:
                      data = ROUTERCTL.get_ha_data()
                      body = json.dumps(data).encode("utf-8")
                      _cache_body = body
                      _cache_ts = time.monotonic()
                      return 200, body
                  except Exception as exc:
                      err = json.dumps({"available": False, "reason": f"collector error: {exc}"}).encode("utf-8")
                      return 500, err


          class IPv4Server(http.server.ThreadingHTTPServer):
              allow_reuse_address = True
              request_queue_size = 32


          class IPv6Server(http.server.ThreadingHTTPServer):
              address_family = socket.AF_INET6
              allow_reuse_address = True
              request_queue_size = 32


          class Handler(http.server.BaseHTTPRequestHandler):
              def _peer_allowed(self):
                  if not ALLOWED_PEERS:
                      return True
                  try:
                      addr = ipaddress.ip_address(self.client_address[0])
                      if isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped:
                          addr = addr.ipv4_mapped
                      return addr in ALLOWED_PEERS
                  except ValueError:
                      return False

              def do_GET(self):
                  if not self._peer_allowed():
                      body = b'{"available":false,"reason":"forbidden peer address"}'
                      self.send_response(403)
                      self.send_header("Content-Type", "application/json")
                      self.send_header("Content-Length", str(len(body)))
                      self.end_headers()
                      self.wfile.write(body)
                      return
                  path, _, query = self.path.partition("?")
                  if path in ("/v1/ha/role", "/v1/ha/role/"):
                      # WHY: Fast tmpfs-only role endpoint for partitionGuard; avoids
                      # synchronous Kea/DNS/conntrackd collectors that can exceed the
                      # guard's HTTP timeout budget.
                      role = ROUTERCTL.read_text(ROUTERCTL.HA_ROLE_FILE) or ""
                      body = json.dumps({
                          "vrrp": {
                              "role": role,
                              "partition_guard_active": os.path.exists(ROUTERCTL.HA_PARTITION_GUARD_FILE),
                          }
                      }).encode("utf-8")
                      self.send_response(200)
                      self.send_header("Content-Type", "application/json")
                      self.send_header("Content-Length", str(len(body)))
                      self.end_headers()
                      self.wfile.write(body)
                      return
                  if path in ("/metrics", "/metrics/"):
                      try:
                          local_data = ROUTERCTL.get_ha_data()
                          peer_reachable = None
                          peer_data = None
                          pair_cfg = ROUTERCTL.read_pair_config()
                          if pair_cfg.get("peer_address") or (pair_cfg.get("conntrack_sync") or {}).get("peer_address"):
                              peer_reachable, peer_resp = ROUTERCTL.fetch_peer_ha(timeout=1.5)
                              peer_data = peer_resp if peer_reachable else None
                          body = ROUTERCTL.format_ha_prometheus_metrics(
                              local_data,
                              peer_data=peer_data,
                              peer_reachable=peer_reachable,
                          ).encode("utf-8")
                          self.send_response(200)
                          self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
                          self.send_header("Content-Length", str(len(body)))
                          self.end_headers()
                          self.wfile.write(body)
                      except Exception as exc:
                          err = f"# collector error: {exc}\n".encode("utf-8")
                          self.send_response(500)
                          self.send_header("Content-Type", "text/plain; charset=utf-8")
                          self.send_header("Content-Length", str(len(err)))
                          self.end_headers()
                          self.wfile.write(err)
                      return
                  if path not in ("/v1/ha", "/v1/ha/"):
                      self.send_response(404)
                      self.end_headers()
                      return
                  fresh = "fresh=1" in query.split("&")
                  status, body = get_cached_ha_json(fresh=fresh)
                  self.send_response(status)
                  self.send_header("Content-Type", "application/json")
                  self.send_header("Content-Length", str(len(body)))
                  self.end_headers()
                  self.wfile.write(body)

              def log_message(self, fmt, *args):
                  return


          bind = os.environ.get("PAIR_STATUS_BIND", "127.0.0.1")
          port = int(os.environ.get("PAIR_STATUS_PORT", "9198"))
          cls = IPv6Server if ":" in bind else IPv4Server
          cls((bind, port), Handler).serve_forever()
        '';

        # WHY: Shared-policy fingerprint (router-bdw) hashes only cross-node
        # policy (firewall, zones, Kea, VRRP) and excludes per-node fields
        # (hostName, role, priority, NIC names, unicast/sync/Kea peer IPs) so
        # both nodes of a healthy pair produce the identical digest, while any
        # shared policy drift alters it.
        hasFirewall = options ? services.router-firewall && (config.services.router-firewall.enable or false);
        fwCfg = config.services.router-firewall;
        hasZones = options ? services.router-zones && (config.services.router-zones.enable or false);
        zonesCfg = config.services.router-zones;
        hasKea = options ? services.router-kea && (config.services.router-kea.enable or false);
        keaCfg = config.services.router-kea;
        hasSecurity =
          options ? services.router-security-hardened
          && (config.services.router-security-hardened.enable or false);
        secCfg = config.services.router-security-hardened;
        hasOpt = options ? services.router-optimization;
        optIfaces = if hasOpt then config.services.router-optimization.interfaces else { };
        hasClat = options ? services.router-clat && (config.services.router-clat.enable or false);
        clatCfg = config.services.router-clat;

        wanDevs = unique (
          (if hasFirewall then fwCfg.wanInterfaces else [ ])
          ++ mapAttrsToList (_: iface: iface.device) (filterAttrs (_: iface: iface.role == "wan") optIfaces)
          ++ optional (hasClat && builtins.isString clatCfg.upstreamInterface && clatCfg.upstreamInterface != "") clatCfg.upstreamInterface
        );
        lanDevs = filter (d: !(elem d wanDevs)) (
          unique (
            (if hasFirewall then fwCfg.lanInterfaces else [ ])
            ++ mapAttrsToList (_: iface: iface.device) (filterAttrs (_: iface: iface.role == "lan") optIfaces)
            ++ (if hasClat then clatCfg.listenInterfaces else [ ])
          )
        );
        mgmtDevs = filter (d: !(elem d wanDevs) && !(elem d lanDevs)) (
          unique (
            (if hasFirewall then fwCfg.managementInterfaces else [ ])
            ++ mapAttrsToList (_: iface: iface.device) (filterAttrs (_: iface: iface.role == "management") optIfaces)
          )
        );
        normalizeIfaceName =
          iface:
          if elem iface wanDevs then
            "<wan>"
          else if elem iface lanDevs then
            "<lan>"
          else if elem iface mgmtDevs then
            "<mgmt>"
          else
            iface;
        # WHY: Modules such as router-wireguard (routeToWan), router-openvpn,
        # router-nat64, and router-clat inject quoted local physical NIC names
        # into extraForwardRules and other extra*Rules hooks. Replace those
        # per-node device names with role placeholders so pairs with different
        # physical NICs still produce an identical policy fingerprint.
        ruleReplaceFrom = map (d: "\"${d}\"") (wanDevs ++ lanDevs ++ mgmtDevs);
        ruleReplaceTo =
          (map (_: "\"<wan>\"") wanDevs)
          ++ (map (_: "\"<lan>\"") lanDevs)
          ++ (map (_: "\"<mgmt>\"") mgmtDevs);
        normalizeRuleText =
          text:
          if ruleReplaceFrom == [ ] then
            text
          else
            builtins.replaceStrings ruleReplaceFrom ruleReplaceTo text;

        sharedPolicySpec = {
          firewall =
            if hasFirewall then
              {
                enable = true;
                allowSsh = fwCfg.allowSsh;
                dnsTcpPorts = sort lessThan fwCfg.dnsTcpPorts;
                dnsUdpPorts = sort lessThan fwCfg.dnsUdpPorts;
                lanToWan = fwCfg.lanToWan;
                managementToWan = fwCfg.managementToWan;
                allowTrustedInterconnect = fwCfg.allowTrustedInterconnect;
                enableIpv6 = fwCfg.enableIpv6;
                wanTcpPorts = sort lessThan fwCfg.wanTcpPorts;
                wanUdpPorts = sort lessThan fwCfg.wanUdpPorts;
                trustedTcpPorts = sort lessThan fwCfg.trustedTcpPorts;
                trustedUdpPorts = sort lessThan fwCfg.trustedUdpPorts;
                enableIpv4Masquerade = fwCfg.enableIpv4Masquerade;
                enableNat64Masquerade = fwCfg.enableNat64Masquerade;
                hairpinNat = {
                  enable = fwCfg.hairpinNat.enable;
                  ipv4Cidrs = sort lessThan fwCfg.hairpinNat.ipv4Cidrs;
                };
                # WHY: Omit extraInputRules, extraFilterTableRules, and
                # extraForwardEarlyRules because router-ha, router-zones, and
                # per-node LAN fallback routes inject per-node NIC names and
                # peer IPs into them; zone policies are hashed under `zones`
                # and MAC security under `security`.
                extraInputEarlyRules = normalizeRuleText fwCfg.extraInputEarlyRules;
                extraWanLocalRules = normalizeRuleText fwCfg.extraWanLocalRules;
                extraLanLocalRules = normalizeRuleText fwCfg.extraLanLocalRules;
                extraMgmtLocalRules = normalizeRuleText fwCfg.extraMgmtLocalRules;
                extraForwardRules = normalizeRuleText fwCfg.extraForwardRules;
                extraOutputRules = normalizeRuleText fwCfg.extraOutputRules;
                extraOutputEarlyRules = normalizeRuleText fwCfg.extraOutputEarlyRules;
                extraWanInRules = normalizeRuleText fwCfg.extraWanInRules;
                extraLanInRules = normalizeRuleText fwCfg.extraLanInRules;
                extraMgmtInRules = normalizeRuleText fwCfg.extraMgmtInRules;
                extraIpv6NatRules = normalizeRuleText fwCfg.extraIpv6NatRules;
                extraIpv6PreroutingRules = normalizeRuleText fwCfg.extraIpv6PreroutingRules;
              }
            else
              { enable = false; };
          security =
            if hasSecurity then
              {
                enable = true;
                macSecurity = {
                  enable = secCfg.macSecurity.enable;
                  policy = secCfg.macSecurity.policy;
                  whitelists = sort (
                    a: b:
                    a.interface < b.interface
                    || (a.interface == b.interface && builtins.toJSON a.macs < builtins.toJSON b.macs)
                  ) (
                    mapAttrsToList (iface: macs: {
                      interface = normalizeIfaceName iface;
                      macs = sort lessThan (unique (map toLower macs));
                    }) secCfg.macSecurity.whitelists
                  );
                };
                egressBogonBlocking = {
                  enable = secCfg.egressBogonBlocking.enable;
                  ipv4Cidrs = sort lessThan secCfg.egressBogonBlocking.ipv4Cidrs;
                };
              }
            else
              { enable = false; };
          zones =
            if hasZones then
              {
                enable = true;
                zones = mapAttrs (_: z: {
                  defaultForwardAction = z.defaultForwardAction;
                }) zonesCfg.zones;
                policies = zonesCfg.policies;
              }
            else
              { enable = false; };
          kea =
            if hasKea then
              {
                enable = true;
                dhcp4 = {
                  subnet = keaCfg.dhcp4.subnet;
                  gatewayAddress = keaCfg.dhcp4.gatewayAddress;
                  dnsServers = keaCfg.dhcp4.dnsServers;
                  ntpServers = keaCfg.dhcp4.ntpServers;
                  searchDomains = keaCfg.dhcp4.searchDomains;
                  poolRanges = keaCfg.dhcp4.poolRanges;
                  defaultLeaseTimeSec = keaCfg.dhcp4.defaultLeaseTimeSec;
                  maxLeaseTimeSec = keaCfg.dhcp4.maxLeaseTimeSec;
                  matchClientId = keaCfg.dhcp4.matchClientId;
                  reservations = keaCfg.dhcp4.reservations;
                  ha = {
                    enable = keaCfg.dhcp4.ha.enable;
                    mode = keaCfg.dhcp4.ha.mode;
                    heartbeatDelaySec = keaCfg.dhcp4.ha.heartbeatDelaySec;
                    maxResponseDelaySec = keaCfg.dhcp4.ha.maxResponseDelaySec;
                    maxUnackedClients = keaCfg.dhcp4.ha.maxUnackedClients;
                  };
                };
                ddns =
                  if keaCfg.ddns.enable then
                    {
                      enable = true;
                      forwardZone = keaCfg.ddns.forwardZone;
                      reverseZone = keaCfg.ddns.reverseZone;
                    }
                  else
                    { enable = false; };
              }
            else
              { enable = false; };
          vrrp = {
            vrrpId = cfg.vrrpId;
            virtualIp = cfg.virtualIp;
            preemptDelay = cfg.preemptDelay;
            peerWaitSec = cfg.peerWaitSec;
            routerAdvertisementsMode = cfg.routerAdvertisements.mode;
            singleActiveUnits = sort lessThan (unique cfg.singleActiveUnits);
            serviceClasses = mapAttrs (_: sc: {
              ha_class = sc.haClass;
              unit = normalizeUnitName sc.unit;
              preferred_node = sc.preferredNode;
            }) cfg.serviceClasses;
          };
        };
        sharedPolicyJson = builtins.toJSON sharedPolicySpec;
        sharedPolicyDrv = pkgs.writeText "router-ha-shared-policy.json" sharedPolicyJson;
        sharedPolicyFingerprint = builtins.hashString "sha256" sharedPolicyJson;
      in
      mkMerge [
        {
          services.router-ha.policyFingerprint = sharedPolicyFingerprint;
          services.router-ha.sharedPolicyFile = sharedPolicyDrv;

          # SECURITY: Non-secret metadata only; never includes VRRP password or API tokens.
          environment.etc."router-ha/pair.json".text = builtins.toJSON {
            node_name = config.networking.hostName;
            configuration_revision = config.system.configurationRevision or null;
            policy_fingerprint = sharedPolicyFingerprint;
            configured_role = cfg.role;
            priority = cfg.priority;
            vrrp_interface = cfg.vrrpInterface;
            virtual_ip = cfg.virtualIp;
            peer_address = effectivePeerAddr;
            pair_status_port = ps.port;
            service_classes = mapAttrs (_: sc: {
              ha_class = sc.haClass;
              unit = normalizeUnitName sc.unit;
              preferred_node = sc.preferredNode;
              description = sc.description;
            }) cfg.serviceClasses;
            wan = {
              enabled = cfg.wan.enable;
              interface = if cfg.wan.enable then cfg.wan.interface else null;
            };
            conntrack_sync = {
              enabled = cts.enable;
              interface = if cts.enable then cts.interface else null;
              local_address = if cts.enable then cts.localAddress else null;
              peer_address = if cts.enable then cts.peerAddress else null;
            };
            kea_ha = {
              enabled =
                (config.services.router-kea.enable or false)
                && (config.services.router-kea.dhcp4.ha.enable or false);
            };
            dns = {
              enabled =
                (config.services.router-technitium.enable or false)
                && (config.services.router-technitium.zoneReplication.ha.enable or false);
            };
          };
        }

        (mkIf (ps.enable && effectivePeerAddr != null) {
          # WHY: Read-only peer status endpoint for `routerctl ha --pair --json`
          # (router-8gk). Allows routers without outbound SSH keys to inspect
          # peer readiness before planned handover.
          # INVARIANT: Never feeds VRRP election or modifies router state.
          warnings = optional (bindAddr == "127.0.0.1" || bindAddr == "::1")
            "services.router-ha.pairStatus is enabled, but bindAddress fell back to loopback (${bindAddr}); set pairStatus.bindAddress, conntrackSync, or unicastSrcIp so the peer can reach it.";

          systemd.services.router-ha-pair-status = {
            description = "Read-only HA pair status endpoint for routerctl ha --pair";
            wantedBy = [ "multi-user.target" ];
            after = [ "network.target" ];
            path = [
              pkgs.coreutils
              pkgs.iproute2
              pkgs.systemd
            ] ++ optional cts.enable cts.package;
            environment = {
              PAIR_STATUS_BIND = bindAddr;
              PAIR_STATUS_PORT = toString ps.port;
              PAIR_STATUS_ALLOWED_PEERS = concatStringsSep "," (unique [
                effectivePeerAddr
                bindAddr
                "127.0.0.1"
                "::1"
              ]);
            };
            serviceConfig = {
              ExecStart = "${pairStatusServer}/bin/router-ha-pair-status";
              Restart = "on-failure";
              RestartSec = "3s";
              NoNewPrivileges = true;
              PrivateTmp = true;
              ProtectSystem = "strict";
              ProtectHome = true;
              TasksMax = 32;
              MemoryMax = "128M";
              # WHY: in-process routerctl calls `ip` (AF_NETLINK), Kea/systemd sockets (AF_UNIX), and HTTP (AF_INET/AF_INET6).
              RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
            };
          };

          # WHY: Automatically register the local /metrics endpoint with
          # Prometheus whenever both pairStatus and Prometheus are enabled so
          # router-alerting HA rules always have live series to evaluate.
          services.prometheus.scrapeConfigs = mkIf (config.services.prometheus.enable or false) [
            {
              job_name = "router-ha";
              metrics_path = "/metrics";
              scrape_interval = "15s";
              static_configs = [
                {
                  targets = [ "${if hasInfix ":" bindAddr then "[${bindAddr}]" else bindAddr}:${toString ps.port}" ];
                }
              ];
            }
          ];

          networking.firewall.extraInputRules = mkIf (
            !(hasRouterFirewall && (config.services.router-firewall.enable or false))
            && (config.networking.firewall.enable or false)
            && (config.networking.nftables.enable or false)
          ) ''
            iifname "${effectivePairIface}" ${if peerIsIpv6 then "ip6" else "ip"} saddr ${effectivePeerAddr} tcp dport ${toString ps.port} accept comment "Allow HA pair status from VRRP peer"
          '';
        })

        # Firewall integration
        (if hasRouterFirewall then {
          services.router-firewall = mkIf (config.services.router-firewall.enable or false) {
            # VRRP is IP protocol 112 (multicast, or unicast with unicastPeers)
            extraInputRules = ''
              meta l4proto vrrp accept comment "Allow VRRP traffic"
            '' + optionalString cts.enable ''
              iifname "${cts.interface}" ip saddr ${cts.peerAddress} udp dport ${toString cts.port} accept comment "Allow conntrackd sync from the VRRP peer"
            '' + optionalString (ps.enable && effectivePeerAddr != null) ''
              iifname "${effectivePairIface}" ${if peerIsIpv6 then "ip6" else "ip"} saddr ${effectivePeerAddr} tcp dport ${toString ps.port} accept comment "Allow HA pair status from VRRP peer"
            '';
          };
        } else { })
      ]
    )
  ]);
}
