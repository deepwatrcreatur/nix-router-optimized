#!/usr/bin/env python3
"""
routerctl: Operational Diagnostics CLI and Policy Explainer for NixOS Router
Provides structured observability, `--json` serialization, and compile-time
firewall policy explanation.
"""

import argparse
import json
import os
import re
import subprocess
import sys
from typing import Any

# ANSI Colors
RED = "\033[0;31m"
GREEN = "\033[0;32m"
YELLOW = "\033[1;33m"
BLUE = "\033[0;34m"
BOLD = "\033[1m"
NC = "\033[0m"


def run_cmd(cmd, timeout=5):
    """Run an external command with a bounded timeout and return (rc, stdout, stderr)."""
    try:
        res = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
        )
        return res.returncode, res.stdout, res.stderr
    except subprocess.TimeoutExpired:
        return 124, "", f"Command timed out after {timeout}s: {cmd[0]}"
    except FileNotFoundError:
        return 127, "", f"Command not found: {cmd[0]}"
    except Exception as e:
        return -1, "", str(e)


# ── Subcommand: Interfaces ──────────────────────────────────────────────────


def get_interfaces_data():
    data: dict[str, Any] = {"interfaces": [], "offload_status": None}

    # Fetch brief addresses
    rc, out, _ = run_cmd(["ip", "-brief", "addr", "show"])
    if rc == 0:
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 2:
                dev = parts[0]
                state = parts[1].lower()
                addrs = parts[2:] if len(parts) > 2 else []

                operstate_file = f"/sys/class/net/{dev}/operstate"
                operstate = "unknown"
                if os.path.exists(operstate_file):
                    try:
                        with open(operstate_file) as f:
                            operstate = f.read().strip()
                    except Exception:
                        pass

                data["interfaces"].append(
                    {
                        "device": dev,
                        "state": state,
                        "operstate": operstate,
                        "addresses": addrs,
                    }
                )

    # Check for nic offload status
    offload_file = "/run/router/nic-offload-status.json"
    if os.path.exists(offload_file):
        try:
            with open(offload_file) as f:
                data["offload_status"] = json.load(f)
        except Exception as e:
            data["offload_status"] = {"error": f"Failed to parse offload file: {e}"}

    return data


def cmd_interfaces(args):
    data = get_interfaces_data()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0

    print(f"{YELLOW}--- Interface Status ---{NC}")
    for iface in data["interfaces"]:
        dev = iface["device"]
        state = iface["state"]
        oper = iface["operstate"]
        color = GREEN if oper == "up" else RED
        addrs = ", ".join(iface["addresses"]) if iface["addresses"] else "none"
        print(f"  {BOLD}{dev:<12}{NC} Operstate: {color}{oper:<7}{NC} State: {state:<6} Addresses: {addrs}")

    if data["offload_status"] and "interfaces" in data["offload_status"]:
        print(f"\n{YELLOW}--- Hardware Offload Profiles ---{NC}")
        off_prof = data["offload_status"].get("global_profile", "unknown")
        print(f"  Global Profile: {BOLD}{off_prof}{NC}")
        for dev, info in data["offload_status"]["interfaces"].items():
            driver = info.get("driver", "unknown")
            role = info.get("role", "unknown")
            qdisc = info.get("qdisc", "unknown")
            offloads = info.get("offloads", {})
            lro_eff = offloads.get("lro", {}).get("effective", "unknown")
            gro_eff = offloads.get("gro", {}).get("effective", "unknown")
            print(f"  {dev:<12} Driver: {driver:<10} Role: {role:<6} GRO: {gro_eff:<4} LRO: {lro_eff:<4} Qdisc: {qdisc}")

    return 0


# ── Subcommand: Health ──────────────────────────────────────────────────────


def get_health_data():
    services = [
        "health-mgmt-ip",
        "health-lan-ip",
        "health-wan-carrier",
        "health-wan-ip",
        "nftables",
        "systemd-networkd",
    ]

    checks = []
    all_passed = True
    for svc in services:
        rc, _, _ = run_cmd(["systemctl", "is-active", "--quiet", svc])
        passed = (rc == 0)
        if not passed:
            all_passed = False
        checks.append({
            "service": svc,
            "status": "PASS" if passed else "FAIL",
            "active": passed
        })

    return {
        "checks": checks,
        "allPassed": all_passed
    }


def cmd_health(args):
    data = get_health_data()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0 if data["allPassed"] else 1

    print(f"{YELLOW}--- Router Health Checks ---{NC}")
    for chk in data["checks"]:
        svc = chk["service"]
        status = chk["status"]
        color = GREEN if status == "PASS" else RED
        print(f"  {svc:<24}: {color}{status}{NC}")

    return 0 if data["allPassed"] else 1


# ── Subcommand: VPN ─────────────────────────────────────────────────────────


def get_vpn_data():
    vpn_data: dict[str, dict[str, Any]] = {
        "wireguard": {"active": False, "interfaces": [], "output": ""},
        "tailscale": {"active": False, "status": "not running", "output": ""}
    }

    rc, out, _ = run_cmd(["wg", "show"])
    if rc == 0 and out.strip():
        vpn_data["wireguard"]["active"] = True
        vpn_data["wireguard"]["output"] = out.strip()
        lines = out.strip().splitlines()
        for line in lines:
            if line.startswith("interface:"):
                vpn_data["wireguard"]["interfaces"].append(line.split(":", 1)[1].strip())

    rc, out, _ = run_cmd(["tailscale", "status"])
    if rc == 0 and out.strip():
        vpn_data["tailscale"]["active"] = True
        vpn_data["tailscale"]["status"] = "running"
        vpn_data["tailscale"]["output"] = out.strip()

    return vpn_data


# ── Subcommand: Firewall ────────────────────────────────────────────────────


def get_firewall_summary():
    data: dict[str, Any] = {
        "nftables_available": False,
        "tables": [],
        "active_counters": [],
    }

    rc, out, _ = run_cmd(["nft", "list", "tables"])
    if rc == 0:
        data["nftables_available"] = True
        data["tables"] = [line.strip() for line in out.splitlines() if line.strip()]

        rc_rules, out_rules, _ = run_cmd(["nft", "list", "ruleset"])
        if rc_rules == 0:
            for line in out_rules.splitlines():
                if re.search(r"counter packets [1-9]", line):
                    data["active_counters"].append(line.strip())

    return data


def cmd_firewall_summary(args):
    data = get_firewall_summary()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0

    print(f"{YELLOW}--- Firewall Summary (nftables) ---{NC}")
    if not data["nftables_available"]:
        print(f"{RED}Error: nft command not found or failed to list tables.{NC}")
        return 1

    print("Active tables:")
    if data["tables"]:
        for t in data["tables"]:
            print(f"  {t}")
    else:
        print("  (none)")

    print("\nRuleset statistics (non-zero counters):")
    if data["active_counters"]:
        for c in data["active_counters"]:
            print(f"  {c}")
    else:
        print("  No active counters found.")

    return 0


def cmd_firewall_explain(args):
    manifest_path = getattr(args, "manifest", None) or "/etc/router/policy-manifest.json"
    manifest = None
    if os.path.exists(manifest_path):
        try:
            with open(manifest_path) as f:
                manifest = json.load(f)
        except Exception as e:
            err_data = {"error": f"Failed to load policy manifest from {manifest_path}: {e}"}
            if args.json:
                print(json.dumps(err_data, indent=2))
            else:
                print(f"{RED}{err_data['error']}{NC}")
            return 1

    if not manifest:
        msg = f"Policy manifest not found at {manifest_path} (services.router-zones may not be configured)."
        if args.json:
            print(json.dumps({"error": msg}, indent=2))
        else:
            print(f"{YELLOW}Notice: {msg}{NC}")
        return 1

    src_iface = getattr(args, "src_iface", None)
    dst_iface = getattr(args, "dst_iface", None)
    src_zone = getattr(args, "src_zone", None) or getattr(args, "src_zone_pos", None)
    dst_zone = getattr(args, "dst_zone", None) or getattr(args, "dst_zone_pos", None)
    proto = getattr(args, "proto", "tcp") or "tcp"
    dport = getattr(args, "dport", "any") or "any"

    iface_to_zone = manifest.get("interfaceToZone", {})

    if src_iface and not src_zone:
        src_zone = iface_to_zone.get(src_iface)
    if dst_iface and not dst_zone:
        dst_zone = iface_to_zone.get(dst_iface)

    zones = manifest.get("zones", {})
    policies = manifest.get("policies", [])

    matched_policy = None
    if src_zone and dst_zone:
        for pol in policies:
            if pol.get("fromZone") == src_zone and pol.get("toZone") == dst_zone:
                matched_policy = pol
                break

    decision = "DROP"
    action = "drop"
    chain = f"zone_{src_zone}_forward" if src_zone else "unknown"
    matching_rule = None
    reason = ""

    if matched_policy:
        action = matched_policy.get("action", "accept")
        decision = "ALLOW" if action == "accept" else ("REJECT" if action == "reject" else "DROP")
        matching_rule = f"{src_zone} -> {dst_zone}"
        reason = f"Explicit zone policy match: {src_zone} -> {dst_zone} (action: {action})"
    elif src_zone and src_zone in zones:
        zone_info = zones[src_zone]
        def_action = zone_info.get("defaultForwardAction", "return")
        action = def_action
        if def_action == "return":
            decision = "DROP"
            matching_rule = f"{src_zone} default (return)"
            reason = f"No explicit policy; zone '{src_zone}' default is return (blocked by base router-firewall forward chain)."
        elif def_action == "accept":
            decision = "ALLOW"
            matching_rule = f"{src_zone} default (accept)"
            reason = f"No explicit policy; fell back to zone '{src_zone}' defaultForwardAction: accept."
        else:
            decision = "DROP" if def_action == "drop" else "REJECT"
            matching_rule = f"{src_zone} default ({def_action})"
            reason = f"No explicit policy; fell back to zone '{src_zone}' defaultForwardAction: {def_action}."
    else:
        decision = "UNKNOWN"
        reason = "Could not resolve source or destination interface to a configured zone."

    result = {
        "decision": decision,
        "action": action,
        "srcIface": src_iface,
        "srcZone": src_zone,
        "dstIface": dst_iface,
        "dstZone": dst_zone,
        "proto": proto,
        "dport": dport,
        "chain": chain,
        "matchingRule": matching_rule,
        "reason": reason,
    }

    if args.json:
        print(json.dumps(result, indent=2))
        return 0

    dec_color = GREEN if decision == "ALLOW" else RED
    print(f"{YELLOW}--- Firewall Policy Resolution ---{NC}")
    print(f"  Source Interface:      {src_iface or 'unspecified'} (Zone: {src_zone or 'unknown'})")
    print(f"  Destination Interface: {dst_iface or 'unspecified'} (Zone: {dst_zone or 'unknown'})")
    print(f"  Protocol / Port:       {proto} / {dport}")
    print(f"  Decision:              {dec_color}{BOLD}{decision}{NC}")
    print(f"  Action:                {action}")
    print(f"  Nftables Chain:        {chain}")
    print(f"  Matching Rule:         {matching_rule or 'none'}")
    print(f"  Reason:                {reason}")

    return 0


