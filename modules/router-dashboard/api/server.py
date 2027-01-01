#!/usr/bin/env python3
"""
Enhanced Router Dashboard API Server
Provides REST endpoints for dashboard widgets
"""

import calendar
import http.server
import socketserver
import subprocess
import json
import logging
import os
import csv
import re
import shlex
import secrets
import socket
import ssl
import ipaddress
import time
import urllib.request
import urllib.error
import threading
import select
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import NamedTemporaryFile
from urllib.parse import urlparse, parse_qs, urlencode

logger = logging.getLogger('router-dashboard')

# Configuration from environment
PORT = int(os.environ.get('DASHBOARD_PORT', 8888))
BIND = os.environ.get('DASHBOARD_BIND', '0.0.0.0')
STATIC_DIR = os.environ.get('DASHBOARD_STATIC', '/etc/router-dashboard')
try:
    DASHBOARD_SERVICES = json.loads(os.environ.get('DASHBOARD_SERVICES', '[]'))
except json.JSONDecodeError:
    DASHBOARD_SERVICES = []
try:
    DASHBOARD_VPNS = json.loads(os.environ.get('DASHBOARD_VPNS', '[]'))
except json.JSONDecodeError:
    DASHBOARD_VPNS = []
try:
    DASHBOARD_TUNNELS = json.loads(os.environ.get('DASHBOARD_TUNNELS', '[]'))
except json.JSONDecodeError:
    DASHBOARD_TUNNELS = []
try:
    DASHBOARD_REMOTE_ADMIN = json.loads(os.environ.get('DASHBOARD_REMOTE_ADMIN', '[]'))
except json.JSONDecodeError:
    DASHBOARD_REMOTE_ADMIN = []
try:
    DASHBOARD_INTERFACES = json.loads(os.environ.get('DASHBOARD_INTERFACES', '[]'))
except json.JSONDecodeError:
    DASHBOARD_INTERFACES = []
try:
    WOL_DEVICES = json.loads(os.environ.get('DASHBOARD_WOL_DEVICES', '[]'))
except json.JSONDecodeError:
    WOL_DEVICES = []
DEFAULT_GATEWAY_HEALTH_TARGETS = [
    {'name': 'Cloudflare', 'host': '1.1.1.1'},
    {'name': 'Google', 'host': '8.8.8.8'},
]


def load_gateway_health_targets(raw):
    """Parse DASHBOARD_GATEWAY_HEALTH_TARGETS; fall back to the defaults when unset."""
    if raw is None:
        return DEFAULT_GATEWAY_HEALTH_TARGETS
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        return DEFAULT_GATEWAY_HEALTH_TARGETS
    if not isinstance(parsed, list):
        return DEFAULT_GATEWAY_HEALTH_TARGETS
    targets = []
    # INVARIANT: the widget keys latency history by name, so names stay unique and 'Gateway' is reserved.
    seen = {'Gateway'}
    for item in parsed:
        if not isinstance(item, dict):
            continue
        name, host = item.get('name'), item.get('host')
        # SECURITY: host is passed to ping as an argument; a leading '-' would be read as an option.
        if (isinstance(name, str) and name not in seen
                and isinstance(host, str) and host and not host.startswith('-')):
            seen.add(name)
            targets.append({'name': name, 'host': host})
    return targets


GATEWAY_HEALTH_TARGETS = load_gateway_health_targets(os.environ.get('DASHBOARD_GATEWAY_HEALTH_TARGETS'))

PROMETHEUS_URL = os.environ.get('DASHBOARD_PROMETHEUS_URL', '').rstrip('/')
OUI_FILE = os.environ.get('DASHBOARD_OUI_FILE', '')
CLIENTS_STATE_FILE = os.environ.get('DASHBOARD_CLIENTS_STATE_FILE', '')
try:
    CLIENTS_HIDDEN_MACS = json.loads(os.environ.get('DASHBOARD_CLIENTS_HIDDEN_MACS', '[]'))
except json.JSONDecodeError:
    CLIENTS_HIDDEN_MACS = []
CLIENTS_SAMPLE_INTERVAL = 60


def parse_duration_seconds(value, default=60):
    """Prometheus duration ('15s', '1m', '1h30m') to seconds; default when unparseable."""
    if not isinstance(value, str):
        return default
    units = {'ms': 0.001, 's': 1, 'm': 60, 'h': 3600, 'd': 86400, 'w': 604800, 'y': 31536000}
    parts = re.findall(r'(\d+)(ms|s|m|h|d|w|y)', value.strip())
    if not parts or ''.join(n + u for n, u in parts) != value.strip():
        return default
    seconds = sum(int(n) * units[u] for n, u in parts)
    return seconds if seconds > 0 else default


PROMETHEUS_SCRAPE_INTERVAL = parse_duration_seconds(os.environ.get('DASHBOARD_PROMETHEUS_SCRAPE_INTERVAL', '1m'))
try:
    DASHBOARD_WAN_DEVICES = json.loads(os.environ.get('DASHBOARD_WAN_DEVICES', '[]'))
except json.JSONDecodeError:
    DASHBOARD_WAN_DEVICES = []
INTERFACE_NAME_RE = re.compile(r'^[A-Za-z0-9_.:@-]{1,32}$')
# Range name -> (span seconds, step seconds); about 60-170 points each.
CHART_RANGES = {
    '1h': (3600, 60),
    '6h': (6 * 3600, 300),
    '24h': (24 * 3600, 900),
    '7d': (7 * 86400, 3600),
}
BLACKBOX_JOB = 'blackbox-icmp'


def promql_device_matcher(devices):
    """An anchored PromQL regex for exact interface names, or None if none are valid."""
    names = [d for d in devices if isinstance(d, str) and INTERFACE_NAME_RE.match(d)]
    if not names:
        return None
    # GOTCHA: '.' is the only regex metacharacter the name charset allows; the
    # doubled backslash survives PromQL string unescaping as a literal '\.'.
    return '|'.join(name.replace('.', '\\\\.') for name in sorted(set(names)))


def build_chart_queries(chart, range_name, wan_devices, scrape_interval):
    """The fixed PromQL for a named chart.

    SECURITY: this is the only place chart PromQL is written. Requests choose
    a chart and a range by name; nothing they send is put into a query except
    through these allowlists. Returns None for an unknown chart or range.
    """
    if range_name not in CHART_RANGES:
        return None
    span, step = CHART_RANGES[range_name]
    # WHY: rate() needs at least two samples in its window, and windows no
    # shorter than the step leave no gaps between points.
    window = f'{int(max(step, 4 * scrape_interval))}s'
    spec = {'chart': chart, 'range': range_name, 'span': span, 'step': step, 'window': window}
    if chart == 'clients':
        spec.update(unit='count', series=[
            {'name': 'Neighbour entries', 'query': 'sum(node_arp_entries{job="node"})'},
        ])
    elif chart == 'wan-throughput':
        matcher = promql_device_matcher(wan_devices)
        if matcher is None:
            spec.update(unit='bps', series=[], message='No WAN interface is known to the dashboard')
            return spec
        spec.update(unit='bps', devices=sorted(set(d for d in wan_devices if isinstance(d, str) and INTERFACE_NAME_RE.match(d))), series=[
            {'name': 'Download', 'query': f'sum(rate(node_network_receive_bytes_total{{job="node",device=~"{matcher}"}}[{window}])) * 8'},
            {'name': 'Upload', 'query': f'sum(rate(node_network_transmit_bytes_total{{job="node",device=~"{matcher}"}}[{window}])) * 8'},
        ])
    elif chart == 'gateway-latency':
        # WHY: blackbox records probe_duration_seconds for failed probes too
        # (the time until the timeout); averaging those in would show an
        # outage as a latency spike. Only successful probes count; a window
        # with none has no point, and the loss chart shows the outage.
        succeeded = (
            f'probe_duration_seconds{{job="{BLACKBOX_JOB}"}}'
            f' and on (instance, friendly_name) probe_success{{job="{BLACKBOX_JOB}"}} == 1'
        )
        spec.update(unit='ms', labelSeries='friendly_name', series=[
            {'query': f'avg by (friendly_name) (avg_over_time(({succeeded})[{window}:{int(scrape_interval)}s]) * 1000)'},
        ])
    elif chart == 'gateway-loss':
        spec.update(unit='percent', labelSeries='friendly_name', series=[
            {'query': f'avg by (friendly_name) ((1 - avg_over_time(probe_success{{job="{BLACKBOX_JOB}"}}[{window}])) * 100)'},
        ])
    else:
        return None
    return spec


def chart_series_from_result(spec_series, result, label_series=None):
    """Prometheus matrix results to [{name, points: [[ts, value], ...]}]."""
    series = []
    for entry in result:
        metric = entry.get('metric', {})
        name = metric.get(label_series) if label_series else None
        name = name or metric.get('instance') or spec_series.get('name') or 'value'
        points = []
        for ts, value in entry.get('values', []):
            try:
                number = float(value)
            except (TypeError, ValueError):
                continue
            if number != number or number in (float('inf'), float('-inf')):
                continue
            points.append([int(float(ts)), round(number, 3)])
        series.append({'name': name, 'points': points})
    return series
# WHY: forget a device that has not been seen for this long, so the seen store
# stays small on networks with randomised MACs.
CLIENTS_SEEN_RETENTION = 90 * 24 * 3600
# Neighbour states: a confirmed entry is online; STALE means present but not
# confirmed recently; FAILED/INCOMPLETE entries carry no usable MAC.
NEIGHBOR_ONLINE_STATES = {'REACHABLE', 'DELAY', 'PROBE', 'PERMANENT', 'NOARP'}
NEIGHBOR_IDLE_STATES = {'STALE'}


def format_mac(value):
    digits = re.sub(r'[^0-9a-f]', '', (value or '').lower())
    if len(digits) != 12 or digits == '0' * 12:
        return None
    return ':'.join(digits[i:i + 2] for i in range(0, 12, 2))


def parse_oui_text(lines):
    """Parse hwdata/IEEE oui.txt lines ('28-6F-B9   (hex)\t\tVendor') to {'286fb9': vendor}."""
    vendors = {}
    for line in lines:
        if '(hex)' not in line:
            continue
        prefix, _, vendor = line.partition('(hex)')
        key = re.sub(r'[^0-9a-f]', '', prefix.lower())
        vendor = vendor.strip()
        if len(key) == 6 and vendor:
            vendors.setdefault(key, vendor)
    return vendors


OUI_CACHE = {'vendors': None}
OUI_LOCK = threading.Lock()


def lookup_vendor(mac):
    """Vendor for a MAC from the OUI file; None when unknown or no file is configured."""
    if not mac:
        return None
    # GOTCHA: a set locally-administered bit means the MAC is not from an OUI
    # (phones randomise MACs per network); a lookup would name a wrong vendor.
    if int(mac[1], 16) & 0x2:
        return 'Private (randomised MAC)'
    with OUI_LOCK:
        if OUI_CACHE['vendors'] is None:
            vendors = {}
            if OUI_FILE:
                try:
                    with open(OUI_FILE, encoding='utf-8', errors='replace') as handle:
                        vendors = parse_oui_text(handle)
                except OSError:
                    vendors = {}
            OUI_CACHE['vendors'] = vendors
        vendors = OUI_CACHE['vendors']
    return vendors.get(mac.replace(':', '')[:6])


def neighbor_presence(state):
    states = set((state or '').upper().split())
    if states & NEIGHBOR_ONLINE_STATES:
        return 'online'
    if states & NEIGHBOR_IDLE_STATES:
        return 'idle'
    return None


def update_seen_store(seen, clients, now):
    """Return the seen store updated with the clients present now, pruned of old entries."""
    updated = {}
    for mac, entry in (seen or {}).items():
        if isinstance(entry, dict) and now - entry.get('lastSeen', 0) <= CLIENTS_SEEN_RETENTION:
            updated[mac] = dict(entry)
    for client in clients:
        if client.get('presence') not in ('online', 'idle'):
            continue
        entry = updated.setdefault(client['mac'], {'firstSeen': now, 'lastSeen': now})
        entry['firstSeen'] = min(entry.get('firstSeen', now), now)
        entry['lastSeen'] = now
    return updated


class ClientsSeenTracker:
    """First/last-seen times per MAC, sampled in the background and kept on disk."""

    def __init__(self, path):
        self.path = Path(path) if path else None
        self.lock = threading.Lock()
        self.seen = {}
        self.last_write = 0.0
        if self.path:
            try:
                loaded = json.loads(self.path.read_text())
                if isinstance(loaded, dict):
                    self.seen = loaded
            except (OSError, ValueError):
                self.seen = {}

    def snapshot(self):
        with self.lock:
            return {mac: dict(entry) for mac, entry in self.seen.items()}

    def record(self, clients, now=None, on_new_client=None):
        now = int(now if now is not None else time.time())
        with self.lock:
            before = set(self.seen)
            self.seen = update_seen_store(self.seen, clients, now)
            new_macs = set(self.seen) - before
            # WHY: lastSeen moves every sample; writing each minute would wear
            # flash storage for little gain, so persist on new devices or every 5 min.
            if self.path and (new_macs or now - self.last_write >= 300):
                self.write()
                self.last_write = now
        # WHY: an empty store is a first run (or no state file); every device
        # would look new, so the first sample is a baseline, not events.
        if on_new_client and before and new_macs:
            for client in clients:
                if client.get('mac') in new_macs and client.get('role') == 'client':
                    on_new_client(client)

    def write(self):
        try:
            with NamedTemporaryFile('w', dir=self.path.parent, delete=False, encoding='utf-8') as handle:
                json.dump(self.seen, handle)
                temp_name = handle.name
            os.replace(temp_name, self.path)
        except OSError as exc:
            logger.warning('Failed to persist client seen store: %s', exc)


CLIENTS_SEEN = ClientsSeenTracker(CLIENTS_STATE_FILE)


# Network map: the declared wiring, judged from pings, switch ports and what
# still answers behind each device. docs/router-dashboard.md#network-map
try:
    TOPOLOGY = json.loads(os.environ.get('DASHBOARD_TOPOLOGY', '') or '{}')
except json.JSONDecodeError:
    TOPOLOGY = {}
TOPOLOGY_SAMPLE_INTERVAL = 15
# WHY: one lost ping is not an outage; two samples in a row are.
TOPOLOGY_FAILURES_FOR_DOWN = 2


def topology_links(topology):
    """Every declared cable: one uplink per node, plus the extra links."""
    links = []
    for name, node in topology.get('nodes', {}).items():
        uplink = node.get('uplink')
        if uplink:
            links.append({
                'a': uplink['node'], 'b': name,
                'aPort': uplink.get('parentPort') or {}, 'bPort': uplink.get('ownPort') or {},
                'label': None, 'extra': False,
            })
    for link in topology.get('extraLinks', []):
        links.append({
            'a': link['a'], 'b': link['b'],
            'aPort': link.get('aPort') or {}, 'bPort': link.get('bPort') or {},
            'label': link.get('label'), 'extra': True,
        })
    return links


def topology_address(node, neighbors, leases=()):
    """Address to ping: the declared one, or where the node's MAC is seen instead."""
    declared = node.get('address')
    mac = format_mac(node.get('macAddress') or '')
    if not mac:
        return declared
    seen = [entry for entry in neighbors
            if ':' not in entry['address'] and format_mac(entry['hardwareAddress']) == mac
            and entry['state'] in NEIGHBOR_ONLINE_STATES | NEIGHBOR_IDLE_STATES]
    if any(entry['address'] == declared for entry in seen):
        return declared
    if not seen:
        # A quiet device drops out of the neighbour table but keeps its lease.
        return next((lease['address'] for lease in leases
                     if ':' not in lease['address'] and format_mac(lease.get('hardwareAddress')) == mac), declared)
    seen.sort(key=lambda entry: entry['state'] not in NEIGHBOR_ONLINE_STATES)
    return seen[0]['address']


def topology_reachable(start, neighbours, without=None):
    """Nodes connected to start when the node `without` is taken away."""
    if start is None or start == without:
        return set()
    seen = {start}
    queue = [start]
    while queue:
        for other in neighbours.get(queue.pop(), ()):
            if other != without and other not in seen:
                seen.add(other)
                queue.append(other)
    return seen


def evaluate_topology(topology, probes, ports, carriers):
    """Judge every declared node and link.

    probes:   {node: True | False | None} for nodes with an address
    ports:    {(switch address, ifIndex): {'up': bool, 'speed': Mb/s or None}}
    carriers: {interface: bool} for the observer's own interfaces
    """
    nodes = topology.get('nodes', {})
    observer = topology.get('observer')
    links = topology_links(topology)

    def port_state(node_name, port):
        if node_name == observer and port.get('name') in carriers:
            return {'up': carriers[port['name']], 'speed': None}
        address = nodes.get(node_name, {}).get('address')
        return ports.get((address, port.get('ifIndex'))) if port.get('ifIndex') is not None else None

    neighbours = {name: set() for name in nodes}
    for link in links:
        seen_ports = [state for state in (port_state(link['a'], link['aPort']), port_state(link['b'], link['bPort'])) if state]
        link['port'] = None if not seen_ports else all(state['up'] for state in seen_ports)
        link['speed'] = next((state['speed'] for state in seen_ports if state.get('speed')), None)
        # WHY: a spare cable known to be dead is no second path. A dead uplink
        # stays in: the device on it is the one to report.
        if not (link['extra'] and link['port'] is False):
            neighbours[link['a']].add(link['b'])
            neighbours[link['b']].add(link['a'])

    alive = {name for name in nodes if probes.get(name) is True}
    if observer in nodes:
        alive.add(observer)

    wired = topology_reachable(observer, neighbours) if observer in nodes else set()
    results = {}
    for name, node in nodes.items():
        connected = topology_reachable(observer, neighbours, without=name)
        # Everything that can only be reached through this node. Devices with no
        # declared path to the observer at all prove nothing about it.
        behind = wired - connected - {name} if name in wired and name != observer else set()
        answering = behind & alive
        silent = {other for other in behind if probes.get(other) is False}
        own_ports = [link['port'] for link in links if name in (link['a'], link['b']) and link['port'] is not None]
        inferred = False
        if name == observer:
            state, reason = 'up', 'This router, which draws the map'
        elif name in alive:
            state, reason = 'up', 'Answers ping or ARP'
        elif answering:
            # INVARIANT: traffic crossing a node proves it forwards, whatever
            # its management address does.
            state, inferred = 'up', True
            reason = f'{len(answering)} device(s) behind it answer'
            if probes.get(name) is False:
                reason = f'Its own address is silent, but {reason}'
        elif own_ports and not any(own_ports):
            state, inferred = 'down', not node.get('address')
            reason = 'No link on its cable: powered off or unplugged'
        elif probes.get(name) is False:
            state = 'down'
            reason = 'Does not answer' + (', though its cable has link' if any(own_ports) else '')
        elif len(silent) >= 2 and not any(own_ports):
            state, inferred = 'down', True
            reason = f'All {len(silent)} known devices behind it are silent'
        elif any(own_ports) and not behind:
            state, inferred, reason = 'up', True, 'Its cable has link'
        else:
            state = 'unknown'
            reason = 'Nothing behind it answers' if silent else 'Nothing to judge it by yet'
            if any(own_ports):
                reason = f'Its cable has link. {reason}'
        results[name] = {'state': state, 'reason': reason, 'inferred': inferred}

    # A silent node that is only reachable through a down node is cut off, not
    # broken itself; the map should point at the first failure.
    # INVARIANT: judged against the states above, never against 'unreachable'.
    down = {name for name, result in results.items() if result['state'] == 'down'}
    if observer in nodes:
        for name, result in results.items():
            if result['state'] not in ('down', 'unknown') or name == observer or name not in wired:
                continue
            blockers = sorted(other for other in down - {name}
                              if name not in topology_reachable(observer, neighbours, without=other))
            if blockers:
                # The blocker nearest the observer still sees the others behind it.
                first = next((b for b in blockers
                              if all(b in topology_reachable(observer, neighbours, without=o) for o in blockers if o != b)),
                             blockers[0])
                result['next'] = ('unreachable', f'Cut off by {nodes[first].get("label") or first}')
        for result in results.values():
            if 'next' in result:
                result['state'], result['reason'] = result.pop('next')

    for link in links:
        ends = {results[link['a']]['state'], results[link['b']]['state']}
        if link['port'] is False or 'down' in ends:
            link['state'] = 'down'
        elif ends == {'up'} and (link['port'] or not link['extra']):
            link['state'] = 'up'
        elif link['port']:
            link['state'] = 'up'
        else:
            # An extra link carries no proof of its own without a port to read.
            link['state'] = 'unknown'
    return results, links


class TopologyMonitor:
    """Latest judged map, refreshed in the background and shared by all pages."""

    def __init__(self, topology):
        self.topology = topology
        self.lock = threading.Lock()
        self.failures = {}
        self.since = {}
        self.snapshot_data = None

    def debounce(self, answers):
        """Turn raw ping answers into True/False, or None until a failure repeats."""
        probes = {}
        for name, answered in answers.items():
            self.failures[name] = 0 if answered else self.failures.get(name, 0) + 1
            if answered:
                probes[name] = True
            elif self.failures[name] >= TOPOLOGY_FAILURES_FOR_DOWN:
                probes[name] = False
            else:
                # Keep the previous verdict for the first miss.
                probes[name] = True if name in self.since and self.since[name][2] else None
        return probes

    def update(self, answers, ports, carriers, ports_available, now=None, addresses=None):
        now = int(now if now is not None else time.time())
        probes = self.debounce(answers)
        results, links = evaluate_topology(self.topology, probes, ports, carriers)
        nodes = []
        for name, node in self.topology.get('nodes', {}).items():
            result = results[name]
            previous = self.since.get(name)
            since = previous[1] if previous and previous[0] == result['state'] else now
            self.since[name] = (result['state'], since, probes.get(name) is True)
            nodes.append({
                'id': name,
                'label': node.get('label') or name,
                'kind': node.get('kind') or 'device',
                'address': node.get('address'),
                # Set when the device was looked for at another address.
                'currentAddress': (addresses or {}).get(name, node.get('address')),
                'managed': node.get('managed', True),
                'confirmed': node.get('confirmed', True),
                'note': node.get('note'),
                'parent': (node.get('uplink') or {}).get('node'),
                'since': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(since)),
                **result,
            })
        data = {
            'available': True,
            'generatedAt': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(now)),
            'observer': self.topology.get('observer'),
            'portsAvailable': ports_available,
            'nodes': nodes,
            'links': [{
                'from': link['a'], 'to': link['b'], 'state': link['state'],
                'fromPort': link['aPort'].get('name'), 'toPort': link['bPort'].get('name'),
                'label': link['label'], 'extra': link['extra'], 'speedMbps': link['speed'],
            } for link in links],
            'summary': {state: len([n for n in nodes if n['state'] == state])
                        for state in ('up', 'down', 'unreachable', 'unknown')},
        }
        with self.lock:
            self.snapshot_data = data
        return data

    def snapshot(self):
        with self.lock:
            return self.snapshot_data


TOPOLOGY_MONITOR = TopologyMonitor(TOPOLOGY)


# systemd-networkd's own DHCP server (services.router-dhcp). Its leases live in
# networkd, not in a file the dashboard can read, so they come from networkctl.
NETWORKD_DHCP_ENABLED = os.environ.get('DASHBOARD_NETWORKD_DHCP', '0') == '1'


def _networkd_bytes(value):
    """networkd prints addresses and hardware addresses as JSON byte arrays."""
    # GOTCHA: bool is an int subclass; JSON true/false are not bytes.
    if not isinstance(value, list) or not all(type(b) is int and 0 <= b <= 255 for b in value):
        return None
    return bytes(value)


def _networkd_lease_mac(lease):
    chaddr = _networkd_bytes(lease.get('HardwareAddress'))
    length = lease.get('HardwareAddressLength')
    if chaddr and type(length) is int and 0 < length <= len(chaddr):
        return ':'.join(f'{b:02x}' for b in chaddr[:length])
    # WHY: a lease made from a client ID alone (htype 1 + MAC) still names the device.
    client_id = _networkd_bytes(lease.get('ClientId'))
    if client_id and len(client_id) == 7 and client_id[0] == 1:
        return ':'.join(f'{b:02x}' for b in client_id[1:])
    return ''