def cmd_firewall_trace(args):
    src_iface = getattr(args, "src_iface", None) or "any"
    proto = getattr(args, "proto", None) or "ip"
    dport = getattr(args, "dport", None)

    msg = {
        "action": "trace",
        "instructions": (
            "To trace live packets in nftables:\n"
            f"1. Run: nft add rule inet filter forward iifname '{src_iface}' meta nftrace set 1 comment 'routerctl-trace'\n"
            "2. Stream trace events: nft monitor trace\n"
            "3. Cleanup rule: nft delete rule inet filter forward handle <handle>"
        ),
        "filter": {
            "srcIface": src_iface,
            "proto": proto,
            "dport": dport
        }
    }

    if args.json:
        print(json.dumps(msg, indent=2))
        return 0

    print(f"{YELLOW}--- Live Packet Tracing (nftrace) ---{NC}")
    print(msg["instructions"])
    return 0


# ── Subcommand: Status ──────────────────────────────────────────────────────


def cmd_status(args):
    hostname = "unknown"
    if os.path.exists("/proc/sys/kernel/hostname"):
        try:
            with open("/proc/sys/kernel/hostname") as f:
                hostname = f.read().strip()
        except Exception:
            pass

    uptime_str = "unknown"
    if os.path.exists("/proc/uptime"):
        try:
            with open("/proc/uptime") as f:
                sec = float(f.read().split()[0])
                hours = int(sec // 3600)
                mins = int((sec % 3600) // 60)
                uptime_str = f"{hours}h {mins}m ({int(sec)}s)"
        except Exception:
            pass

    ifaces_data = get_interfaces_data()
    health_data = get_health_data()
    vpn_data = get_vpn_data()
    fw_data = get_firewall_summary()

    status_obj = {
        "hostname": hostname,
        "uptime": uptime_str,
        "interfaces": ifaces_data["interfaces"],
        "offload_status": ifaces_data.get("offload_status"),
        "health": health_data,
        "vpn": vpn_data,
        "firewall": fw_data,
    }

    if args.json:
        print(json.dumps(status_obj, indent=2))
        return 0

    print(f"{BOLD}=== NixOS Router Status ({hostname}) ==={NC}")
    print(f"Uptime: {uptime_str}\n")

    cmd_interfaces(args)
    print("")
    cmd_health(args)
    print("")

    print(f"{YELLOW}--- VPN Status ---{NC}")
    wg_status = GREEN + "active" + NC if vpn_data["wireguard"]["active"] else "inactive"
    print(f"  WireGuard: {wg_status}")
    ts_status = GREEN + vpn_data["tailscale"]["status"] + NC if vpn_data["tailscale"]["active"] else "not running"
    print(f"  Tailscale: {ts_status}")
    print("")

    cmd_firewall_summary(args)

    return 0


# ── Subcommand: Diagnostics ─────────────────────────────────────────────────


def cmd_diagnostics(args):
    conntrack_count: int | str = "unknown"
    conntrack_max: int | str = "unknown"
    if os.path.exists("/proc/sys/net/netfilter/nf_conntrack_count"):
        try:
            with open("/proc/sys/net/netfilter/nf_conntrack_count") as f:
                conntrack_count = int(f.read().strip())
        except Exception:
            pass
    if os.path.exists("/proc/sys/net/netfilter/nf_conntrack_max"):
        try:
            with open("/proc/sys/net/netfilter/nf_conntrack_max") as f:
                conntrack_max = int(f.read().strip())
        except Exception:
            pass

    sysctls = {}
    for sc in ["net.ipv4.ip_forward", "net.ipv6.conf.all.forwarding", "net.ipv4.tcp_congestion_control"]:
        path = f"/proc/sys/{sc.replace('.', '/')}"
        if os.path.exists(path):
            try:
                with open(path) as f:
                    sysctls[sc] = f.read().strip()
            except Exception:
                sysctls[sc] = "error"

    data: dict[str, Any] = {
        "conntrack": {
            "count": conntrack_count,
            "max": conntrack_max,
            "utilization_pct": round((conntrack_count / conntrack_max * 100), 2) if isinstance(conntrack_count, int) and isinstance(conntrack_max, int) and conntrack_max > 0 else None
        },
        "sysctl": sysctls,
    }

    if args.json:
        print(json.dumps(data, indent=2))
        return 0

    print(f"{YELLOW}--- System Diagnostics ---{NC}")
    ct_pct = f"({data['conntrack']['utilization_pct']}%)" if data["conntrack"]["utilization_pct"] is not None else ""
    print(f"  Conntrack entries: {conntrack_count} / {conntrack_max} {ct_pct}")
    print("  Key Kernel Parameters:")
    for k, v in sysctls.items():
        print(f"    {k:<35}: {v}")

    return 0


# ── CLI Parser & Backward Compatibility ────────────────────────────────────


# ── Operational state: ha, leases, dns, routes ──────────────────────────────
#
# INVARIANT: every section is {"available": bool, "reason": str|None, ...}
# so scripts can tell "service not configured" from "service broken", and
# the top level carries SCHEMA_VERSION. Bump it on any incompatible change.
# SECURITY: tokens and keepalived.conf (VRRP password) are never printed or
# read into the output.

SCHEMA_VERSION = 1

HA_ROLE_FILE = "/run/router-ha/role"
HA_PENALTY_FILE = "/run/router-ha/wan-penalty"
HA_WAN_YIELD_REASON_FILE = "/run/router-ha/wan-yield-reason"
HA_WAN_PROBE_JSON_FILE = "/run/router-ha/wan-probe.json"
HA_RECOVERY_JSON_FILE = "/run/router-ha/recovery.json"
HA_TRANSITIONS_JSON_FILE = "/run/router-ha/transitions.json"
HA_PEER_SERVICES_JSON_FILE = "/run/router-ha/peer-services.json"
HA_EVENT_SYSLOG_TAG = "router-ha-event"
KEA_DHCP4_SOCKET = "/run/kea/dhcp4.sock"
KEA_DHCP4_LEASES = "/var/lib/kea/dhcp4.leases"
TECHNITIUM_TOKEN_FILE = "/var/lib/private/technitium-dns-server/nix-router-api-token"
TECHNITIUM_API = "http://127.0.0.1:5380/api"
HA_PAIR_CONFIG_FILE = "/etc/router-ha/pair.json"
HA_CONNTRACK_LAST_SYNC_FILE = "/run/router-ha/conntrack-last-sync"
HA_HANDOVER_UNTIL_FILE = "/run/router-ha/handover-until"
HA_HANDOVER_YIELD_FILE = "/run/router-ha/handover-yield-until"
HA_PARTITION_GUARD_FILE = "/run/router-ha/partition-guard"
# SECURITY: the abort fence; router-ha's keepalived track script and unit
# condition read this fixed path (modules/router-ha.nix fenceFile).
HA_FENCE_FILE = "/var/lib/router-ha/fenced"
KEA_HEALTHY_STATES = frozenset({"load-balancing", "hot-standby"})
DEFAULT_CONNTRACK_MAX_AGE = 300


def unavailable(reason, **extra):
    out = {"available": False, "reason": reason}
    out.update(extra)
    return out


def read_text(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return None


def unit_active(unit):
    rc, out, _ = run_cmd(["systemctl", "is-active", unit])
    return out.strip() == "active"


def kea_command(command, arguments=None, sock_path=KEA_DHCP4_SOCKET, timeout=3.0):
    """Send one command to a Kea control socket; return (response, error)."""
    import socket

    if not os.path.exists(sock_path):
        return None, f"control socket {sock_path} not found"
    req = {"command": command}
    if arguments is not None:
        req["arguments"] = arguments
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(timeout)
            s.connect(sock_path)
            s.sendall(json.dumps(req).encode())
            buf = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                buf += chunk
                try:
                    return json.loads(buf.decode()), None
                except ValueError:
                    continue
            return json.loads(buf.decode()), None
    except PermissionError:
        return None, f"permission denied on {sock_path} (run as root)"
    except (OSError, ValueError) as e:
        return None, f"control socket error: {e}"


def get_kea_ha_state():
    resp, err = kea_command("ha-heartbeat")
    if err:
        return unavailable(err)
    if resp.get("result") != 0:
        # result 2: unsupported command, i.e. the HA hook is not loaded.
        return unavailable(f"Kea HA not enabled ({resp.get('text', 'no text')})")
    args = resp.get("arguments") or {}
    return {
        "available": True,
        "reason": None,
        "state": args.get("state"),
        "scopes": args.get("scopes", []),
        "unsent_update_count": args.get("unsent-update-count"),
    }


def read_pair_config(path=HA_PAIR_CONFIG_FILE):
    raw = read_text(path)
    if not raw:
        return {}
    try:
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except ValueError:
        return {}


def parse_conntrackd_cache_stats(text):
    """Parse `conntrackd -s cache` into (internal_active, external_active)."""
    internal = None
    external = None
    section = None
    for line in text.splitlines():
        if line.startswith("cache:internal"):
            section = "internal"
        elif line.startswith("cache:external"):
            section = "external"
        m = re.search(r"active objects:\s+(\d+)", line)
        if m:
            val = int(m.group(1))
            if section == "internal":
                internal = val
            elif section == "external":
                external = val
    return internal, external


def parse_conntrackd_network_stats(text):
    """Parse `conntrackd -s network` into (packets_sent, packets_recv)."""
    m = re.search(r"(\d+)\s+Pckts sent\s+(\d+)\s+Pckts recv", text)
    if not m:
        return None, None
    return int(m.group(1)), int(m.group(2))


def get_conntrack_state(pair_cfg=None):
    import time

    pair_cfg = pair_cfg or {}
    cts_cfg = pair_cfg.get("conntrack_sync") or {}
    configured = bool(cts_cfg.get("enabled", False))
    active = unit_active("conntrackd.service")
    if not active:
        reason = (
            "conntrackd.service is not active"
            if configured
            else "conntrackd is not enabled or stopped"
        )
        return unavailable(
            reason,
            configured=configured,
            active=False,
            external_cache_entries=None,
            internal_cache_entries=None,
            packets_sent=None,
            packets_recv=None,
            last_sync_age_seconds=None,
        )

    rc_c, out_c, err_c = run_cmd(["conntrackd", "-s", "cache"])
    if rc_c != 0:
        return unavailable(
            f"conntrackd -s cache failed: {(err_c or out_c).strip() or f'exit {rc_c}'}",
            configured=configured,
            active=True,
            external_cache_entries=None,
            internal_cache_entries=None,
            packets_sent=None,
            packets_recv=None,
            last_sync_age_seconds=None,
        )
    int_entries, ext_entries = parse_conntrackd_cache_stats(out_c)

    rc_n, out_n, _ = run_cmd(["conntrackd", "-s", "network"])
    pkts_sent, pkts_recv = parse_conntrackd_network_stats(out_n) if rc_n == 0 else (None, None)

    now = int(time.time())
    last_sync_age = None
    sync_ts_raw = read_text(HA_CONNTRACK_LAST_SYNC_FILE)
    if sync_ts_raw and sync_ts_raw.isdigit():
        last_sync_age = max(0, now - int(sync_ts_raw))
    elif os.path.exists("/run/conntrackd/conntrackd.ctl"):
        try:
            last_sync_age = max(0, now - int(os.stat("/run/conntrackd/conntrackd.ctl").st_mtime))
        except OSError:
            last_sync_age = None

    return {
        "available": True,
        "reason": None,
        "configured": configured,
        "active": True,
        "external_cache_entries": ext_entries,
        "internal_cache_entries": int_entries,
        "packets_sent": pkts_sent,
        "packets_recv": pkts_recv,
        "last_sync_age_seconds": last_sync_age,
    }


def _read_sysctl_flag(path):
    try:
        with open(path) as f:
            return f.read().strip() == "1"
    except OSError:
        return None


def get_wan_state(pair_cfg=None):
    """Inspect configured WAN interface lease, default-route, and forwarding state."""
    pair_cfg = pair_cfg or {}
    wan_cfg = pair_cfg.get("wan") or {}
    configured = bool(wan_cfg.get("enabled", False))
    iface = wan_cfg.get("interface")
    v4_fwd = _read_sysctl_flag("/proc/sys/net/ipv4/ip_forward")
    v6_fwd = _read_sysctl_flag("/proc/sys/net/ipv6/conf/all/forwarding")
    if not configured or not iface:
        return unavailable(
            "WAN ownership not configured in router-ha",
            configured=False,
            interface=None,
            operstate=None,
            ipv4_addresses=[],
            ipv6_addresses=[],
            has_default_v4=False,
            has_default_v6=False,
            ipv4_forwarding=v4_fwd,
            ipv6_forwarding=v6_fwd,
        )

    rc_a, out_a, err_a = run_cmd(["ip", "-j", "addr", "show", "dev", iface])
    if rc_a != 0:
        return unavailable(
            f"ip addr show {iface} failed: {(err_a or out_a).strip() or f'exit {rc_a}'}",
            configured=True,
            interface=iface,
            operstate=None,
            ipv4_addresses=[],
            ipv6_addresses=[],
            has_default_v4=False,
            has_default_v6=False,
            ipv4_forwarding=v4_fwd,
            ipv6_forwarding=v6_fwd,
        )
    try:
        items = json.loads(out_a)
        info = items[0] if items else {}
    except ValueError:
        info = {}

    operstate = (info.get("operstate") or "unknown").lower()
    v4_addrs = []
    v6_addrs = []
    for addr in info.get("addr_info") or []:
        if addr.get("scope") != "global":
            continue
        cidr = f"{addr.get('local')}/{addr.get('prefixlen')}"
        if addr.get("family") == "inet":
            v4_addrs.append(cidr)
        elif addr.get("family") == "inet6":
            v6_addrs.append(cidr)

    rc_r4, out_r4, _ = run_cmd(["ip", "-4", "-j", "route", "show", "default", "dev", iface])
    rc_r6, out_r6, _ = run_cmd(["ip", "-6", "-j", "route", "show", "default", "dev", iface])
    try:
        has_v4 = rc_r4 == 0 and len(json.loads(out_r4 or "[]")) > 0
    except ValueError:
        has_v4 = False
    try:
        has_v6 = rc_r6 == 0 and len(json.loads(out_r6 or "[]")) > 0
    except ValueError:
        has_v6 = False

    return {
        "available": True,
        "reason": None,
        "configured": True,
        "interface": iface,
        "operstate": operstate,
        "ipv4_addresses": v4_addrs,
        "ipv6_addresses": v6_addrs,
        "has_default_v4": has_v4,
        "has_default_v6": has_v6,
        "ipv4_forwarding": v4_fwd,
        "ipv6_forwarding": v6_fwd,
    }


def read_handover_until(now=None):
    import time

    if now is None:
        now = int(time.time())
    raw = read_text(HA_HANDOVER_UNTIL_FILE)
    if raw and raw.isdigit():
        until = int(raw)
        if until > now:
            return until
    return None


def get_running_generation():
    try:
        if os.path.exists("/run/current-system"):
            return os.path.realpath("/run/current-system")
    except OSError:
        pass
    return None


def read_json_file(path):
    raw = read_text(path)
    if not raw:
        return None
    try:
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else None
    except ValueError:
        return None


def get_ha_services(pair_cfg, local_node):
    """Collect local unit status for classified HA services from pair.json."""
    raw_classes = pair_cfg.get("service_classes")
    if not isinstance(raw_classes, dict):
        return {}
    services = {}
    for name, info in sorted(raw_classes.items()):
        if not isinstance(info, dict):
            continue
        unit = info.get("unit") or (name if name.endswith(".service") else f"{name}.service")
        ha_class = info.get("ha_class") or "single-active"
        pref = info.get("preferred_node")
        services[name] = {
            "name": name,
            "unit": unit,
            "ha_class": ha_class,
            "preferred_node": pref,
            "description": info.get("description") or "",
            "active": unit_active(unit),
            "hosted_here": (pref == local_node) if ha_class == "preferred-node-only" else True,
        }
    return services


def _cache_peer_services(peer_services):
    """Best-effort cache of peer HA service classifications for outage reporting."""
    if not isinstance(peer_services, dict) or not peer_services:
        return
    sanitized = {}
    for name, info in peer_services.items():
        if not isinstance(info, dict):
            continue
        sanitized[name] = {
            "name": name,
            "unit": info.get("unit"),
            "ha_class": info.get("ha_class"),
            "preferred_node": info.get("preferred_node"),
            "description": info.get("description") or "",
        }
    if not sanitized:
        return
    try:
        write_atomic(HA_PEER_SERVICES_JSON_FILE, json.dumps(sanitized, separators=(",", ":")) + "\n")
    except OSError:
        pass


def evaluate_ha_services(local, peer, peer_reachable):
    """Evaluate pair-wide availability for gateway-ha, single-active, and preferred-node-only services."""
    local_node = local.get("node") or "local"
    peer_node = (peer.get("node") if isinstance(peer, dict) else None) or "peer"
    raw_local_svcs = local.get("services")
    local_svcs: dict[str, Any] = raw_local_svcs if isinstance(raw_local_svcs, dict) else {}
    raw_peer_svcs = peer.get("services") if (peer_reachable and isinstance(peer, dict)) else None
    peer_svcs: dict[str, Any] = raw_peer_svcs if isinstance(raw_peer_svcs, dict) else {}
    if peer_reachable and peer_svcs:
        _cache_peer_services(peer_svcs)
    cached_peer_svcs: dict[str, Any] = {}
    if not peer_reachable:
        loaded = read_json_file(HA_PEER_SERVICES_JSON_FILE)
        if isinstance(loaded, dict):
            cached_peer_svcs = loaded

    all_names = sorted(set(local_svcs.keys()) | set(peer_svcs.keys()) | set(cached_peer_svcs.keys()))
    result = {}
    for name in all_names:
        l_info = local_svcs.get(name)
        p_info = peer_svcs.get(name)
        c_info = cached_peer_svcs.get(name)
        meta = l_info or p_info or c_info or {}
        ha_class = meta.get("ha_class") or "single-active"
        unit = meta.get("unit") or f"{name}.service"
        pref = meta.get("preferred_node")
        local_active = bool(l_info.get("active")) if isinstance(l_info, dict) else False
        peer_active = bool(p_info.get("active")) if isinstance(p_info, dict) else False

        available = False
        reason = None
        if ha_class == "preferred-node-only":
            if pref == local_node:
                available = local_active
                if not available:
                    reason = f"preferred-node service {name} ({unit}) is inactive on {local_node}"
            elif peer_reachable and pref == peer_node:
                available = peer_active
                if not available:
                    reason = f"preferred-node service {name} ({unit}) is inactive on {peer_node}"
            elif not peer_reachable:
                available = False
                reason = f"preferred-node service {name} ({unit}) is unavailable: preferred node {pref} is unreachable"
            else:
                available = False
                reason = f"preferred-node service {name} ({unit}) preferred node {pref} does not match local ({local_node}) or peer ({peer_node})"
        elif ha_class == "gateway-ha":
            available = local_active or (peer_reachable and peer_active)
            if not available:
                reason = f"gateway-ha service {name} ({unit}) is inactive on all reachable nodes"
        else:
            available = local_active or (peer_reachable and peer_active)
            if not available:
                reason = f"single-active service {name} ({unit}) is inactive on all reachable nodes"

        result[name] = {
            "name": name,
            "unit": unit,
            "ha_class": ha_class,
            "preferred_node": pref,
            "local_active": local_active,
            "peer_active": peer_active if peer_reachable else None,
            "available": available,
            "reason": reason,
        }
    return result


def get_ha_data():
    import socket
    import time

    pair_cfg = read_pair_config()
    role = read_text(HA_ROLE_FILE)
    if role == "":
        # GOTCHA: the notify scripts truncate then write; retry past that.
        time.sleep(0.2)
        role = read_text(HA_ROLE_FILE)
    kea_ha = get_kea_ha_state()
    kea_ha["configured"] = bool((pair_cfg.get("kea_ha") or {}).get("enabled", False))
    conntrack = get_conntrack_state(pair_cfg)
    wan = get_wan_state(pair_cfg)
    dns_full = get_dns_data()
    dns = {k: v for k, v in dns_full.items() if k != "schema_version"}
    dns["configured"] = bool((pair_cfg.get("dns") or {}).get("enabled", False))
    if role is None:
        vrrp = unavailable(f"{HA_ROLE_FILE} not found (router-ha not enabled)")
    elif role == "":
        vrrp = unavailable(f"{HA_ROLE_FILE} is empty (role change in progress)")
    else:
        try:
            since = int(os.stat(HA_ROLE_FILE).st_mtime)
        except OSError:
            since = None
        penalty = read_text(HA_PENALTY_FILE)
        wan_pinned = penalty == "1"
        wan_yield_reason = read_text(HA_WAN_YIELD_REASON_FILE) or None
        handover_until = read_handover_until()
        handover_pinned = handover_until is not None
        configured_prio = pair_cfg.get("priority")
        effective_prio = 1 if (wan_pinned or handover_pinned) else configured_prio
        vrrp = {
            "available": True,
            "reason": None,
            "role": role,
            "role_since": since,
            "priority": effective_prio,
            "configured_priority": configured_prio,
            "keepalived_active": unit_active("keepalived.service"),
            # router-ha wan.healthCheck: "1" means this node yielded and its
            # VRRP priority is pinned to 1.
            "wan_health_pinned": wan_pinned,
            "wan_yield_reason": wan_yield_reason,
            "handover_pinned": handover_pinned,
            "handover_until": handover_until,
            "partition_guard_active": os.path.exists(HA_PARTITION_GUARD_FILE),
            "fenced": os.path.exists(HA_FENCE_FILE),
        }
    node_name = pair_cfg.get("node_name") or socket.gethostname()
    return {
        "schema_version": SCHEMA_VERSION,
        "node": node_name,
        "generation": get_running_generation(),
        "configuration_revision": pair_cfg.get("configuration_revision"),
        "policy_fingerprint": pair_cfg.get("policy_fingerprint"),
        "vrrp": vrrp,
        "wan": wan,
        "wan_probe": read_json_file(HA_WAN_PROBE_JSON_FILE),
        "recovery": read_json_file(HA_RECOVERY_JSON_FILE),
        "transitions": read_json_file(HA_TRANSITIONS_JSON_FILE),
        "services": get_ha_services(pair_cfg, node_name),
        "conntrack": conntrack,
        "kea_ha": kea_ha,
        "dns": dns,
    }


def fetch_peer_ha(peer_url=None, peer_file=None, timeout=3.0, fresh=False):
    """Fetch the peer node's `routerctl ha --json` snapshot."""
    import urllib.request

    if peer_file:
        raw = read_text(peer_file)
        if not raw:
            return False, unavailable(f"peer file {peer_file} unreadable or empty")
        try:
            return True, json.loads(raw)
        except ValueError as e:
            return False, unavailable(f"peer file {peer_file} invalid JSON: {e}")

    if not peer_url:
        pair_cfg = read_pair_config()
        peer_addr = pair_cfg.get("peer_address")
        if not peer_addr:
            peer_addr = (pair_cfg.get("conntrack_sync") or {}).get("peer_address")
        port = pair_cfg.get("pair_status_port", 9198)
        if not peer_addr:
            return False, unavailable("no peer_address configured in /etc/router-ha/pair.json")
        host_part = f"[{peer_addr}]" if ":" in peer_addr else peer_addr
        peer_url = f"http://{host_part}:{port}/v1/ha"

    if fresh and "?" not in peer_url:
        peer_url = f"{peer_url}?fresh=1"

    try:
        with urllib.request.urlopen(peer_url, timeout=timeout) as r:
            body = json.load(r)
        if not isinstance(body, dict):
            return False, unavailable("peer returned non-object JSON")
        return True, body
    except Exception as e:
        return False, unavailable(f"peer request failed: {type(e).__name__}: {e}")


def evaluate_pair_readiness(local, peer, peer_reachable, conntrack_max_age=DEFAULT_CONNTRACK_MAX_AGE):
    """Evaluate maintenance handover readiness across a router HA pair.

    INVARIANT: Read-only readiness check; never feeds VRRP election.
    """
    checks = []

    def fail(code, node, message):
        checks.append({"code": code, "node": node, "message": message})

    if not peer_reachable:
        fail("peer_unreachable", "peer", peer.get("reason") or "peer status unreachable")

    local_vrrp = local.get("vrrp") or {}
    peer_vrrp = (peer.get("vrrp") or {}) if peer_reachable else {}

    if not local_vrrp.get("available"):
        fail("vrrp_unavailable", "local", local_vrrp.get("reason") or "local VRRP unavailable")
    if peer_reachable and not peer_vrrp.get("available"):
        fail("vrrp_unavailable", "peer", peer_vrrp.get("reason") or "peer VRRP unavailable")

    if local_vrrp.get("available"):
        if not local_vrrp.get("keepalived_active"):
            fail("vrrp_inactive", "local", "keepalived.service is not active on local node")
        if local_vrrp.get("role") == "fault":
            fail("vrrp_fault", "local", "local node VRRP role is fault")
        if local_vrrp.get("wan_health_pinned"):
            fail("wan_health_pinned", "local", "local node WAN health check pinned VRRP priority to 1")
        if local_vrrp.get("handover_pinned"):
            fail("handover_pinned", "local", "local node has an active planned handover hold")
        if local_vrrp.get("fenced"):
            fail("fenced", "local", f"local node is fenced ({HA_FENCE_FILE}); run `routerctl ha unfence`")

    if peer_reachable and peer_vrrp.get("available"):
        if not peer_vrrp.get("keepalived_active"):
            fail("vrrp_inactive", "peer", "keepalived.service is not active on peer node")
        if peer_vrrp.get("role") == "fault":
            fail("vrrp_fault", "peer", "peer node VRRP role is fault")
        if peer_vrrp.get("wan_health_pinned"):
            fail("wan_health_pinned", "peer", "peer node WAN health check pinned VRRP priority to 1")
        if peer_vrrp.get("handover_pinned"):
            fail("handover_pinned", "peer", "peer node has an active planned handover hold")
        if peer_vrrp.get("fenced"):
            fail("fenced", "peer", f"peer node is fenced ({HA_FENCE_FILE}); run `routerctl ha unfence` there")

    if local_vrrp.get("available") and peer_reachable and peer_vrrp.get("available"):
        roles = [local_vrrp.get("role"), peer_vrrp.get("role")]
        if roles.count("master") > 1:
            fail("vrrp_split_brain", "pair", "both nodes report VRRP role master")
        elif roles.count("master") == 0:
            fail("vrrp_no_master", "pair", f"no node reports VRRP role master (roles={roles})")

    # Conntrackd sync readiness
    local_ct = local.get("conntrack") or {}
    peer_ct = (peer.get("conntrack") or {}) if peer_reachable else {}
    ct_expected = any([
        local_ct.get("configured"),
        local_ct.get("active"),
        peer_reachable and (peer_ct.get("configured") or peer_ct.get("active")),
    ])
    if ct_expected:
        if not local_ct.get("available") or not local_ct.get("active"):
            fail("conntrack_stale", "local", local_ct.get("reason") or "local conntrackd is not active")
        if peer_reachable:
            if not peer_ct.get("available") or not peer_ct.get("active"):
                fail("conntrack_stale", "peer", peer_ct.get("reason") or "peer conntrackd is not active")
            elif local_ct.get("available") and peer_ct.get("available"):
                # Check sync freshness on the BACKUP node (the takeover target).
                if local_vrrp.get("role") == "backup":
                    backup_label, backup_ct, master_ct = "local", local_ct, peer_ct
                elif peer_vrrp.get("role") == "backup":
                    backup_label, backup_ct, master_ct = "peer", peer_ct, local_ct
                else:
                    backup_label, backup_ct, master_ct = None, None, None
                if backup_ct is not None and master_ct is not None:
                    ext_entries = backup_ct.get("external_cache_entries") or 0
                    pkts_recv = backup_ct.get("packets_recv") or 0
                    master_int = master_ct.get("internal_cache_entries") or 0
                    age = backup_ct.get("last_sync_age_seconds")
                    if master_int > 0 and ext_entries == 0:
                        fail(
                            "conntrack_stale",
                            backup_label,
                            "backup conntrackd external cache is empty while master has active entries",
                        )
                    elif all([
                        ext_entries == 0,
                        pkts_recv == 0,
                        age is not None and age > conntrack_max_age,
                    ]):
                        fail(
                            "conntrack_stale",
                            backup_label,
                            f"conntrackd has received no sync traffic and startup resync age {age}s exceeds {conntrack_max_age}s",
                        )

    # Kea HA readiness
    local_kea = local.get("kea_ha") or {}
    peer_kea = (peer.get("kea_ha") or {}) if peer_reachable else {}
    kea_expected = any([
        local_kea.get("configured"),
        local_kea.get("available"),
        peer_reachable and (peer_kea.get("configured") or peer_kea.get("available")),
    ])
    if kea_expected:
        for label, kea in (("local", local_kea), ("peer", peer_kea)):
            if label == "peer" and not peer_reachable:
                continue
            if not kea.get("available"):
                fail("kea_partner_down", label, kea.get("reason") or f"{label} Kea HA unavailable")
            else:
                state = kea.get("state")
                if state not in KEA_HEALTHY_STATES:
                    fail("kea_partner_down", label, f"{label} Kea HA state is {state}")
                unsent = kea.get("unsent_update_count") or 0
                if unsent > 0:
                    fail("kea_partner_down", label, f"{label} Kea HA has {unsent} unsent updates")

    # Technitium DNS zone serial readiness
    local_dns = local.get("dns") or {}
    peer_dns = (peer.get("dns") or {}) if peer_reachable else {}
    dns_expected = any([
        local_dns.get("configured"),
        local_dns.get("available"),
        peer_reachable and (peer_dns.get("configured") or peer_dns.get("available")),
    ])
    if dns_expected:
        if not local_dns.get("available"):
            fail("dns_lag", "local", local_dns.get("reason") or "local Technitium DNS unavailable")
        if peer_reachable and not peer_dns.get("available"):
            fail("dns_lag", "peer", peer_dns.get("reason") or "peer Technitium DNS unavailable")

        for label, dns in (("local", local_dns), ("peer", peer_dns)):
            if label == "peer" and not peer_reachable:
                continue
            if not dns.get("available"):
                continue
            for z in dns.get("zones") or []:
                bad = [f for f in ("sync_failed", "notify_failed", "expired") if z.get(f)]
                if bad:
                    fail("dns_lag", label, f"zone {z.get('name')} flags: {','.join(bad)}")

        if local_dns.get("available") and peer_reachable and peer_dns.get("available"):
            local_zones = {z.get("name"): z for z in (local_dns.get("zones") or []) if z.get("name")}
            peer_zones = {z.get("name"): z for z in (peer_dns.get("zones") or []) if z.get("name")}
            for zname in sorted(set(local_zones) | set(peer_zones)):
                lz = local_zones.get(zname)
                pz = peer_zones.get(zname)
                if lz is None or pz is None:
                    fail("dns_lag", "pair", f"zone {zname} missing on {'local' if lz is None else 'peer'}")
                    continue
                ls = lz.get("soa_serial")
                ps = pz.get("soa_serial")
                if ls is None or ps is None or ls != ps:
                    fail("dns_lag", "pair", f"zone {zname} SOA serial mismatch (local={ls}, peer={ps})")

    services_eval = evaluate_ha_services(local, peer, peer_reachable)
    for svc_name, svc in services_eval.items():
        if svc.get("ha_class") == "preferred-node-only" and not svc.get("available"):
            fail(
                "preferred_node_service_unavailable",
                svc.get("preferred_node") or "pair",
                svc.get("reason") or f"preferred-node service {svc_name} is unavailable",
            )

    local_gen = local.get("generation")
    peer_gen = peer.get("generation") if peer_reachable else None
    local_rev = local.get("configuration_revision")
    peer_rev = peer.get("configuration_revision") if peer_reachable else None
    local_fp = local.get("policy_fingerprint")
    peer_fp = peer.get("policy_fingerprint") if peer_reachable else None
    # WHY: Skew is reported for operator visibility (router-bdw) but never
    # added to `checks`/`reasons`, so intentional rolling upgrades are not blocked.
    # Compare shared `configuration_revision` rather than per-node
    # `/run/current-system` store paths (which always differ across hostnames).
    generation_mismatch = bool(
        peer_reachable and local_rev and peer_rev and local_rev != peer_rev
    )
    policy_mismatch = bool(
        peer_reachable and local_fp and peer_fp and local_fp != peer_fp
    )
    skew = {
        "detected": generation_mismatch or policy_mismatch,
        "generation_mismatch": generation_mismatch,
        "policy_mismatch": policy_mismatch,
        "local_revision": local_rev,
        "peer_revision": peer_rev,
        "local_generation": local_gen,
        "peer_generation": peer_gen,
        "local_policy_fingerprint": local_fp,
        "peer_policy_fingerprint": peer_fp,
    }

    reasons = list(dict.fromkeys(c["code"] for c in checks))
    return {
        "schema_version": SCHEMA_VERSION,
        "ready": len(reasons) == 0,
        "reasons": reasons,
        "checks": checks,
        "peer_reachable": peer_reachable,
        "skew": skew,
        "services": services_eval,
        "local": local,
        "peer": peer,
    }


def get_ha_pair_data(peer_url=None, peer_file=None, conntrack_max_age=DEFAULT_CONNTRACK_MAX_AGE, fresh=False):
    local = get_ha_data()
    peer_reachable, peer = fetch_peer_ha(peer_url=peer_url, peer_file=peer_file, fresh=fresh)
    return evaluate_pair_readiness(
        local,
        peer,
        peer_reachable,
        conntrack_max_age=conntrack_max_age,
    )


def write_atomic(path, content):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w") as f:
        f.write(content)
    os.replace(tmp, path)


def clear_handover_files():
    for path in (HA_HANDOVER_YIELD_FILE, HA_HANDOVER_UNTIL_FILE):
        try:
            os.remove(path)
        except FileNotFoundError:
            pass


def peer_wan_ready(peer, expect_v6=False, expect_wan=False):
    wan = peer.get("wan")
    if not isinstance(wan, dict) or wan.get("configured") is None:
        if expect_wan:
            return False, "peer did not report WAN state (upgrade peer before handover)"
        return True, None
    if wan.get("configured") is False:
        if expect_wan:
            return False, "peer WAN ownership is not configured while local node owns WAN"
        if wan.get("ipv4_forwarding") is False:
            return False, "peer IPv4 forwarding is disabled"
        if expect_v6 and wan.get("ipv6_forwarding") is False:
            return False, "peer IPv6 forwarding is disabled"
        return True, None
    if not wan.get("available"):
        return False, wan.get("reason") or "peer WAN unavailable"
    if wan.get("operstate") != "up":
        return False, f"peer WAN operstate is {wan.get('operstate')}"
    if wan.get("ipv4_forwarding") is False:
        return False, "peer IPv4 forwarding is disabled"
    if not wan.get("ipv4_addresses") or not wan.get("has_default_v4"):
        return False, "peer WAN lacks IPv4 lease or default IPv4 route"
    if expect_v6 and wan.get("ipv6_forwarding") is False:
        return False, "peer IPv6 forwarding is disabled"
    if expect_v6 and not wan.get("has_default_v6"):
        return False, "peer WAN lacks default IPv6 route"
    if (peer.get("vrrp") or {}).get("wan_health_pinned"):
        return False, "peer WAN health check pinned priority to 1"
    return True, None


def cmd_ha_handover(args):
    import fcntl
    import time

    def emit(payload, rc):
        if args.json:
            print(json.dumps(payload, indent=2))
        else:
            if payload.get("ok"):
                print(f"{GREEN}Handover OK:{NC} {payload.get('message')}")
            else:
                print(f"{RED}Handover FAILED:{NC} {payload.get('message')}", file=sys.stderr)
                for r in payload.get("reasons") or []:
                    print(f"  - {r}", file=sys.stderr)
        return rc

    lock_dir = os.path.dirname(HA_HANDOVER_UNTIL_FILE) or "/run/router-ha"
    os.makedirs(lock_dir, exist_ok=True)
    lock_path = os.path.join(lock_dir, "handover.lock")
    lock_fd = open(lock_path, "w")
    try:
        fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX)
        return _cmd_ha_handover_locked(args, emit, time)
    finally:
        try:
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_UN)
        finally:
            lock_fd.close()


def _cmd_ha_handover_locked(args, emit, time):
    if getattr(args, "cancel", False):
        clear_handover_files()
        return emit(
            {
                "schema_version": SCHEMA_VERSION,
                "ok": True,
                "action": "cancel",
                "message": "cleared planned handover hold; normal VRRP priority restored",
            },
            0,
        )

    hold_seconds = getattr(args, "hold_seconds", None)
    if hold_seconds is None:
        hold_seconds = max(1, int(round(getattr(args, "hold_minutes", 15.0) * 60)))
    timeout_sec = max(5, int(getattr(args, "timeout", 45)))
    peer_url = getattr(args, "peer_url", None)
    peer_file = getattr(args, "peer_file", None)
    conntrack_max_age = getattr(args, "conntrack_max_age", DEFAULT_CONNTRACK_MAX_AGE)

    # 1. Verify local node is MASTER and pair is ready before touching anything.
    readiness = get_ha_pair_data(
        peer_url=peer_url,
        peer_file=peer_file,
        conntrack_max_age=conntrack_max_age,
        fresh=True,
    )
    local_vrrp = (readiness.get("local") or {}).get("vrrp") or {}
    if not local_vrrp.get("available") or local_vrrp.get("role") != "master":
        return emit(
            {
                "schema_version": SCHEMA_VERSION,
                "ok": False,
                "action": "handover",
                "reasons": ["not_master"],
                "message": f"local node is not VRRP master (role={local_vrrp.get('role')})",
                "readiness": readiness,
            },
            1,
        )

    if local_vrrp.get("configured_priority") == 255:
        return emit(
            {
                "schema_version": SCHEMA_VERSION,
                "ok": False,
                "action": "handover",
                "reasons": ["address_owner_cannot_pin"],
                "message": "planned handover refused: priority 255 (VRRP address owner) cannot be pinned by track scripts",
                "readiness": readiness,
            },
            1,
        )

    if not readiness.get("ready"):
        return emit(
            {
                "schema_version": SCHEMA_VERSION,
                "ok": False,
                "action": "handover",
                "reasons": readiness.get("reasons", []),
                "message": f"pair is not ready for handover: {', '.join(readiness.get('reasons', []))}",
                "readiness": readiness,
            },
            1,
        )

    local_wan = (readiness.get("local") or {}).get("wan") or {}
    expect_wan = bool(local_wan.get("configured"))
    expect_v6 = bool(expect_wan and local_wan.get("has_default_v6"))

    # 2. Pin priority to 1 for hold_seconds, then yield briefly (FAULT -> priority-0)
    # so the peer takes over immediately while keepalived stays running.
    now = int(time.time())
    hold_until = now + hold_seconds
    yield_until = now + 3
    try:
        write_atomic(HA_HANDOVER_UNTIL_FILE, f"{hold_until}\n")
        write_atomic(HA_HANDOVER_YIELD_FILE, f"{yield_until}\n")

        # 3. Wait for local -> BACKUP, peer -> MASTER, and peer WAN lease/forwarding.
        deadline = time.monotonic() + timeout_sec
        last_reason = "timed out waiting for peer takeover"
        peer_node = (readiness.get("peer") or {}).get("node")
        while time.monotonic() < deadline:
            local_now = get_ha_data()
            peer_ok, peer_now = fetch_peer_ha(peer_url=peer_url, peer_file=peer_file)
            lv = local_now.get("vrrp") or {}
            pv = (peer_now.get("vrrp") or {}) if peer_ok else {}

            if not lv.get("keepalived_active"):
                last_reason = "local keepalived became inactive during handover"
            elif lv.get("role") != "backup":
                last_reason = f"local role is still {lv.get('role')}"
            elif not peer_ok:
                last_reason = peer_now.get("reason") or "peer unreachable during handover"
            elif pv.get("role") != "master":
                last_reason = f"peer role is still {pv.get('role')}"
            else:
                wan_ok, wan_err = peer_wan_ready(peer_now, expect_v6=expect_v6, expect_wan=expect_wan)
                if wan_ok:
                    peer_node = peer_now.get("node") or peer_node
                    return emit(
                        {
                            "schema_version": SCHEMA_VERSION,
                            "ok": True,
                            "action": "handover",
                            "handed_over_to": peer_node,
                            "hold_seconds": hold_seconds,
                            "hold_until": hold_until,
                            "keepalived_active": True,
                            "message": f"handed over to {peer_node}; preemption suppressed for {hold_seconds}s",
                            "local": local_now,
                            "peer": peer_now,
                        },
                        0,
                    )
                last_reason = wan_err or "peer WAN not ready"
            time.sleep(1.0)
    except Exception as exc:
        clear_handover_files()
        return emit(
            {
                "schema_version": SCHEMA_VERSION,
                "ok": False,
                "action": "handover",
                "reasons": ["handover_error"],
                "message": f"handover aborted and hold was cleared: {exc}",
            },
            1,
        )

    # Verification failed: clear handover files so local node can recover cleanly.
    clear_handover_files()
    return emit(
        {
            "schema_version": SCHEMA_VERSION,
            "ok": False,
            "action": "handover",
            "reasons": ["handover_verification_failed"],
            "message": f"handover failed and hold was cleared: {last_reason}",
        },
        1,
    )


def _prom_escape(value):
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def format_ha_prometheus_metrics(data, peer_data=None, peer_reachable=None):
    """Render router HA state, WAN probe quality, and recovery metrics in Prometheus exposition format."""
    lines = []
    vrrp = data.get("vrrp") or {}
    role = vrrp.get("role") if vrrp.get("available") else None

    lines.append("# HELP router_ha_vrrp_role Current VRRP role (1 for active role, 0 otherwise).")
    lines.append("# TYPE router_ha_vrrp_role gauge")
    for r in ("master", "backup", "fault"):
        lines.append(f'router_ha_vrrp_role{{role="{r}"}} {1 if role == r else 0}')

    peer_role = None
    if isinstance(peer_data, dict):
        pv = peer_data.get("vrrp") or {}
        if pv.get("available"):
            peer_role = pv.get("role")

    lines.append("# HELP router_ha_dual_master 1 when both local and peer report VRRP MASTER.")
    lines.append("# TYPE router_ha_dual_master gauge")
    dual_master = 1 if (role == "master" and peer_role == "master") else 0
    lines.append(f"router_ha_dual_master {dual_master}")

    if peer_reachable is not None:
        lines.append("# HELP router_ha_peer_reachable 1 when HA peer responds on pairStatus, 0 otherwise.")
        lines.append("# TYPE router_ha_peer_reachable gauge")
        lines.append(f"router_ha_peer_reachable {1 if peer_reachable else 0}")

    lines.append("# HELP router_ha_wan_pinned 1 when WAN health check pinned VRRP priority low.")
    lines.append("# TYPE router_ha_wan_pinned gauge")
    lines.append(f"router_ha_wan_pinned {1 if vrrp.get('wan_health_pinned') else 0}")

    lines.append("# HELP router_ha_fenced 1 when the abort fence keeps this node out of the VRRP election.")
    lines.append("# TYPE router_ha_fenced gauge")
    lines.append(f"router_ha_fenced {1 if vrrp.get('fenced') else 0}")

    lines.append("# HELP router_ha_partition_guard_active 1 when split-brain partition guard is latched.")
    lines.append("# TYPE router_ha_partition_guard_active gauge")
    lines.append(f"router_ha_partition_guard_active {1 if vrrp.get('partition_guard_active') else 0}")

    ct = data.get("conntrack") or {}
    if ct.get("available") and ct.get("last_sync_age_seconds") is not None:
        lines.append("# HELP router_ha_conntrack_sync_age_seconds Age in seconds of last confirmed conntrackd sync.")
        lines.append("# TYPE router_ha_conntrack_sync_age_seconds gauge")
        lines.append(f"router_ha_conntrack_sync_age_seconds {ct['last_sync_age_seconds']}")

    kea = data.get("kea_ha") or {}
    if kea.get("configured") or kea.get("available"):
        lines.append("# HELP router_ha_kea_partner_down 1 when Kea DHCP HA is in partner-down state.")
        lines.append("# TYPE router_ha_kea_partner_down gauge")
        partner_down = 1 if (kea.get("state") == "partner-down") else 0
        lines.append(f"router_ha_kea_partner_down {partner_down}")

    transitions = data.get("transitions") or {}
    counts = transitions.get("counts") if isinstance(transitions, dict) else None
    last_ts = transitions.get("last_timestamp") if isinstance(transitions, dict) else None
    if isinstance(counts, dict) and counts:
        lines.append("# HELP router_ha_vrrp_transitions_total Total VRRP role transitions by role and reason.")
        lines.append("# TYPE router_ha_vrrp_transitions_total counter")
        for key, count in sorted(counts.items()):
            t_role, _, t_reason = str(key).partition(":")
            t_reason = t_reason or "unknown"
            lines.append(
                f'router_ha_vrrp_transitions_total{{role="{_prom_escape(t_role)}",reason="{_prom_escape(t_reason)}"}} {count}'
            )
    if isinstance(last_ts, dict) and last_ts:
        lines.append("# HELP router_ha_vrrp_last_transition_timestamp_seconds Unix timestamp of last VRRP transition.")
        lines.append("# TYPE router_ha_vrrp_last_transition_timestamp_seconds gauge")
        for key, ts_val in sorted(last_ts.items()):
            t_role, _, t_reason = str(key).partition(":")
            t_reason = t_reason or "unknown"
            lines.append(
                f'router_ha_vrrp_last_transition_timestamp_seconds{{role="{_prom_escape(t_role)}",reason="{_prom_escape(t_reason)}"}} {ts_val}'
            )

    wan_probe = data.get("wan_probe") or {}
    targets = wan_probe.get("targets") if isinstance(wan_probe, dict) else None
    if isinstance(targets, list) and targets:
        lines.append("# HELP router_ha_wan_probe_rtt_seconds Latest WAN health probe RTT in seconds.")
        lines.append("# TYPE router_ha_wan_probe_rtt_seconds gauge")
        lines.append("# HELP router_ha_wan_probe_loss_ratio Latest WAN health probe packet loss ratio (0 or 1).")
        lines.append("# TYPE router_ha_wan_probe_loss_ratio gauge")
        for entry in targets:
            if not isinstance(entry, dict):
                continue
            target = _prom_escape(entry.get("target", "unknown"))
            family = _prom_escape(entry.get("family", "ipv4"))
            loss = entry.get("loss", 1)
            lines.append(f'router_ha_wan_probe_loss_ratio{{target="{target}",family="{family}"}} {loss}')
            rtt = entry.get("rtt_seconds")
            if rtt is not None:
                lines.append(f'router_ha_wan_probe_rtt_seconds{{target="{target}",family="{family}"}} {rtt}')

    recovery = data.get("recovery") or {}
    if isinstance(recovery, dict) and recovery:
        lease_ts_lines = []
        rec_ts_lines = []
        rec_dur_lines = []
        for fam in ("ipv4", "ipv6"):
            finfo = recovery.get(fam)
            if not isinstance(finfo, dict):
                continue
            if finfo.get("lease_timestamp") is not None:
                lease_ts_lines.append(
                    f'router_ha_wan_lease_timestamp_seconds{{family="{fam}"}} {finfo["lease_timestamp"]}'
                )
            if finfo.get("forwarding_recovered_timestamp") is not None:
                rec_ts_lines.append(
                    f'router_ha_forwarding_recovered_timestamp_seconds{{family="{fam}"}} {finfo["forwarding_recovered_timestamp"]}'
                )
            if finfo.get("forwarding_recovery_duration_seconds") is not None:
                rec_dur_lines.append(
                    f'router_ha_forwarding_recovery_duration_seconds{{family="{fam}"}} {finfo["forwarding_recovery_duration_seconds"]}'
                )
        if lease_ts_lines:
            lines.append("# HELP router_ha_wan_lease_timestamp_seconds Unix timestamp of last acquired WAN lease or PD.")
            lines.append("# TYPE router_ha_wan_lease_timestamp_seconds gauge")
            lines.extend(lease_ts_lines)
        if recovery.get("pd_prefix_count") is not None:
            lines.append("# HELP router_ha_wan_pd_prefix_count Number of delegated IPv6 prefixes on WAN.")
            lines.append("# TYPE router_ha_wan_pd_prefix_count gauge")
            lines.append(f"router_ha_wan_pd_prefix_count {recovery['pd_prefix_count']}")
        if rec_ts_lines:
            lines.append("# HELP router_ha_forwarding_recovered_timestamp_seconds Unix timestamp when per-family forwarding recovered after promotion.")
            lines.append("# TYPE router_ha_forwarding_recovered_timestamp_seconds gauge")
            lines.extend(rec_ts_lines)
        if rec_dur_lines:
            lines.append("# HELP router_ha_forwarding_recovery_duration_seconds Seconds from MASTER promotion to per-family forwarding recovery.")
            lines.append("# TYPE router_ha_forwarding_recovery_duration_seconds gauge")
            lines.extend(rec_dur_lines)

    services_eval = evaluate_ha_services(data, peer_data, bool(peer_reachable))
    pref_lines = []
    for svc_name, svc in sorted(services_eval.items()):
        if svc.get("ha_class") == "preferred-node-only":
            pref_node = _prom_escape(svc.get("preferred_node") or "unknown")
            up_val = 1 if svc.get("available") else 0
            pref_lines.append(
                f'router_ha_preferred_node_service_up{{service="{_prom_escape(svc_name)}",preferred_node="{pref_node}"}} {up_val}'
            )
    if pref_lines:
        lines.append("# HELP router_ha_preferred_node_service_up 1 when a preferred-node-only HA service is active on its preferred node, 0 otherwise.")
        lines.append("# TYPE router_ha_preferred_node_service_up gauge")
        lines.extend(pref_lines)

    return "\n".join(lines) + "\n"


def parse_ha_history_lines(lines, event_filter=None, limit=50):
    """Parse newline-delimited JSON HA events from journald (or a test file)."""
    events = []
    for raw in lines:
        raw = raw.strip()
        if not raw or not raw.startswith("{"):
            continue
        try:
            obj = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(obj, dict):
            continue
        if event_filter and obj.get("event") != event_filter:
            continue
        events.append(obj)
    if limit is not None and limit > 0:
        events = events[-limit:]
    return events


def cmd_ha_history(args):
    history_file = getattr(args, "history_file", None)
    event_filter = getattr(args, "event", None)
    limit = getattr(args, "limit", 50)
    since = getattr(args, "since", None)

    if history_file:
        try:
            with open(history_file) as f:
                raw_lines = f.readlines()
        except OSError as exc:
            err: dict[str, Any] = {"ok": False, "error": f"cannot read {history_file}: {exc}", "events": []}
            if args.json:
                print(json.dumps(err, indent=2))
            else:
                print(f"{RED}Error:{NC} {err['error']}", file=sys.stderr)
            return 1
    else:
        cmd = ["journalctl", "-t", HA_EVENT_SYSLOG_TAG, "-o", "cat", "--no-pager"]
        if since:
            cmd.extend(["--since", since])
        rc, out, err_out = run_cmd(cmd)
        if rc != 0 and not out:
            payload: dict[str, Any] = {"ok": False, "error": (err_out or f"journalctl exited {rc}").strip(), "events": []}
            if args.json:
                print(json.dumps(payload, indent=2))
            else:
                print(f"{RED}Error:{NC} {payload['error']}", file=sys.stderr)
            return 1
        raw_lines = out.splitlines()

    events = parse_ha_history_lines(raw_lines, event_filter=event_filter, limit=limit)
    if args.json:
        print(json.dumps({"schema_version": SCHEMA_VERSION, "count": len(events), "events": events}, indent=2))
        return 0

    print(f"{YELLOW}--- HA Event History ({len(events)} events) ---{NC}")
    if not events:
        print("  (no structured HA events recorded)")
        return 0
    for ev in events:
        ts = ev.get("ts") or "-"
        kind = ev.get("event") or "event"
        role = ev.get("role") or ev.get("family") or "-"
        reason = ev.get("reason") or "-"
        details = ev.get("details")
        detail_str = f" {json.dumps(details, sort_keys=True)}" if isinstance(details, dict) and details else ""
        print(f"  {ts}  {kind:<22} {role:<8} reason={reason}{detail_str}")
    return 0


def cmd_ha_fence(args, fence):
    """Set or clear the abort fence (docs/router-ha-pair-guide.md#abort-fence)."""
    import time

    if fence:
        os.makedirs(os.path.dirname(HA_FENCE_FILE), exist_ok=True)
        with open(HA_FENCE_FILE, "w") as f:
            f.write(f"fenced by routerctl at {int(time.time())}\n")
        # The track script moves a running keepalived to FAULT within a second;
        # the unit condition keeps it from starting until unfence.
        message = "fenced: this node gives up MASTER and stays out of the election"
    else:
        try:
            os.remove(HA_FENCE_FILE)
        except FileNotFoundError:
            pass
        # WHY: keepalived does not start while fenced; queue a start (no-op if
        # running). --no-block: its peer wait can legitimately take
        # peerWaitSec (60 s by default), which is not a failure.
        rc, _, err = run_cmd(["systemctl", "start", "--no-block", "keepalived.service"], timeout=10)
        if rc != 0:
            message = f"unfenced, but queueing keepalived's start failed: {err.strip()}"
            if args.json:
                print(json.dumps({"ok": False, "fenced": False, "message": message}, indent=2))
            else:
                print(f"{RED}{message}{NC}", file=sys.stderr)
            return 1
        message = (
            "unfenced: keepalived is starting (it may first wait for the peer, up to peerWaitSec) "
            "and this node then rejoins the election"
        )
    payload = {"ok": True, "fenced": fence, "message": message}
    print(json.dumps(payload, indent=2) if args.json else f"{GREEN}{message}{NC}")
    return 0


def cmd_ha(args):
    if getattr(args, "ha_action", None) == "handover":
        return cmd_ha_handover(args)
    if getattr(args, "ha_action", None) == "history":
        return cmd_ha_history(args)
    if getattr(args, "ha_action", None) in ("fence", "unfence"):
        return cmd_ha_fence(args, args.ha_action == "fence")
    if getattr(args, "pair", False):
        data = get_ha_pair_data(
            peer_url=getattr(args, "peer_url", None),
            peer_file=getattr(args, "peer_file", None),
            conntrack_max_age=getattr(args, "conntrack_max_age", DEFAULT_CONNTRACK_MAX_AGE),
        )
        if args.json:
            print(json.dumps(data, indent=2))
            return 0
        print(f"{YELLOW}--- HA Pair Readiness ---{NC}")
        status_str = f"{GREEN}READY{NC}" if data["ready"] else f"{RED}NOT READY{NC}"
        print(f"  Readiness:   {status_str}")
        print(f"  Peer link:   {'reachable' if data['peer_reachable'] else RED + 'unreachable' + NC}")
        skew = data.get("skew") or {}
        if skew.get("detected"):
            skew_parts = []
            if skew.get("policy_mismatch"):
                skew_parts.append("policy")
            if skew.get("generation_mismatch"):
                skew_parts.append("generation")
            print(f"  Skew:        {YELLOW}{', '.join(skew_parts)} mismatch (non-blocking){NC}")
        elif data["peer_reachable"]:
            print(f"  Skew:        {GREEN}none{NC}")
        if data["checks"]:
            print("  Reasons:")
            for c in data["checks"]:
                print(f"    - [{c['code']}] ({c['node']}) {c['message']}")
        for label in ("local", "peer"):
            node_data = data[label]
            if label == "peer" and not data["peer_reachable"]:
                print(f"  {label}:       unavailable ({node_data.get('reason')})")
                continue
            v = node_data.get("vrrp") or {}
            ct = node_data.get("conntrack") or {}
            k = node_data.get("kea_ha") or {}
            role = v.get("role", "?") if v.get("available") else "unavailable"
            prio = v.get("priority")
            ct_str = f"ext={ct.get('external_cache_entries')} age={ct.get('last_sync_age_seconds')}s" if ct.get("available") else "off/unavail"
            kea_str = k.get("state") if k.get("available") else "off/unavail"
            print(f"  {label:<12} {node_data.get('node', '?')} role={role} prio={prio} conntrack=({ct_str}) kea={kea_str}")
        svcs = data.get("services") or {}
        if svcs:
            print("  Services:")
            for sname, sinfo in sorted(svcs.items()):
                avail_str = f"{GREEN}available{NC}" if sinfo.get("available") else f"{RED}unavailable{NC}"
                pref_str = f" preferred={sinfo['preferred_node']}" if sinfo.get("preferred_node") else ""
                print(f"    - {sname:<22} class={sinfo.get('ha_class')}{pref_str} status={avail_str}")
        return 0

    data = get_ha_data()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0
    print(f"{YELLOW}--- High Availability ---{NC}")
    v = data["vrrp"]
    if v["available"]:
        color = GREEN if v["role"] == "master" else (RED if v["role"] == "fault" else BLUE)
        pinned = f" {RED}(WAN health: priority pinned){NC}" if v["wan_health_pinned"] else ""
        prio_str = f" prio={v['priority']}" if v.get("priority") is not None else ""
        print(f"  VRRP role:   {color}{v['role']}{NC}{prio_str}{pinned}")
        print(f"  keepalived:  {'active' if v['keepalived_active'] else RED + 'inactive' + NC}")
        if v.get("fenced"):
            print(f"  Fence:       {RED}fenced{NC} ({HA_FENCE_FILE}); `routerctl ha unfence` to rejoin")
    else:
        print(f"  VRRP:        unavailable: {v['reason']}")
    ct = data["conntrack"]
    if ct["available"]:
        print(f"  conntrackd:  active ext={ct['external_cache_entries']} int={ct['internal_cache_entries']} age={ct['last_sync_age_seconds']}s")
    elif ct.get("configured"):
        print(f"  conntrackd:  {RED}unavailable: {ct['reason']}{NC}")
    k = data["kea_ha"]
    if k["available"]:
        print(f"  Kea HA:      {BOLD}{k['state']}{NC} scopes={','.join(k['scopes']) or '-'} unsent={k['unsent_update_count']}")
    else:
        print(f"  Kea HA:      unavailable: {k['reason']}")
    return 0


def parse_memfile_leases(paths, now):
    """Current DHCPv4 leases from Kea memfile CSVs (later rows win)."""
    import csv

    by_addr = {}
    for path in paths:
        try:
            with open(path, newline="") as f:
                for row in csv.DictReader(f):
                    by_addr[row.get("address")] = row
        except OSError:
            continue
    leases = []
    for addr, row in by_addr.items():
        try:
            expire = int(row.get("expire") or 0)
            valid = int(row.get("valid_lifetime") or 0)
            state = int(row.get("state") or 0)
        except ValueError:
            continue
        # valid_lifetime 0 marks a deleted lease; state 0 is "default".
        if valid == 0 or state != 0 or expire <= now:
            continue
        leases.append(
            {
                "address": addr,
                "hwaddr": row.get("hwaddr") or None,
                "hostname": row.get("hostname") or None,
                "subnet_id": int(row["subnet_id"]) if (row.get("subnet_id") or "").isdigit() else None,
                "expires": expire,
            }
        )
    return leases


def get_leases_data():
    import time

    now = int(time.time())
    base: dict[str, Any] = {"schema_version": SCHEMA_VERSION}
    if not unit_active("kea-dhcp4-server.service"):
        base.update(unavailable("kea-dhcp4-server is not running (Kea not enabled or stopped)", source=None, leases=[]))
        return base
    resp, err = kea_command("lease4-get-all")
    if resp is not None and resp.get("result") in (0, 3):
        leases = []
        for lease in (resp.get("arguments") or {}).get("leases", []):
            if lease.get("state", 0) != 0:
                continue
            expire = lease.get("cltt", 0) + lease.get("valid-lft", 0)
            # Kea keeps expired leases in state 0 until reclamation runs.
            if expire <= now:
                continue
            leases.append(
                {
                    "address": lease.get("ip-address"),
                    "hwaddr": lease.get("hw-address") or None,
                    "hostname": lease.get("hostname") or None,
                    "subnet_id": lease.get("subnet-id"),
                    "expires": expire,
                }
            )
        source = "control-socket"
    else:
        # GOTCHA: lease4-get-all needs the lease_cmds hook, which router-kea
        # loads only with dhcp4.ha; fall back to the memfile (with the
        # LFC's previous file first, so newer rows win).
        memfiles = [KEA_DHCP4_LEASES + ".2", KEA_DHCP4_LEASES]
        if not any(os.path.exists(f) for f in memfiles):
            base.update(unavailable(err or f"{KEA_DHCP4_LEASES} not found", source=None, leases=[]))
            return base
        leases = parse_memfile_leases(memfiles, now)
        source = "memfile"
    leases.sort(key=lambda entry: tuple(int(p) for p in (entry["address"] or "0.0.0.0").split(".")))
    base.update({"available": True, "reason": None, "source": source, "leases": leases})
    return base


def cmd_leases(args):
    data = get_leases_data()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0
    print(f"{YELLOW}--- DHCPv4 Leases ---{NC}")
    if not data["available"]:
        print(f"  unavailable: {data['reason']}")
        return 0
    import time

    now = int(time.time())
    for lease in data["leases"]:
        left = max(0, lease["expires"] - now)
        print(f"  {lease['address']:<16} {lease['hwaddr'] or '-':<18} {lease['hostname'] or '-':<24} {left}s left")
    print(f"  {len(data['leases'])} lease(s), from {data['source']}")
    return 0


def get_dns_data():
    import urllib.parse
    import urllib.request

    base: dict[str, Any] = {"schema_version": SCHEMA_VERSION}
    if not unit_active("technitium-dns-server.service"):
        base.update(unavailable("technitium-dns-server is not running (Technitium not enabled or stopped)", zones=[]))
        return base
    # The bootstrap token exists with bootstrapPasswordSecretName; a managed
    # key (apiKeySecretName) is exported as TECHNITIUM_API_KEY_FILE instead.
    token_files = [TECHNITIUM_TOKEN_FILE] + [f for f in [os.environ.get("TECHNITIUM_API_KEY_FILE")] if f]
    token = next((t for t in (read_text(f) for f in token_files) if t), None)
    if not token:
        base.update(unavailable(f"no readable API token in {', '.join(token_files)} (run as root)", zones=[]))
        return base
    url = f"{TECHNITIUM_API}/zones/list?" + urllib.parse.urlencode({"token": token})
    try:
        with urllib.request.urlopen(url, timeout=5) as r:
            body = json.load(r)
    except Exception as e:
        # SECURITY: urllib errors can echo the URL; never include it.
        base.update(unavailable(f"Technitium API request failed: {type(e).__name__}", zones=[]))
        return base
    # GOTCHA: Technitium returns HTTP 200 for errors; check .status.
    if body.get("status") != "ok":
        base.update(unavailable(f"Technitium API error: {body.get('errorMessage', body.get('status'))}", zones=[]))
        return base
    zones = []
    for z in (body.get("response") or {}).get("zones", []):
        if z.get("internal"):
            continue
        zones.append(
            {
                "name": z.get("name"),
                "type": z.get("type"),
                "disabled": bool(z.get("disabled")),
                "soa_serial": z.get("soaSerial"),
                "sync_failed": bool(z.get("syncFailed")),
                "notify_failed": bool(z.get("notifyFailed")),
                "expired": bool(z.get("isExpired")),
            }
        )
    zones.sort(key=lambda z: z["name"] or "")
    base.update({"available": True, "reason": None, "zones": zones})
    return base


def cmd_dns(args):
    data = get_dns_data()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0
    print(f"{YELLOW}--- DNS Zones (Technitium) ---{NC}")
    if not data["available"]:
        print(f"  unavailable: {data['reason']}")
        return 0
    for z in data["zones"]:
        flags = [f for f in ("disabled", "sync_failed", "notify_failed", "expired") if z[f]]
        color = RED if flags else GREEN
        print(f"  {z['name']:<32} {z['type']:<12} serial={z['soa_serial']} {color}{','.join(flags) or 'ok'}{NC}")
    return 0


def get_routes_data():
    data: dict[str, Any] = {"schema_version": SCHEMA_VERSION}
    kernel: dict[str, Any] = {"available": True, "reason": None}
    for family, flag in (("ipv4", "-4"), ("ipv6", "-6")):
        rc, out, err = run_cmd(["ip", "-j", flag, "route", "show", "table", "main"])
        if rc != 0:
            kernel = unavailable(f"ip route failed: {err.strip()}")
            break
        try:
            kernel[family] = json.loads(out or "[]")
        except ValueError as e:
            kernel = unavailable(f"ip route returned invalid JSON: {e}")
            break
    data["kernel"] = kernel

    if not unit_active("frr.service"):
        data["frr"] = unavailable("frr is not running (FRR not enabled or stopped)")
    else:
        frr: dict[str, Any] = {"available": True, "reason": None}
        for family, cmd in (("ipv4", "show ip route json"), ("ipv6", "show ipv6 route json")):
            rc, out, err = run_cmd(["vtysh", "-c", cmd])
            if rc != 0:
                frr = unavailable(f"vtysh failed: {(err or out).strip()}")
                break
            try:
                frr[family] = json.loads(out or "{}")
            except ValueError as e:
                frr = unavailable(f"vtysh returned invalid JSON: {e}")
                break
        data["frr"] = frr
    return data


def cmd_routes(args):
    data = get_routes_data()
    if args.json:
        print(json.dumps(data, indent=2))
        return 0
    print(f"{YELLOW}--- Kernel Routes (main table) ---{NC}")
    k = data["kernel"]
    if k["available"]:
        for family in ("ipv4", "ipv6"):
            for r in k[family]:
                via = f" via {r['gateway']}" if r.get("gateway") else ""
                dev = f" dev {r['dev']}" if r.get("dev") else ""
                proto = f" proto {r['protocol']}" if r.get("protocol") else ""
                print(f"  {r.get('dst', '?'):<28}{via}{dev}{proto}")
    else:
        print(f"  unavailable: {k['reason']}")
    f = data["frr"]
    print(f"{YELLOW}--- FRR RIB ---{NC}")
    if f["available"]:
        for family in ("ipv4", "ipv6"):
            for prefix, entries in f[family].items():
                protos = ",".join(sorted({e.get("protocol", "?") for e in entries}))
                print(f"  {prefix:<28} {protos}")
    else:
        print(f"  unavailable: {f['reason']}")
    return 0


def build_parser():
    common_parser = argparse.ArgumentParser(add_help=False)
    common_parser.add_argument(
        "--json",
        action="store_true",
        help="Output machine-readable JSON",
    )

    parser = argparse.ArgumentParser(
        prog="routerctl",
        parents=[common_parser],
        description="Operational Diagnostics CLI and Policy Explainer",
    )

    subparsers = parser.add_subparsers(
        dest="command",
        help="Available subcommands",
    )

    # status
    subparsers.add_parser(
        "status",
        parents=[common_parser],
        help="Comprehensive router status summary",
    )

    # health
    subparsers.add_parser(
        "health",
        parents=[common_parser],
        help="Router service and network health checks",
    )

    # interfaces
    subparsers.add_parser(
        "interfaces",
        parents=[common_parser],
        help="Interface addresses, operstate, and offload profiles",
    )

    # diagnostics
    subparsers.add_parser(
        "diagnostics",
        parents=[common_parser],
        help="Kernel sysctls and connection tracking metrics",
    )

    ha_parser = subparsers.add_parser(
        "ha",
        parents=[common_parser],
        help="VRRP role, WAN health pin, Kea HA state, pair readiness, and planned handover",
    )
    ha_parser.add_argument(
        "ha_action",
        nargs="?",
        choices=["handover", "history", "fence", "unfence"],
        default=None,
        help=(
            "Optional action: 'handover' performs a guarded planned handover; "
            "'history' shows structured HA events; "
            "'fence' takes this node out of the election (persists across reboots); "
            "'unfence' lets it rejoin"
        ),
    )
    ha_parser.add_argument(
        "--limit",
        type=int,
        default=50,
        help="Maximum number of HA history events to display (default: 50)",
    )
    ha_parser.add_argument(
        "--since",
        default=None,
        help="Filter HA history events since timestamp/relative time (passed to journalctl --since)",
    )
    ha_parser.add_argument(
        "--event",
        default=None,
        help="Filter HA history by event type (e.g. vrrp_transition, wan_yield, wan_lease, wan_pd, forwarding_recovered)",
    )
    ha_parser.add_argument(
        "--history-file",
        default=None,
        help="Read newline-delimited JSON HA events from a file instead of journald",
    )
    ha_parser.add_argument(
        "--pair",
        action="store_true",
        help="Query local and peer router nodes and evaluate maintenance readiness",
    )
    ha_parser.add_argument(
        "--hold-minutes",
        type=float,
        default=15.0,
        help="Minutes to suppress preemption back after handover (default: 15)",
    )
    ha_parser.add_argument(
        "--hold-seconds",
        type=int,
        default=None,
        help="Override hold duration in seconds (for short drills/tests)",
    )
    ha_parser.add_argument(
        "--timeout",
        type=int,
        default=45,
        help="Seconds to wait for peer takeover and WAN readiness (default: 45)",
    )
    ha_parser.add_argument(
        "--cancel",
        action="store_true",
        help="Clear an active handover hold so normal VRRP priority resumes immediately",
    )
    ha_parser.add_argument(
        "--peer-url",
        default=None,
        help="Override peer status HTTP URL (default: from /etc/router-ha/pair.json)",
    )
    ha_parser.add_argument(
        "--peer-file",
        default=None,
        help="Read peer `routerctl ha --json` snapshot from a local file",
    )
    ha_parser.add_argument(
        "--conntrack-max-age",
        type=int,
        default=DEFAULT_CONNTRACK_MAX_AGE,
        help="Maximum acceptable conntrackd sync age in seconds before conntrack_stale",
    )
    subparsers.add_parser(
        "leases",
        parents=[common_parser],
        help="Current Kea DHCPv4 leases",
    )
    subparsers.add_parser(
        "dns",
        parents=[common_parser],
        help="Technitium zone types and sync state",
    )
    subparsers.add_parser(
        "routes",
        parents=[common_parser],
        help="Kernel main-table routes and the FRR RIB",
    )

    # firewall
    fw_parser = subparsers.add_parser(
        "firewall",
        parents=[common_parser],
        help="Firewall statistics, policy explanation, and tracing",
    )
    fw_subparsers = fw_parser.add_subparsers(
        dest="fw_subcommand",
        help="Firewall operations",
    )

    fw_subparsers.add_parser(
        "summary",
        parents=[common_parser],
        help="Firewall tables and counter hits",
    )

    explain_parser = fw_subparsers.add_parser(
        "explain",
        parents=[common_parser],
        help="Explain zone policy resolution for a flow",
    )
    explain_parser.add_argument(
        "src_zone_pos", nargs="?", help="Positional source zone (e.g. lan)"
    )
    explain_parser.add_argument(
        "dst_zone_pos", nargs="?", help="Positional destination zone (e.g. wan)"
    )
    explain_parser.add_argument(
        "--src-iface", help="Source interface name (e.g. eth1)"
    )
    explain_parser.add_argument(
        "--dst-iface", help="Destination interface name (e.g. eth0)"
    )
    explain_parser.add_argument(
        "--src-zone", help="Source zone override (e.g. lan)"
    )
    explain_parser.add_argument(
        "--dst-zone", help="Destination zone override (e.g. wan)"
    )
    explain_parser.add_argument(
        "--proto", default="tcp", help="Protocol (tcp, udp, icmp)"
    )
    explain_parser.add_argument(
        "--dport", default="any", help="Destination port"
    )
    explain_parser.add_argument(
        "--manifest", help="Custom path to policy-manifest.json"
    )

    trace_parser = fw_subparsers.add_parser(
        "trace",
        parents=[common_parser],
        help="Live packet tracing via nftrace hooks",
    )
    trace_parser.add_argument("--src-iface", help="Source interface to trace")
    trace_parser.add_argument(
        "--proto", default="ip", help="Protocol to trace"
    )
    trace_parser.add_argument("--dport", help="Destination port to trace")

    # backward compatible "show" subcommand
    show_parser = subparsers.add_parser(
        "show",
        parents=[common_parser],
        help="Legacy router-diag show command",
    )
    show_parser.add_argument(
        "topic",
        choices=["interfaces", "firewall", "vpn", "health"],
        help="Topic to show",
    )

    return parser


def main():
    parser = build_parser()

    # Handle backward-compatible router-diag arguments (e.g. `router-diag show interfaces`)
    argv = sys.argv[1:]
    if not argv:
        parser.print_help()
        sys.exit(0)

    # Translate `show <topic>` directly if needed
    if len(argv) >= 1 and argv[0] == "show":
        if len(argv) >= 2:
            topic = argv[1]
            extra_args = argv[2:]
            if topic == "interfaces":
                argv = ["interfaces"] + extra_args
            elif topic == "firewall":
                argv = ["firewall", "summary"] + extra_args
            elif topic == "health":
                argv = ["health"] + extra_args
            elif topic == "vpn":
                argv = ["status"] + extra_args
        else:
            parser.print_help()
            sys.exit(1)

    args = parser.parse_args(argv)

    if args.command == "status":
        sys.exit(cmd_status(args))
    elif args.command == "health":
        sys.exit(cmd_health(args))
    elif args.command == "interfaces":
        sys.exit(cmd_interfaces(args))
    elif args.command == "diagnostics":
        sys.exit(cmd_diagnostics(args))
    elif args.command == "ha":
        sys.exit(cmd_ha(args))
    elif args.command == "leases":
        sys.exit(cmd_leases(args))
    elif args.command == "dns":
        sys.exit(cmd_dns(args))
    elif args.command == "routes":
        sys.exit(cmd_routes(args))
    elif args.command == "firewall":
        fw_sub = getattr(args, "fw_subcommand", None) or "summary"
        if fw_sub == "explain":
            sys.exit(cmd_firewall_explain(args))
        elif fw_sub == "trace":
            sys.exit(cmd_firewall_trace(args))
        else:
            sys.exit(cmd_firewall_summary(args))
    else:
        parser.print_help()
        sys.exit(1)


if __name__ == "__main__":
    main()