def parse_networkd_dhcp_server_leases(description):
    """Leases from `networkctl --json=short` (systemd 255+), shaped like the Kea leases.

    Each interface running the DHCP server carries DHCPServer.Leases (bound,
    with ExpirationRealtimeUSec) and DHCPServer.StaticLeases (no expiry).
    """
    leases = []
    interfaces = description.get('Interfaces') if isinstance(description, dict) else None
    for iface in interfaces if isinstance(interfaces, list) else []:
        if not isinstance(iface, dict) or not isinstance(iface.get('DHCPServer'), dict):
            continue
        name = iface.get('Name') or ''
        server = iface['DHCPServer']
        for kind in ('Leases', 'StaticLeases'):
            entries = server.get(kind)
            for lease in entries if isinstance(entries, list) else []:
                if not isinstance(lease, dict):
                    continue
                address = _networkd_bytes(lease.get('Address'))
                if not address or len(address) != 4:
                    continue
                expire_epoch = 0
                expiry = lease.get('ExpirationRealtimeUSec')
                if kind == 'Leases' and type(expiry) is int and expiry > 0:
                    expire_epoch = expiry // 1_000_000
                hostname = lease.get('Hostname')
                leases.append({
                    'address': socket.inet_ntoa(address),
                    'hostname': hostname.rstrip('.') if isinstance(hostname, str) else '',
                    'hardwareAddress': _networkd_lease_mac(lease),
                    'leaseExpires': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(expire_epoch)) if expire_epoch else '',
                    'expire_epoch': expire_epoch,
                    'scope': name,
                    'interface': name,
                    'static': kind == 'StaticLeases',
                })
    # A static lease the client has taken also shows as bound: keep the bound
    # one. Keyed per interface: two segments may hand out the same address.
    by_key = {}
    for lease in leases:
        key = (lease['interface'], lease['address'])
        current = by_key.get(key)
        if current is None or (current['static'] and not lease['static']):
            by_key[key] = lease
    return sorted(by_key.values(), key=lambda lease: (socket.inet_aton(lease['address']), lease['interface']))


# Attention banners (/api/attention): conditions the operator has to act on,
# which a quiet dashboard would otherwise hide. docs/router-dashboard.md#attention-banners
ATTENTION_BOOTED_SYSTEM = os.environ.get('DASHBOARD_BOOTED_SYSTEM', '/run/booted-system')
ATTENTION_CURRENT_SYSTEM = os.environ.get('DASHBOARD_CURRENT_SYSTEM', '/run/current-system')
ATTENTION_DISK_PATHS = json.loads(os.environ.get('DASHBOARD_ATTENTION_DISK_PATHS', '["/"]'))
ATTENTION_DISK_THRESHOLD = int(os.environ.get('DASHBOARD_ATTENTION_DISK_THRESHOLD', '90'))
ATTENTION_CERT_FILES = json.loads(os.environ.get('DASHBOARD_ATTENTION_CERT_FILES', '[]'))
ATTENTION_CERT_DAYS = int(os.environ.get('DASHBOARD_ATTENTION_CERT_DAYS', '14'))
# The parts of a generation that only a reboot brings into use.
BOOT_COMPONENTS = ('kernel', 'initrd', 'kernel-modules')
DISK_CRITICAL_PERCENT = 98


def reboot_needed_banner(booted, current):
    """A banner when the running kernel, initrd or modules are not the current generation's."""
    if not (os.path.isdir(booted) and os.path.isdir(current)):
        return None
    changed = []
    for name in BOOT_COMPONENTS:
        booted_path = os.path.join(booted, name)
        current_path = os.path.join(current, name)
        # GOTCHA: a generation without the link (a container) is not a change.
        if not (os.path.lexists(booted_path) and os.path.lexists(current_path)):
            continue
        if os.path.realpath(booted_path) != os.path.realpath(current_path):
            changed.append(name)
    if not changed:
        return None
    return {
        'id': 'reboot-needed',
        'key': 'reboot-needed:' + os.path.realpath(current),
        'severity': 'warning',
        'title': 'Reboot needed',
        'detail': f"The current generation has a new {', '.join(changed)}; the router still runs the booted one.",
    }


def disk_usage_percent(stat):
    """Used space as df reports it: reserved blocks count as neither used nor free."""
    used = stat.f_blocks - stat.f_bfree
    usable = used + stat.f_bavail
    return (used / usable * 100) if usable > 0 else 0.0


def disk_banners(paths, threshold, statvfs=os.statvfs, device_of=lambda path: os.stat(path).st_dev):
    """One banner per filesystem above the threshold; paths on one filesystem are reported once."""
    banners = []
    seen = set()
    for path in paths:
        try:
            device = device_of(path)
            stat = statvfs(path)
        except OSError:
            continue
        if device in seen:
            continue
        seen.add(device)
        percent = disk_usage_percent(stat)
        if percent < threshold:
            continue
        free = stat.f_bavail * stat.f_frsize
        banners.append({
            'id': f'disk:{path}',
            'key': f'disk:{path}',
            'severity': 'critical' if percent >= DISK_CRITICAL_PERCENT else 'warning',
            'title': f'Disk {path} is {percent:.0f}% full',
            'detail': f'{free // (1024 * 1024)} MiB free; services that write state (Kea, the journal) fail when it fills.',
        })
    return banners


def certificate_banner(path, not_after, now, warn_days):
    """A banner for a certificate that expires within warn_days, or has expired."""
    if not_after is None:
        return {
            'id': f'cert:{path}',
            'key': f'cert-unreadable:{path}',
            'severity': 'warning',
            'title': 'Certificate unreadable',
            'detail': f'{path} could not be read, so its expiry is unknown.',
        }
    days = (not_after - now) / 86400
    if days > warn_days:
        return None
    expires = time.strftime('%Y-%m-%d %H:%M UTC', time.gmtime(not_after))
    return {
        'id': f'cert:{path}',
        'key': f'cert:{path}:{int(not_after)}',
        'severity': 'critical' if days <= 0 else 'warning',
        'title': 'Certificate expired' if days <= 0 else f'Certificate expires in {max(0, int(days))} days',
        'detail': f'{path}: not valid after {expires}.',
    }


def read_certificate_not_after(path):
    """The notAfter of the first certificate in a PEM file, as an epoch, or None."""
    try:
        result = subprocess.run(
            ['openssl', 'x509', '-noout', '-enddate', '-in', path],
            capture_output=True, text=True, timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    line = result.stdout.strip()
    if result.returncode != 0 or not line.startswith('notAfter='):
        return None
    try:
        return float(ssl.cert_time_to_seconds(line.split('=', 1)[1]))
    except ValueError:
        return None


def ha_alert_banner(alert_names):
    """One banner for the router-ha Prometheus alerts that are firing."""
    names = sorted({name for name in alert_names if name})
    if not names:
        return None
    return {
        'id': 'ha',
        'key': 'ha:' + ','.join(names),
        'severity': 'critical',
        'title': 'HA pair needs attention',
        'detail': 'Firing: ' + ', '.join(names) + '. See docs/router-ha-pair-guide.md for each alert.',
    }


def ha_unavailable_banner(message):
    """A banner when the HA alerts cannot be read: no HA banner is not the same as a healthy pair."""
    return {
        'id': 'ha',
        'key': 'ha-unavailable',
        'severity': 'warning',
        'title': 'HA alert state unknown',
        'detail': f'The router-ha alerts could not be read from Prometheus ({message}), so a failing pair would not show here.',
    }


SEVERITY_ORDER = {'critical': 0, 'warning': 1}


def sort_banners(banners):
    return sorted((b for b in banners if b), key=lambda b: (SEVERITY_ORDER.get(b['severity'], 9), b['id']))


# Top talkers (/api/top-talkers): per-host LAN byte counts from the
# router-dashboard-accounting nftables table, kept as hourly totals.
TOP_TALKERS_ENABLED = os.environ.get('DASHBOARD_TOP_TALKERS', '0') == '1'
TOP_TALKERS_TABLE = os.environ.get('DASHBOARD_TOP_TALKERS_TABLE', 'router-accounting')
TOP_TALKERS_STATE_FILE = os.environ.get('DASHBOARD_TOP_TALKERS_STATE_FILE', '')
TOP_TALKERS_SAMPLE_INTERVAL = 60
TOP_TALKERS_HOURS = 24
UNATTRIBUTED = 'unattributed'


def _nft_bytes(counter):
    value = counter.get('bytes') if isinstance(counter, dict) else None
    return value if type(value) is int and value >= 0 else None


def parse_accounting_table(document):
    """Cumulative bytes per MAC and direction from `nft -j list table netdev ...`.

    Returns {'up': {mac: bytes}, 'down': {mac: bytes}, 'generation': handle},
    with the unattributed counters under the UNATTRIBUTED key of each
    direction and the table's handle as its generation.
    """
    sample = {'up': {}, 'down': {}, 'generation': None}
    for item in (document or {}).get('nftables', []) or []:
        if not isinstance(item, dict):
            continue
        if isinstance(item.get('table'), dict):
            # A recreated table gets a new handle; that marks a counter reset.
            handle = item['table'].get('handle')
            sample['generation'] = handle if type(handle) is int else None
        elif isinstance(item.get('set'), dict):
            direction = item['set'].get('name')
            if direction not in sample:
                continue
            for element in item['set'].get('elem', []) or []:
                # An element is {"elem": {"val": mac, "counter": {...}}}; one
                # without a timeout can be the bare value, which has no counter.
                inner = element.get('elem') if isinstance(element, dict) else None
                if not isinstance(inner, dict):
                    continue
                mac = format_mac(inner.get('val')) if isinstance(inner.get('val'), str) else ''
                count = _nft_bytes(inner.get('counter'))
                if mac and count is not None:
                    sample[direction][mac] = count
        elif isinstance(item.get('counter'), dict):
            name = item['counter'].get('name')
            count = _nft_bytes(item['counter'])
            if count is None:
                continue
            if name == 'unattributed_up':
                sample['up'][UNATTRIBUTED] = count
            elif name == 'unattributed_down':
                sample['down'][UNATTRIBUTED] = count
    return sample


def accounting_deltas(previous, sample):
    """Bytes since `previous` per direction and key.

    A new table generation (the table was reloaded) makes every count new,
    whatever its size. Within one generation a count lower than before means
    the host's element expired and came back, so all of it is new too, as is
    a key missing before: its element was created after the previous sample.
    """
    deltas = {'up': {}, 'down': {}}
    reloaded = (previous or {}).get('generation') != sample.get('generation')
    for direction in deltas:
        before = {} if reloaded else ((previous or {}).get(direction, {}) or {})
        for key, count in (sample.get(direction) or {}).items():
            prior = before.get(key)
            delta = count - prior if isinstance(prior, int) and count >= prior else count
            if delta > 0:
                deltas[direction][key] = delta
    return deltas


class TopTalkersTracker:
    """Hourly per-host byte totals, built from successive accounting samples."""

    def __init__(self, path, hours=TOP_TALKERS_HOURS):
        self.path = Path(path) if path else None
        self.hours = hours
        self.lock = threading.Lock()
        self.last_write = 0.0
        self.state = self._empty()
        if self.path:
            try:
                loaded = json.loads(self.path.read_text())
                if isinstance(loaded, dict) and isinstance(loaded.get('buckets'), dict):
                    self.state = {**self._empty(), **loaded}
            except (OSError, ValueError):
                pass

    @staticmethod
    def _empty():
        return {'since': None, 'last': None, 'buckets': {}}

    def record(self, sample, now=None):
        now = int(now if now is not None else time.time())
        hour = str(now - now % 3600)
        with self.lock:
            last = self.state.get('last')
            # WHY: with no previous sample the counters hold traffic from an
            # unknown span (since the table loaded); the first sample is a
            # baseline, so only traffic seen between samples is ranked.
            if last is not None:
                bucket = self.state['buckets'].setdefault(hour, {})
                for direction, index in (('up', 0), ('down', 1)):
                    for key, delta in accounting_deltas(last, sample)[direction].items():
                        totals = bucket.setdefault(key, [0, 0])
                        totals[index] += delta
            if self.state.get('since') is None:
                self.state['since'] = now
            # Keys absent now are dropped, so a host that expires and returns
            # is counted from zero.
            self.state['last'] = {d: dict(sample.get(d) or {}) for d in ('up', 'down')}
            self.state['last']['generation'] = sample.get('generation')
            oldest = now - now % 3600 - self.hours * 3600
            self.state['buckets'] = {
                ts: bucket for ts, bucket in self.state['buckets'].items()
                if ts.isdigit() and int(ts) >= oldest
            }
            # WHY: as with the seen store, persist every 5 min, not each sample.
            if self.path and now - self.last_write >= 300:
                self.write()
                self.last_write = now

    def totals(self, hours, now=None):
        """{key: [up, down]} over the last `hours` hours (the current one included)."""
        now = int(now if now is not None else time.time())
        start = now - now % 3600 - (hours - 1) * 3600
        result = {}
        with self.lock:
            for ts, bucket in self.state['buckets'].items():
                if not ts.isdigit() or int(ts) < start:
                    continue
                for key, (up, down) in bucket.items():
                    totals = result.setdefault(key, [0, 0])
                    totals[0] += up
                    totals[1] += down
            since = self.state.get('since')
        return result, since

    def write(self):
        try:
            with NamedTemporaryFile('w', dir=self.path.parent, delete=False, encoding='utf-8') as handle:
                json.dump(self.state, handle)
                temp_name = handle.name
            os.replace(temp_name, self.path)
        except OSError as exc:
            logger.warning('Failed to persist top talkers store: %s', exc)


def read_accounting_table():
    result = subprocess.run(
        ['nft', '-j', 'list', 'table', 'netdev', TOP_TALKERS_TABLE],
        capture_output=True, text=True, timeout=10,
    )
    if result.returncode != 0:
        raise RuntimeError(result.stderr.strip() or f'nft exited with {result.returncode}')
    return parse_accounting_table(json.loads(result.stdout))


def rank_top_talkers(totals, clients, limit):
    """The `limit` hosts with most bytes, named from the clients list."""
    by_mac = {client.get('mac'): client for client in clients or []}
    hosts = []
    for mac, (up, down) in totals.items():
        if mac == UNATTRIBUTED:
            continue
        client = by_mac.get(mac) or {}
        hosts.append({
            'mac': mac,
            'name': client.get('name'),
            'ipv4': (client.get('ipv4') or [None])[0],
            'network': client.get('network'),
            'vendor': client.get('vendor'),
            'up': up,
            'down': down,
            'total': up + down,
        })
    hosts.sort(key=lambda host: (-host['total'], host['mac']))
    return hosts[:limit], len(hosts)


TOP_TALKERS = TopTalkersTracker(TOP_TALKERS_STATE_FILE if TOP_TALKERS_ENABLED else '')


# Activity feed (/api/events): typed events from a narrow allowlist of journal sources.
EVENT_SYSLOG_TAG = 'router-dashboard-event'
HA_EVENT_SYSLOG_TAG = 'router-ha-event'
# systemd catalog IDs, as PID 1 logs them ("Failed with result", "Scheduled restart job").
MESSAGE_ID_UNIT_FAILED = 'd9b373ed55a64feb8242e02dbe79a49c'
MESSAGE_ID_UNIT_RESTART = '5eb03494b6584870a536b337290809b3'
HA_EVENTS_ENABLED = os.environ.get('DASHBOARD_HA_EVENTS', '0') == '1'
JOURNAL_SOCKET = '/run/systemd/journal/socket'
NETWORKD_CARRIER_RE = re.compile(r'^(?P<iface>[^:\s]+): (?P<change>Lost|Gained) carrier$')
KEEPALIVED_STATE_RE = re.compile(r'^\((?P<instance>[^)]+)\) Entering (?P<state>MASTER|BACKUP|FAULT) STATE')
FAIL2BAN_RE = re.compile(r'\[(?P<jail>[^\]]+)\]\s+(?P<action>Ban|Unban)\s+(?P<address>\S+)')
NIXOS_SWITCH_RE = re.compile(r'^switching to system configuration (?P<path>/nix/store/\S+)$')
VRRP_ROLE_SEVERITY = {'master': 'I', 'backup': 'W', 'fault': 'E'}


def journal_event_queries(ha_enabled):
    """journalctl match arguments, one query per source group.

    SECURITY: the feed reads only these matches; nothing from the request
    reaches journalctl. networkd is queried apart, with --grep, because its
    DHCP chatter would otherwise crowd the quiet sources out of the scan.
    """
    units = [f'MESSAGE_ID={MESSAGE_ID_UNIT_FAILED}', f'MESSAGE_ID={MESSAGE_ID_UNIT_RESTART}', '_PID=1']
    quiet = [
        '_SYSTEMD_UNIT=fail2ban.service',
        '+', 'SYSLOG_IDENTIFIER=nixos',
        '+', f'SYSLOG_IDENTIFIER={EVENT_SYSLOG_TAG}',
    ]
    if ha_enabled:
        quiet += ['+', f'SYSLOG_IDENTIFIER={HA_EVENT_SYSLOG_TAG}']
    else:
        # WHY: router-ha already reports each VRRP transition with its reason;
        # keepalived's own line would show it twice.
        quiet += ['+', 'SYSLOG_IDENTIFIER=Keepalived_vrrp']
    return [
        {'grep': None, 'matches': quiet},
        # WHY: a unit in a restart loop logs hundreds of lines; its own query
        # keeps it from using up the scan of the quiet sources.
        {'grep': None, 'matches': units},
        {'grep': '^[^:]+: (Lost|Gained) carrier$', 'matches': ['SYSLOG_IDENTIFIER=systemd-networkd']},
    ]


def _journal_timestamp(entry):
    try:
        return int(entry.get('__REALTIME_TIMESTAMP')) / 1_000_000
    except (TypeError, ValueError):
        return None


def _journal_message(entry):
    message = entry.get('MESSAGE')
    if isinstance(message, list):
        # journalctl -o json gives non-UTF-8 messages as byte arrays.
        try:
            message = bytes(message).decode('utf-8', 'replace')
        except (TypeError, ValueError):
            return ''
    return message if isinstance(message, str) else ''


def parse_journal_event(entry, ha_enabled=False):
    """One journal entry (journalctl -o json) to a typed event, or None."""
    ts = _journal_timestamp(entry)
    if ts is None:
        return None
    message = _journal_message(entry).strip()
    ident = entry.get('SYSLOG_IDENTIFIER')
    message_id = entry.get('MESSAGE_ID')
    event = None

    if message_id in (MESSAGE_ID_UNIT_FAILED, MESSAGE_ID_UNIT_RESTART) and str(entry.get('_PID')) == '1':
        unit = entry.get('UNIT')
        if not isinstance(unit, str) or not unit:
            return None
        if message_id == MESSAGE_ID_UNIT_FAILED:
            result = entry.get('UNIT_RESULT') or 'failed'
            event = {'kind': 'unit-failed', 'severity': 'E', 'title': f'{unit} failed', 'detail': f'result: {result}', 'unit': unit}
        else:
            restarts = entry.get('N_RESTARTS')
            detail = f'restart {restarts}' if restarts else 'restart scheduled'
            event = {'kind': 'unit-restart', 'severity': 'W', 'title': f'{unit} restarting', 'detail': detail, 'unit': unit}
    elif ident == 'systemd-networkd':
        match = NETWORKD_CARRIER_RE.match(message)
        if match:
            iface = match.group('iface')
            up = match.group('change') == 'Gained'
            event = {
                'kind': 'link-up' if up else 'link-down',
                'severity': 'I' if up else 'W',
                'title': f'{iface} link {"up" if up else "down"}',
                'detail': message,
                'interface': iface,
            }
    elif ident == HA_EVENT_SYSLOG_TAG and ha_enabled:
        try:
            record = json.loads(message)
        except ValueError:
            return None
        if not isinstance(record, dict):
            return None
        name = record.get('event')
        reason = record.get('reason')
        iface = record.get('interface')
        family = record.get('family')
        if name == 'vrrp_transition':
            role = str(record.get('role') or 'unknown').lower()
            event = {'kind': 'vrrp', 'severity': VRRP_ROLE_SEVERITY.get(role, 'W'), 'title': f'VRRP: now {role}', 'detail': reason or ''}
        elif name == 'wan_yield':
            event = {'kind': 'wan-yield', 'severity': 'E', 'title': f'WAN {iface or ""} failed: yielding to the peer'.replace('  ', ' '), 'detail': reason or ''}
        elif name in ('wan_lease', 'wan_pd', 'forwarding_recovered'):
            titles = {'wan_lease': 'WAN lease', 'wan_pd': 'WAN prefix delegated', 'forwarding_recovered': 'Forwarding recovered'}
            details = record.get('details') if isinstance(record.get('details'), dict) else {}
            values = details.get('prefixes') or details.get('addresses') or []
            detail = ', '.join(str(v) for v in values) if isinstance(values, list) else ''
            if name == 'forwarding_recovered' and details.get('elapsed_sec') is not None:
                detail = f'after {details["elapsed_sec"]} s' + (f' ({detail})' if detail else '')
            event = {'kind': 'ha', 'severity': 'I', 'title': ' '.join(filter(None, [titles[name], family, iface and f'on {iface}'])), 'detail': detail}
        else:
            return None
    elif ident == 'Keepalived_vrrp' and not ha_enabled:
        match = KEEPALIVED_STATE_RE.match(message)
        if match:
            role = match.group('state').lower()
            event = {'kind': 'vrrp', 'severity': VRRP_ROLE_SEVERITY[role], 'title': f'VRRP {match.group("instance")}: now {role}', 'detail': message}
    elif entry.get('_SYSTEMD_UNIT') == 'fail2ban.service':
        match = FAIL2BAN_RE.search(message)
        if match:
            banned = match.group('action') == 'Ban'
            event = {
                'kind': 'fail2ban-ban' if banned else 'fail2ban-unban',
                'severity': 'W' if banned else 'I',
                'title': f'{"Banned" if banned else "Unbanned"} {match.group("address")}',
                'detail': f'jail {match.group("jail")}',
            }
    elif ident == 'nixos':
        match = NIXOS_SWITCH_RE.match(message)
        if match:
            name = match.group('path').rsplit('/', 1)[-1].split('-', 1)[-1]
            event = {'kind': 'deploy', 'severity': 'I', 'title': 'System configuration switched', 'detail': name}
    elif ident == EVENT_SYSLOG_TAG:
        try:
            record = json.loads(message)
        except ValueError:
            return None
        if isinstance(record, dict) and record.get('event') == 'new_client':
            label = record.get('name') or record.get('mac') or 'unknown'
            addresses = record.get('ipv4') if isinstance(record.get('ipv4'), list) else []
            event = {
                'kind': 'new-client',
                'severity': 'I',
                'title': f'New client {label}',
                'detail': ' '.join([str(record.get('mac') or '')] + [str(a) for a in addresses]).strip(),
            }
    if event is None:
        return None
    event['ts'] = round(ts, 3)
    event['source'] = ident or entry.get('_SYSTEMD_UNIT') or 'systemd'
    cursor = entry.get('__CURSOR')
    if isinstance(cursor, str):
        event['id'] = cursor
    return event


def build_events(entries, ha_enabled=False, limit=200):
    """Typed events from journal entries, newest first, without duplicates.

    Restarts of one unit collapse into its newest restart, with a count and
    the time of the first, so a restart loop is one line, not hundreds.
    """
    events = []
    seen = set()
    for entry in entries:
        event = parse_journal_event(entry, ha_enabled)
        if event is None:
            continue
        key = event.get('id') or (event['ts'], event['kind'], event['title'])
        if key in seen:
            continue
        seen.add(key)
        events.append(event)
    events.sort(key=lambda item: item['ts'], reverse=True)
    collapsed = []
    restarts = {}
    for event in events:
        if event['kind'] == 'unit-restart':
            newest = restarts.get(event['unit'])
            if newest is not None:
                newest['count'] += 1
                newest['firstTs'] = event['ts']
                continue
            event['count'] = 1
            event['firstTs'] = event['ts']
            restarts[event['unit']] = event
        collapsed.append(event)
    for event in restarts.values():
        if event['count'] > 1:
            event['detail'] = f'{event["count"]} restarts; latest: {event["detail"]}'
    return collapsed[:limit]


def report_new_client(client):
    emit_journal_event({
        'event': 'new_client',
        'mac': client.get('mac'),
        'ipv4': client.get('ipv4') or [],
        'name': client.get('name'),
        'network': client.get('network'),
    })


def emit_journal_event(record, socket_path=JOURNAL_SOCKET):
    """Write one structured event line to journald under EVENT_SYSLOG_TAG."""
    line = json.dumps(record, separators=(',', ':'), sort_keys=True)
    payload = f'SYSLOG_IDENTIFIER={EVENT_SYSLOG_TAG}\nPRIORITY=6\nMESSAGE={line}\n'.encode('utf-8')
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.sendto(payload, socket_path)
    except OSError as exc:
        logger.warning('Failed to write a journal event: %s', exc)


def summarize_health(gateway_targets, services, failed_units, prometheus=None):
    """Decide the overall green/amber/red state and the reasons for it.

    Red: the default gateway does not answer, or no upstream target answers.
    Amber: some upstream targets are down, a monitored unit is not active,
    systemd reports failed units, or Prometheus alerts are firing.
    """
    red, amber = [], []
    gateway = next((t for t in gateway_targets if t.get('name') == 'Gateway'), None)
    upstream = [t for t in gateway_targets if t.get('name') != 'Gateway']
    upstream_up = [t for t in upstream if t.get('status') == 'up']

    if gateway is not None and gateway.get('status') != 'up':
        red.append(f"Gateway {gateway.get('host')} is not answering")
    if upstream and not upstream_up:
        red.append('WAN unreachable: no upstream target answers')
    elif len(upstream_up) < len(upstream):
        down = [t.get('name') for t in upstream if t.get('status') != 'up']
        amber.append(f"{len(down)} of {len(upstream)} upstream targets down: {', '.join(down)}")

    # WHY: 'not-found' means the unit is not installed on this host (the
    # default service list names optional ones), which is not a fault.
    inactive = [s for s in services if s.get('status') not in ('active', 'not-found')]
    for service in inactive:
        amber.append(f"{service.get('name')} is {service.get('status')}")

    inactive_units = {s.get('systemdUnit') for s in inactive}
    extra_failed = [unit for unit in failed_units if unit not in inactive_units]
    if extra_failed:
        amber.append(f"{len(extra_failed)} failed unit{'s' if len(extra_failed) != 1 else ''}: {', '.join(extra_failed[:5])}")

    firing = (prometheus or {}).get('alertsFiring') or 0
    if firing:
        amber.append(f"{firing} alert{'s' if firing != 1 else ''} firing")

    state = 'red' if red else 'amber' if amber else 'green'
    latencies = [t.get('latency') for t in upstream_up if t.get('latency') is not None]
    if not upstream:
        wan_state = 'unknown' if gateway is None else ('up' if gateway.get('status') == 'up' else 'down')
    else:
        wan_state = 'up' if len(upstream_up) == len(upstream) else 'down' if not upstream_up else 'degraded'

    return {
        'state': state,
        'headline': (red + amber)[0] if red or amber else 'All systems nominal',
        'reasons': red + amber,
        'wan': {
            'state': wan_state,
            'up': len(upstream_up),
            'total': len(upstream),
            'gateway': None if gateway is None else {
                'host': gateway.get('host'),
                'status': gateway.get('status'),
                'latency': gateway.get('latency'),
            },
            'latency': min(latencies) if latencies else None,
        },
        'services': {
            'monitored': len([s for s in services if s.get('status') != 'not-found']),
            'inactive': [{'name': s.get('name'), 'status': s.get('status')} for s in inactive],
            'failedUnits': list(failed_units),
            'problemCount': len(inactive) + len(extra_failed),
        },
    }

MUTATION_AUTH_TOKEN_FILE = os.environ.get('DASHBOARD_MUTATION_AUTH_TOKEN_FILE', '')
try:
    DASHBOARD_SERVICE_CONTROL = json.loads(os.environ.get('DASHBOARD_SERVICE_CONTROL_SERVICES', '[]'))
except json.JSONDecodeError:
    DASHBOARD_SERVICE_CONTROL = []
DASHBOARD_SYSTEMCTL_PATH = os.environ.get('DASHBOARD_SYSTEMCTL_PATH', '')
INVENTORY_FILE = os.environ.get('DASHBOARD_INVENTORY_FILE', '')
INVENTORY_ENABLED = os.environ.get('DASHBOARD_INVENTORY_ENABLED', '0') == '1'

NAT64_PREFIX = os.environ.get('DASHBOARD_NAT64_PREFIX', '')
NAT64_POOL = os.environ.get('DASHBOARD_NAT64_POOL', '')
CLAT_STATUS_FILE = os.environ.get('DASHBOARD_CLAT_STATUS_FILE', '')

# Rate tracking for interface stats
RATE_CACHE = {}
RATE_CACHE_TIME = {}
CPU_CACHE = {
    'idle': None,
    'total': None,
    'usage': 0.0,
    'timestamp': 0.0
}
SYSTEM_INFO_CACHE = {
    'data': None,
    'timestamp': 0.0
}
CADDY_DNS_CACHE = {
    'data': None,
    'timestamp': 0.0,
    'signature': None
}

# Technitium DNS Server configuration
TECHNITIUM_URL = os.environ.get('TECHNITIUM_URL', 'http://localhost:5380')
TECHNITIUM_RUNTIME_API_KEY_FILE = os.environ.get('TECHNITIUM_RUNTIME_API_KEY_FILE', '')
TECHNITIUM_API_KEY_FILE = os.environ.get('TECHNITIUM_API_KEY_FILE', '')
TECHNITIUM_TOKEN_CACHE = {'token': None, 'expires': 0}
CLOUDFLARE_TOKEN_FILE = os.environ.get('DASHBOARD_CLOUDFLARE_TOKEN_FILE', '')
if CLOUDFLARE_TOKEN_FILE and os.path.exists(CLOUDFLARE_TOKEN_FILE):
    try:
        with open(CLOUDFLARE_TOKEN_FILE, 'r', encoding='utf-8') as handle:
            _cf_token = handle.read().strip()
            if _cf_token:
                os.environ['CLOUDFLARE_API_TOKEN'] = _cf_token
    except Exception:
        pass
FAIL2BAN_STATUS_FILE = os.environ.get('DASHBOARD_FAIL2BAN_STATUS_FILE', '/run/router-dashboard/fail2ban-status.json')
KEA_SNAPSHOT_FILE = os.environ.get('DASHBOARD_KEA_LEASES_FILE', '/run/router-dashboard/kea-dhcp4.leases')
KEA_LEASE_FILES = [
    Path(KEA_SNAPSHOT_FILE),
    Path('/var/lib/private/kea/dhcp4.leases.2'),
    Path('/var/lib/private/kea/dhcp4.leases'),
    Path('/var/lib/kea/dhcp4.leases.2'),
    Path('/var/lib/kea/dhcp4.leases'),
]

# Speed test state
SPEEDTEST_STATE = {
    'running': False,
    'stage': None,
    'progress': 0,
    'result': None,
    'error': None,
    'thread': None
}


class RouterAPIHandler(http.server.SimpleHTTPRequestHandler):
    """HTTP handler for router dashboard API and static files"""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=STATIC_DIR, **kwargs)

    def log_message(self, format, *args):
        """Suppress default logging"""
        pass

    def end_headers(self):
        """Disable caching for dashboard assets and API responses"""
        self.send_header('Cache-Control', 'no-store, no-cache, must-revalidate, max-age=0')
        self.send_header('Pragma', 'no-cache')
        self.send_header('Expires', '0')
        super().end_headers()

    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        query = parse_qs(parsed.query)

        # API routes
        if path == '/api/system/status':
            self.handle_system_status()
        elif path == '/api/system/resources':
            self.handle_system_resources()
        elif path == '/api/system/info':
            self.handle_system_info()
        elif path == '/api/interfaces/stats':
            self.handle_interface_stats()
        elif path == '/api/connections/summary':
            self.handle_connections_summary()
        elif path == '/api/connections/top':
            self.handle_connections_top(query)
        elif path == '/api/services/status':
            self.handle_services_status()
        elif path == '/api/vpn/status':
            self.handle_vpn_status()
        elif path == '/api/tunnels/status':
            self.handle_tunnels_status()
        elif path == '/api/remote-admin/status':
            self.handle_remote_admin_status()
        elif path == '/api/caddy/status':
            self.handle_caddy_status()
        elif path == '/api/service/logs':
            self.handle_service_logs(query)
        elif path == '/api/firewall/stats':
            self.handle_firewall_stats()
        elif path == '/api/firewall/activity-summary':
            self.handle_firewall_activity_summary(query)
        elif path == '/api/firewall/logs/recent':
            self.handle_firewall_logs_recent(query)
        elif path == '/api/firewall/logs/stream':
            self.handle_firewall_logs_stream(query)
        elif path == '/api/gateway/health':
            self.handle_gateway_health()
        elif path == '/api/dns/stats':
            self.handle_dns_stats()
        elif path == '/api/dhcp/leases':
            self.handle_dhcp_leases()
        elif path == '/api/health/summary':
            self.handle_health_summary()
        elif path == '/api/clients':
            self.handle_clients()
        elif path == '/api/events':
            self.handle_events(query)
        elif path == '/api/charts':
            self.handle_charts(query)
        elif path == '/api/topology':
            self.handle_topology()
        elif path == '/api/top-talkers':
            self.handle_top_talkers(query)
        elif path == '/api/attention':
            self.handle_attention()
        elif path == '/api/inventory':
            self.handle_inventory()
        elif path == '/api/fail2ban/status':
            self.handle_fail2ban_status()
        elif path == '/api/speedtest/status':
            self.handle_speedtest_status()
        elif path == '/api/nat64/connections':
            self.handle_nat64_connections()
        elif path == '/api/clat/status':
            self.handle_clat_status()
        elif path.startswith('/api/'):
            self.send_error(404, 'API endpoint not found')
        else:
            # Serve static files
            if path == '/':
                self.path = '/index.html'
            super().do_GET()

    def do_POST(self):
        parsed = urlparse(self.path)
        path = parsed.path

        if path == '/api/speedtest/run':
            if self.require_mutation_auth('run dashboard speed tests'):
                self.handle_speedtest_run()
        elif path == '/api/wol/wake':
            if self.require_mutation_auth('send Wake-on-LAN packets'):
                self.handle_wol_wake()
        elif path == '/api/services/control':
            if self.require_mutation_auth('control dashboard-managed services'):
                self.handle_service_control()
        else:
            self.send_error(404, 'API endpoint not found')

    def send_json(self, data, status=200):
        """Send JSON response"""
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Access-Control-Allow-Origin', '*')
        self.send_header('Cache-Control', 'no-cache')
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())

    def send_error_json(self, status, message):
        """Send JSON error response"""
        self.send_json({'error': message}, status)

    def read_json_request(self, max_length=1024 * 1024):
        """Read a small JSON request body safely"""
        try:
            content_length = int(self.headers.get('Content-Length', '0'))
        except (TypeError, ValueError):
            raise ValueError('Invalid Content-Length header')

        if content_length < 0:
            raise ValueError('Invalid Content-Length header')
        if content_length > max_length:
            raise ValueError(f'Request body too large (max {max_length} bytes)')

        raw_body = self.rfile.read(content_length) if content_length > 0 else b'{}'
        try:
            return json.loads(raw_body.decode('utf-8'))
        except json.JSONDecodeError as exc:
            raise ValueError('Invalid JSON payload') from exc

    def get_mutation_auth_token(self):
        """Read the shared dashboard mutation token from its runtime file"""
        if not MUTATION_AUTH_TOKEN_FILE:
            return None

        try:
            with open(MUTATION_AUTH_TOKEN_FILE, 'r') as handle:
                token = handle.read().strip()
                return token or None
        except Exception:
            return None

    def require_mutation_auth(self, action_label='perform dashboard mutations'):
        """Require a valid bearer token for write endpoints"""
        configured_token = self.get_mutation_auth_token()
        if not configured_token:
            self.send_error_json(403, 'Dashboard mutation auth is not configured')
            return False

        auth_header = self.headers.get('Authorization', '')
        if not auth_header.startswith('Bearer '):
            self.send_error_json(401, f'Bearer token required to {action_label}')
            return False

        provided_token = auth_header.split(' ', 1)[1].strip()
        if not provided_token or not secrets.compare_digest(provided_token, configured_token):
            self.send_error_json(403, 'Invalid dashboard mutation token')
            return False

        return True

    # === API Handlers ===

    def handle_system_status(self):
        """System status endpoint"""
        try:
            hostname = self.read_file('/proc/sys/kernel/hostname').strip()
            uptime = self.get_uptime()
            kernel = self.read_file('/proc/version').split()[2] if self.read_file('/proc/version') else 'unknown'

            self.send_json({
                'hostname': hostname,
                'uptime': uptime,
                'kernel': kernel,
                'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S')
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_system_resources(self):
        """CPU, memory, disk, load average"""
        try:
            # CPU usage
            cpu = self.get_cpu_usage()

            # Memory
            meminfo = self.parse_meminfo()
            mem_total = meminfo.get('MemTotal', 0)
            mem_available = meminfo.get('MemAvailable', 0)
            mem_used = mem_total - mem_available
            mem_percent = (mem_used / mem_total * 100) if mem_total > 0 else 0

            # Disk usage (root filesystem)
            disk_percent, disk_used, disk_total = self.get_disk_usage_detailed('/')

            # Load average
            loadavg = self.read_file('/proc/loadavg').split()[:3] if self.read_file('/proc/loadavg') else ['0', '0', '0']

            # Process count
            try:
                procs = len([d for d in os.listdir('/proc') if d.isdigit()])
            except:
                procs = 0

            self.send_json({
                'cpu': cpu,
                'memory': mem_percent,
                'memory_total': mem_total,
                'memory_used': mem_used,
                'memory_available': mem_available,
                'memory_total_human': self.format_bytes(mem_total),
                'memory_used_human': self.format_bytes(mem_used),
                'disk': disk_percent,
                'disk_total': disk_total,
                'disk_used': disk_used,
                'disk_total_human': self.format_bytes(disk_total),
                'disk_used_human': self.format_bytes(disk_used),
                'load_avg': loadavg,
                'processes': procs
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_interface_stats(self):
        """Network interface statistics"""
        try:
            interfaces = {}
            net_path = Path('/sys/class/net')

            # Expose configured interfaces by both their real device names and
            # stable dashboard role aliases. When multiple interfaces share a
            # role (for example LAN + VLAN subinterfaces), prefer the
            # non-VLAN device for the role alias and always keep the device
            # entry so the frontend can address exact NIC names directly.
            iface_map = {}
            role_candidates = {}
            for iface in DASHBOARD_INTERFACES:
                device = iface.get('device')
                role = iface.get('role')
                if device:
                    iface_map[device] = device
                if device and role:
                    current = role_candidates.get(role)
                    if current is None or self.prefer_interface_alias(device, current):
                        role_candidates[role] = device

            for iface_path in net_path.iterdir():
                name = iface_path.name
                if name.startswith(('lo', 'docker', 'veth', 'br-', 'virbr')):
                    continue

                stats_path = iface_path / 'statistics'
                if not stats_path.exists():
                    continue

                def read_int(path):
                    raw = self.read_file(path)
                    if not raw:
                        return 0
                    try:
                        return int(str(raw).strip())
                    except ValueError:
                        return 0

                def read_state(path):
                    raw = self.read_file(path)
                    if not raw:
                        return 'UNKNOWN'
                    return str(raw).strip().upper() or 'UNKNOWN'

                rx_bytes = read_int(stats_path / 'rx_bytes')
                tx_bytes = read_int(stats_path / 'tx_bytes')

                # Calculate rates
                rx_rate, tx_rate = self.calculate_rates(name, rx_bytes, tx_bytes)

                # Get IP addresses
                ipv4 = self.get_ipv4(name)
                ipv6_list = self.get_ipv6(name)

                stats = {
                    'device': name,
                    'state': read_state(iface_path / 'operstate'),
                    'ipv4': ipv4,
                    'ipv6': ipv6_list,
                    'rx_bytes': rx_bytes,
                    'tx_bytes': tx_bytes,
                    'rx_rate': rx_rate,
                    'tx_rate': tx_rate,
                    'rx_packets': read_int(stats_path / 'rx_packets'),
                    'tx_packets': read_int(stats_path / 'tx_packets'),
                    'rx_errors': read_int(stats_path / 'rx_errors'),
                    'tx_errors': read_int(stats_path / 'tx_errors')
                }

                interfaces[name] = stats

            for role, device in role_candidates.items():
                if device in interfaces:
                    interfaces[role] = interfaces[device]

            self.send_json(interfaces)
        except Exception as e:
            self.send_error_json(500, str(e))

    def prefer_interface_alias(self, candidate, current):
        """Prefer physical base interfaces over VLAN subinterfaces for role aliases."""
        if current == candidate:
            return False
        candidate_is_vlan = '.' in candidate
        current_is_vlan = '.' in current
        if candidate_is_vlan != current_is_vlan:
            return not candidate_is_vlan
        return candidate < current

    def handle_system_info(self):
        """Static-ish host information for the system info widget"""
        try:
            self.send_json(self.get_system_info())
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_connections_summary(self):
        """Connection tracking summary"""
        try:
            count = int(self.read_file('/proc/sys/net/netfilter/nf_conntrack_count') or 0)
            max_count = int(self.read_file('/proc/sys/net/netfilter/nf_conntrack_max') or 262144)

            # Get protocol breakdown using conntrack
            # Format with -o extended: "ipv4     2 tcp      6 ..." or "ipv4     2 udp      17 ..."
            by_protocol = {'tcp': 0, 'udp': 0, 'icmp': 0, 'other': 0}
            try:
                result = subprocess.run(
                    ['conntrack', '-L', '-o', 'extended'],
                    capture_output=True, text=True, timeout=3,
                    env={**os.environ, 'LC_ALL': 'C'}
                )
                for line in result.stdout.split('\n'):
                    if not line.strip():
                        continue
                    # Parse: "ipv4     2 tcp      6 ..." - protocol is 3rd field
                    parts = line.split()
                    if len(parts) >= 3:
                        proto = parts[2].lower()
                        if proto == 'tcp':
                            by_protocol['tcp'] += 1
                        elif proto == 'udp':
                            by_protocol['udp'] += 1
                        elif proto == 'icmp':
                            by_protocol['icmp'] += 1
                        else:
                            by_protocol['other'] += 1
            except:
                pass

            self.send_json({
                'count': count,
                'max': max_count,
                'by_protocol': by_protocol
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_services_status(self):
        """Systemd services status"""
        systemctl, results = self.get_services_status_data()
        if not systemctl:
            self.send_json({'services': [], 'error': 'systemctl not found'})
            return

        self.send_json({
            'services': results,
            'controlBoundary': self.get_control_boundary()
        })

    def get_services_status_data(self):
        services_to_check = DASHBOARD_SERVICES or [
            'nftables',
            'caddy',
            'prometheus',
            'grafana',
            'netdata'
        ]

        # Find systemctl - try common NixOS paths
        systemctl = None
        for path in ['/run/current-system/sw/bin/systemctl', '/usr/bin/systemctl', 'systemctl']:
            try:
                result = subprocess.run([path, '--version'], capture_output=True, timeout=2)
                if result.returncode == 0:
                    systemctl = path
                    break
            except OSError:
                continue

        if not systemctl:
            return None, []

        results = []
        for service in services_to_check:
            status = self.get_service_status(systemctl, service)
            status['control'] = self.get_service_control_metadata(status)
            results.append(status)
        return systemctl, results

    def get_control_boundary(self):
        """Describe the supported dashboard mutation boundary"""
        return {
            'authConfigured': bool(self.get_mutation_auth_token()),
            'authType': 'bearer-token',
            'tokenFileConfigured': bool(MUTATION_AUTH_TOKEN_FILE),
            'mutationsRequireAuth': True,
            'serviceControl': {
                'enabled': bool(DASHBOARD_SERVICE_CONTROL),
                'supportedActions': ['restart'],
                'services': DASHBOARD_SERVICE_CONTROL
            },
            'otherMutationEndpoints': [
                {
                    'path': '/api/speedtest/run',
                    'kind': 'speedtest'
                },
                {
                    'path': '/api/wol/wake',
                    'kind': 'wake-on-lan'
                }
            ]
        }

    def handle_vpn_status(self):
        """Declarative VPN status from router module metadata"""
        systemctl = self.find_systemctl()
        vpns = []

        for entry in DASHBOARD_VPNS:
            vpns.append(self.get_vpn_entry_status(systemctl, entry))

        active_count = len([vpn for vpn in vpns if vpn.get('status') == 'up'])
        warning_count = len([vpn for vpn in vpns if vpn.get('status') == 'warning'])
        down_count = len([vpn for vpn in vpns if vpn.get('status') == 'down'])

        self.send_json({
            'configured': len(vpns),
            'active': active_count,
            'warning': warning_count,
            'down': down_count,
            'vpns': vpns
        })

    def get_vpn_entry_status(self, systemctl, entry):
        """Build one VPN runtime status row from declarative metadata"""
        kind = entry.get('kind', 'unknown')
        name = entry.get('name') or kind
        systemd_unit = entry.get('systemdUnit') or entry.get('unit') or ''
        interface = entry.get('interface')

        service = self.get_service_status(systemctl, systemd_unit) if systemctl and systemd_unit else {
            'name': systemd_unit,
            'unit': systemd_unit,
            'systemdUnit': systemd_unit,
            'status': 'unknown',
            'active': False
        }
        interface_status = self.get_interface_status(interface) if interface else None
        details = self.get_vpn_details(kind, interface)

        service_active = service.get('active', False)
        interface_up = interface_status is None or interface_status.get('state') in ('UP', 'UNKNOWN')
        status = 'up' if service_active and interface_up else 'down'
        if service_active and not interface_up:
            status = 'warning'

        return {
            'kind': kind,
            'name': name,
            'systemdUnit': service.get('systemdUnit') or service.get('unit') or systemd_unit,
            'unit': service.get('unit') or systemd_unit,
            'service': service,
            'interface': interface_status,
            'status': status,
            'details': details
        }

    def handle_tunnels_status(self):
        """Declarative tunnels status from router module metadata"""
        systemctl = self.find_systemctl()
        tunnels = []

        for entry in DASHBOARD_TUNNELS:
            tunnels.append(self.get_tunnel_entry_status(systemctl, entry))

        active_count = len([t for t in tunnels if t.get('status') == 'up'])
        warning_count = len([t for t in tunnels if t.get('status') == 'warning'])
        down_count = len([t for t in tunnels if t.get('status') == 'down'])

        self.send_json({
            'configured': len(tunnels),
            'active': active_count,
            'warning': warning_count,
            'down': down_count,
            'tunnels': tunnels
        })

    def get_tunnel_entry_status(self, systemctl, entry):
        """Build one tunnel runtime status row from declarative metadata"""
        provider = entry.get('provider') or 'other'
        name = entry.get('name') or provider
        systemd_unit = entry.get('systemdUnit') or entry.get('unit') or ''
        public_url = entry.get('publicUrl') or ''
        description = entry.get('description') or ''

        service = self.get_service_status(systemctl, systemd_unit) if systemctl and systemd_unit else {
            'name': systemd_unit,
            'unit': systemd_unit,
            'systemdUnit': systemd_unit,
            'status': 'unknown',
            'active': False
        }

        service_status = service.get('status', 'unknown')
        service_active = service.get('active', False)

        if service_active and service_status == 'active' and public_url:
            status = 'up'
        elif service_active:
            status = 'warning'
        else:
            status = 'down'

        return {
            'provider': provider,
            'name': name,
            'systemdUnit': service.get('systemdUnit') or service.get('unit') or systemd_unit,
            'unit': service.get('unit') or systemd_unit,
            'publicUrl': public_url,
            'service': service,
            'status': status,
            'details': {
                'description': description,
                'publicUrl': public_url
            }
        }

    def handle_remote_admin_status(self):
        """Declarative remote administration status from router module metadata"""
        systemctl = self.find_systemctl()
        entries = []

        for entry in DASHBOARD_REMOTE_ADMIN:
            entries.append(self.get_remote_admin_entry_status(systemctl, entry))

        active_count = len([e for e in entries if e.get('status') == 'up'])
        warning_count = len([e for e in entries if e.get('status') == 'warning'])
        down_count = len([e for e in entries if e.get('status') == 'down'])

        self.send_json({
            'configured': len(entries),
            'active': active_count,
            'warning': warning_count,
            'down': down_count,
            'entries': entries
        })

    def get_remote_admin_entry_status(self, systemctl, entry):
        """Build one remote admin runtime status row from declarative metadata"""
        kind = entry.get('kind') or 'other'
        name = entry.get('name') or kind
        systemd_unit = entry.get('systemdUnit') or entry.get('unit') or ''
        url = entry.get('url') or ''
        description = entry.get('description') or ''

        service = self.get_service_status(systemctl, systemd_unit) if systemctl and systemd_unit else {
            'name': systemd_unit,
            'unit': systemd_unit,
            'systemdUnit': systemd_unit,
            'status': 'unknown',
            'active': False
        }

        service_status = service.get('status', 'unknown')
        service_active = service.get('active', False)

        if service_active and service_status == 'active' and url:
            status = 'up'
        elif service_active:
            status = 'warning'
        else:
            status = 'down'

        return {
            'kind': kind,
            'name': name,
            'systemdUnit': service.get('systemdUnit') or service.get('unit') or systemd_unit,
            'unit': service.get('unit') or systemd_unit,
            'url': url,
            'service': service,
            'status': status,
            'details': {
                'description': description,
                'url': url
            }
        }

    def get_interface_status(self, interface):
        """Return a small interface status object without failing missing devices"""
        if not interface:
            return None

        iface_path = Path('/sys/class/net') / interface
        if not iface_path.exists():
            return {
                'name': interface,
                'state': 'missing',
                'ipv4': '',
                'ipv6': []
            }

        return {
            'name': interface,
            'state': (self.read_file(iface_path / 'operstate').strip() or 'unknown').upper(),
            'ipv4': self.get_ipv4(interface),
            'ipv6': self.get_ipv6(interface)
        }

    def get_vpn_details(self, kind, interface):
        """Return best-effort VPN-specific counters"""
        if kind == 'wireguard' and interface:
            return self.get_wireguard_details(interface)
        if kind == 'tailscale':
            return self.get_tailscale_details()
        return {}

    def get_wireguard_details(self, interface):
        """Use wg dump for peer count and latest handshake when available"""
        wg = self.find_executable(['/run/current-system/sw/bin/wg', '/usr/bin/wg', 'wg'], ['help'])
        if not wg:
            return {'available': False, 'message': 'wg command unavailable'}

        try:
            result = subprocess.run(
                [wg, 'show', interface, 'dump'],
                capture_output=True, text=True, timeout=3
            )
        except Exception as exc:
            return {'available': False, 'message': str(exc)}

        if result.returncode != 0:
            return {
                'available': False,
                'message': (result.stderr or result.stdout).strip() or 'wg dump failed'
            }

        lines = [line for line in result.stdout.splitlines() if line.strip()]
        peer_lines = lines[1:] if lines else []
        handshakes = []
        for line in peer_lines:
            fields = line.split('\t')
            if len(fields) >= 5:
                try:
                    timestamp = int(fields[4])
                    if timestamp > 0:
                        handshakes.append(timestamp)
                except ValueError:
                    pass

        return {
            'available': True,
            'peerCount': len(peer_lines),
            'latestHandshake': max(handshakes) if handshakes else None
        }

    def get_tailscale_details(self):
        """Use tailscale status json when available"""
        tailscale = self.find_executable(
            ['/run/current-system/sw/bin/tailscale', '/usr/bin/tailscale', 'tailscale'],
            ['version']
        )
        if not tailscale:
            return {'available': False, 'message': 'tailscale command unavailable'}

        try:
            result = subprocess.run(
                [tailscale, 'status', '--json'],
                capture_output=True, text=True, timeout=4
            )
        except Exception as exc:
            return {'available': False, 'message': str(exc)}

        if result.returncode != 0:
            return {
                'available': False,
                'message': (result.stderr or result.stdout).strip() or 'tailscale status failed'
            }

        try:
            data = json.loads(result.stdout)
        except json.JSONDecodeError:
            return {'available': False, 'message': 'tailscale returned invalid JSON'}

        peers = data.get('Peer') or {}
        return {
            'available': True,
            'backendState': data.get('BackendState', 'unknown'),
            'peerCount': len(peers)
        }

    def handle_caddy_status(self):
        """Detailed Caddy diagnostics"""
        systemctl = self.find_systemctl()
        if not systemctl:
            self.send_json({
                'available': False,
                'message': 'systemctl not found'
            })
            return

        properties = self.get_unit_properties(systemctl, 'caddy', [
            'Id',
            'ActiveState',
            'SubState',
            'Result',
            'ExecMainStatus',
            'ExecStartPre',
            'EnvironmentFiles',
            'ExecStart'
        ])        
        caddy_bin = self.find_executable([
            '/run/current-system/sw/bin/caddy',
            '/usr/bin/caddy',
            'caddy'
        ], [ 'version' ]) or self.extract_exec_path(properties.get('ExecStart', ''))
        env_file = '/run/caddy/caddy.env'
        token_file = CLOUDFLARE_TOKEN_FILE or os.environ.get('DASHBOARD_CLOUDFLARE_TOKEN_FILE', '') or '/run/agenix/cloudflare-api-key'
        env_configured = '/run/caddy/caddy.env' in properties.get('EnvironmentFiles', '')
        env_present = env_configured or os.path.exists(env_file)
        token_exists = os.path.exists(token_file)
        token_value = ''
        if token_exists:
            token_value = self.read_file(token_file).strip()
        elif os.environ.get('CLOUDFLARE_API_TOKEN'):
            token_value = os.environ.get('CLOUDFLARE_API_TOKEN', '').strip()
        live_config = None

        config_valid = False
        config_message = 'caddy binary not found'
        if properties.get('ActiveState') == 'active':
            config_valid, config_message = self.check_live_caddy_admin_config()
            live_config = self.fetch_live_caddy_admin_config()
        elif caddy_bin:
            try:
                validate_env = dict(os.environ)
                if env_present:
                    validate_env.update(self.read_env_file(env_file))
                elif token_value:
                    validate_env['CLOUDFLARE_API_TOKEN'] = token_value

                config_valid, config_message = self.validate_caddy_config(caddy_bin, validate_env)
            except Exception as exc:
                config_message = str(exc)

        logs = self.read_service_logs('caddy', 25)
        recent_logs = self.get_recent_caddy_logs(logs)
        latest_error = self.get_latest_caddy_error(logs)
        message = latest_error or config_message
        dns_status = self.get_caddy_dns_status(live_config, token_value)
        if properties.get('ActiveState') == 'active' and not latest_error:
            if config_valid:
                message = 'Caddy is running and the current config is healthy'
            elif 'permission denied' in config_message.lower() and '/var/log/caddy/' in config_message:
                message = 'Caddy is running; offline validation is blocked by log-file permissions'

        self.send_json({
            'available': True,
            'unit': properties.get('Id', 'caddy.service'),
            'activeState': properties.get('ActiveState', 'unknown'),
            'subState': properties.get('SubState', 'unknown'),
            'result': properties.get('Result', 'unknown'),
            'active': properties.get('ActiveState') == 'active',
            'configValid': config_valid,
            'configMessage': config_message,
            'environmentFile': {
                'path': env_file,
                'configured': env_configured,
                'present': env_present
            },
            'cloudflareToken': {
                'path': token_file,
                'exists': token_exists,
                'usableForValidation': bool(token_value)
            },
            'dnsStatus': dns_status,
            'message': message,
            'logs': recent_logs[-12:]
        })

    def check_live_caddy_admin_config(self):
        """Use the local admin API as the source of truth for the running Caddy instance."""
        try:
            with urllib.request.urlopen('http://127.0.0.1:2019/config/', timeout=3) as response:
                if response.status == 200:
                    return True, 'Live Caddy admin config loaded successfully'
                return False, f'Caddy admin API returned HTTP {response.status}'
        except Exception as exc:
            return False, f'Unable to read live Caddy admin config: {exc}'

    def fetch_live_caddy_admin_config(self):
        """Fetch the live Caddy admin config JSON."""
        try:
            with urllib.request.urlopen('http://127.0.0.1:2019/config/', timeout=3) as response:
                if response.status != 200:
                    return None
                return json.loads(response.read().decode())
        except Exception:
            return None

    def get_caddy_dns_status(self, live_config, token_value):
        """Compare managed Cloudflare records with the current WAN IPs."""
        dynamic_dns = ((live_config.get('apps') or {}).get('dynamic_dns') or {}) if live_config else {}
        domains_by_zone = dynamic_dns.get('domains') or {}
        cache_signature = json.dumps(domains_by_zone, sort_keys=True)
        cache_age = time.time() - CADDY_DNS_CACHE['timestamp']
        if (
            CADDY_DNS_CACHE['data'] is not None
            and cache_age < 60
            and CADDY_DNS_CACHE['signature'] == cache_signature
        ):
            return CADDY_DNS_CACHE['data']

        if not live_config:
            data = {
                'available': False,
                'message': 'Live Caddy admin config unavailable',
                'domains': []
            }
            CADDY_DNS_CACHE['data'] = data
            CADDY_DNS_CACHE['timestamp'] = time.time()
            CADDY_DNS_CACHE['signature'] = cache_signature
            return data

        if not domains_by_zone:
            data = {
                'available': False,
                'message': 'Caddy dynamic DNS is not configured',
                'domains': []
            }
            CADDY_DNS_CACHE['data'] = data
            CADDY_DNS_CACHE['timestamp'] = time.time()
            CADDY_DNS_CACHE['signature'] = cache_signature
            return data

        if not token_value:
            data = {
                'available': False,
                'message': 'Cloudflare API token unavailable to dashboard',
                'domains': []
            }
            CADDY_DNS_CACHE['data'] = data
            CADDY_DNS_CACHE['timestamp'] = time.time()
            CADDY_DNS_CACHE['signature'] = cache_signature
            return data

        wan_iface = self.get_default_route_interface()
        wan_ipv4 = self.get_ipv4(wan_iface) if wan_iface else ''
        wan_ipv6 = self.get_ipv6(wan_iface) if wan_iface else []

        all_domains = []
        for zone_name, labels in domains_by_zone.items():
            zone_id = self.get_cloudflare_zone_id(token_value, zone_name)
            if not zone_id:
                for label in labels:
                    fqdn = zone_name if label == '@' else f'{label}.{zone_name}'
                    all_domains.append({
                        'name': fqdn,
                        'status': 'zone-missing',
                        'records': [],
                        'expectedIpv4': wan_ipv4,
                        'expectedIpv6': wan_ipv6
                    })
                continue

            records = self.get_cloudflare_zone_records(token_value, zone_id)
            by_name = {}
            for record in records:
                by_name.setdefault(record.get('name', ''), []).append(record)

            for label in labels:
                fqdn = zone_name if label == '@' else f'{label}.{zone_name}'
                domain_records = by_name.get(fqdn, [])
                ipv4_ok, ipv6_ok, status = self.evaluate_cloudflare_record_status(
                    fqdn,
                    by_name,
                    wan_ipv4,
                    wan_ipv6
                )

                all_domains.append({
                    'name': fqdn,
                    'status': status,
                    'records': [
                        {
                            'type': record.get('type'),
                            'content': record.get('content'),
                            'proxied': record.get('proxied', False)
                        }
                        for record in domain_records
                    ],
                    'expectedIpv4': wan_ipv4,
                    'expectedIpv6': wan_ipv6
                })

        data = {
            'available': True,
            'message': 'Managed Cloudflare records compared with current WAN IPs',
            'wanIpv4': wan_ipv4,
            'wanIpv6': wan_ipv6,
            'domains': all_domains
        }
        CADDY_DNS_CACHE['data'] = data
        CADDY_DNS_CACHE['timestamp'] = time.time()
        CADDY_DNS_CACHE['signature'] = cache_signature
        return data

    def evaluate_cloudflare_record_status(self, name, by_name, wan_ipv4, wan_ipv6, seen=None):
        if seen is None:
            seen = set()

        normalized_name = name.rstrip('.')
        if normalized_name in seen:
            return False, False, 'stale'
        seen.add(normalized_name)

        records = by_name.get(normalized_name, [])
        if not records:
            return False, False, 'missing'

        ipv4_records = [r.get('content') for r in records if r.get('type') == 'A']
        ipv6_records = [r.get('content') for r in records if r.get('type') == 'AAAA']

        ipv4_ok = (not wan_ipv4) or (wan_ipv4 in ipv4_records)
        ipv6_ok = (not wan_ipv6) or all(ip in ipv6_records for ip in wan_ipv6)

        if ipv4_records or ipv6_records:
            if ipv4_ok and ipv6_ok:
                return ipv4_ok, ipv6_ok, 'current'
            if ipv4_ok or ipv6_ok:
                return ipv4_ok, ipv6_ok, 'partial'
            return ipv4_ok, ipv6_ok, 'stale'

        cname_records = [r.get('content', '').rstrip('.') for r in records if r.get('type') == 'CNAME']
        if cname_records:
            best_status = 'stale'
            best_ipv4 = False
            best_ipv6 = False
            rank = {'current': 3, 'partial': 2, 'stale': 1, 'missing': 0}
            for target in cname_records:
                target_ipv4_ok, target_ipv6_ok, target_status = self.evaluate_cloudflare_record_status(
                    target,
                    by_name,
                    wan_ipv4,
                    wan_ipv6,
                    seen.copy()
                )
                if rank.get(target_status, -1) > rank.get(best_status, -1):
                    best_status = target_status
                    best_ipv4 = target_ipv4_ok
                    best_ipv6 = target_ipv6_ok
            return best_ipv4, best_ipv6, best_status

        return False, False, 'stale'

    def get_cloudflare_zone_id(self, token, zone_name):
        response = self.cloudflare_api_get(token, f'/zones?name={urlencode({"name": zone_name}).split("=", 1)[1]}')
        results = response.get('result') or []
        return results[0].get('id') if results else None

    def get_cloudflare_zone_records(self, token, zone_id):
        response = self.cloudflare_api_get(token, f'/zones/{zone_id}/dns_records?per_page=200')
        return response.get('result') or []

    def cloudflare_api_get(self, token, path):
        request = urllib.request.Request(
            f'https://api.cloudflare.com/client/v4{path}',
            headers={
                'Authorization': f'Bearer {token}',
                'Content-Type': 'application/json'
            }
        )
        with urllib.request.urlopen(request, timeout=5) as response:
            return json.loads(response.read().decode())

    def get_default_route_interface(self):
        try:
            result = subprocess.run(
                ['ip', 'route', 'show', 'default'],
                capture_output=True, text=True, timeout=3
            )
            if result.returncode != 0:
                return ''
            parts = result.stdout.split()
            if 'dev' in parts:
                return parts[parts.index('dev') + 1]
        except Exception:
            pass
        return ''

    def get_system_info(self):
        """Return cached system identity information."""
        global SYSTEM_INFO_CACHE

        now = time.time()
        if SYSTEM_INFO_CACHE['data'] is not None and (now - SYSTEM_INFO_CACHE['timestamp']) < 300:
            return SYSTEM_INFO_CACHE['data']

        hostname = self.read_file('/proc/sys/kernel/hostname').strip() or 'unknown'
        os_release = self.parse_os_release()
        meminfo = self.parse_meminfo()
        default_iface = self.get_default_route_interface()
        generation = self.get_current_generation()
        root_total = self.get_disk_usage_detailed('/')[2]

        data = {
            'hostname': hostname,
            'os': os_release.get('PRETTY_NAME') or os_release.get('NAME') or 'NixOS',
            'kernel': self.read_file('/proc/sys/kernel/osrelease').strip() or 'unknown',
            'uptime': self.get_uptime(),
            'virtualization': self.detect_virtualization(),
            'cpuModel': self.get_cpu_model(),
            'cpuCores': os.cpu_count() or 0,
            'memoryTotal': meminfo.get('MemTotal', 0),
            'memoryTotalHuman': self.format_bytes(meminfo.get('MemTotal', 0)),
            'swapTotal': meminfo.get('SwapTotal', 0),
            'swapTotalHuman': self.format_bytes(meminfo.get('SwapTotal', 0)),
            'rootTotal': root_total,
            'rootTotalHuman': self.format_bytes(root_total),
            'defaultInterface': default_iface,
            'defaultIpv4': self.get_ipv4(default_iface) if default_iface else 'N/A',
            'defaultIpv6': self.get_ipv6(default_iface) if default_iface else [],
            'nixosVersion': self.get_nixos_version(),
            'systemGeneration': generation.get('label', 'unknown'),
            'systemPath': generation.get('path', ''),
            'bootedAt': self.get_boot_time_iso()
        }

        SYSTEM_INFO_CACHE['data'] = data
        SYSTEM_INFO_CACHE['timestamp'] = now
        return data

    def validate_caddy_config(self, caddy_bin, validate_env):
        """Validate the live Caddy config without requiring writable runtime log targets"""
        config_path = '/etc/caddy/caddy_config'
        adapt = subprocess.run(
            [caddy_bin, 'adapt', '--config', config_path, '--adapter', 'caddyfile'],
            capture_output=True,
            text=True,
            timeout=10,
            env=validate_env
        )
        if adapt.returncode != 0:
            message = (adapt.stderr or adapt.stdout).strip() or 'caddy adapt failed'
            return False, message

        adapted_json = (adapt.stdout or '').strip()
        if not adapted_json:
            return False, 'caddy adapt returned no JSON output'

        try:
            config = json.loads(adapted_json)
        except json.JSONDecodeError as exc:
            return False, f'Adapted JSON was invalid: {exc}'

        logging_cfg = config.get('logging', {}).get('logs', {})
        patched_logs = {}
        for name, log_cfg in logging_cfg.items():
            if isinstance(log_cfg, dict) and log_cfg.get('writer', {}).get('output') == 'file':
                patched = dict(log_cfg)
                patched['writer'] = {'output': 'discard'}
                patched_logs[name] = patched
            else:
                patched_logs[name] = log_cfg
        if logging_cfg:
            config.setdefault('logging', {})['logs'] = patched_logs

        with NamedTemporaryFile('w', delete=False, suffix='.json') as temp_config:
            json.dump(config, temp_config)
            temp_path = temp_config.name

        try:
            validate = subprocess.run(
                [caddy_bin, 'validate', '--config', temp_path],
                capture_output=True,
                text=True,
                timeout=10,
                env=validate_env
            )
        finally:
            try:
                os.unlink(temp_path)
            except OSError:
                pass

        config_valid = validate.returncode == 0
        message = (validate.stderr or validate.stdout).strip() or ('Config is valid' if config_valid else 'Validation failed')
        return config_valid, message

    def get_latest_caddy_error(self, logs):
        """Ignore stale errors that happened before the most recent successful start/reload."""
        success_markers = ('Started Caddy.', 'Reloaded Caddy.')
        relevant_logs = self.get_recent_caddy_logs(logs, success_markers)

        for line in reversed(relevant_logs):
            lowered = line.lower()
            if 'error' in lowered or 'fail' in lowered or 'permission denied' in lowered:
                return line
        return ''

    def get_recent_caddy_logs(self, logs, success_markers=('Started Caddy.', 'Reloaded Caddy.')):
        """Return only log lines from the most recent successful start/reload onward."""
        for index in range(len(logs) - 1, -1, -1):
            if any(marker in logs[index] for marker in success_markers):
                return logs[index:]
        return logs

    def handle_service_logs(self, query):
        """Generic service journal endpoint for dashboard detail pages"""
        unit = (query.get('unit') or [''])[0].strip()
        if not unit:
            self.send_error_json(400, 'Missing unit')
            return

        lines = self.parse_positive_int((query.get('lines') or [50])[0], default=50, minimum=1, maximum=500)
        logs = self.read_service_logs(unit, lines)
        self.send_json({
            'unit': unit,
            'logs': logs
        })

    def handle_firewall_stats(self):
        """nftables statistics"""
        try:
            result = subprocess.run(
                ['nft', '-j', 'list', 'ruleset'],
                capture_output=True, text=True, timeout=5
            )

            if result.returncode != 0:
                self.send_json({'error': 'Failed to get nftables stats'})
                return

            data = json.loads(result.stdout)
            rules_count = 0
            flowtable_active = False
            offloaded_flows = 0
            chains_info = []

            for item in data.get('nftables', []):
                if 'rule' in item:
                    rules_count += 1
                    exprs = item.get('rule', {}).get('expr', [])
                    for expr in exprs:
                        if 'flow' in expr:
                            flowtable_active = True
                if 'flowtable' in item:
                    flowtable_active = True
                if 'chain' in item:
                    chain = item['chain']
                    chain_data = {
                        'table': chain.get('table'),
                        'name': chain.get('name'),
                        'packets': 0,
                        'bytes': 0,
                        'rules': 0
                    }
                    chains_info.append(chain_data)

            # Map rules to chains and sum counters
            for item in data.get('nftables', []):
                if 'rule' in item:
                    rule = item['rule']
                    table_name = rule.get('table')
                    chain_name = rule.get('chain')
                    
                    for ci in chains_info:
                        if ci['table'] == table_name and ci['name'] == chain_name:
                            ci['rules'] += 1
                            # Check for counters in rule expressions
                            for expr in rule.get('expr', []):
                                if 'counter' in expr:
                                    ci['packets'] += expr['counter'].get('packets', 0)
                                    ci['bytes'] += expr['counter'].get('bytes', 0)
                            break

            # Get flowtable flow count if available
            try:
                # Use conntrack count for efficiency if possible
                count_result = subprocess.run(
                    ['conntrack', '-C'],
                    capture_output=True, text=True, timeout=2
                )
                if count_result.returncode == 0:
                    total_conns = int(count_result.stdout.strip())
                    
                    # Estimate offloaded from total if we can't grep (high volume grepping is slow)
                    # For now, stick to sample grep if count is reasonable
                    if total_conns < 5000:
                        ft_result = subprocess.run(
                            ['conntrack', '-L', '-o', 'extended'],
                            capture_output=True, text=True, timeout=3
                        )
                        offloaded_flows = ft_result.stdout.count('[OFFLOAD]')
                    else:
                        # Fallback for high volume
                        offloaded_flows = -1 # Indicates "too many to count accurately"
            except:
                pass

            if not flowtable_active:
                try:
                    raw_result = subprocess.run(
                        ['nft', 'list', 'ruleset'],
                        capture_output=True, text=True, timeout=5
                    )
                    if raw_result.returncode == 0 and 'flowtable' in raw_result.stdout:
                        flowtable_active = True
                except Exception:
                    pass

            # Get packet counters from interfaces
            packets_in = 0
            packets_out = 0
            try:
                # Try DASHBOARD_INTERFACES first
                tracked_ifaces = [iface.get('device') for iface in DASHBOARD_INTERFACES if iface.get('device')]
                # Fallback to some defaults if none configured
                if not tracked_ifaces:
                    tracked_ifaces = ['eth0', 'eth1', 'wan', 'lan']

                for iface in tracked_ifaces:
                    rx = self.read_file(f'/sys/class/net/{iface}/statistics/rx_packets')
                    tx = self.read_file(f'/sys/class/net/{iface}/statistics/tx_packets')
                    if rx:
                        try:
                            packets_in += int(rx)
                        except ValueError:
                            pass
                    if tx:
                        try:
                            packets_out += int(tx)
                        except ValueError:
                            pass
            except:
                pass

            self.send_json({
                'rules_count': rules_count,
                'flowtable_active': flowtable_active,
                'offloaded_flows': offloaded_flows,
                'packets_in': packets_in,
                'packets_out': packets_out,
                'chains': sorted(chains_info, key=lambda x: x['packets'], reverse=True)
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_firewall_activity_summary(self, query):
        """Return a bounded summary of recent firewall activity"""
        limit = self.parse_positive_int(query.get('limit', ['120'])[0], default=120, minimum=10, maximum=400)

        try:
            logs = self.read_firewall_logs(limit=limit)
            fail2ban = self.get_fail2ban_status_data()
            banned_ips = set(fail2ban.get('allBannedIPs', [])) if fail2ban.get('available') else set()

            activity = self.summarize_firewall_activity(logs, banned_ips)
            activity['fail2banAvailable'] = fail2ban.get('available', False)
            activity['currentlyBanned'] = fail2ban.get('totalCurrentlyBanned', 0) if fail2ban.get('available') else 0
            self.send_json(activity)
        except Exception as e:
            self.send_error_json(500, f'Failed to summarize firewall activity: {e}')

    def handle_gateway_health(self):
        """Ping upstream gateways and DNS servers"""
        self.send_json({'targets': self.get_gateway_health_data()})

    def get_gateway_health_data(self):
        targets = [{'name': 'Gateway', 'host': self.get_default_gateway()}] + GATEWAY_HEALTH_TARGETS
        targets = [target for target in targets if target['host']]

        ping_cmd = self.find_ping()

        # WHY: each probe takes ~2 s; probing in turn made the health summary
        # wait for every target. Results keep the configured order.
        with ThreadPoolExecutor(max_workers=max(1, min(len(targets), 8))) as pool:
            return list(pool.map(lambda target: self.probe_gateway_target(ping_cmd, target), targets))

    def find_ping(self):
        """Ping binary: the setuid wrapper on NixOS when it works."""
        for path in ['/run/wrappers/bin/ping', '/usr/bin/ping', 'ping']:
            try:
                test = subprocess.run([path, '-c', '1', '-W', '1', '127.0.0.1'],
                                     capture_output=True, timeout=3)
                if test.returncode == 0:
                    return path
            except (OSError, subprocess.TimeoutExpired):
                continue
        return 'ping'

    def probe_gateway_target(self, ping_cmd, target):
        try:
            result = subprocess.run(
                [ping_cmd, '-c', '3', '-W', '2', target['host']],
                capture_output=True, text=True, timeout=10
            )

            latency = None
            loss = 100.0
            status = 'down'

            if result.returncode == 0:
                # Parse ping output for latency
                # Example: "rtt min/avg/max/mdev = 1.234/2.345/3.456/0.567 ms"
                for line in result.stdout.split('\n'):
                    if 'avg' in line and '/' in line:
                        try:
                            parts = line.split('=')[1].strip().split('/')
                            latency = float(parts[1])
                        except (IndexError, ValueError):
                            pass
                    if 'packet loss' in line:
                        try:
                            loss = float(line.split('%')[0].split()[-1])
                        except (IndexError, ValueError):
                            pass

                if latency is not None:
                    status = 'up'

            return {
                'name': target['name'],
                'host': target['host'],
                'latency': latency,
                'loss': loss,
                'status': status
            }
        except Exception:
            return {
                'name': target['name'],
                'host': target['host'],
                'latency': None,
                'loss': 100.0,
                'status': 'error'
            }

    def handle_connections_top(self, query):
        """Get top connections by various criteria"""
        try:
            limit = int(query.get('limit', ['10'])[0])
            filter_proto = query.get('filter', ['all'])[0]

            connections = []
            result = subprocess.run(
                ['conntrack', '-L', '-o', 'extended'],
                capture_output=True, text=True, timeout=5,
                env={**os.environ, 'LC_ALL': 'C'}
            )

            for line in result.stdout.split('\n'):
                if not line.strip():
                    continue

                parts = line.split()
                if len(parts) < 10:
                    continue

                proto = parts[2].lower() if len(parts) > 2 else 'unknown'

                # Apply filter
                if filter_proto != 'all' and proto != filter_proto:
                    continue

                # Parse connection details
                conn = {'protocol': proto}

                # Extract timeout (4th field typically)
                try:
                    conn['timeout'] = int(parts[4]) if parts[4].isdigit() else None
                except:
                    conn['timeout'] = None

                # Parse src/dst from the line
                for part in parts:
                    if part.startswith('src='):
                        if 'src_ip' not in conn:
                            conn['src_ip'] = part.split('=')[1]
                    elif part.startswith('dst='):
                        if 'dst_ip' not in conn:
                            conn['dst_ip'] = part.split('=')[1]
                    elif part.startswith('sport='):
                        if 'src_port' not in conn:
                            conn['src_port'] = part.split('=')[1]
                    elif part.startswith('dport='):
                        if 'dst_port' not in conn:
                            conn['dst_port'] = part.split('=')[1]

                # Get state for TCP
                conn['state'] = None
                for state in ['ESTABLISHED', 'TIME_WAIT', 'SYN_SENT', 'SYN_RECV', 'FIN_WAIT', 'CLOSE_WAIT', 'CLOSE']:
                    if state in parts:
                        conn['state'] = state
                        break

                # Only add if we have the required fields
                if all(k in conn for k in ['src_ip', 'dst_ip', 'src_port', 'dst_port']):
                    connections.append(conn)

                if len(connections) >= limit:
                    break

            self.send_json({'connections': connections})
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_clat_status(self):
        """Get CLAT runtime status from the control-plane status file"""
        if not CLAT_STATUS_FILE:
            self.send_json({'enabled': False})
            return

        try:
            with open(CLAT_STATUS_FILE) as f:
                status = json.load(f)
            if not isinstance(status, dict):
                logger.warning(
                    "Invalid CLAT status payload type from %s: %s",
                    CLAT_STATUS_FILE,
                    type(status).__name__,
                )
                self.send_json({
                    'enabled': True,
                    'state': 'degraded',
                    'error': 'Invalid CLAT status payload',
                })
                return
            status['enabled'] = True
            self.send_json(status)
        except FileNotFoundError:
            self.send_json({
                'enabled': True,
                'state': 'inactive',
                'error': 'Status file not found — control plane may not be running',
            })
        except (json.JSONDecodeError, OSError) as e:
            logger.warning("Failed to read CLAT status file %s: %s", CLAT_STATUS_FILE, e)
            self.send_json({
                'enabled': True,
                'state': 'degraded',
                'error': 'Failed to read CLAT status',
            })

    def handle_nat64_connections(self):
        """Get NAT64 translations from conntrack"""
        if not NAT64_PREFIX:
            self.send_json({'enabled': False, 'connections': []})
            return

        try:
            self.send_json({
                'enabled': True,
                'prefix': NAT64_PREFIX,
                'pool': NAT64_POOL,
                'connections': self.get_nat64_connections()
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def get_nat64_connections(self, limit=100):
        """Extract NAT64 translations from conntrack table"""
        connections = []
        try:
            # conntrack -L lists all entries
            result = subprocess.run(
                ['conntrack', '-L', '-o', 'extended'],
                capture_output=True, text=True, timeout=5,
                env={**os.environ, 'LC_ALL': 'C'}
            )
            
            # NAT64 prefix without CIDR for matching
            prefix_base = NAT64_PREFIX.split('/')[0]
            pool_base = NAT64_POOL.split('/')[0].rsplit('.', 1)[0] # e.g., 192.168.255

            for line in result.stdout.split('\n'):
                if not line.strip():
                    continue
                
                # We look for connections where one side is the NAT64 prefix
                # and the other is the NAT64 pool.
                if prefix_base in line and pool_base in line:
                    parts = line.split()
                    conn = {}
                    
                    # Simple parser for conntrack output
                    # Format: ipv4 2 tcp 6 431981 ESTABLISHED src=192.168.255.1 dst=8.8.8.8 sport=...
                    # or for IPv6 side: src=2001:db8::... dst=64:ff9b::8.8.8.8
                    
                    try:
                        conn['proto'] = parts[2]
                        for part in parts:
                            if part.startswith('src='):
                                if 'src' not in conn: conn['src'] = part.split('=')[1]
                                else: conn['reply_src'] = part.split('=')[1]
                            elif part.startswith('dst='):
                                if 'dst' not in conn: conn['dst'] = part.split('=')[1]
                                else: conn['reply_dst'] = part.split('=')[1]
                            elif part.startswith('sport='):
                                if 'sport' not in conn: conn['sport'] = part.split('=')[1]
                                else: conn['reply_sport'] = part.split('=')[1]
                            elif part.startswith('dport='):
                                if 'dport' not in conn: conn['dport'] = part.split('=')[1]
                                else: conn['reply_dport'] = part.split('=')[1]
                        
                        if 'src' in conn:
                            connections.append(conn)
                    except (IndexError, ValueError):
                        continue

                if len(connections) >= limit:
                    break
        except Exception:
            pass
        return connections

    def handle_dns_stats(self):
        """Get DNS statistics from Technitium"""
        try:
            token = self.get_technitium_token()
            if not token:
                # Return mock/empty data if Technitium not available
                self.send_json({
                    'available': False,
                    'message': 'Technitium DNS not configured or unavailable'
                })
                return

            # Get dashboard stats
            stats_url = f"{TECHNITIUM_URL}/api/dashboard/stats/get?token={token}&type=LastHour&utc=true"
            stats_data = self.fetch_technitium_api(stats_url)

            if not self.technitium_response_ok(stats_data):
                self.send_json({
                    'available': False,
                    'message': self.technitium_error_message(stats_data, 'Failed to get DNS stats')
                })
                return

            response = stats_data.get('response', {})
            stats = response.get('stats', response)
            main_chart = stats.get('mainChartData', response.get('mainChartData', {}))

            # Calculate totals from chart data
            total_queries = self.sum_numeric_values(
                main_chart.get('totalQueries'),
                stats.get('totalQueries'),
                response.get('totalQueries')
            )
            total_blocked = self.sum_numeric_values(
                main_chart.get('totalBlockedQueries'),
                main_chart.get('totalBlocked'),
                stats.get('totalBlockedQueries'),
                stats.get('totalBlocked'),
                response.get('totalBlockedQueries'),
                response.get('totalBlocked')
            )
            total_cached = self.sum_numeric_values(
                main_chart.get('totalCachedQueries'),
                main_chart.get('totalCached'),
                stats.get('totalCachedQueries'),
                stats.get('totalCached'),
                response.get('totalCachedQueries'),
                response.get('totalCached')
            )
            cached_entries = self.sum_numeric_values(
                stats.get('cachedEntries'),
                response.get('cachedEntries')
            )

            # Get top stats
            top_url = f"{TECHNITIUM_URL}/api/dashboard/stats/getTop?token={token}&type=LastHour&statsType=TopDomains&limit=5&utc=true"
            top_data = self.fetch_technitium_api(top_url)
            top_domains = []
            if self.technitium_response_ok(top_data):
                top_response = top_data.get('response', {})
                top_domains = (top_response.get('topDomains')
                               or top_response.get('domains')
                               or top_response.get('items')
                               or [])[:5]

            # Get top clients
            clients_url = f"{TECHNITIUM_URL}/api/dashboard/stats/getTop?token={token}&type=LastHour&statsType=TopClients&limit=5&utc=true"
            clients_data = self.fetch_technitium_api(clients_url)
            top_clients = []
            if self.technitium_response_ok(clients_data):
                clients_response = clients_data.get('response', {})
                top_clients = (clients_response.get('topClients')
                               or clients_response.get('clients')
                               or clients_response.get('items')
                               or [])[:5]

            self.send_json({
                'available': True,
                'totalQueries': total_queries,
                'totalBlocked': total_blocked,
                'totalCached': total_cached,
                'cachedEntries': cached_entries,
                'blockRate': (total_blocked / total_queries * 100) if total_queries > 0 else 0,
                'cacheRate': (total_cached / total_queries * 100) if total_queries > 0 else 0,
                'topDomains': top_domains,
                'topClients': top_clients
            })
        except Exception as e:
            self.send_json({
                'available': False,
                'message': str(e)
            })

    def handle_dhcp_leases(self):
        """Get DHCP lease information from Technitium or local Kea lease state"""
        try:
            kea_leases = self.get_kea_dhcp_leases()
            # A declared Kea subnet means Kea serves DHCP even before it has
            # handed out any leases, so don't key Kea mode off lease count.
            kea_scope = self.get_kea_scope_from_inventory()
            kea_active = bool(kea_leases) or kea_scope is not None
            networkd_leases = [] if kea_active else self.get_networkd_dhcp_leases()
            networkd_active = not kea_active and NETWORKD_DHCP_ENABLED
            token = self.get_technitium_token()
            scopes = []

            if token:
                # Get DHCP scopes
                scopes_url = f"{TECHNITIUM_URL}/api/dhcp/scopes/list?token={token}"
                scopes_data = self.fetch_technitium_api(scopes_url)

                if self.technitium_response_ok(scopes_data):
                    scopes = scopes_data.get('response', {}).get('scopes', [])
                elif not kea_active and not networkd_active:
                    self.send_json({
                        'available': False,
                        'message': self.technitium_error_message(scopes_data, 'Failed to get DHCP scopes')
                    })
                    return
            elif networkd_active:
                self.send_networkd_dhcp_leases(networkd_leases)
                return
            elif not kea_active:
                self.send_json({
                    'available': False,
                    'message': 'Technitium DNS not configured or unavailable'
                })
                return

            all_leases = []
            scope_stats = []
            sections = []

            all_raw_leases = []
            if token:
                leases_url = f"{TECHNITIUM_URL}/api/dhcp/leases/list?token={token}"
                leases_data = self.fetch_technitium_api(leases_url)
                if self.technitium_response_ok(leases_data):
                    all_raw_leases = leases_data.get('response', {}).get('leases', [])

            if networkd_active and not all_raw_leases:
                self.send_networkd_dhcp_leases(networkd_leases)
                return

            if kea_active and not all_raw_leases:
                # Kea is the active DHCP server. Technitium's scope list (often
                # just its built-in, disabled "Default" 192.168.1.0/24 scope)
                # says nothing about Kea, so describe Kea's own declared pools.
                self.send_kea_dhcp_leases(kea_leases, [kea_scope] if kea_scope else [])
                return

            for scope in scopes:
                scope_name = scope.get('name', 'unknown')
                interface_name = (
                    scope.get('interface')
                    or scope.get('interfaceName')
                    or scope.get('networkInterface')
                    or scope.get('adapter')
                    or scope_name
                )

                # Filter leases for this scope
                leases = [l for l in all_raw_leases if l.get('scope') == scope_name]

                # Skip disabled scopes with no leases (e.g. Technitium's
                # built-in "Default" scope) so they don't masquerade as live.
                if not scope.get('enabled', False) and not leases:
                    continue

                # Add scope info
                scope_stats.append({
                    'name': scope_name,
                    'interface': interface_name,
                    'enabled': scope.get('enabled', False),
                    'startAddress': scope.get('startingAddress', ''),
                    'endAddress': scope.get('endingAddress', ''),
                    'leaseCount': len(leases)
                })

                section_leases = []
                # Add leases with scope name (show all from this scope)
                for lease in leases:
                    lease_entry = {
                        'scope': scope_name,
                        'interface': interface_name,
                        'address': lease.get('address', ''),
                        'hostname': lease.get('hostName', ''),
                        'hardwareAddress': lease.get('hardwareAddress', ''),
                        'leaseExpires': lease.get('leaseExpires', ''),
                        'type': lease.get('type', '')
                    }
                    all_leases.append(lease_entry)
                    section_leases.append(lease_entry)

                sections.append({
                    'id': scope_name,
                    'title': interface_name if interface_name != scope_name else scope_name,
                    'scope': scope_name,
                    'interface': interface_name,
                    'enabled': scope.get('enabled', False),
                    'startAddress': scope.get('startingAddress', ''),
                    'endAddress': scope.get('endingAddress', ''),
                    'leaseCount': len(section_leases),
                    'leases': section_leases[:50]
                })

            # Calculate real total before truncation
            real_total = len(all_raw_leases)

            self.send_json({
                'available': True,
                'scopes': scope_stats,
                'leases': all_leases[:100],  # Display up to 100 leases
                'sections': sections,
                'totalLeases': real_total,
                'displayedLeases': min(len(all_leases), 100)
            })
        except Exception as e:
            self.send_json({
                'available': False,
                'message': str(e)
            })

    def handle_health_summary(self):
        """One band of headline health figures for the Overview page."""
        try:
            with ThreadPoolExecutor(max_workers=4) as pool:
                gateway_future = pool.submit(self.get_gateway_health_data)
                services_future = pool.submit(self.get_services_status_data)
                prometheus_future = pool.submit(self.get_prometheus_health)
                clients_future = pool.submit(self.collect_clients)
                gateway = gateway_future.result()
                systemctl, services = services_future.result()
                prometheus = prometheus_future.result()
                clients = clients_future.result()

            summary = summarize_health(gateway, services, self.get_failed_units(systemctl), prometheus)
            visible = [client for client in clients if not client.get('hidden')]
            summary['clients'] = {
                'active': len([c for c in visible if c.get('presence') in ('online', 'idle')]),
                'online': len([c for c in visible if c.get('presence') == 'online']),
                'known': len(visible),
                'trend': prometheus.get('clientTrend'),
            }
            summary['prometheus'] = prometheus
            summary['generatedAt'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
            self.send_json(summary)
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_attention(self):
        """Banners for conditions that need the operator, most severe first."""
        try:
            banners = [reboot_needed_banner(ATTENTION_BOOTED_SYSTEM, ATTENTION_CURRENT_SYSTEM)]
            banners += disk_banners(ATTENTION_DISK_PATHS, ATTENTION_DISK_THRESHOLD)
            now = time.time()
            for path in ATTENTION_CERT_FILES:
                banners.append(certificate_banner(path, read_certificate_not_after(path), now, ATTENTION_CERT_DAYS))
            if HA_EVENTS_ENABLED and PROMETHEUS_URL:
                try:
                    firing = self.prometheus_api('query', {
                        'query': 'ALERTS{alertstate="firing", alertname=~"RouterHa.+"}',
                    })
                    banners.append(ha_alert_banner(
                        series.get('metric', {}).get('alertname', '') for series in firing
                    ))
                except (OSError, ValueError, urllib.error.URLError) as exc:
                    banners.append(ha_unavailable_banner(str(exc)))
            self.send_json({
                'banners': sort_banners(banners),
                'generatedAt': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def get_failed_units(self, systemctl):
        if not systemctl:
            return []
        try:
            result = subprocess.run(
                [systemctl, 'list-units', '--state=failed', '--plain', '--no-legend', '--no-pager'],
                capture_output=True, text=True, timeout=5
            )
        except (OSError, subprocess.SubprocessError):
            return []
        if result.returncode != 0:
            return []
        return [line.split()[0] for line in result.stdout.splitlines() if line.strip()]

    def prometheus_api(self, path, params):
        # SECURITY: only fixed queries written in this file reach Prometheus;
        # nothing from the request is forwarded.
        url = f"{PROMETHEUS_URL}/api/v1/{path}?{urlencode(params)}"
        with urllib.request.urlopen(url, timeout=3) as response:
            payload = json.loads(response.read().decode('utf-8'))
        if payload.get('status') != 'success':
            raise ValueError(payload.get('error') or 'Prometheus query failed')
        return payload.get('data', {}).get('result', [])

    def prometheus_scalar(self, query):
        result = self.prometheus_api('query', {'query': query})
        if not result:
            return None
        try:
            return float(result[0]['value'][1])
        except (KeyError, IndexError, TypeError, ValueError):
            return None

    def get_prometheus_health(self):
        if not PROMETHEUS_URL:
            return {'available': False, 'message': 'Prometheus not configured'}
        now = time.time()
        try:
            trend_series = self.prometheus_api('query_range', {
                'query': 'sum(node_arp_entries)',
                'start': f'{now - 24 * 3600:.0f}',
                'end': f'{now:.0f}',
                'step': '900',
            })
            trend = [
                [int(float(ts)), float(value)]
                for ts, value in (trend_series[0].get('values', []) if trend_series else [])
            ]
            # WHY: docs/router-dashboard.md#health-summary explains how
            # availability is measured from the router's own Prometheus.
            up_steps = self.prometheus_scalar('count_over_time((max(up{job="node"}) == 1)[30d:5m])')
            first_sample = self.prometheus_scalar('min_over_time(timestamp(max(up{job="node"}))[30d:5m])')
            availability = None
            window_days = None
            if up_steps is not None and first_sample is not None:
                expected = (now - first_sample) // 300 + 1
                availability = round(min(1.0, up_steps / expected) * 100, 2) if expected > 0 else None
                window_days = round((now - first_sample) / 86400, 1)
            reboots = self.prometheus_scalar('changes(max(node_boot_time_seconds{job="node"})[30d:5m])')
            alerts_24h = self.prometheus_scalar('count(max_over_time(ALERTS{alertstate="firing"}[24h]))')
            alerts_firing = self.prometheus_scalar('count(ALERTS{alertstate="firing"})')
            return {
                'available': True,
                'clientTrend': trend,
                'availability30d': availability,
                'availabilityWindowDays': window_days,
                'reboots30d': int(reboots) if reboots is not None else 0,
                'alerts24h': int(alerts_24h) if alerts_24h is not None else 0,
                'alertsFiring': int(alerts_firing) if alerts_firing is not None else 0,
            }
        except (OSError, ValueError, urllib.error.URLError) as exc:
            return {'available': False, 'message': f'Prometheus unavailable: {exc}'}

    def read_journal_events(self, since, scan=1000):
        """Journal entries from the allowlisted sources since an epoch, newest first."""
        entries = []
        for spec in journal_event_queries(HA_EVENTS_ENABLED):
            cmd = ['journalctl', '-o', 'json', '--no-pager', '-r', '-n', str(scan), '--since', f'@{int(since)}']
            if spec['grep']:
                cmd += ['--grep', spec['grep']]
            cmd += spec['matches']
            result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
            # journalctl exits 1 when --grep matches nothing.
            if result.returncode not in (0, 1):
                raise RuntimeError(result.stderr.strip() or 'journalctl failed')
            for line in result.stdout.splitlines():
                try:
                    entries.append(json.loads(line))
                except ValueError:
                    continue
        return entries

    def handle_events(self, query):
        """The activity feed: typed events from the journal, newest first."""
        # SECURITY: a fixed parameter set; the browser cannot choose journal matches.
        unknown = sorted(set(query) - {'limit', 'hours'})
        if unknown:
            self.send_error_json(400, f'Unsupported parameter: {unknown[0]}')
            return
        try:
            limit = int((query.get('limit') or ['200'])[0])
            hours = int((query.get('hours') or ['24'])[0])
        except ValueError:
            self.send_error_json(400, 'limit and hours must be integers')
            return
        if not (1 <= limit <= 500 and 1 <= hours <= 168):
            self.send_error_json(400, 'limit must be 1-500 and hours 1-168')
            return
        now = time.time()
        try:
            entries = self.read_journal_events(now - hours * 3600)
        except (OSError, subprocess.SubprocessError, RuntimeError) as exc:
            self.send_json({'available': False, 'message': f'Journal unavailable: {exc}', 'events': []})
            return
        events = build_events(entries, HA_EVENTS_ENABLED, limit)
        counts = {severity: sum(1 for e in events if e['severity'] == severity) for severity in ('E', 'W', 'I')}
        self.send_json({
            'available': True,
            'hours': hours,
            'generatedAt': round(now, 3),
            'counts': counts,
            'events': events,
        })

    def get_wan_devices(self):
        """WAN interfaces from the module, else the device of the IPv4 default route."""
        devices = [d for d in DASHBOARD_WAN_DEVICES if isinstance(d, str) and INTERFACE_NAME_RE.match(d)]
        if devices:
            return devices
        try:
            result = subprocess.run(['ip', '-j', 'route', 'show', 'default'], capture_output=True, text=True, timeout=3)
            routes = json.loads(result.stdout or '[]')
        except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
            return []
        return sorted({r['dev'] for r in routes if isinstance(r, dict) and isinstance(r.get('dev'), str)})

    def handle_charts(self, query):
        """History for one named chart over a named range, from the local Prometheus."""
        # SECURITY: a fixed parameter set; PromQL is never taken from the request.
        unknown = sorted(set(query) - {'chart', 'range'})
        if unknown:
            self.send_error_json(400, f'Unsupported parameter: {unknown[0]}')
            return
        chart = (query.get('chart') or [''])[0]
        range_name = (query.get('range') or ['24h'])[0]
        spec = build_chart_queries(chart, range_name, self.get_wan_devices(), PROMETHEUS_SCRAPE_INTERVAL)
        if spec is None:
            self.send_error_json(400, f'Unknown chart or range: {chart!r} {range_name!r}')
            return
        response = {
            'chart': chart,
            'range': range_name,
            'step': spec['step'],
            'unit': spec['unit'],
            'ranges': list(CHART_RANGES),
            'series': [],
        }
        if 'devices' in spec:
            response['devices'] = spec['devices']
        if not PROMETHEUS_URL:
            response.update(available=False, message='Prometheus not configured')
            self.send_json(response)
            return
        if spec.get('message'):
            response.update(available=False, message=spec['message'])
            self.send_json(response)
            return
        # WHY: end at now, not at a step boundary, so the newest point is
        # current; Prometheus evaluates at start + k * step either way.
        end = int(time.time())
        start = end - spec['span']
        response.update(start=start, end=end)
        try:
            for series_spec in spec['series']:
                result = self.prometheus_api('query_range', {
                    'query': series_spec['query'],
                    'start': str(start),
                    'end': str(end),
                    'step': str(spec['step']),
                })
                response['series'].extend(chart_series_from_result(series_spec, result, spec.get('labelSeries')))
        except (OSError, ValueError, urllib.error.URLError) as exc:
            response.update(available=False, message=f'Prometheus unavailable: {exc}', series=[])
            self.send_json(response)
            return
        response['series'].sort(key=lambda item: item['name'])
        if chart.startswith('gateway-') and not response['series']:
            response.update(available=False, message='No gateway probes in Prometheus: enable router.monitoring.blackbox with targets')
        else:
            response['available'] = True
        self.send_json(response)

    def handle_top_talkers(self, query):
        """Hosts ranked by LAN bytes over the last hours."""
        unknown = sorted(set(query) - {'limit', 'hours'})
        if unknown:
            self.send_error_json(400, f'Unsupported parameter: {unknown[0]}')
            return
        try:
            limit = int((query.get('limit') or ['10'])[0])
            hours = int((query.get('hours') or [str(TOP_TALKERS_HOURS)])[0])
        except ValueError:
            self.send_error_json(400, 'limit and hours must be integers')
            return
        if not (1 <= limit <= 100 and 1 <= hours <= TOP_TALKERS_HOURS):
            self.send_error_json(400, f'limit must be 1-100 and hours 1-{TOP_TALKERS_HOURS}')
            return
        if not TOP_TALKERS_ENABLED:
            self.send_json({
                'available': False,
                'enabled': False,
                'message': 'Traffic accounting is off (services.router-dashboard.topTalkers.enable)',
                'hosts': [],
            })
            return
        now = time.time()
        totals, since = TOP_TALKERS.totals(hours, now)
        try:
            clients = self.collect_clients()
        except Exception as exc:
            logger.warning('Top talkers: client names unavailable: %s', exc)
            clients = []
        hosts, host_count = rank_top_talkers(totals, clients, limit)
        unattributed = totals.get(UNATTRIBUTED, [0, 0])
        self.send_json({
            'available': True,
            'enabled': True,
            'hours': hours,
            'generatedAt': round(now, 3),
            'since': since,
            'hostCount': host_count,
            'hosts': hosts,
            'unattributed': {'up': unattributed[0], 'down': unattributed[1]},
            'total': sum(up + down for up, down in totals.values()),
        })

    def handle_clients(self):
        """Every device the router knows of: leases, neighbours and declared hosts, by MAC."""
        try:
            clients = self.collect_clients()
            seen = CLIENTS_SEEN.snapshot()
            for client in clients:
                entry = seen.get(client['mac']) or {}
                client['firstSeen'] = self.format_epoch(entry.get('firstSeen'))
                client['lastSeen'] = self.format_epoch(entry.get('lastSeen'))
            visible = [c for c in clients if not c.get('hidden')]
            self.send_json({
                'available': True,
                'generatedAt': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
                'clients': clients,
                'networks': sorted({c['network'] for c in clients if c.get('network')}),
                'vendorDatabase': bool(OUI_FILE),
                'summary': {
                    'total': len(visible),
                    'online': len([c for c in visible if c.get('presence') == 'online']),
                    'idle': len([c for c in visible if c.get('presence') == 'idle']),
                    'offline': len([c for c in visible if c.get('presence') == 'offline']),
                    'hidden': len(clients) - len(visible),
                },
            })
        except Exception as e:
            self.send_error_json(500, str(e))

    def handle_topology(self):
        """The network map as last sampled; the request itself probes nothing."""
        if not TOPOLOGY.get('nodes'):
            self.send_json({'available': False, 'message': 'No network map is declared', 'nodes': [], 'links': []})
            return
        data = TOPOLOGY_MONITOR.snapshot()
        if data is None:
            self.send_json({'available': False, 'message': 'First check still running', 'nodes': [], 'links': []})
            return
        # WHY: a stuck sampler must not leave an old map looking live.
        age = time.time() - calendar.timegm(time.strptime(data['generatedAt'], '%Y-%m-%dT%H:%M:%SZ'))
        self.send_json({**data, 'stale': age > 4 * TOPOLOGY_SAMPLE_INTERVAL + 30})

    def ping_once(self, ping_cmd, address):
        try:
            return subprocess.run([ping_cmd, '-n', '-q', '-c', '2', '-i', '0.3', '-W', '1', address],
                                  capture_output=True, timeout=5).returncode == 0
        except (OSError, subprocess.TimeoutExpired):
            return False

    def sample_topology(self, ping_cmd):
        nodes = TOPOLOGY.get('nodes', {})
        # A device that has not (yet) taken its declared address is found by MAC.
        # GOTCHA: only while the declared address is unresolved, so an old
        # neighbour entry cannot replace an address that is in use.
        before = self.get_runtime_neighbors()
        leases = self.get_runtime_dhcp_leases()
        addresses = {name: topology_address(node, before, leases) for name, node in nodes.items()
                     if name != TOPOLOGY.get('observer')}
        silent = {name: False for name, address in addresses.items() if not address and nodes[name].get('macAddress')}
        addresses = {name: address for name, address in addresses.items() if address}
        with ThreadPoolExecutor(max_workers=16) as pool:
            answers = dict(zip(addresses, pool.map(lambda a: self.ping_once(ping_cmd, a), addresses.values())))
        # Some devices drop ping but must answer ARP; the ping just refreshed the entry.
        resolved = {entry['address'] for entry in self.get_runtime_neighbors() if entry['state'] == 'REACHABLE'}
        answers = {name: answered or addresses[name] in resolved for name, answered in answers.items()}
        answers.update(silent)
        ports, ports_available = self.get_switch_ports()
        return TOPOLOGY_MONITOR.update(answers, ports, self.get_carriers(), ports_available, addresses=addresses)

    def get_switch_ports(self):
        """Port state by (switch address, ifIndex), from the SNMP exporter's if_mib metrics."""
        if not PROMETHEUS_URL:
            return {}, False
        try:
            status = self.prometheus_api('query', {'query': 'ifOperStatus'})
            speeds = self.prometheus_api('query', {'query': 'ifHighSpeed'})
        except (OSError, ValueError) as exc:
            logger.warning('Network map: cannot read switch ports: %s', exc)
            return {}, False
        ports = {}
        for series in status:
            key = self.switch_port_key(series)
            if key:
                ports[key] = {'up': float(series['value'][1]) == 1, 'speed': None}
        for series in speeds:
            key = self.switch_port_key(series)
            if key in ports and float(series['value'][1]) > 0:
                ports[key]['speed'] = int(float(series['value'][1]))
        return ports, True

    def switch_port_key(self, series):
        metric = series.get('metric', {})
        try:
            return metric['instance'], int(metric['ifIndex'])
        except (KeyError, ValueError):
            return None

    def get_carriers(self):
        carriers = {}
        for link in topology_links(TOPOLOGY):
            for node, port in ((link['a'], link['aPort']), (link['b'], link['bPort'])):
                name = port.get('name') or ''
                if node != TOPOLOGY.get('observer') or not INTERFACE_NAME_RE.match(name):
                    continue
                try:
                    carriers[name] = Path(f'/sys/class/net/{name}/carrier').read_text().strip() == '1'
                except OSError as exc:
                    # GOTCHA: carrier reads fail with EINVAL while the interface is
                    # administratively down; that says nothing about the cable.
                    logger.debug('No carrier state for %s: %s', name, exc)
        return carriers

    def format_epoch(self, value):
        if not value:
            return None
        return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(value))

    def load_inventory_file(self):
        if not INVENTORY_FILE:
            return {}
        try:
            return json.loads(Path(INVENTORY_FILE).read_text())
        except (OSError, ValueError):
            return {}

    def get_router_mac_addresses(self):
        macs = set()
        try:
            for entry in Path('/sys/class/net').iterdir():
                try:
                    mac = format_mac((entry / 'address').read_text())
                except OSError:
                    continue
                if mac:
                    macs.add(mac)
        except OSError:
            pass
        return macs

    def collect_clients(self):
        return self.build_clients(
            self.get_runtime_dhcp_leases(),
            self.get_runtime_neighbors(),
            self.load_inventory_file(),
            self.get_router_mac_addresses(),
            {format_mac(mac) for mac in CLIENTS_HIDDEN_MACS if format_mac(mac)},
        )

    def build_clients(self, leases, neighbors, inventory, router_macs, hidden_macs):
        """Join leases, neighbours and declared hosts into one record per MAC."""
        clients = {}
        subnets = inventory.get('subnets', []) or []
        interfaces = inventory.get('interfaces', []) or []
        subnet_by_id = {subnet.get('id'): subnet for subnet in subnets}

        def client_for(mac):
            return clients.setdefault(mac, {
                'mac': mac,
                'name': None,
                'nameSource': None,
                'leaseHostname': None,
                'ipv4': [],
                'ipv6': [],
                'device': None,
                'presence': 'offline',
                'neighborState': None,
                'lease': None,
                'reservation': None,
            })

        def add_address(client, address):
            try:
                family = ipaddress.ip_address(address).version
            except ValueError:
                return
            key = 'ipv4' if family == 4 else 'ipv6'
            if address not in client[key]:
                client[key].append(address)

        for lease in leases:
            mac = format_mac(lease.get('hardwareAddress'))
            if not mac:
                continue
            client = client_for(mac)
            add_address(client, lease.get('address'))
            client['lease'] = {
                'address': lease.get('address'),
                'expires': lease.get('leaseExpires') or None,
                'scope': lease.get('scope'),
            }
            if lease.get('hostname'):
                client['leaseHostname'] = lease.get('hostname')

        presence_rank = {'offline': 0, 'idle': 1, 'online': 2}
        for neighbor in neighbors:
            mac = format_mac(neighbor.get('hardwareAddress'))
            presence = neighbor_presence(neighbor.get('state'))
            if not mac or presence is None:
                continue
            client = client_for(mac)
            add_address(client, neighbor.get('address'))
            if presence_rank[presence] > presence_rank[client['presence']]:
                client['presence'] = presence
                client['neighborState'] = neighbor.get('state')
            if neighbor.get('interface') and not client['device']:
                client['device'] = neighbor.get('interface')

        declared_by_ip = {}
        for host in inventory.get('hosts', []) or []:
            mac = format_mac(host.get('macAddress'))
            if not mac:
                if host.get('ipv4Address'):
                    declared_by_ip[host['ipv4Address']] = host
                continue
            client = client_for(mac)
            if host.get('ipv4Address'):
                add_address(client, host['ipv4Address'])
            client['reservation'] = {
                'address': host.get('ipv4Address'),
                'source': host.get('sourceKind'),
                'id': host.get('id'),
            }
            client['name'] = host.get('label') or host.get('hostname')
            client['nameSource'] = 'inventory'

        result = []
        for client in clients.values():
            if not client['name']:
                declared = next((declared_by_ip[a] for a in client['ipv4'] if a in declared_by_ip), None)
                if declared:
                    client['name'] = declared.get('label') or declared.get('hostname')
                    client['nameSource'] = 'inventory'
                elif client['leaseHostname']:
                    client['name'] = client['leaseHostname']
                    client['nameSource'] = 'lease'

            client['ipv4'].sort(key=self.sort_ip_address)
            client['ipv6'].sort(key=self.sort_ip_address)
            client['vendor'] = lookup_vendor(client['mac'])

            subnet_id = next(
                (sid for sid in (self.subnet_id_for_address(a, subnets) for a in client['ipv4']) if sid),
                None
            )
            iface = next((i for i in interfaces if subnet_id and subnet_id in (i.get('subnetRefs') or [])), None)
            if iface is None and client['device']:
                iface = next((i for i in interfaces if i.get('device') == client['device']), None)
            subnet = subnet_by_id.get(subnet_id) or {}
            client['network'] = (
                (iface or {}).get('name') or subnet.get('label') or client['device'] or None
            )
            client['vlanId'] = (iface or {}).get('vlanId')
            client['subnet'] = subnet.get('cidr')
            if not client['device'] and iface:
                client['device'] = iface.get('device')

            if client['mac'] in router_macs:
                client['role'] = 'router'
            elif client['mac'] in hidden_macs:
                client['role'] = 'infrastructure'
            else:
                client['role'] = 'client'
            client['hidden'] = client['role'] != 'client'
            result.append(client)

        presence_order = {'online': 0, 'idle': 1, 'offline': 2}
        return sorted(result, key=lambda c: (
            presence_order[c['presence']],
            self.sort_ip_address(c['ipv4'][0]) if c['ipv4'] else (99, ''),
            c['mac'],
        ))

    def handle_inventory(self):
        """Serve the read-only declarative inventory reduction artifact."""
        try:
            if not INVENTORY_ENABLED or not INVENTORY_FILE:
                self.send_json({
                    'available': False,
                    'message': 'Inventory export not configured'
                }, status=404)
                return

            inventory_path = Path(INVENTORY_FILE)
            if not inventory_path.exists() or not inventory_path.is_file():
                self.send_json({
                    'available': False,
                    'message': 'Inventory export file not found'
                }, status=404)
                return

            inventory = json.loads(inventory_path.read_text())
            inventory = self.decorate_inventory_with_runtime(inventory)
            inventory['available'] = True
            self.send_json(inventory)
        except json.JSONDecodeError as exc:
            self.send_error_json(500, f'Invalid inventory JSON: {exc}')
        except Exception as e:
            self.send_error_json(500, str(e))

    def decorate_inventory_with_runtime(self, inventory):
        runtime_leases = self.get_runtime_dhcp_leases()
        runtime_neighbors = self.get_runtime_neighbors()
        runtime_routes = self.get_runtime_routes()
        declared_hosts = inventory.get('hosts', [])
        declared_by_address = {host.get('ipv4Address'): dict(host) for host in declared_hosts if host.get('ipv4Address')}
        runtime_by_address = {lease.get('address'): lease for lease in runtime_leases if lease.get('address')}
        neighbor_by_address = {neighbor.get('address'): neighbor for neighbor in runtime_neighbors if neighbor.get('address')}

        merged_hosts = []
        conflict_count = 0
        runtime_only_count = 0
        stale_count = 0

        for host in declared_hosts:
            merged = dict(host)
            address = host.get('ipv4Address')
            runtime = runtime_by_address.get(address)
            neighbor = neighbor_by_address.get(address)
            status = 'reserved'
            tags = [ 'reserved' ]
            runtime_evidence = []
            declared_provenance = list(host.get('provenance', []))

            if runtime:
                status = 'leased'
                tags.append('leased')
                declared_mac = self.normalize_mac_address(host.get('macAddress', ''))
                runtime_mac = self.normalize_mac_address(runtime.get('hardwareAddress', ''))
                if declared_mac and runtime_mac and declared_mac != runtime_mac:
                    status = 'conflict'
                    conflict_count += 1
                    tags.append('conflict')

                runtime_evidence.append({
                    'type': 'dhcp-lease',
                    'label': runtime.get('hostname') or runtime.get('address') or 'runtime lease',
                    'address': runtime.get('address'),
                    'hostname': runtime.get('hostname'),
                    'hardwareAddress': runtime.get('hardwareAddress'),
                    'leaseExpires': runtime.get('leaseExpires'),
                    'scope': runtime.get('scope'),
                    'interface': runtime.get('interface'),
                })

            if neighbor:
                tags.append('neighbor')
                neighbor_mac = self.normalize_mac_address(neighbor.get('hardwareAddress', ''))
                declared_mac = self.normalize_mac_address(host.get('macAddress', ''))
                runtime_mac = self.normalize_mac_address(runtime.get('hardwareAddress', '')) if runtime else ''
                if (
                    status != 'conflict'
                    and declared_mac
                    and neighbor_mac
                    and declared_mac != neighbor_mac
                    and (not runtime_mac or runtime_mac != declared_mac)
                ):
                    status = 'conflict'
                    conflict_count += 1
                    tags.append('conflict')

                if self.neighbor_state_is_stale(neighbor.get('state')):
                    tags.append('stale')
                    stale_count += 1

                runtime_evidence.append({
                    'type': 'neighbor',
                    'label': neighbor.get('address') or 'neighbor',
                    'address': neighbor.get('address'),
                    'hardwareAddress': neighbor.get('hardwareAddress'),
                    'interface': neighbor.get('interface'),
                    'state': neighbor.get('state'),
                })

            merged['status'] = status
            merged['reconciliationTags'] = self.unique_tags(tags)
            merged['runtimeLease'] = next((entry for entry in runtime_evidence if entry.get('type') == 'dhcp-lease'), None)
            merged['runtimeNeighbor'] = next((entry for entry in runtime_evidence if entry.get('type') == 'neighbor'), None)
            merged['runtimeEvidence'] = runtime_evidence
            merged['provenance'] = declared_provenance + self.runtime_provenance_entries(runtime, neighbor)
            merged_hosts.append(merged)

        for address in sorted(
            set(runtime_by_address.keys()) | set(neighbor_by_address.keys()),
            key=lambda value: self.parse_ipv4_address(value or '0.0.0.0') or 0
        ):
            if address in declared_by_address:
                continue

            runtime = runtime_by_address.get(address)
            neighbor = neighbor_by_address.get(address)
            tags = [ 'runtime-only' ]
            status = 'runtime-only'
            if runtime:
                tags.append('leased')
            if neighbor:
                tags.append('neighbor')
                if self.neighbor_state_is_stale(neighbor.get('state')):
                    tags.append('stale')
                    status = 'stale'
                    stale_count += 1

            runtime_only_count += 1
            merged_hosts.append({
                'id': f'runtime:{address}',
                'label': (runtime or {}).get('hostname') or address,
                'hostname': (runtime or {}).get('hostname') or None,
                'ipv4Address': address,
                'macAddress': (runtime or {}).get('hardwareAddress') or (neighbor or {}).get('hardwareAddress') or None,
                'subnetRef': self.subnet_id_for_address(address, inventory.get('subnets', [])),
                'sourceKind': 'runtime-lease' if runtime else 'runtime-neighbor',
                'status': status,
                'reconciliationTags': self.unique_tags(tags),
                'provenance': self.runtime_provenance_entries(runtime, neighbor),
                'runtimeLease': {
                    'type': 'dhcp-lease',
                    'label': runtime.get('hostname') or runtime.get('address') or 'runtime lease',
                    'address': runtime.get('address'),
                    'hostname': runtime.get('hostname'),
                    'hardwareAddress': runtime.get('hardwareAddress'),
                    'leaseExpires': runtime.get('leaseExpires'),
                    'scope': runtime.get('scope'),
                    'interface': runtime.get('interface'),
                } if runtime else None,
                'runtimeNeighbor': {
                    'type': 'neighbor',
                    'label': neighbor.get('address') or 'neighbor',
                    'address': neighbor.get('address'),
                    'hardwareAddress': neighbor.get('hardwareAddress'),
                    'interface': neighbor.get('interface'),
                    'state': neighbor.get('state'),
                } if neighbor else None,
                'runtimeEvidence': [entry for entry in [
                    {
                        'type': 'dhcp-lease',
                        'label': runtime.get('hostname') or runtime.get('address') or 'runtime lease',
                        'address': runtime.get('address'),
                        'hostname': runtime.get('hostname'),
                        'hardwareAddress': runtime.get('hardwareAddress'),
                        'leaseExpires': runtime.get('leaseExpires'),
                        'scope': runtime.get('scope'),
                        'interface': runtime.get('interface'),
                    } if runtime else None,
                    {
                        'type': 'neighbor',
                        'label': neighbor.get('address') or 'neighbor',
                        'address': neighbor.get('address'),
                        'hardwareAddress': neighbor.get('hardwareAddress'),
                        'interface': neighbor.get('interface'),
                        'state': neighbor.get('state'),
                    } if neighbor else None,
                ] if entry is not None],
            })

        inventory['hosts'] = sorted(
            merged_hosts,
            key=lambda host: self.parse_ipv4_address(host.get('ipv4Address') or '0.0.0.0') or 0
        )
        inventory['reservedAddresses'] = sorted([
            {
                'address': host.get('ipv4Address'),
                'label': host.get('label'),
                'hostRef': host.get('id'),
                'subnetRef': host.get('subnetRef'),
                'sourceKind': host.get('sourceKind'),
                'status': host.get('status'),
                'reconciliationTags': host.get('reconciliationTags', []),
                'provenance': host.get('provenance', [])
            }
            for host in inventory['hosts']
            if host.get('ipv4Address') and host.get('sourceKind') not in ('runtime-lease', 'runtime-neighbor')
        ], key=lambda entry: self.parse_ipv4_address(entry.get('address') or '0.0.0.0') or 0)

        for subnet in inventory.get('subnets', []):
            subnet_hosts = [host for host in inventory['hosts'] if host.get('subnetRef') == subnet.get('id')]
            runtime_only_hosts = [host for host in subnet_hosts if host.get('status') == 'runtime-only']
            stale_hosts = [host for host in subnet_hosts if 'stale' in host.get('reconciliationTags', [])]
            subnet_conflicts = [host for host in subnet_hosts if host.get('status') == 'conflict']
            live_leases = [host for host in subnet_hosts if host.get('status') in ('leased', 'runtime-only', 'conflict')]
            neighbor_hosts = [host for host in subnet_hosts if 'neighbor' in host.get('reconciliationTags', [])]

            dynamic_capacity = self.dynamic_pool_capacity(subnet.get('dynamicPools', []))
            occupied = len(live_leases)
            subnet['runtimeSummary'] = {
                'declaredHostCount': len([
                    host for host in subnet_hosts
                    if host.get('sourceKind') not in ('runtime-lease', 'runtime-neighbor')
                ]),
                'liveLeaseCount': occupied,
                'neighborCount': len(neighbor_hosts),
                'runtimeOnlyLeaseCount': len(runtime_only_hosts),
                'conflictCount': len(subnet_conflicts),
                'staleCount': len(stale_hosts),
                'dynamicAddressCapacity': dynamic_capacity,
                'occupiedAddressCount': occupied,
                'occupancyPercent': round((occupied / dynamic_capacity) * 100, 1) if dynamic_capacity > 0 else 0.0,
            }

        inventory['runtimeSummary'] = {
            'liveLeaseCount': len(runtime_leases),
            'neighborCount': len(runtime_neighbors),
            'runtimeOnlyLeaseCount': runtime_only_count,
            'conflictCount': conflict_count,
            'staleCount': stale_count,
            'reconciliationStates': ['reserved', 'leased', 'runtime-only', 'conflict', 'stale']
        }
        inventory['runtimeRoutes'] = runtime_routes
        inventory['edges'] = self.build_inventory_edges(inventory, runtime_routes)
        inventory['edgeSummary'] = {
            'edgeCount': len(inventory['edges']),
            'runtimeRouteCount': len(runtime_routes),
            'upstreamCount': len([edge for edge in inventory['edges'] if edge.get('kind') == 'upstream']),
            'routeCount': len([edge for edge in inventory['edges'] if edge.get('kind') == 'route']),
        }
        return inventory

    def build_inventory_edges(self, inventory, runtime_routes):
        interfaces = inventory.get('interfaces', [])
        prefixes = inventory.get('prefixes', [])
        declared_edges = [dict(edge) for edge in inventory.get('edges', [])]
        interfaces_by_id = {iface.get('id'): iface for iface in interfaces if iface.get('id')}
        interfaces_by_device = {iface.get('device'): iface for iface in interfaces if iface.get('device')}
        prefixes_by_cidr = {prefix.get('cidr'): prefix for prefix in prefixes if prefix.get('cidr')}
        default_route_edges = []
        route_edges = []

        for route in runtime_routes:
            interface = interfaces_by_device.get(route.get('interface'))
            interface_ref = interface.get('id') if interface else None
            prefix = prefixes_by_cidr.get(route.get('destination'))
            route_kind = 'default-route' if self.is_default_route_destination(route.get('destination')) else 'route'
            route_edge = {
                'id': self.runtime_route_edge_id(route),
                'kind': 'route',
                'routeKind': route_kind,
                'label': self.runtime_route_label(route),
                'interfaceRef': interface_ref,
                'prefixRef': prefix.get('id') if prefix else None,
                'subnetRef': (prefix.get('id') or '').replace('prefix:', '') if prefix else None,
                'destination': route.get('destination'),
                'gatewayAddress': route.get('gatewayAddress'),
                'routeProtocol': route.get('protocol'),
                'scope': route.get('scope'),
                'table': route.get('table'),
                'active': True,
                'confidence': 'runtime-observed',
                'inference': 'runtime-observed',
                'provenance': self.runtime_route_provenance_entries(),
            }
            route_edges.append(route_edge)
            if self.is_default_route_destination(route.get('destination')):
                default_route_edges.append(route_edge)

        merged_edges = []
        for edge in declared_edges:
            merged = dict(edge)
            if merged.get('kind') == 'upstream':
                observed_route = next((
                    route for route in default_route_edges
                    if route.get('interfaceRef') == merged.get('interfaceRef')
                ), None)
                if observed_route:
                    merged['gatewayAddress'] = observed_route.get('gatewayAddress')
                    merged['active'] = True
                    merged['confidence'] = 'runtime-observed'
                    merged['inference'] = 'runtime-observed'
                    merged['runtimeRouteRef'] = observed_route.get('id')
                    merged['provenance'] = list(merged.get('provenance', [])) + self.runtime_route_provenance_entries()
                else:
                    merged['active'] = False
            elif merged.get('kind') == 'segment':
                prefix = prefixes_by_cidr.get(merged.get('destination'))
                if prefix and prefix.get('role') != 'wan':
                    merged['upstreamEdgeRefs'] = [edge_id for edge_id in (
                        route_edge.get('id') for route_edge in default_route_edges
                    ) if edge_id]
                    merged['confidence'] = 'inferred'
                    merged['inference'] = 'derived-from-default-route'
                matching_route = next((
                    route for route in route_edges
                    if route.get('destination') == merged.get('destination')
                    and route.get('interfaceRef') == merged.get('interfaceRef')
                ), None)
                if matching_route:
                    merged['routeEdgeRefs'] = [matching_route.get('id')]
            elif merged.get('kind') == 'overlay':
                iface = interfaces_by_id.get(merged.get('interfaceRef'))
                merged['active'] = True if iface else None

            merged_edges.append(merged)

        merged_edges.extend(route_edges)
        return sorted(
            merged_edges,
            key=lambda edge: (
                self.edge_kind_sort_key(edge.get('kind')),
                edge.get('destination') or 'zzzz',
                edge.get('label') or edge.get('id') or ''
            )
        )

    def runtime_provenance_entries(self, runtime_lease, runtime_neighbor):
        entries = []
        if runtime_lease:
            entries.append({
                'module': 'router-dashboard',
                'path': 'runtime-dhcp-leases',
                'authority': 'runtime'
            })
        if runtime_neighbor:
            entries.append({
                'module': 'router-dashboard',
                'path': 'runtime-neighbors',
                'authority': 'runtime'
            })
        return entries

    def unique_tags(self, tags):
        return list(dict.fromkeys([tag for tag in tags if tag]))

    def neighbor_state_is_stale(self, state):
        return (state or '').upper() in ('STALE', 'DELAY', 'PROBE', 'FAILED', 'INCOMPLETE')

    def runtime_route_provenance_entries(self):
        return [
            {
                'module': 'router-dashboard',
                'path': 'runtime-routes',
                'authority': 'runtime'
            }
        ]

    def edge_kind_sort_key(self, kind):
        order = {
            'upstream': 0,
            'segment': 1,
            'overlay': 2,
            'route': 3,
        }
        return order.get(kind, 99)

    def runtime_route_edge_id(self, route):
        destination = (route.get('destination') or 'route').replace('/', '-')
        interface_name = route.get('interface') or 'unknown'
        gateway = route.get('gatewayAddress') or 'direct'
        return f"edge:route:{destination}:{interface_name}:{gateway}"

    def runtime_route_label(self, route):
        destination = route.get('destination') or 'route'
        gateway = route.get('gatewayAddress')
        interface_name = route.get('interface') or 'unknown-interface'
        if self.is_default_route_destination(destination):
            return f"default via {gateway or interface_name}"
        if gateway:
            return f"{destination} via {gateway}"
        return f"{destination} on {interface_name}"

    def normalize_route_destination(self, destination, family=None):
        if not destination or destination == 'default':
            if family == 6:
                return '::/0'
            return '0.0.0.0/0'
        return destination

    def is_default_route_destination(self, destination):
        return destination in ('0.0.0.0/0', '::/0')

    def get_runtime_neighbors(self):
        try:
            neighbors = []
            for family_flag in ('-4', '-6'):
                result = subprocess.run(
                    ['ip', family_flag, '-j', 'neigh', 'show'],
                    capture_output=True, text=True, timeout=3
                )
                if result.returncode != 0:
                    continue

                payload = json.loads(result.stdout or '[]')
                for entry in payload:
                    address = (entry.get('dst') or '').strip()
                    if not address:
                        continue

                    state = entry.get('state') or entry.get('nud') or ''
                    if isinstance(state, list):
                        state = ' '.join(str(part) for part in state if part)

                    neighbors.append({
                        'address': address,
                        'hardwareAddress': (entry.get('lladdr') or '').strip(),
                        'interface': (entry.get('dev') or '').strip(),
                        'state': str(state).upper(),
                    })

            return sorted(
                neighbors,
                key=lambda neighbor: self.sort_ip_address(neighbor.get('address'))
            )
        except Exception:
            return []

    def get_runtime_routes(self):
        try:
            routes = []
            for family_flag, family in (('-4', 4), ('-6', 6)):
                result = subprocess.run(
                    ['ip', family_flag, '-j', 'route', 'show'],
                    capture_output=True, text=True, timeout=3
                )
                if result.returncode != 0:
                    continue

                payload = json.loads(result.stdout or '[]')
                for entry in payload:
                    destination = self.normalize_route_destination(entry.get('dst'), family=family)
                    interface_name = (entry.get('dev') or '').strip()
                    gateway_address = (entry.get('gateway') or entry.get('via') or '').strip()
                    if not destination:
                        continue

                    routes.append({
                        'destination': destination,
                        'interface': interface_name,
                        'gatewayAddress': gateway_address or None,
                        'protocol': entry.get('protocol') or entry.get('proto') or None,
                        'scope': entry.get('scope') or None,
                        'table': entry.get('table') or None,
                        'type': entry.get('type') or 'unicast',
                    })

            return sorted(
                routes,
                key=lambda route: (
                    not self.is_default_route_destination(route.get('destination')),
                    self.sort_ip_network(route.get('destination')),
                    route.get('interface') or ''
                )
            )
        except Exception:
            return []

    def get_runtime_dhcp_leases(self):
        kea_leases = self.get_kea_dhcp_leases()
        token = self.get_technitium_token()
        scopes = []
        live_leases = []

        if token:
            scopes_url = f"{TECHNITIUM_URL}/api/dhcp/scopes/list?token={token}"
            scopes_data = self.fetch_technitium_api(scopes_url)
            if self.technitium_response_ok(scopes_data):
                scopes = scopes_data.get('response', {}).get('scopes', [])

            leases_url = f"{TECHNITIUM_URL}/api/dhcp/leases/list?token={token}"
            leases_data = self.fetch_technitium_api(leases_url)
            if self.technitium_response_ok(leases_data):
                for lease in leases_data.get('response', {}).get('leases', []):
                    live_leases.append({
                        'address': lease.get('address', ''),
                        'hostname': lease.get('hostName', ''),
                        'hardwareAddress': lease.get('hardwareAddress', ''),
                        'leaseExpires': lease.get('leaseExpires', ''),
                        'scope': lease.get('scope', ''),
                        'interface': lease.get('scope', ''),
                    })

        if live_leases:
            return sorted(
                live_leases,
                key=lambda lease: self.parse_ipv4_address(lease.get('address') or '0.0.0.0') or 0
            )

        if kea_leases:
            if scopes:
                scope = scopes[0]
                scope_name = scope.get('name', 'LAN')
                interface_name = (
                    scope.get('interface')
                    or scope.get('interfaceName')
                    or scope.get('networkInterface')
                    or scope.get('adapter')
                    or 'Kea DHCP'
                )
                for lease in kea_leases:
                    lease['scope'] = scope_name
                    lease['interface'] = interface_name
            return kea_leases

        # INVARIANT: same precedence as handle_dhcp_leases(): a declared Kea
        # scope means Kea serves DHCP, even before it has handed out a lease.
        if self.get_kea_scope_from_inventory() is not None:
            return []
        # WHY: a static lease nobody has taken is configuration, not runtime
        # evidence; counting it would mark a never-seen host as leased.
        return [lease for lease in self.get_networkd_dhcp_leases() if not lease['static']]

    def get_networkd_dhcp_leases(self):
        """Leases held by systemd-networkd's DHCP server, or [] when it is not in use."""
        if not NETWORKD_DHCP_ENABLED:
            return []
        try:
            result = subprocess.run(['networkctl', '--json=short'], capture_output=True, text=True, timeout=5)
            if result.returncode != 0:
                return []
            return parse_networkd_dhcp_server_leases(json.loads(result.stdout or '{}'))
        except (OSError, subprocess.SubprocessError, ValueError):
            return []

    def normalize_mac_address(self, value):
        return re.sub(r'[^0-9A-F]', '', (value or '').upper())

    def parse_ipv4_address(self, address):
        try:
            return int.from_bytes(socket.inet_aton(address), 'big')
        except OSError:
            return None

    def parse_ip_address(self, address):
        try:
            return ipaddress.ip_address(address)
        except ValueError:
            return None

    def sort_ip_address(self, address):
        parsed = self.parse_ip_address(address or '')
        if parsed is None:
            return (99, '')
        return (parsed.version, int(parsed))

    def sort_ip_network(self, cidr):
        try:
            network = ipaddress.ip_network(cidr or '', strict=False)
        except ValueError:
            return (99, '', '')
        return (network.version, int(network.network_address), network.prefixlen)

    def subnet_id_for_address(self, address, subnets):
        ip_value = self.parse_ipv4_address(address)
        if ip_value is None:
            return None

        routed_match = None
        fallback_match = None
        for subnet in subnets:
            cidr = subnet.get('cidr', '')
            if '/' not in cidr:
                continue
            base_address, prefix = cidr.split('/', 1)
            base_value = self.parse_ipv4_address(base_address)
            if base_value is None:
                continue
            try:
                prefix_length = int(prefix)
            except ValueError:
                continue
            if prefix_length < 0 or prefix_length > 32:
                continue

            host_bits = 32 - prefix_length
            host_count = 2 ** host_bits
            network = (base_value // host_count) * host_count
            broadcast = network + host_count - 1
            if network <= ip_value <= broadcast:
                if str(subnet.get('id', '')).startswith('routed:'):
                    routed_match = subnet.get('id')
                    break
                if fallback_match is None:
                    fallback_match = subnet.get('id')

        return routed_match or fallback_match

    def dynamic_pool_capacity(self, pools):
        total = 0
        for pool in pools or []:
            start = self.parse_ipv4_address(pool.get('start', ''))
            end = self.parse_ipv4_address(pool.get('end', ''))
            if start is None or end is None or end < start:
                continue
            total += (end - start) + 1
        return total

    def get_kea_dhcp_leases(self):
        leases_by_address = {}
        now = int(time.time())

        for lease_file in KEA_LEASE_FILES:
            # The raw Kea files usually live under /var/lib/private (mode 0700),
            # where even stat() fails with EACCES for the dashboard user and
            # Path.exists() re-raises it. Treat unreadable candidates as absent.
            try:
                if not lease_file.is_file():
                    continue
            except OSError:
                continue

            try:
                with lease_file.open(newline='', encoding='utf-8', errors='replace') as handle:
                    lines = [line for line in handle if line.strip() and not line.startswith('#')]
                    if not lines:
                        continue

                    reader = csv.reader(lines)
                    header_map = {}
                    first_row = True

                    for row in reader:
                        if not row:
                            continue

                        # Check if first line is CSV header
                        if first_row:
                            first_row = False
                            col0 = row[0].strip().lower()
                            if col0 == 'address':
                                header_map = {col.strip().lower(): idx for idx, col in enumerate(row)}
                                continue

                        def get_col(name, idx, default=''):
                            if name in header_map:
                                col_idx = header_map[name]
                                return row[col_idx].strip() if col_idx < len(row) else default
                            return row[idx].strip() if idx < len(row) else default

                        address = get_col('address', 0)
                        if not address or address.lower() == 'address':
                            continue

                        hwaddr = get_col('hwaddr', 1)
                        raw_expire = get_col('expire', 4, '0')
                        hostname = get_col('hostname', 8)
                        state_str = get_col('state', 9, '0')

                        try:
                            state = int(state_str)
                        except ValueError:
                            state = 0

                        try:
                            expire_epoch = int(raw_expire)
                        except ValueError:
                            expire_epoch = 0

                        if state != 0:
                            continue

                        if expire_epoch > 0 and expire_epoch <= now:
                            continue

                        existing = leases_by_address.get(address)
                        if existing and existing['expire_epoch'] >= expire_epoch:
                            continue

                        if hostname.endswith('.'):
                            hostname = hostname[:-1]

                        lease_expires = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(expire_epoch)) if expire_epoch > 0 else ''

                        leases_by_address[address] = {
                            'address': address,
                            'hostname': hostname,
                            'hardwareAddress': hwaddr,
                            'leaseExpires': lease_expires,
                            'expire_epoch': expire_epoch,
                            'scope': 'LAN',
                            'interface': 'Kea DHCP',
                        }
            except OSError:
                continue

        def ip_sort_key(value):
            try:
                return (0, ipaddress.ip_address(value))
            except ValueError:
                return (1, value)

        return sorted(
            leases_by_address.values(),
            key=lambda lease: ip_sort_key(lease['address'])
        )

    def get_kea_metrics_data(self):
        metrics_file = Path('/run/router/kea-metrics.json')
        if metrics_file.exists():
            try:
                with metrics_file.open() as handle:
                    return json.load(handle)
            except Exception:
                pass
        return {}

    def get_kea_scope_from_inventory(self):
        """Describe the Kea DHCPv4 scope from the declarative inventory export.

        Returns a Technitium-shaped scope dict (name/interface/enabled/
        startingAddress/endingAddress) or None when no Kea subnet is declared.
        """
        if not INVENTORY_FILE:
            return None
        try:
            inventory = json.loads(Path(INVENTORY_FILE).read_text())
        except (OSError, ValueError):
            return None

        kea_subnets = [
            subnet for subnet in inventory.get('subnets', []) or []
            if isinstance(subnet, dict) and subnet.get('dhcpBackend') == 'kea'
        ]
        if not kea_subnets:
            return None

        pools = []
        for subnet in kea_subnets:
            for pool in subnet.get('dynamicPools', []) or []:
                start = self.parse_ipv4_address(pool.get('start', ''))
                end = self.parse_ipv4_address(pool.get('end', ''))
                if start is not None and end is not None and start <= end:
                    pools.append((start, end, pool.get('start'), pool.get('end')))

        subnet = kea_subnets[0]
        scope = {
            'name': subnet.get('cidr') or 'LAN',
            'interface': 'Kea DHCP',
            'enabled': True,
        }
        if pools:
            scope['startingAddress'] = min(pools)[2]
            scope['endingAddress'] = max(pools, key=lambda pool: pool[1])[3]
        return scope

    def send_networkd_dhcp_leases(self, leases):
        """The DHCP widget's payload for networkd's DHCP server, one section per interface."""
        interfaces = sorted({lease['interface'] for lease in leases})
        sections = []
        for name in interfaces:
            own = [lease for lease in leases if lease['interface'] == name]
            sections.append({
                'id': name,
                'title': name,
                'scope': name,
                'interface': name,
                'enabled': True,
                'startAddress': '',
                'endAddress': '',
                'leaseCount': len(own),
                'leases': own[:50],
            })
        self.send_json({
            'available': True,
            'provider': 'networkd',
            'scopes': [{key: section[key] for key in ('scope', 'interface', 'enabled', 'startAddress', 'endAddress', 'leaseCount')}
                       | {'name': section['scope']} for section in sections],
            'leases': leases[:100],
            'sections': sections,
            'totalLeases': len(leases),
            'displayedLeases': min(len(leases), 100),
        })

    def send_kea_dhcp_leases(self, leases, scopes):
        scope = scopes[0] if scopes else {}
        scope_name = scope.get('name', 'LAN')
        interface_name = (
            scope.get('interface')
            or scope.get('interfaceName')
            or scope.get('networkInterface')
            or scope.get('adapter')
            or 'Kea DHCP'
        )

        for lease in leases:
            lease['scope'] = scope_name
            lease['interface'] = interface_name

        section = {
            'id': scope_name,
            'title': interface_name if interface_name != scope_name else scope_name,
            'scope': scope_name,
            'interface': interface_name,
            'enabled': scope.get('enabled', True),
            'startAddress': scope.get('startingAddress', ''),
            'endAddress': scope.get('endingAddress', ''),
            'leaseCount': len(leases),
            'leases': leases[:50],
        }

        kea_metrics = self.get_kea_metrics_data()

        self.send_json({
            'available': True,
            'provider': 'kea',
            'scopes': [{
                'name': scope_name,
                'interface': interface_name,
                'enabled': scope.get('enabled', True),
                'startAddress': scope.get('startingAddress', ''),
                'endAddress': scope.get('endingAddress', ''),
                'leaseCount': len(leases),
            }],
            'leases': leases[:100],
            'sections': [section],
            'totalLeases': len(leases),
            'displayedLeases': min(len(leases), 100),
            'poolUtilization': kea_metrics.get('pool_utilization_percent', 0.0),
            'declinedAddresses': kea_metrics.get('declined_addresses', 0),
            'totalAddresses': kea_metrics.get('total_addresses', 0),
            'assignedAddresses': kea_metrics.get('assigned_addresses', len(leases)),
            'nakSentCount': kea_metrics.get('pkt4_nak_sent', 0),
            'ackReceivedCount': kea_metrics.get('pkt4_ack_received', 0),
        })

    def get_fail2ban_status_data(self):
        """Get Fail2ban jail status and banned IPs"""
        if FAIL2BAN_STATUS_FILE and os.path.exists(FAIL2BAN_STATUS_FILE):
            try:
                with open(FAIL2BAN_STATUS_FILE, 'r', encoding='utf-8') as f:
                    return json.load(f)
            except Exception:
                pass

        try:
            # Find fail2ban-client
            f2b_client = None
            for path in ['/run/current-system/sw/bin/fail2ban-client', '/usr/bin/fail2ban-client', 'fail2ban-client']:
                try:
                    result = subprocess.run([path, '--version'], capture_output=True, timeout=2)
                    if result.returncode == 0:
                        f2b_client = path
                        break
                except:
                    continue

            if not f2b_client:
                return {
                    'available': False,
                    'message': 'fail2ban-client not found'
                }

            if os.geteuid() == 0:
                status_cmd = [f2b_client, 'status']
                jail_cmd = lambda jail: [f2b_client, 'status', jail]
            else:
                # Find sudo wrapper (NixOS uses /run/wrappers/bin/sudo)
                sudo_cmd = '/run/wrappers/bin/sudo'
                if not os.path.exists(sudo_cmd):
                    sudo_cmd = 'sudo'
                status_cmd = [sudo_cmd, '-n', f2b_client, 'status']
                jail_cmd = lambda jail: [sudo_cmd, '-n', f2b_client, 'status', jail]

            # Get jail list
            result = subprocess.run(
                status_cmd,
                capture_output=True, text=True, timeout=5
            )

            if result.returncode != 0:
                return {
                    'available': False,
                    'message': result.stderr.strip() or result.stdout.strip() or 'Failed to get fail2ban status'
                }

            # Parse jail list
            jails = []
            for line in result.stdout.split('\n'):
                if 'Jail list:' in line:
                    jail_names = line.split(':')[1].strip().split(', ')
                    jails = [j.strip() for j in jail_names if j.strip()]
                    break

            # Get status for each jail
            jail_stats = []
            total_banned = 0
            all_banned_ips = []

            for jail in jails:
                jail_result = subprocess.run(
                    jail_cmd(jail),
                    capture_output=True, text=True, timeout=5
                )

                if jail_result.returncode != 0:
                    continue

                stats = {
                    'name': jail,
                    'currentlyFailed': 0,
                    'totalFailed': 0,
                    'currentlyBanned': 0,
                    'totalBanned': 0,
                    'bannedIPs': []
                }

                for line in jail_result.stdout.split('\n'):
                    line = line.strip()
                    if 'Currently failed:' in line:
                        stats['currentlyFailed'] = int(line.split(':')[1].strip())
                    elif 'Total failed:' in line:
                        stats['totalFailed'] = int(line.split(':')[1].strip())
                    elif 'Currently banned:' in line:
                        stats['currentlyBanned'] = int(line.split(':')[1].strip())
                    elif 'Total banned:' in line:
                        stats['totalBanned'] = int(line.split(':')[1].strip())
                    elif 'Banned IP list:' in line:
                        ip_list = line.split(':')[1].strip()
                        if ip_list:
                            stats['bannedIPs'] = ip_list.split()
                            all_banned_ips.extend(stats['bannedIPs'])

                total_banned += stats['currentlyBanned']
                jail_stats.append(stats)

            return {
                'available': True,
                'jails': jail_stats,
                'totalCurrentlyBanned': total_banned,
                'allBannedIPs': list(set(all_banned_ips))
            }

        except Exception as e:
            return {
                'available': False,
                'message': str(e)
            }

    def handle_fail2ban_status(self):
        """Get Fail2ban jail status and banned IPs"""
        self.send_json(self.get_fail2ban_status_data())

    def handle_speedtest_run(self):
        """Start a speed test"""
        global SPEEDTEST_STATE

        if SPEEDTEST_STATE['running']:
            self.send_json({'error': 'Speed test already running'}, 400)
            return

        # Find speedtest-cli
        speedtest_cmd = None
        for path in ['/run/current-system/sw/bin/speedtest-cli', '/usr/bin/speedtest-cli', 'speedtest-cli']:
            try:
                result = subprocess.run([path, '--version'], capture_output=True, timeout=2)
                if result.returncode == 0:
                    speedtest_cmd = path
                    break
            except:
                continue

        if not speedtest_cmd:
            self.send_json({'error': 'speedtest-cli not found'}, 500)
            return

        # Reset state
        SPEEDTEST_STATE['running'] = True
        SPEEDTEST_STATE['stage'] = 'Initializing...'
        SPEEDTEST_STATE['progress'] = 0
        SPEEDTEST_STATE['result'] = None
        SPEEDTEST_STATE['error'] = None

        # Start speed test in background thread
        def run_speedtest():
            global SPEEDTEST_STATE
            try:
                SPEEDTEST_STATE['stage'] = 'Finding best server...'
                SPEEDTEST_STATE['progress'] = 10

                # Run speedtest-cli with JSON output
                result = subprocess.run(
                    [speedtest_cmd, '--json', '--secure'],
                    capture_output=True, text=True, timeout=120
                )

                if result.returncode != 0:
                    SPEEDTEST_STATE['error'] = result.stderr or 'Speed test failed'
                    SPEEDTEST_STATE['running'] = False
                    return

                # Parse JSON output
                data = json.loads(result.stdout)

                # Extract results (speedtest-cli outputs bits/second, convert to Mbps)
                download_mbps = data.get('download', 0) / 1_000_000
                upload_mbps = data.get('upload', 0) / 1_000_000
                ping_ms = data.get('ping', 0)

                # Get server info
                server = data.get('server', {})
                server_name = f"{server.get('name', 'Unknown')} ({server.get('sponsor', '')})"

                SPEEDTEST_STATE['result'] = {
                    'download': download_mbps,
                    'upload': upload_mbps,
                    'ping': ping_ms,
                    'server': server_name,
                    'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S')
                }
                SPEEDTEST_STATE['progress'] = 100
                SPEEDTEST_STATE['stage'] = 'Complete'

            except subprocess.TimeoutExpired:
                SPEEDTEST_STATE['error'] = 'Speed test timed out'
            except json.JSONDecodeError as e:
                SPEEDTEST_STATE['error'] = f'Failed to parse results: {e}'
            except Exception as e:
                SPEEDTEST_STATE['error'] = str(e)
            finally:
                SPEEDTEST_STATE['running'] = False

        # Progress simulation thread (speedtest-cli doesn't give real-time progress)
        def simulate_progress():
            global SPEEDTEST_STATE
            stages = [
                (10, 'Finding best server...'),
                (20, 'Connecting to server...'),
                (30, 'Testing download speed...'),
                (50, 'Testing download speed...'),
                (70, 'Testing upload speed...'),
                (85, 'Testing upload speed...'),
                (95, 'Finalizing...')
            ]
            for progress, stage in stages:
                if not SPEEDTEST_STATE['running']:
                    break
                SPEEDTEST_STATE['progress'] = progress
                SPEEDTEST_STATE['stage'] = stage
                time.sleep(3)

        thread = threading.Thread(target=run_speedtest, daemon=True)
        progress_thread = threading.Thread(target=simulate_progress, daemon=True)
        SPEEDTEST_STATE['thread'] = thread
        thread.start()
        progress_thread.start()

        self.send_json({'status': 'started'})

    def handle_speedtest_status(self):
        """Get speed test status"""
        global SPEEDTEST_STATE

        self.send_json({
            'running': SPEEDTEST_STATE['running'],
            'stage': SPEEDTEST_STATE['stage'],
            'progress': SPEEDTEST_STATE['progress'],
            'result': SPEEDTEST_STATE['result'],
            'error': SPEEDTEST_STATE['error']
        })

    def handle_firewall_logs_recent(self, query):
        """Return recent firewall log lines"""
        limit = self.parse_positive_int(query.get('limit', ['30'])[0], default=30, minimum=1, maximum=200)

        try:
            logs = self.read_firewall_logs(limit=limit)
            self.send_json({
                'logs': logs,
                'count': len(logs)
            })
        except Exception as e:
            self.send_error_json(500, f'Failed to read firewall logs: {e}')

    def handle_firewall_logs_stream(self, query):
        """Stream firewall logs via Server-Sent Events"""
        limit = self.parse_positive_int(query.get('limit', ['20'])[0], default=20, minimum=0, maximum=100)

        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Cache-Control', 'no-cache')
        self.send_header('Connection', 'keep-alive')
        self.send_header('Access-Control-Allow-Origin', '*')
        self.end_headers()

        try:
            initial_logs = self.read_firewall_logs(limit=limit)
            for entry in initial_logs:
                self.write_sse_event('log', entry)

            self.write_sse_event('ready', {'count': len(initial_logs)})

            process = subprocess.Popen(
                ['journalctl', '-k', '-f', '-n', '0', '-o', 'short-iso'],
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                text=True,
                bufsize=1
            )

            try:
                stdout = process.stdout
                if stdout is None:
                    self.write_sse_event('error', {'message': 'journalctl stream unavailable'})
                    return

                while True:
                    ready, _, _ = select.select([stdout], [], [], 15)
                    if ready:
                        line = stdout.readline()
                        if not line:
                            break

                        entry = self.parse_firewall_log_line(line)
                        if entry:
                            self.write_sse_event('log', entry)
                    else:
                        self.write_sse_event('heartbeat', {'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S')})
            finally:
                process.terminate()
                try:
                    process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    process.kill()
        except (BrokenPipeError, ConnectionResetError):
            return
        except Exception as e:
            try:
                self.write_sse_event('error', {'message': str(e)})
            except Exception:
                pass

    def handle_wol_wake(self):
        """Send a Wake-on-LAN magic packet"""
        if not WOL_DEVICES:
            self.send_error_json(403, 'Wake-on-LAN is not configured')
            return

        try:
            payload = self.read_json_request()
        except ValueError as exc:
            self.send_error_json(400, str(exc))
            return

        mac_address = str(payload.get('macAddress', '')).strip()
        if not self.is_valid_mac_address(mac_address):
            self.send_error_json(400, 'Invalid or missing macAddress')
            return

        device = self.find_wol_device(mac_address)
        if not device:
            self.send_error_json(403, 'Requested device is not allowed')
            return

        broadcast_address = str(device.get('broadcastAddress', '255.255.255.255')).strip() or '255.255.255.255'
        port = int(device.get('port', 9))

        try:
            self.send_magic_packet(mac_address, broadcast_address, port)
            self.send_json({
                'status': 'sent',
                'macAddress': mac_address,
                'broadcastAddress': broadcast_address,
                'port': port
            })
        except Exception as e:
            self.send_error_json(500, f'Failed to send magic packet: {e}')

    def handle_service_control(self):
        """Restart explicitly allowed services"""
        if not DASHBOARD_SERVICE_CONTROL:
            self.send_error_json(403, 'Dashboard service control is not configured')
            return

        try:
            payload = self.read_json_request()
        except ValueError as exc:
            self.send_error_json(400, str(exc))
            return

        service_name = str(payload.get('service', '')).strip()
        action = str(payload.get('action', '')).strip().lower()

        if action != 'restart':
            self.send_error_json(403, 'Only the restart action is supported by dashboard service control')
            return

        service_entry = self.get_allowed_service_control(service_name)
        if not service_entry:
            self.send_error_json(403, 'Requested service is not in the dashboard control allowlist')
            return

        systemctl = self.find_systemctl()
        if not systemctl:
            self.send_error_json(500, 'systemctl not found')
            return

        service_status = self.get_service_status(systemctl, service_entry['unit'])
        if not service_status.get('systemdUnit'):
            self.send_error_json(404, f'Service {service_name} is not present on this system')
            return

        command = [
            '/run/wrappers/bin/sudo',
            systemctl,
            'restart',
            service_entry['unit'],
        ]

        try:
            result = subprocess.run(
                command,
                capture_output=True,
                text=True,
                timeout=20,
                env={**os.environ, 'LC_ALL': 'C'}
            )
        except Exception as exc:
            self.send_error_json(500, f'Failed to execute service control: {exc}')
            return

        if result.returncode != 0:
            message = (result.stderr or result.stdout).strip() or 'systemctl restart failed'
            self.send_error_json(500, message)
            return

        refreshed = self.get_service_status(systemctl, service_entry['unit'])
        refreshed['name'] = service_entry['name']
        refreshed['control'] = self.get_service_control_metadata(refreshed)
        self.send_json({
            'status': 'ok',
            'action': action,
            'service': refreshed
        })

    def get_technitium_token(self):
        """Get Technitium API token from file or cache"""
        global TECHNITIUM_TOKEN_CACHE

        # Check cache
        if TECHNITIUM_TOKEN_CACHE['token'] and time.time() < TECHNITIUM_TOKEN_CACHE['expires']:
            return TECHNITIUM_TOKEN_CACHE['token']

        # Read token from file using the same runtime-first contract as
        # router-technitium.
        for token_path in [TECHNITIUM_RUNTIME_API_KEY_FILE, TECHNITIUM_API_KEY_FILE]:
            if not token_path or not os.path.exists(token_path):
                continue
            try:
                with open(token_path, 'r') as f:
                    token = f.read().strip()
                    if token:
                        # Cache for 25 minutes (Technitium default is 30 min)
                        TECHNITIUM_TOKEN_CACHE['token'] = token
                        TECHNITIUM_TOKEN_CACHE['expires'] = time.time() + 1500
                        return token
            except:
                continue

        return None

    def fetch_technitium_api(self, url):
        """Fetch data from Technitium API"""
        try:
            req = urllib.request.Request(url, headers={'User-Agent': 'RouterDashboard/1.0'})
            with urllib.request.urlopen(req, timeout=5) as response:
                data = json.loads(response.read().decode())
            if isinstance(data, dict) and data.get('status') == 'invalid-token':
                # The cached token was rotated or is stale (e.g. a concurrent
                # cache fill raced a re-mint). Drop it so the next request
                # re-reads the token file instead of failing for the full TTL.
                TECHNITIUM_TOKEN_CACHE['token'] = None
                TECHNITIUM_TOKEN_CACHE['expires'] = 0
            return data
        except urllib.error.HTTPError as e:
            return {'status': 'error', 'errorMessage': f'HTTP {e.code}'}
        except urllib.error.URLError as e:
            return {'status': 'error', 'errorMessage': str(e.reason)}
        except Exception as e:
            return {'status': 'error', 'errorMessage': str(e)}

    def technitium_response_ok(self, data):
        return bool(data) and data.get('status') == 'ok'

    def technitium_error_message(self, data, default_message):
        if not data:
            return default_message
        status = data.get('status')
        error = data.get('errorMessage')
        if status and status != 'ok':
            return error or f'Technitium API returned {status}'
        return error or default_message

    def get_default_gateway(self):
        """Get the default gateway IP"""
        try:
            result = subprocess.run(
                ['ip', 'route', 'show', 'default'],
                capture_output=True, text=True, timeout=2
            )
            # Parse: "default via 192.168.1.1 dev eth0"
            for part in result.stdout.split():
                if re.match(r'\d+\.\d+\.\d+\.\d+', part):
                    return part
        except:
            pass
        return None

    def parse_positive_int(self, value, default=0, minimum=0, maximum=None):
        """Parse positive integer query parameter safely"""
        try:
            result = int(value)
        except (TypeError, ValueError):
            return default

        if result < minimum:
            return default
        if maximum is not None and result > maximum:
            return maximum
        return result

    def sum_numeric_values(self, *values):
        """Sum numeric values from scalars or lists"""
        total = 0
        for value in values:
            if value is None:
                continue
            if isinstance(value, list):
                total += sum(v for v in value if isinstance(v, (int, float)))
            elif isinstance(value, (int, float)):
                total += value
        return total

    def find_executable(self, candidates, version_args=None):
        """Find first runnable executable from candidate paths"""
        for path in candidates:
            try:
                cmd = [path] + (version_args or [])
                result = subprocess.run(cmd, capture_output=True, timeout=2)
                if result.returncode == 0:
                    return path
            except Exception:
                continue
        return None

    def find_systemctl(self):
        """Find a working systemctl binary"""
        if DASHBOARD_SYSTEMCTL_PATH:
            resolved = self.find_executable([DASHBOARD_SYSTEMCTL_PATH], ['--version'])
            if resolved:
                return resolved
        return self.find_executable(
            ['/run/current-system/sw/bin/systemctl', '/usr/bin/systemctl', 'systemctl'],
            ['--version']
        )

    def get_allowed_service_control(self, service_name):
        """Return the configured control entry for a dashboard service name"""
        for entry in DASHBOARD_SERVICE_CONTROL:
            if entry.get('name') == service_name:
                return entry
        return None

    def get_service_control_metadata(self, service_status):
        """Attach bounded control metadata to one service status row"""
        entry = self.get_allowed_service_control(service_status.get('name', ''))
        if not entry:
            return {
                'allowed': False,
                'actions': [ ],
                'unit': service_status.get('systemdUnit') or service_status.get('unit') or ''
            }

        return {
            'allowed': True,
            'actions': entry.get('allowedActions') or ['restart'],
            'unit': entry.get('unit') or service_status.get('systemdUnit') or service_status.get('unit') or ''
        }

    def get_unit_properties(self, systemctl, service, properties):
        """Return selected systemd properties for a unit"""
        candidates = [service]
        if not service.endswith('.service'):
            candidates.append(f'{service}.service')

        property_arg = '--property=' + ','.join(properties)
        for candidate in candidates:
            try:
                result = subprocess.run(
                    [systemctl, 'show', candidate, property_arg],
                    capture_output=True, text=True, timeout=3,
                    env={**os.environ, 'DBUS_SESSION_BUS_ADDRESS': ''}
                )
                if result.returncode != 0:
                    continue

                parsed = {}
                for line in result.stdout.strip().splitlines():
                    if '=' not in line:
                        continue
                    key, value = line.split('=', 1)
                    parsed[key] = value

                if parsed.get('LoadState') == 'not-found':
                    continue

                if parsed:
                    return parsed
            except Exception:
                continue

        return {}

    def get_service_status(self, systemctl, service):
        """Resolve and return status for a systemd unit name"""
        properties = self.get_unit_properties(systemctl, service, ['Id', 'ActiveState', 'LoadState'])
        if properties:
            unit_id = properties.get('Id', service)
            active_state = properties.get('ActiveState', 'unknown')
            return {
                'name': service,
                'unit': unit_id or service,
                'systemdUnit': unit_id or service,
                'status': active_state or 'unknown',
                'active': active_state == 'active'
            }

        return {
            'name': service,
            'unit': '',
            'systemdUnit': '',
            'status': 'not-found',
            'active': False
        }

    def read_service_logs(self, unit, lines=50):
        """Read recent logs for a systemd unit"""
        result = subprocess.run(
            ['journalctl', '-u', unit, '-n', str(lines), '-o', 'short-iso', '--no-pager'],
            capture_output=True, text=True, timeout=8
        )

        if result.returncode != 0:
            return [result.stderr.strip() or 'journalctl failed']

        return [line for line in result.stdout.splitlines() if line.strip()]

    def read_env_file(self, path):
        """Parse simple KEY=VALUE environment files"""
        values = {}
        try:
            with open(path, 'r') as handle:
                for line in handle:
                    line = line.strip()
                    if not line or line.startswith('#') or '=' not in line:
                        continue
                    key, value = line.split('=', 1)
                    values[key] = value
        except Exception:
            return values
        return values

    def extract_exec_path(self, systemd_exec_value):
        """Extract executable path from systemd show ExecStart output"""
        if not systemd_exec_value:
            return None

        match = re.search(r'path=([^ ;]+)', systemd_exec_value)
        if match:
            return match.group(1)

        try:
            parts = shlex.split(systemd_exec_value)
            return parts[0] if parts else None
        except Exception:
            return None

    def read_firewall_logs(self, limit=30):
        """Read recent firewall logs from the kernel journal"""
        result = subprocess.run(
            ['journalctl', '-k', '-n', str(limit * 5), '-o', 'short-iso', '--no-pager'],
            capture_output=True, text=True, timeout=5
        )

        if result.returncode != 0:
            raise RuntimeError(result.stderr.strip() or 'journalctl failed')

        logs = []
        for line in result.stdout.splitlines():
            entry = self.parse_firewall_log_line(line)
            if entry:
                logs.append(entry)

        return logs[-limit:]

    def parse_firewall_log_line(self, line):
        """Parse a kernel journal line into structured firewall log data"""
        if 'FW-' not in line:
            return None

        raw = line.strip()
        prefix_match = re.search(r'(FW-[A-Z-]+)', raw)
        prefix = prefix_match.group(1) if prefix_match else 'FW-LOG'

        fields = {}
        for key in ['IN', 'OUT', 'MAC', 'SRC', 'DST', 'LEN', 'TOS', 'PREC', 'TTL',
                    'ID', 'DF', 'PROTO', 'SPT', 'DPT', 'WINDOW', 'RES', 'SYN',
                    'URGP', 'MARK']:
            match = re.search(rf'\b{key}=([^\s]+)', raw)
            if match:
                fields[key] = match.group(1)

        action = prefix.replace('FW-', '').replace('-', ' ').title()
        proto = fields.get('PROTO', '--')
        src = fields.get('SRC', '--')
        dst = fields.get('DST', '--')

        summary = f'{action}: {proto} {src}'
        if 'SPT' in fields:
            summary += f':{fields["SPT"]}'
        summary += f' -> {dst}'
        if 'DPT' in fields:
            summary += f':{fields["DPT"]}'

        timestamp_match = re.match(r'^(\S+\s+\S+)\s+', raw)

        return {
            'timestamp': timestamp_match.group(1) if timestamp_match else '',
            'prefix': prefix,
            'action': action,
            'summary': summary,
            'raw': raw,
            'interfaceIn': fields.get('IN', ''),
            'interfaceOut': fields.get('OUT', ''),
            'protocol': proto,
            'src': src,
            'srcPort': fields.get('SPT'),
            'dst': dst,
            'dstPort': fields.get('DPT')
        }

    def summarize_firewall_activity(self, logs, banned_ips):
        """Build a bounded summary from parsed firewall log entries"""
        prefix_counts = {}
        source_counts = {}
        destination_port_counts = {}
        protocol_counts = {}
        banned_hits = []

        for entry in logs:
            prefix = entry.get('prefix') or 'FW-LOG'
            source = entry.get('src') or '--'
            protocol = entry.get('protocol') or '--'
            destination_port = entry.get('dstPort') or '--'

            prefix_counts[prefix] = prefix_counts.get(prefix, 0) + 1
            source_counts[source] = source_counts.get(source, 0) + 1
            protocol_counts[protocol] = protocol_counts.get(protocol, 0) + 1
            destination_port_counts[destination_port] = destination_port_counts.get(destination_port, 0) + 1

            if source in banned_ips:
                banned_hits.append({
                    'ip': source,
                    'prefix': prefix,
                    'summary': entry.get('summary') or entry.get('raw') or '',
                    'timestamp': entry.get('timestamp') or ''
                })

        def top_items(counts, key_name):
            return [
                {key_name: key, 'count': value}
                for key, value in sorted(counts.items(), key=lambda item: item[1], reverse=True)[:5]
            ]

        return {
            'eventsAnalyzed': len(logs),
            'prefixCounts': top_items(prefix_counts, 'prefix'),
            'topSources': top_items(source_counts, 'ip'),
            'topDestinationPorts': top_items(destination_port_counts, 'port'),
            'protocolCounts': top_items(protocol_counts, 'protocol'),
            'bannedSourceHits': banned_hits[:5],
            'mostRecentEvent': logs[-1] if logs else None
        }

    def write_sse_event(self, event_name, payload):
        """Write a single SSE event to the client"""
        body = json.dumps(payload)
        self.wfile.write(f'event: {event_name}\n'.encode())
        self.wfile.write(f'data: {body}\n\n'.encode())
        self.wfile.flush()

    def is_valid_mac_address(self, value):
        """Validate MAC address format"""
        return bool(re.fullmatch(r'([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}', value))

    def normalize_mac_address(self, value):
        """Normalize MAC address for comparisons"""
        return value.replace('-', ':').upper()

    def find_wol_device(self, mac_address):
        """Return configured Wake-on-LAN device by MAC address"""
        normalized_mac = self.normalize_mac_address(mac_address)
        for device in WOL_DEVICES:
            configured_mac = str(device.get('macAddress', ''))
            if self.is_valid_mac_address(configured_mac) and self.normalize_mac_address(configured_mac) == normalized_mac:
                return device
        return None

    def send_magic_packet(self, mac_address, broadcast_address, port):
        """Send a Wake-on-LAN magic packet over UDP broadcast"""
        mac_hex = self.normalize_mac_address(mac_address).replace(':', '')
        payload = bytes.fromhex('FF' * 6 + mac_hex * 16)

        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            sock.sendto(payload, (broadcast_address, port))
        finally:
            sock.close()

    # === Helper Methods ===

    def read_file(self, path):
        """Read file contents safely"""
        try:
            with open(path, 'r') as f:
                return f.read()
        except:
            return ''

    def parse_os_release(self):
        result = {}
        for line in self.read_file('/etc/os-release').splitlines():
            if '=' not in line:
                continue
            key, value = line.split('=', 1)
            result[key] = value.strip().strip('"')
        return result

    def get_uptime(self):
        """Get human-readable uptime"""
        try:
            uptime_secs = float(self.read_file('/proc/uptime').split()[0])
            days = int(uptime_secs // 86400)
            hours = int((uptime_secs % 86400) // 3600)
            minutes = int((uptime_secs % 3600) // 60)
            return f"up {days}d {hours}h {minutes}m"
        except:
            return 'unknown'

    def get_boot_time_iso(self):
        try:
            uptime_secs = float(self.read_file('/proc/uptime').split()[0])
            boot_ts = time.time() - uptime_secs
            return time.strftime('%Y-%m-%dT%H:%M:%S', time.localtime(boot_ts))
        except:
            return ''

    def parse_meminfo(self):
        """Parse /proc/meminfo into dict"""
        result = {}
        try:
            for line in self.read_file('/proc/meminfo').split('\n'):
                if ':' in line:
                    key, value = line.split(':')
                    # Convert kB to bytes
                    value = value.strip().replace(' kB', '')
                    result[key.strip()] = int(value) * 1024
        except:
            pass
        return result

    def get_cpu_usage(self):
        """Calculate CPU usage percentage"""
        try:
            def read_cpu_times():
                with open('/proc/stat', 'r') as f:
                    parts = f.readline().split()

                idle_time = int(parts[4]) + int(parts[5])
                total_time = sum(int(p) for p in parts[1:9])
                return idle_time, total_time

            global CPU_CACHE

            idle_now, total_now = read_cpu_times()
            now = time.time()

            if CPU_CACHE['idle'] is None or CPU_CACHE['total'] is None:
                CPU_CACHE['idle'] = idle_now
                CPU_CACHE['total'] = total_now
                CPU_CACHE['timestamp'] = now
                return CPU_CACHE['usage']

            diff_idle = idle_now - CPU_CACHE['idle']
            diff_total = total_now - CPU_CACHE['total']

            if diff_total > 0:
                current_usage = (1.0 - diff_idle / diff_total) * 100
                elapsed = max(now - CPU_CACHE['timestamp'], 0.0)

                # Exponential smoothing to avoid bursty 1-tick spikes.
                if elapsed <= 0:
                    alpha = 0.25
                else:
                    alpha = min(max(elapsed / 5.0, 0.15), 0.5)

                CPU_CACHE['usage'] = (
                    CPU_CACHE['usage'] * (1.0 - alpha) + current_usage * alpha
                )

            CPU_CACHE['idle'] = idle_now
            CPU_CACHE['total'] = total_now
            CPU_CACHE['timestamp'] = now
            return CPU_CACHE['usage']
        except:
            return 0.0

    def get_disk_usage(self, path):
        """Get disk usage percentage for a path"""
        try:
            stat = os.statvfs(path)
            total = stat.f_blocks * stat.f_frsize
            free = stat.f_bfree * stat.f_frsize
            used = total - free
            return (used / total * 100) if total > 0 else 0
        except:
            return 0

    def get_disk_usage_detailed(self, path):
        """Get disk usage with absolute values"""
        try:
            stat = os.statvfs(path)
            total = stat.f_blocks * stat.f_frsize
            free = stat.f_bfree * stat.f_frsize
            used = total - free
            percent = (used / total * 100) if total > 0 else 0
            return percent, used, total
        except:
            return 0, 0, 0

    def format_bytes(self, bytes_val):
        """Format bytes to human readable string"""
        if bytes_val == 0:
            return "0 B"
        units = ['B', 'KB', 'MB', 'GB', 'TB']
        i = 0
        val = float(bytes_val)
        while val >= 1024 and i < len(units) - 1:
            val /= 1024
            i += 1
        return f"{val:.1f} {units[i]}"

    def get_ipv4(self, interface):
        """Get IPv4 address for interface"""
        try:
            result = subprocess.run(
                ['ip', '-4', 'addr', 'show', interface],
                capture_output=True, text=True, timeout=2
            )
            match = re.search(r'inet (\d+\.\d+\.\d+\.\d+)', result.stdout)
            return match.group(1) if match else 'N/A'
        except:
            return 'N/A'

    def get_ipv6(self, interface):
        """Get IPv6 addresses for interface (global scope only)"""
        try:
            result = subprocess.run(
                ['ip', '-6', 'addr', 'show', interface, 'scope', 'global'],
                capture_output=True, text=True, timeout=2
            )
            # Find all global IPv6 addresses
            addresses = re.findall(r'inet6 ([0-9a-f:]+)', result.stdout)
            return addresses if addresses else []
        except:
            return []

    def get_cpu_model(self):
        try:
            for line in self.read_file('/proc/cpuinfo').splitlines():
                if line.startswith('model name'):
                    return line.split(':', 1)[1].strip()
        except:
            pass
        return 'unknown'

    def detect_virtualization(self):
        try:
            result = subprocess.run(
                ['systemd-detect-virt'],
                capture_output=True, text=True, timeout=2
            )
            if result.returncode == 0:
                return result.stdout.strip() or 'virtualized'
        except Exception:
            pass
        return 'bare-metal'

    def get_nixos_version(self):
        try:
            result = subprocess.run(
                ['nixos-version'],
                capture_output=True, text=True, timeout=3
            )
            if result.returncode == 0:
                return result.stdout.strip()
        except Exception:
            pass

        os_release = self.parse_os_release()
        return os_release.get('VERSION', 'unknown')

    def get_current_generation(self):
        path = ''
        label = 'unknown'
        try:
            path = os.path.realpath('/run/current-system')
            label = os.path.basename(path)
        except Exception:
            pass
        return {
            'path': path,
            'label': label
        }

    def calculate_rates(self, interface, rx_bytes, tx_bytes):
        """Calculate RX/TX rates based on previous readings"""
        global RATE_CACHE, RATE_CACHE_TIME

        now = time.time()
        rx_rate = 0
        tx_rate = 0

        cache_key = interface
        if cache_key in RATE_CACHE:
            prev_rx, prev_tx = RATE_CACHE[cache_key]
            prev_time = RATE_CACHE_TIME[cache_key]
            time_diff = now - prev_time

            if time_diff > 0:
                rx_rate = max(0, (rx_bytes - prev_rx) / time_diff)
                tx_rate = max(0, (tx_bytes - prev_tx) / time_diff)

        RATE_CACHE[cache_key] = (rx_bytes, tx_bytes)
        RATE_CACHE_TIME[cache_key] = now

        return int(rx_rate), int(tx_rate)


class DashboardHTTPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    """Threaded HTTP server for the dashboard API."""

    allow_reuse_address = True
    daemon_threads = True
    # WHY: TCPServer passes request_queue_size to listen(); the default is 5.
    # Threads only help after accept(), so a burst of widget polls filled the
    # accept queue and the kernel dropped SYNs (TcpExtListenOverflows, ~7/min
    # on a production router). The kernel caps this at net.core.somaxconn.
    request_queue_size = 128


def sample_clients_forever():
    """Record which clients are present, so first/last seen covers time the page was closed."""
    sampler = RouterAPIHandler.__new__(RouterAPIHandler)
    while True:
        try:
            CLIENTS_SEEN.record(sampler.collect_clients(), on_new_client=report_new_client)
        except Exception as exc:
            logger.warning('Client sampling failed: %s', exc)
        time.sleep(CLIENTS_SAMPLE_INTERVAL)


def sample_topology_forever():
    """Keep the network map current, so opening the page costs no probes."""
    sampler = RouterAPIHandler.__new__(RouterAPIHandler)
    ping_cmd = sampler.find_ping()
    while True:
        try:
            sampler.sample_topology(ping_cmd)
        except Exception as exc:
            logger.warning('Network map sampling failed: %s', exc)
        time.sleep(TOPOLOGY_SAMPLE_INTERVAL)


def sample_top_talkers_forever():
    """Fold the accounting counters into hourly totals while the dashboard runs."""
    while True:
        try:
            TOP_TALKERS.record(read_accounting_table())
        except Exception as exc:
            logger.warning('Top talkers sampling failed: %s', exc)
        time.sleep(TOP_TALKERS_SAMPLE_INTERVAL)


def run_server():
    """Start the HTTP server"""
    handler = RouterAPIHandler

    threading.Thread(target=sample_clients_forever, name='clients-sampler', daemon=True).start()
    if TOPOLOGY.get('nodes'):
        threading.Thread(target=sample_topology_forever, name='topology-sampler', daemon=True).start()
    if TOP_TALKERS_ENABLED:
        threading.Thread(target=sample_top_talkers_forever, name='top-talkers-sampler', daemon=True).start()

    with DashboardHTTPServer((BIND, PORT), handler) as httpd:
        print(f"Router Dashboard serving on http://{BIND}:{PORT}")
        print(f"Static files from: {STATIC_DIR}")
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            print("\nShutting down...")


if __name__ == '__main__':
    run_server()
