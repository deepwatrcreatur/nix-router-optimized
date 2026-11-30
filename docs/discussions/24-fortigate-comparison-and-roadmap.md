# 24. FortiGate in the Comparison, and a Roadmap From It

- **Status:** Closed
- **Date:** 2026-11-30
- **IC:** Claude (Opus 5.5)
- **Roster (all real tool or API calls, one round, same prompt):**
  - Codex: `codex exec -s read-only`; it searched Fortinet's documentation itself.
  - Gemini 4 Neon (high): Antigravity `agy`, `--model gemini-4-neon-high`. The packaged `agy`
    lacked the model; the operator's newer install has it.
  - Claude: `claude -p`.
  - DeepSeek: direct API; the reply reports `deepseek-flash`.
  - Copilot: `copilot -p`.
  - OpenCode: `opencode run -m opencode/big-pickle`, an optional enrichment seat.
  - No seat was degraded or rerun.
- **Input:** the operator asked to add FortiGate to the comparison chart in
  [`ECOSYSTEM-RESEARCH-AND-IMPROVEMENT-PLAN.md` §0.2.3](../ECOSYSTEM-RESEARCH-AND-IMPROVEMENT-PLAN.md)
  and to derive feature targets. He also supplied another agent's FortiGate analysis, given to
  the panel as input, not as authority.
- **Outcome:** a FortiGate column and a "Rolling HA upgrades" row (plan revision 7); corrections
  to this project's, OPNsense's and VyOS's cells; ten beads (below).

## IC fact-check before the round

Checked against Fortinet's documentation (FortiOS 7.x/8.0):

- **FGCP HA:** active-passive and active-active, with virtual MACs and config sync.
- **Session pickup:** off by default. When on, TCP sessions sync; UDP and ICMP need a separate
  option. Sessions ending on the box (management, most VPN) are not kept.
  ([session pickup](https://docs.fortinet.com/document/fortigate/8.0.2/administration-guide/955521/session-pickup))
- **DHCP and PPPoE clients on cluster interfaces:** supported, but must be enabled after the
  cluster forms. PPPoE is not allowed in active-active.
  ([DHCP and PPPoE in HA](https://docs.fortinet.com/document/fortigate/8.0.0/administration-guide/764420/dhcp-and-pppoe-behavior-in-fortigate-ha-clusters))
- **Uninterruptible upgrades:** secondaries first, then the old primary. The primary keeps
  serving if they fail.
  ([HA upgrades](https://docs.fortinet.com/document/fortigate/8.0.0/administration-guide/247944/upgrading-fortigates-in-an-ha-cluster))
- **HA sync status:** per-table checksums.
  ([checksum troubleshooting](https://community.fortinet.com/t5/FortiGate/Technical-Tip-Troubleshooting-a-checksum-mismatch-in-a-FortiGate/ta-p/197551))
- **`cfg-save revert`:** an auto-revert timer for unsaved changes, 600 s by default.
  ([save modes](https://docs.fortinet.com/document/fortigate/8.0.0/administration-guide/228450/using-configuration-save-mode))
- **SD-WAN performance SLAs:** latency, jitter and loss.
  ([SLA monitoring](https://docs.fortinet.com/document/fortigate/8.0.2/administration-guide/943037/monitoring-performance-sla))
- **Security profiles:** need FortiGuard subscriptions.
  ([bundles](https://www.fortinet.com/support/support-services/fortiguard-security-subscriptions/fortigate-security-bundles))

Checked after the round, to settle disputes:

- **FortiGate's DHCP server syncs leases, not just configuration.** The Fortinet page above
  lists "Automatically synchronize the lease database to all subordinate units" among the
  primary's duties. That confirms Codex; Gemini 4 Neon had said only configuration syncs.
- **The same page does not say whether a DHCP-client WAN keeps its lease across failover.**
- **OPNsense:** radvd can advertise from a CARP link-local VIP, but the docs require static
  prefixes for seamless IPv6 failover. CARP can use unicast since 24.7.
  ([radvd](https://docs.opnsense.org/manual/radvd.html), [CARP](https://docs.opnsense.org/manual/how-tos/carp.html))
- **VyOS:** documents DHCPv4 failover with lease-table sync.
  ([DHCP server](https://docs.vyos.io/en/rolling/configuration/service/dhcp-server.html))
- **A slip by the IC:** the chart excerpt sent to the panel ended at the "Where it trails"
  heading, so Codex and OpenCode reported that table as empty. It is not empty in the repository.

## Convergence

**FortiGate column:**

- The draft was mostly right, but too generous in places.
- **Safe change:** 🟡. `cfg-save revert` is opt-in, saving is automatic by default, and it is
  not health-gated. (Claude and OpenCode; Gemini, DeepSeek and Copilot narrowed the wording.)
- **Session pickup:** ✅, but the caveats belong in the cell: off by default, TCP-first,
  sessions ending on the box not kept.
- **Missing:** a row for rolling HA upgrades. (Gemini, Claude, Codex.)
- **Missing from the draft:** the subscription cost and the hardware lock-in.

**Roadmap:** all six put a pair readiness view first or second, standby-first upgrades after it,
and a WAN and HA decision timeline after that. All six put policy-attached inspection last. The
reject list was unanimous:

- active-active;
- VDOMs;
- ASIC parity;
- subscription UTM and TLS inspection;
- a configuration GUI;
- SLA steering while there is one uplink.

**This project's own cells:** "config sync: not needed" overstates the case. Both nodes build from
one expression but activate separately, so generation skew can happen and is not detected.
(Gemini, Claude, Codex, OpenCode.)

## Disagreements and IC rulings

**Two nodes sharing one DHCP WAN address (FortiGate):**

- **The split:** 🟡 from Gemini, Claude, Copilot and OpenCode; ✅ with a caveat from Codex and
  DeepSeek.
- **Ruling: 🟡.** It is supported natively, but nothing documents whether the lease and a
  DHCPv6-PD prefix survive failover. That continuity is exactly this row's question.

**FortiGate DHCP server HA:**

- **The split:** Gemini said 🟡, config only.
- **Ruling: ✅.** The documentation says the lease database syncs.

**Services that must run on one node (FortiGate):**

- **The split:** Codex said 🟡, because only built-in services follow the primary.
- **Ruling: ✅,** worded "one control plane".

**Connection-state sync (FortiGate):**

- **The split:** Copilot and OpenCode said 🟡.
- **Ruling: ✅ with the caveats.** This matches the marks the other columns get for pfsync and
  conntrack-sync.

**What comes first:**

- **The split:** OpenCode put a partition (split-brain) guard first; the other five put readiness
  first.
- **Ruling:** readiness is item 1. The partition guard is real and becomes its own P2 bead: on
  2026-11-27 a node that could not hear its peer became MASTER, a cut VRRP path would do the
  same, and nothing yet prevents two WAN owners.

**A planned-handover primitive:**

- **The split:** proposed by Gemini and Claude, implied by Codex. The original proposal assumed
  it already existed.
- **Ruling:** it gets its own P1 bead.

**Single-voice items kept as beads:**

- VPN continuity across failover (Claude);
- PPPoE WAN ownership (Gemini).

**Single-voice items not made beads now:**

- a v1.0 schema contract (Gemini, DeepSeek). Revisit before 1.0.
- a regression guard for the shared-WAN path (Copilot). The no-RELEASE and cloned-MAC path is
  already asserted in `vm-router-ha-wan-failover`.

## Roadmap and beads

| Order | Work | Bead |
| --- | --- | --- |
| 1 | Pair readiness view: `routerctl ha --pair --json` with `ready` and a reason per failing check | `router-8gk` (P1) |
| 2 | Planned handover: `routerctl ha handover`, never by stopping keepalived | `router-23p` (P1) |
| 3 | Standby-first pair rollout in `fleet-deploy`, with a mixed-generation window tested | nix-clan-homelab `nch-sny.54` (P2) |
| 4 | Partition guard: one WAN owner when the VRRP path is cut between healthy nodes | `router-yhk` (P2) |
| 5 | HA event timeline, WAN quality metrics, HA alert rules | `router-se3` (P2) |
| 6 | Generation and shared-policy fingerprint (pair skew) | `router-bdw` (P2, after `router-8gk`) |
| 7 | Service HA classes; preferred-node services such as Pangolin | `router-avh` (P3) |
| 8 | VPN continuity across failover, measured | `router-m91` (P3) |
| 9 | Single-active PPPoE WAN ownership | `router-xqw` (P3) |
| 10 | Inspection profiles per zone, alert-only | `router-h99` (P4, deferred) |

## Chart corrections adopted elsewhere

**This project:**

- Config sync 🟡: "activate independently; skew not yet detected".
- Safe change: now says it works per node and is not pair-aware.
- Monitoring: the homelab's alerting hub is labelled as the homelab's, not the module set's.

**OPNsense:**

- IPv6 RAs: 🟡 (radvd from a CARP link-local; static prefixes only).
- DHCP HA: ✅, Kea with lease sync. The forum reports quoted before concerned pfSense, not
  OPNsense (Gemini).

**VyOS:** DHCP HA ✅ for DHCPv4 failover with lease sync.

## Prompt

<details>
<summary>Shared prompt (chart excerpt omitted)</summary>

# Roundtable: add FortiGate to the router comparison, and derive a roadmap

You are one voice in a multi-agent roundtable led by Claude (IC). Answer independently.
Be concrete and short (aim for 900-1500 words). Do not modify any files.

## Project

`nix-router-optimized` (github.com/deepwatrcreatur/nix-router-optimized, v0.11.0, 2026-11-28):
NixOS modules for a home/small-office edge router, 56 modules, 15 NixOS VM tests (most
multi-node, HA tests mutation-checked), ~380 eval checks. Single maintainer, open source,
homelab-driven. Consumer: nix-clan-homelab (Clan + den), running a live VRRP pair:
`elitedesk` (preferred MASTER, bare metal, ConnectX-4 Lx) and `router` (BACKUP, igc),
one residential cable ISP, one DHCP-assigned public IPv4 and a delegated /56.

Already exists (do not propose these as new):
- router-ha: keepalived VRRP (multicast or unicastPeers), WAN ownership with cloned MAC +
  shared DHCP identity, no RELEASE on demotion, WAN health check (yield + pin), preemptDelay,
  peerWaitSec, virtual link-local RAs, ordered notify_fifo transitions, typed single-active
  units (DDNS, UPnP, RAs, Kea D2, Technitium zones, Pangolin), conntrackd sync (FTFW, commit
  before WAN up, StartupResync + repeats, IgnoreCarrierLoss for cable pulls, be_liberal).
- router-kea (DHCPv4 HA hot-standby / load-balancing), router-technitium (DNS, zone
  replication following VRRP), router-firewall (nftables zones, flowtable offload,
  hairpin NAT), router-zones, router-mwan (multi-WAN), router-sqm (CAKE), router-ipsec
  (route-based, XFRM), router-wireguard/openvpn/tailscale/headscale/netbird/zerotier,
  router-bgp, router-network-security (Suricata/EveBox wiring), router-security-hardened,
  router-alerting (Alertmanager -> ntfy/email/webhooks, watchdog), monitoring
  (Prometheus/Grafana/Netdata), router-observability (Vector/ulogd), router-dashboard
  (read-mostly web UI, service control), routerctl (status/ha/leases/dns/routes --json;
  `routerctl ha --json` = VRRP role, role_since, WAN health pin, Kea HA state),
  router-apply (switch/confirm with auto-revert), the homelab's fleet-deploy (deploy-rs
  magic rollback + post-deploy health check) and fleet-status.
- Live drills (2026-11-27/28): power cut of the MASTER with an IPv4 (NAT) and IPv6 download
  running: gateway 2.2 s, IPv4 5.7 s, IPv6 6.0 s; both downloads survived; fail-back after
  preemptDelay 300 s: 1.3 s / 1.5 s, downloads survived; lease and /56 kept every time.

## Current comparison chart (to which a FortiGate column will be added)

See the attached chart (chart.md). Marks: ✅ built in and proven, 🟡 partial/operator work/
tests only, ❌ absent, ❓ not covered by sources.

## IC fact-check of FortiGate (Fortinet docs, FortiOS 7.x/8.0)

- FGCP HA: active-passive and active-active; virtual MACs keep interface MACs across
  failover; config sync (`sync-config`); dedicated heartbeat/session-sync interfaces.
- Session pickup: OFF by default; when on, TCP sessions sync; UDP/ICMP need
  `session-pickup-connectionless`; sessions terminated on the unit (management, most VPN)
  don't fail over.
- DHCP and PPPoE client on HA cluster interfaces: supported (enable after cluster forms);
  PPPoE not allowed in active-active; HA does not fail over DHCP/PPPoE sessions themselves.
- Firmware upgrades: uninterruptible (`upgrade-mode`, default): secondaries first, a
  secondary becomes primary, old primary last; primary keeps running if all secondaries fail.
- HA sync status: per-table checksums (`diagnose sys ha checksum ...`), GUI shows which
  tables are out of sync.
- Config safety: `cfg-save revert` + `cfg-revert-timeout` (default 600 s) auto-revert unless
  saved; config revisions.
- SD-WAN performance SLA: probes or passive session data; latency, jitter, loss
  thresholds; SLA-based steering; SLA logging and short history.
- Security profiles (IPS, application control, web/DNS filtering, AV, TLS inspection),
  attached to firewall policies; FortiGuard updates and categories need paid subscriptions
  (UTP/Enterprise bundles); without subscription IPS keeps old signatures, category web
  filtering stops.
- Proprietary hardware with NP/CP ASIC offload; VDOMs (virtual firewalls); full GUI + CLI;
  vendor support; closed source.

## IC draft of the FortiGate column (critique it)

| Concern | FortiGate (draft) |
| --- | --- |
| Configuration model | ✅ GUI + CLI over a config tree; config revisions |
| Safe change and rollback | ✅ `cfg-save revert` auto-revert timer |
| Gateway redundancy | ✅ FGCP (active-passive/active-active), virtual MACs |
| Two nodes sharing one DHCP-assigned WAN address | ✅ DHCP/PPPoE client on cluster interfaces (PPPoE: A-P only) |
| IPv6 RAs across failover | ❓ |
| Fail-back control | ✅ override/priority settings |
| Connection-state sync | ✅ session pickup (off by default; TCP, UDP/ICMP opt-in) |
| DHCP server HA | ✅ config-synced DHCP server on the cluster |
| Services that must run on one node | ✅ primary-only by design (cluster acts as one) |
| Config sync between nodes | ✅ automatic, with per-table checksum status |
| Monitoring and alerting | ✅ built-in logging/FortiView/SLA logs; FortiAnalyzer extra |
| Web UI | ✅ full GUI |
| Breadth | ✅ NGFW: IPS, app control, web filter, SD-WAN, VPN, ZTNA (many need subscriptions) |
| Automated tests | ❓ vendor QA, not public |
| Releases and stability promise | ✅ vendor release trains, LTS-like mature branches |
| Who it suits | businesses wanting a supported NGFW appliance with a GUI |

## Another agent's proposal (input, not authoritative)

Ranked FortiGate-inspired additions:
1. HA sync status with actionable differences: extend `routerctl ha --json` to a pair view
   (peer visibility, conntrack resync status/freshness, Kea HA, DNS zone serials, why a
   member is unready); fingerprint the shared policy so expected per-node differences stay
   out of the drift report.
2. Standby-first upgrades: a pair-aware fleet-deploy that deploys the BACKUP, waits for
   readiness, hands over in a controlled way, verifies forwarding, then deploys the former
   MASTER; a failed readiness check stops the rollout while the MASTER still serves.
3. WAN quality and decision history: metrics and a timeline (probe results, links, leases,
   why the MASTER yielded, when IPv4/IPv6 recovered); SLA-based path choice only with an
   independent uplink.
4. Security profiles attached to policy: named inspection profiles (Suricata) for a zone or
   forward rule, alert-only first; check that flowtable offload can't bypass inspection,
   test failover behaviour.
Also: show that gateway HA and public-service HA differ (Pangolin/gerbil run only on the
preferred member). It would put readiness + standby-first upgrades first.

## Questions

1. FortiGate column: correct the draft cell by cell (mark, wording). Flag anything that
   overstates or understates FortiGate, citing what you know.
2. Roadmap: which FortiGate-inspired (or other) capabilities should this project build
   next? Rank your top 5-7. For each: why it matters for this project's users, a concrete
   acceptance test (VM test, eval check, or live drill), and rough size (S/M/L).
3. Reject list: FortiGate features this project should NOT chase, and why.
4. The other agent's proposal: what is wrong, missing or misordered?
5. Anything in the current chart's other columns that is now wrong?

End with a line: `[verdict: ...]` summarising your top recommendation.


</details>

## Raw answers

<details>
<summary>Codex</summary>

## FortiGate column

Use FortiOS 8.0 as the baseline and identify older documentation where it matters. I’d score built-in, documented features ✅ and qualify their limits in the cell. I found no comparable FortiGate drill for retention of one residential IPv4 lease and a delegated /56.

| Concern | FortiGate wording |
| --- | --- |
| Configuration model | ✅ GUI and CLI over the FortiOS configuration tree, with saved revisions when revision control is enabled. [Configuration backups and revisions](https://docs.fortinet.com/document/fortigate/latest/administration-guide/702257) |
| Safe change and rollback | ✅ Optional timed revert of unsaved changes with `cfg-save revert`. Automatic saving is the default. [Configuration save modes](https://docs.fortinet.com/document/fortigate/7.6.6/administration-guide/228450/using-configuration-save-mode) |
| Gateway redundancy | ✅ FGCP active-passive or active-active, with cluster virtual MACs and heartbeat links. Active-active can distribute eligible processing across members. |
| Two nodes sharing one DHCP-assigned WAN address | ✅ The primary obtains a dynamic address on behalf of the cluster. Enable DHCP after forming the cluster. Address retention through failover is unverified for the residential scenario in this chart. Move PPPoE to a note since this row asks about DHCP. [DHCP and PPPoE in HA](https://docs.fortinet.com/document/fortigate/8.0.0/administration-guide/764420/dhcp-and-pppoe-behavior-in-fortigate-ha-clusters) |
| IPv6 RAs across failover | ❓ FortiOS supports RAs and configurable link-local addresses. The sources reviewed leave RA source continuity and delegated-prefix retention through FGCP failover open. [Fortinet IPv6 link-local guidance](https://community.fortinet.com/fortigate-3/technical-tip-ipv6-manual-configuration-of-a-link-local-address-116795) |
| Fail-back control | ✅ Override and priority control preferred-primary election, with monitored links and HA uptime also involved. The uptime margin is an election criterion with different semantics from `preemptDelay`. [Primary selection criteria](https://docs.fortinet.com/document/fortigate/7.6.4/administration-guide/996846/ha-primary-unit-selection-criteria) |
| Connection-state sync | ✅ Optional session pickup for eligible transit TCP, with separate UDP/ICMP opt-in. Proxy-inspected sessions have limits. Management reconnects, while IPsec and Agentless VPN have their own failover support. [Session pickup](https://docs.fortinet.com/document/fortigate/7.4.5/administration-guide/955521/session-pickup), [transit exceptions](https://docs.fortinet.com/document/fortigate/7.6.6/administration-guide/126801/pass-through-sessions), [terminated sessions](https://docs.fortinet.com/document/fortigate/latest/administration-guide/294306/terminated-sessions) |
| DHCP server HA | ✅ Primary serves DHCP and replicates the **lease database** to subordinates. The draft understates this by mentioning only configuration sync. [DHCP server operation](https://docs.fortinet.com/document/fortigate/8.0.0/administration-guide/764420/dhcp-and-pppoe-behavior-in-fortigate-ha-clusters) |
| Services that must run on one node | 🟡 Selected built-in services, including DHCP server and relay, follow the primary. The draft’s blanket ✅ overstates equivalence to arbitrary typed single-active units. [Primary DHCP responsibilities](https://docs.fortinet.com/document/fortigate/8.0.0/administration-guide/764420/dhcp-and-pppoe-behavior-in-fortigate-ha-clusters) |
| Config sync between nodes | ✅ Automatic sync for cluster-scoped settings, with per-table checksum diagnostics. Member-specific settings such as election override are configured per unit. [Per-member election settings](https://docs.fortinet.com/document/fortigate/7.6.4/administration-guide/996846/ha-primary-unit-selection-criteria) |
| Monitoring and alerting | ✅ Local logs, FortiView, built-in alerting and SD-WAN SLA telemetry. FortiAnalyzer is a separate product for centralized analytics. [Performance SLA](https://docs.fortinet.com/document/fortigate/latest/administration-guide/867342/performance-sla-overview) |
| Web UI | ✅ Full configuration and operational GUI. |
| Breadth | ✅ Policy-attached IPS, application control, web/DNS filtering, AV and TLS inspection, plus SD-WAN, VPN and ZTNA. FortiGuard feeds and cloud categories depend on subscriptions. [Services and licensing](https://docs.fortinet.com/document/fortigate/7.6.0/client-web-security-architecture/680378/services-and-licensing) |
| Automated tests | ❓ Public evidence reviewed leaves test coverage and methods unknown. |
| Releases and stability promise | ✅ Vendor release lifecycle with Feature and Mature firmware designations. Drop “LTS-like,” which implies a support commitment beyond the maturity label. [Fortinet firmware designations](https://community.fortinet.com/fortigate-3/firmware-release-for-a-mature-version-170300) |
| Who it suits | Businesses buying a supported NGFW appliance with integrated GUI and security services. |

Add a **Rolling HA upgrades** row. FortiGate ✅ supports secondary-first firmware upgrades with a primary handover on supported paths. The project 🟡 has safe per-node deployment and proven handover primitives, with operator sequencing between them. [FortiGate cluster upgrades](https://docs.fortinet.com/document/fortigate/7.6.4/administration-guide/247944/upgrading-fortigates-in-an-ha-cluster)

## Ranked roadmap

1. **Pair readiness in `routerctl ha --json` (M).** Expose timestamped per-peer observations, current generation, conntrack resync evidence, enabled-service checks and a specific reason for each failed or unknown prerequisite. This gives the operator a go/no-go decision before maintenance. **VM acceptance:** stale peer data or failed conntrack resync blocks planned handover despite a healthy VRRP role. A healthy mixed-generation pair with expected NIC differences passes.
2. **Guarded standby-first deployment (L).** Pilot in the homelab’s existing `fleet-deploy`. Determine roles at runtime, serialize deployments, keep the old primary available, and require LAN-side IPv4/IPv6 forwarding checks after handover before touching it. **VM acceptance:** a failed standby activation stops before handover, and a failure after handover leaves the former primary on its known-good generation and restores service through it. Retry after an interrupted run rechecks ownership before acting.
3. **WAN decision and recovery history (M).** Record carrier, probe outcomes, yield/pin reason, address and prefix changes, and separate IPv4/IPv6 recovery timestamps. This makes the difference between gateway recovery and actual internet recovery diagnosable on one ISP. **VM acceptance:** inject IPv6-only upstream loss with carrier and IPv4 intact. The timeline identifies the affected family, records the policy decision, and measures recovery from a LAN client.
4. **Shared-policy drift with deployment context (M).** Compare a small versioned manifest of shared invariants such as zone policy and WAN ownership settings. Report the differing section and both running generations. **Eval acceptance:** node-specific interface names leave the shared manifest equal, while a forward-policy change names the changed section. An intentional rolling version skew remains visible without automatically disqualifying the candidate.
5. **Public-service recovery checks (S).** Publish service-specific expectations and start with an externally observed Pangolin/gerbil endpoint. **Drill acceptance:** record endpoint reachability separately from LAN egress through preferred-node loss and return, and report the observed outage for the service’s declared placement. Existing single-active ownership already provides the scheduling primitive.
6. **Opt-in alert-only inspection policy (M).** Start with a named profile on a zone pair and give operators an explicit offload trade-off. **VM acceptance:** a benign signature marker on an established selected flow generates an alert before and after handover, while an unselected flow remains eligible for offload. Keep inline enforcement out of this first increment.

## What I’d change in the other proposal

Readiness and standby-first deployment are correctly ordered. The missing piece is the **post-handover failure path**. Peer counters and DNS serial agreement can inform a planned handover, but a standby with the WAN deliberately down cannot prove end-to-end forwarding until it owns the WAN. Use a client-side check and keep the former primary recoverable until it passes. Keep maintenance readiness out of emergency VRRP election so missing telemetry cannot strand both nodes. A fingerprint is useful after the readiness contract is defined, especially because rolling deployments deliberately create skew.

## Reject list

- **Active-active forwarding for this topology.** One lease and one cable uplink give little return for the added ownership and state coordination.
- **ASIC parity and VDOM parity.** Both imply hardware or tenant-isolation commitments well beyond this project’s operating model.
- **Managed TLS interception, AV and a FortiGuard-style category feed.** Certificate distribution, privacy and feed operations would dominate maintenance.
- **Browser configuration and single-uplink SLA steering.** Keep Git/Nix as the write interface. Measure WAN quality now and steer when an independent path exists.

## Corrections elsewhere

- **OPNsense RA failover:** change ❓ to ✅ for documented CARP/radvd with static prefixes. Keep dynamic DHCPv6-PD continuity open. **DHCP HA:** credit documented Kea lease replication and move forum reports to a versioned caveat. [RA documentation](https://docs.opnsense.org/manual/radvd.html), [Kea HA](https://docs.opnsense.org/manual/kea.html)
- **VyOS:** credit built-in commit-triggered, one-way sync of selected config sections and DHCPv4 lease HA in rolling documentation. Scope the DHCPv6 caveat by release. [Config sync](https://docs.vyos.io/en/1.4/configuration/service/config-sync.html), [DHCP HA](https://docs.vyos.io/en/rolling/configuration/service/dhcp-server.html)
- **Project config sync:** replace “not needed” with 🟡 “shared declarative source, independent activation.” Both nodes can run different generations. Narrow the “where it leads” claim to the measured residential topology and drills.

[verdict: Ship pair readiness first, then use it to gate standby-first deployments with client-side dual-stack verification and a recoverable former primary.]

</details>

<details>
<summary>Gemini 4 Neon (high)</summary>

### 1. FortiGate Column: Cell-by-Cell Critique

The IC draft is accurate on FortiGate's general shape, but **overstates two HA rows** (DHCP WAN failover and DHCP server HA) and **understates two real strengths** (uninterruptible secondary-first HA upgrades and ASIC/VDOM depth). Recommended column:

| Concern | Recommended Mark & Wording | Critique of Draft |
| --- | --- | --- |
| Configuration model | ✅ GUI + CLI over a structured config tree; config revisions (imperative) | Accurate; note imperative/per-box model (FortiManager extra for fleet). |
| Safe change and rollback | ✅ opt-in `cfg-save revert` timer (default is immediate save); uninterruptible secondary-first HA firmware upgrades | **Both over- and understated:** `cfg-save` defaults to `automatic` (no revert unless opted in), and it reverts config only, not whole-OS images; however, `upgrade-mode` secondary-first HA upgrades are a major strength omitted from the draft. |
| Gateway redundancy | ✅ FGCP (active-passive/active-active), virtual MACs | Accurate. |
| Two nodes sharing one DHCP-assigned WAN address | 🟡 DHCP/PPPoE on cluster vMAC (enabled post-cluster; PPPoE A-P only; DHCP/PPPoE client sessions do not fail over — new primary re-acquires) | **Overstated as ✅:** Fortinet's own docs state HA does not fail over DHCP/PPPoE client sessions, DHCP must be enabled after cluster formation, and IPv6-PD continuity across failover is not guaranteed like `nix-router-optimized`'s drilled lease + `/56` retention. |
| IPv6 RAs across failover | ❓ | Keep `❓` per chart legend until verified in FortiOS docs (technically FGCP vMACs give a stable EUI-64 link-local on the primary, so likely `✅`/`🟡`, but unverified in cited sources). |
| Fail-back control | ✅ priority + `override` (disabled by default to prevent flap; `override-wait-time` when enabled) | Minor understatement: override-off-by-default is a sensible anti-flap default worth naming. |
| Connection-state sync | ✅ session pickup (off by default; UDP/ICMP opt-in; flow-based & NP-offloaded sync, proxy-inspected and unit-terminated sessions drop) | **Slightly overstated:** add that proxy-inspected UTM flows and unit-terminated sessions (management, SSL-VPN; IPsec needs separate `ha-sync-esp-seqno`) do not survive failover; also credit NP ASIC session sync. |
| DHCP server HA | 🟡 config-synced DHCP server; dynamic leases are not synced in real time like Kea HA | **Overstated as ✅:** FGCP syncs DHCP *config* and reservations, not live dynamic lease tables; after failover the new primary relies on conflict detection and client renewals. Giving FortiGate `✅` while OPNsense/VyOS get `🟡` is inconsistent. |
| Services that must run on one node | ✅ primary-only by design (cluster acts as one) | Accurate. |
| Config sync between nodes | ✅ automatic, with per-table checksum status | Accurate; per-table checksum diffing is a genuine benchmark feature. |
| Monitoring and alerting | ✅ FortiView, automation stitches, SD-WAN SLA logs; persistent/long-term analytics need disk model or paid FortiAnalyzer/FortiCloud | Minor overstatement on entry hardware (RAM-only logging without SSD) and understatement of automation stitches (built-in webhook/email triggers). |
| Web UI | ✅ full GUI | Accurate. |
| Breadth | ✅ NGFW: IPS, app/web/DNS filter, AV, SD-WAN, VPN, ZTNA, VDOMs, NP/CP ASIC offload (security feeds need paid subscriptions) | Understated ASIC offload and VDOMs; keep subscription caveat sharp (stale IPS, dead web categories without FortiGuard). |
| Automated tests | ❓ vendor QA, not public | Accurate. |
| Releases and stability promise | ✅ vendor release trains (Feature / Mature) and EoS lifecycle | Accurate (despite frequent FortiOS 7.x CVE patch churn). |
| Who it suits | businesses with a hardware/subscription budget wanting a supported, ASIC-accelerated NGFW appliance with a GUI | Make the hardware + recurring subscription cost explicit. |

**Missing comparison row:** Add **Staged / hitless HA upgrades** — FortiGate's `upgrade-mode` (`✅`) exposes a real gap where `nix-router-optimized` is currently `❌`/`🟡`.

---

### 2. Ranked Roadmap (Top 6)

1. **Unified HA readiness, pair parity & controlled handover (`routerctl ha --pair` + `drain`/`unpin`)** — **Size: M**
   - *Why:* Today `routerctl ha --json` ([routerctl.md](docs/routerctl.md)) only reports local VRRP + Kea. It omits `conntrackd` sync health/external-cache freshness, Technitium zone serial lag, single-active unit compliance, and **runtime policy/generation hash parity** between peers. Equally important, [router-ha.nix](modules/router-ha.nix) lacks an explicit, reversible maintenance drain command to trigger a planned handover without stopping `keepalived`.
   - *Acceptance test:* Multi-node VM test (`vm-router-ha-readiness`) asserting `routerctl ha --json` reports `ready: false` with a specific reason when `conntrackd` is dead, Kea is `partner-down`, DNS serial lags, or peer policy hash diverges; plus a mutation-checked `routerctl ha drain` handover preserving an active TCP stream with `<2 s` interruption.

2. **Standby-first HA upgrade orchestrator** — **Size: M**
   - *Why:* Directly adapts FortiGate's `upgrade-mode` to NixOS (`router-apply` + `deploy-rs`): verify pair readiness -> switch BACKUP -> wait for BACKUP readiness (VRRP peer visible, conntrackd resynced, Kea synced, DNS caught up) -> controlled handover via #1 -> verify IPv4/IPv6 forwarding -> switch former MASTER. A bad build aborts while MASTER is untouched.
   - *Acceptance test:* New VM test (`vm-router-ha-staged-upgrade`) running a live IPv4/IPv6 download across a full pair generation switch, plus a negative test with a broken BACKUP config verifying automatic abort with zero MASTER downtime.

3. **HA-native Prometheus metrics, failover timeline & Alertmanager rules** — **Size: S**
   - *Why:* [router-alerting.nix](modules/router-alerting.nix) currently has **no HA alerts** (no dual-MASTER/split-brain, peer-down, WAN-health-pinned, conntrackd-desync, Kea `partner-down`, or pair generation-drift alerts). For a pair serving as the homelab's alerting hub, silent loss of redundancy is the highest-probability failure mode. Export a textfile collector + structured transition reason log.
   - *Acceptance test:* Eval check running `promtool check rules` on generated alerts, plus assertions in `vm-router-ha-wan-health` verifying `router_ha_role`, `router_ha_wan_health_pinned`, and transition-reason metrics update on yield and recovery.

4. **WAN SLA probes & brownout-aware Multi-WAN (`router-mwan` v2)** — **Size: M**
   - *Why:* [router-mwan.nix](modules/router-mwan.nix) currently only checks binary ping reachability (`trackIp`/`failCount`). Adding FortiGate-style SLA targets (RTT, jitter, loss thresholds, hold-down hysteresis, Prometheus series) delivers value even on single-WAN pairs (ISP brownout timeline) and makes multi-WAN steering genuinely usable.
   - *Acceptance test:* VM test (`vm-router-mwan-sla`) injecting `200 ms` delay / `15%` packet loss via `tc netem` on WAN1 (link stays up), asserting traffic steers to WAN2 within bound and only returns after hold-down hysteresis.

5. **Single-active PPPoE WAN ownership in `router-ha`** — **Size: S–M**
   - *Why:* [router-pppoe.nix](modules/router-pppoe.nix) has no `router-ha` integration. Outside US cable ISPs, PPPoE on fiber/VDSL is the norm; wiring `router-ha` single-active WAN control to PPPoE broadens the project's strongest differentiator at modest cost.
   - *Acceptance test:* Multi-node VM test with a `pppoe-server` ISP node verifying single-active PPPoE, failover on MASTER power-cut with cloned MAC, and no dual-session conflict.

6. **Core `v1.0` option & JSON schema stability contract** — **Size: S–M**
   - *Why:* Releases/stability (`🟡 0.x`) is one of the few places `nix-router-optimized` clearly trails. Freezing a core tier (`router-firewall`, `router-zones`, `router-ha`, `router-kea`, `router-technitium`, `routerctl` schema v1) with automated compatibility checks unlocks external adopters without adding runtime surface.
   - *Acceptance test:* New eval check (`tests/compat-v1.nix`) locking option types/defaults and golden JSON fixtures for `routerctl --json`.

---

### 3. Reject List (Do Not Chase)

- **Browser configuration GUI:** Violates NixOS's declarative single-source-of-truth and creates an unsustainable frontend maintenance tax for a solo maintainer. Keep the dashboard read-only plus narrow operational actions.
- **Inline NGFW/UTM (TLS MITM, AV, web/app categorization, paid threat feeds):** Requires commercial feed subscriptions, breaks cert pinning/privacy, kills throughput without NP/CP ASICs, and invites high-severity CVE maintenance burden.
- **Active-Active HA:** High asymmetric-routing and conntrack complexity for zero gain on residential/SOHO uplinks where one node with nftables flowtable offload already saturates multi-gigabit links.
- **VDOMs (multi-tenant virtual firewalls):** Enterprise MSSP feature; `router-zones` already covers SOHO segmentation cleanly.
- **Failover of unit-terminated VPN/tunnel sessions & ZTNA broker:** Even FortiGate drops SSL-VPN/management sessions on failover; overlays (WireGuard, Tailscale, Pangolin) should reconnect at the overlay layer rather than adding fragile state-sync hacks.
- **Daemon-based XMLRPC config sync:** Antithetical to Nix; deploy from one flake and detect runtime generation drift via #1 instead.

---

### 4. Critique of the Other Agent's Proposal

- **Right top priority, missing the bridge primitive:** Putting readiness (#1) and standby-first upgrades (#2) first is right, but it skips **controlled handover / drain** in `router-ha`. Without an explicit, reversible step-down command, a standby-first upgrader has to hack keepalived stops or fake WAN faults to hand over.
- **#4 (Suricata security profiles attached to firewall policies) is misordered and architecturally mismatched:** [router-network-security.md](docs/router-network-security.md) explicitly scopes Suricata as a passive `af-packet` wrapper, not an inline IPS plane. Binding inspection profiles to firewall forward rules forces either `NFQUEUE` or per-zone flowtable exemptions (Linux's `nf_flow_offload_ip_hook` runs in ingress before `AF_PACKET` `ptype_all` on ingress and skips `forward` hooks completely). That is high kernel-path fragility for low homelab ROI and displaces urgently missing **HA Alertmanager rules** and **PPPoE HA**.
- **Missing alerting:** Putting sync/health state only in `routerctl` still requires a human to look; Alertmanager rules (#3 above) must land alongside #1.
- **Good call on gateway HA vs public-service HA:** Explicitly distinguishing VRRP gateway HA from single-node/preferred-node overlay ingress (Pangolin/gerbil) belongs in docs and `routerctl ha --json`, not as new active-active tunnel machinery.

---

### 5. Errors & Drift in the Current Chart's Other Columns

1. **`nix-router-optimized` — "Config sync between nodes":** `✅ not needed: both nodes build from the same expression` overstates runtime safety. A partial deploy or single-node rollback leaves the pair on **different live generations/policies**. Qualify this (or mark `🟡` until pair policy-hash parity exists).
2. **VyOS vs `nix-router-optimized` — "DHCP server HA":** Unfair double standard. VyOS is downgraded to `🟡` because it lacks *DHCPv6* server HA, while `nix-router-optimized` gets `✅` even though [router-kea.nix](modules/router-kea.nix) is **DHCPv4-only** (IPv6 relies on SLAAC/RAs). Scope the row explicitly to DHCPv4 HA (where VyOS also has failover) or note DHCPv4-only on `nix-router-optimized`.
3. **OPNsense — "DHCP server HA":** Citation mix-up. [router-ha-prior-art.md](docs/router-ha-prior-art.md#L36) cites *pfSense* forum reports of Kea upgrade instability, which `chart.md` attributes to OPNsense. OPNsense also had mature ISC DHCP HA historically; fix the attribution.
4. **OPNsense / VyOS — "IPv6 RAs across failover":** Both are `❓`, though OPNsense supports `radvd` bound to a link-local CARP VIP and VyOS supports IPv6 VRRP with transition scripts (worth verifying and updating to `🟡`).
5. **Minor drift:** `chart.md` cites `378 eval checks` vs `~380` in current state; also note in "Where it trails" that live HA pair soak time is still days old (since 2026-11-25) compared to years-old CARP/FGCP deployments.

[verdict: Fix FortiGate's DHCP WAN and DHCP server HA cells to 🟡 (and add a staged-upgrade row), then ship HA readiness + pair policy-hash parity + controlled drain, standby-first upgrades, and HA Alertmanager rules before touching Suricata policy profiles.]

</details>

<details>
<summary>Claude</summary>

# FortiGate column review and roadmap

I answered from my own knowledge of FortiOS and did not open any files. Claims I'm less sure of are marked *(verify)*.

## 1. FortiGate column, cell by cell

| Concern | Proposed cell | Change and reason |
| --- | --- | --- |
| Configuration model | ✅ GUI, CLI and REST API over one config tree; revisions; FortiManager, Terraform or Ansible for fleets | Add the API. It is an imperative config tree, not declarative. |
| Safe change and rollback | 🟡 `cfg-save revert` is CLI-only and global: changes are kept only after `execute cfg save`, otherwise reverted. GUI changes apply immediately. A second firmware partition allows boot fallback. | **The draft overstates this.** VyOS's `commit-confirm` gets ✅ because it is the normal workflow. FortiGate's revert is an opt-in global mode that most GUI users never turn on. |
| Gateway redundancy | ✅ FGCP active-passive or active-active, virtual MACs, needs identical model and firmware; also FGSP and VRRP | Add the identical-hardware requirement. Active-active only spreads security-profile traffic; plain forwarding stays on the primary *(verify on 7.x)*. |
| Two nodes sharing one DHCP-assigned WAN address | 🟡 DHCP or PPPoE client works on cluster interfaces, and the virtual MAC keeps the ISP's view stable. The DHCP/PPPoE session is not failed over; the new primary negotiates again. Nothing is documented about keeping a DHCPv6-PD prefix. | **The draft overstates this.** The IC's own fact list says HA does not fail over DHCP/PPPoE sessions. This row is where the project leads, so FortiGate should not get the same mark without proof that lease and prefix survive. |
| IPv6 RAs across failover | ❓, note: "probably stable, because link-local addresses come from the virtual MAC; not documented" | Keep ❓. Add a separate note that losing the PD prefix would renumber the LAN whatever RAs do. |
| Fail-back control | ✅ No preemption by default (uptime decides, then priority); `override enable`, `override-wait-time`, `ha-uptime-diff-margin` | Note the unusual default: without `override`, the unit with the longest uptime wins, not the highest priority. `override-wait-time` is the counterpart of `preemptDelay`. |
| Connection-state sync | ✅ session pickup: off by default; TCP by default; UDP/ICMP via `session-pickup-connectionless`; `session-pickup-delay` syncs only sessions older than 30 s; IPsec SAs sync; SSL-VPN and sessions ending on the box are lost | **The IC fact understates FortiGate here.** FGCP does sync IKE/IPsec SAs, so IPsec tunnels usually survive *(verify on 7.x)*. Mention the 30 s delay option. |
| DHCP server HA | ✅ the server runs on the primary; FGCP syncs the lease database *(verify)* | "Config-synced" alone leaves out whether leases sync. I believe they do. |
| Services that must run on one node | ✅ by design: one control plane, so the question does not really arise | Fine. Change "primary-only" to "single control plane". |
| Config sync between nodes | ✅ automatic, per-table checksums. Some settings are deliberately not synced (hostname, HA priority/override, reserved management interfaces). | Add the exclusions. That gap is exactly why the "expected per-node differences" idea in the other proposal matters. |
| Monitoring and alerting | ✅ logs, FortiView, SNMP, REST API, automation stitches (email, webhook, Slack, scripts). Disk-less models keep only memory logs. History needs FortiAnalyzer or FortiGate Cloud. No native Prometheus. | Name automation stitches; they are the alerting part. Small models are weak on history. |
| Web UI | ✅ full GUI | OK |
| Breadth | ✅ NGFW plus routing (BGP/OSPF), SD-WAN, IPsec, ZTNA, switch/AP control. IPS, web filtering, AV and app-control updates need a subscription. | Fine. Add that SSL-VPN tunnel mode is being withdrawn in 7.6.x in favour of IPsec *(verify per model)*. |
| Automated tests | ❓ vendor QA, not public | OK |
| Releases and stability promise | ✅ Lifecycle with mature and feature tags and published end-of-support dates. Note a long record of critical, actively exploited CVEs (CVE-2022-42475, CVE-2023-27997, CVE-2024-21762, CVE-2024-55591). | **The draft leaves out the security record.** A stability promise is not a security record, and readers choosing an edge device need both. |
| Who it suits | Businesses that want a supported NGFW appliance with a GUI and accept proprietary hardware, recurring subscriptions and vendor upgrade cadence | Add the cost and lock-in. |

**Rows the chart should gain:**
- **Upgrading the pair:**
  - FortiGate ✅: uninterruptible upgrade.
  - OPNsense 🟡: CARP maintenance mode, then upgrade by hand.
  - VyOS 🟡.
  - This project 🟡: one node at a time by hand. This row shows the gap this roadmap closes.
- **VPN across failover**, because FortiGate's IPsec SA sync is a real strength.

## 2. Roadmap, ranked

1. **Pair readiness: `routerctl ha --pair --json`** (S–M)
   - Report from both nodes:
     - VRRP role and priority
     - peer reachable
     - conntrackd external-cache size and last-sync age
     - Kea HA state
     - Technitium zone serials
     - WAN pin
     - deployed system generation hash
     - a `policy` fingerprint
   - Also report `ready: bool` with a list of reasons.
   - Since both nodes build from one expression, "drift" mostly means *generation skew*. Hash a per-pair shared-policy derivation (firewall, zones, Kea and VRRP config without per-node fields) instead of diffing tables.
   - *Acceptance (VM test):* a two-router test with mutations:
     - stop conntrackd on BACKUP → `ready=false, reasons=[conntrack_stale]`
     - boot BACKUP with one extra firewall rule → `policy_mismatch`
     - make the Kea partner unreachable → `kea_partner_down`
   - *Acceptance (eval check):* the JSON schema.
   - This comes first because it is the gate every later item uses.

2. **Graceful demote/promote primitive** (S)
   - `routerctl ha handover`:
     - commit conntrackd on the peer
     - lower the local priority so the peer takes over (never simply stop keepalived)
     - wait for the peer's WAN lease and IPv6 forwarding
     - fail loudly if that does not happen
   - It also suppresses preemption for N minutes.
   - *Acceptance (VM test):* a download through NAT survives the handover; a mutation that skips the conntrackd commit must fail the test.
   - The other proposal assumes this exists. It doesn't.

3. **Standby-first pair upgrades** (M)
   - Split along the integration contract: the flake ships the readiness and handover primitives plus a reference script; the homelab's fleet-deploy runs the order:
     1. deploy BACKUP
     2. readiness gate
     3. handover
     4. forwarding check
     5. deploy the former MASTER
     6. readiness gate
     7. optional hand-back
   - *Acceptance (VM test):* a new generation with a deliberately broken nftables rule on BACKUP stops the rollout after step 2; the MASTER is never touched and the download keeps running.
   - *Acceptance (live drill):* upgrade a real nixpkgs bump during a download.
   - **The mixed-generation window must be tested.** Kea HA and conntrackd across versions are the real risk, so the VM test needs a variant where the two nodes run different package versions.

4. **HA decision timeline and WAN quality metrics** (S–M)
   - One structured event stream (journald JSON plus Prometheus counters) for:
     - VRRP transitions with their reason
     - WAN probe RTT and loss
     - lease and PD events
     - the time when IPv4 and IPv6 forwarding recovered
   - `routerctl ha history`.
   - Turns drill timings like "5.7 s / 6.0 s" into things the system measures itself instead of measuring by hand.
   - *Acceptance (VM test):* take down the WAN link on MASTER; the history has `yield reason=wan_health` and a recovery timestamp; Alertmanager fires.

5. **VPN continuity across failover** (M)
   - WireGuard on the VIP with identical keys should survive almost for free. IPsec (XFRM) will not without SA sync, so document that it renegotiates and measure how long.
   - *Acceptance (VM test):* a WireGuard peer keeps a ping across a power cut of MASTER, with loss under 10 s; for IPsec, assert the tunnel comes back up within 30 s.
   - Gives the chart an honest new row.

6. **Inspection profiles attached to zones, alert-only** (M)
   - Named Suricata profiles attached to a zone pair.
   - *Acceptance (eval assertion):* a zone with a profile is excluded from the flowtable, or the build fails.
   - *Acceptance (VM test):* a test-signature flow lasting longer than the offload threshold still raises an alert. Run the same test after a failover.
   - Inline/NFQUEUE blocking comes later, behind a fail-open decision.

7. **Gateway HA versus public-service HA, documented and tested** (S)
   - Pangolin and gerbil run only on the preferred member.
   - Add a chart row and a test asserting the declared behaviour: either the service follows MASTER or it is declared preferred-node-only and alerts when that node is down.

## 3. Reject list

- **Subscription UTM** (AV, web category filtering, sandboxing, reputation feeds): there is no open equivalent of FortiGuard. Without fresh feeds it is false security.
- **TLS inspection:** it means distributing a CA to every device, breaks certificate pinning, has privacy and legal costs, and is a large maintenance surface for one maintainer.
- **Active-active load sharing:** it is impossible with one DHCP WAN address, and asymmetric state makes conntrack sync much harder. A home connection doesn't need it.
- **VDOMs:** a homelab doesn't need multi-tenancy. Zones plus netns already cover the edge cases.
- **Configuration in the GUI or a config-sync protocol:** this contradicts Nix as the single source of truth. Keep the UI read-mostly.
- **SSL-VPN:** Fortinet itself is retreating from it, and it is where Fortinet's worst CVEs came from. WireGuard and IPsec are enough.
- **Fabric, FortiLink switch/AP management, ZTNA broker:** this is vendor-ecosystem lock-in, not router function.
- **SLA steering** while only one uplink exists. router-mwan can take it up when a second link is real.
- **ASIC-offload throughput claims:** without benchmarks, don't compete on speed.

## 4. The other agent's proposal

- **The order is mostly right** (readiness first, upgrades second), but **a step is missing in between**: a tested graceful-handover primitive. Without it, "hands over in a controlled way" is an unsolved problem hidden inside item 2.
- **It doesn't address `preemptDelay` during rollout.** After the old MASTER is redeployed, it preempts back 300 s later and causes an unplanned second failover. The rollout must suppress preemption or count that failover as a planned step.
- **The mixed-generation risk is missing.** Kea HA and conntrackd across package versions is the actual failure mode of standby-first upgrades.
- **The drift fingerprint is over-scoped.** With one Nix expression, comparing generation and policy hashes is enough; diffing table contents is the FortiGate solution to a problem this project mostly doesn't have.
- **No module boundary.** Pair orchestration belongs in the homelab; the flake supplies the primitives and a reference test.
- **Item 3 includes SLA steering** that has no use on a single ISP.
- **Item 4 leaves out where Suricata gets packets** (af-packet or NFQUEUE). That choice decides whether offload bypass is even possible.
- **VPN continuity is missing**, which is FortiGate's real HA advantage.
- The Pangolin point is good and should become a chart row.

## 5. Other columns of the current chart

- **This project, "Config sync between nodes":** "not needed" overstates it. Generation skew during deploys is neither reported nor prevented. Use 🟡 or reword as "same expression; skew not yet detected" until roadmap item 1 lands.
- **This project, "Safe change and rollback":** `router-apply` and deploy-rs act per node. Say that no rollback is pair-aware.
- **OPNsense, "no automatic revert":** this is roughly wrong. Its firewall-filter API has savepoint/apply/rollback, which reverts in about 60 s unless cancelled *(verify)*. Keep 🟡 and reword.
- **OPNsense, monitoring:** 🟡 is fair, but plugins add Prometheus exporters, Telegraf, Zabbix and NetFlow/Insight. Mention plugins.
- **Typo:** "(2026-11-28). a cable pull" needs a capital A.
- **"Who it suits" / "Where it leads":** the "redundant alerting hub" is a property of the homelab, not the module set. Label it as such.

[verdict: The draft column is mostly right but too generous in three cells. Mark the shared DHCP WAN and safe change 🟡 for FortiGate, and add its CVE record. Then build pair readiness and a graceful-handover primitive first, then standby-first upgrades tested with mixed generations. Skip subscription UTM, TLS inspection and active-active.]

</details>

<details>
<summary>DeepSeek (deepseek-flash)</summary>

## 1. FortiGate column, cell by cell

- **Configuration model** — ✅ is right, but "config revisions" is weaker than it sounds: FortiOS keeps a rolling set of local revisions and you can revert, but it is not a git-like history and there is no diff/merge workflow. Keep ✅, drop the implication of parity with Nix.
- **Safe change and rollback** — ✅ but narrow it: `cfg-save revert` protects against *losing your own session* (you forgot to save), not against a bad config that you did save. It is not a general "auto-revert unless healthy" mechanism like `router-apply`. Wording: "✅ `cfg-save revert` timer guards against unsaved changes; no health-gated auto-revert."
- **Gateway redundancy** — ✅ correct. Add that FGCP is proprietary and needs matching models/firmware; that's a real constraint the draft hides.
- **Two nodes sharing one DHCP-assigned WAN address** — ✅ is defensible but the draft overstates. Fortinet's own docs say HA does **not** fail over the DHCP/PPPoE *session*; the client re-acquires on the new primary. So the lease is usually kept (same MAC via virtual MAC, same server) but there is a renewal gap. Wording: "✅ DHCP client on cluster interfaces with virtual MAC; session itself is not failed over, client re-acquires." That is materially the same guarantee this project makes, so the ✅ stands — but say why.
- **IPv6 RAs across failover** — ❓ is honest. I would not upgrade it without a source; FortiOS does support IPv6 on HA interfaces and RA, but "seamless across failover" is not something I can cite. Leave ❓.
- **Fail-back control** — ✅, but "override/priority" undersells it: FGCP has override, priority, and `ha-uptime`/`ha-priority` style knobs plus monitor-based failover. Fine as ✅.
- **Connection-state sync** — ✅ but the draft's parenthetical is the important part and should be louder: **off by default**, TCP only unless `session-pickup-connectionless`, and sessions terminated on the unit (mgmt, most VPN) don't move. This is *weaker* than this project's conntrackd FTFW default-on posture. Consider 🟡 with a note, or ✅ with an explicit "opt-in, narrower than conntrackd" caveat. I'd mark ✅ but the caveat must be in the cell.
- **DHCP server HA** — ✅, config-synced. Fine.
- **Services that must run on one node** — ✅ "primary-only by design" is true for the cluster but hides the failure mode: a service pinned to the primary is unavailable during failover unless it's session-synced. The draft's phrasing is fine; add "and unavailable during transition unless session-synced."
- **Config sync between nodes** — ✅, checksum-per-table is genuinely nice and is the single best idea to steal (see roadmap).
- **Monitoring and alerting** — ✅ but FortiAnalyzer/FortiManager are **extra licensed products**; built-in logging is local and limited. The draft says "FortiAnalyzer extra" — good, keep it, maybe strengthen to "alerting at fleet scale needs FortiAnalyzer/Manager (paid)."
- **Web UI** — ✅, no caveat needed.
- **Breadth** — ✅, but "many need subscriptions" should be "**most useful security breadth needs paid FortiGuard subscriptions**; without them IPS signatures freeze and category web filtering stops." That's a big TCO difference vs. this project.
- **Automated tests** — ❓ is right and should stay ❓, not be softened. Vendor QA is not public and not comparable to 15 multi-node VM tests with mutation checks.
- **Releases and stability promise** — ✅ but "LTS-like mature branches" is generous; FortiOS has had high-profile CVEs and rough `.x.0` releases. Wording: "✅ vendor release trains with mature branches; upgrade path is vendor-controlled, and security advisories are frequent."
- **Who it suits** — fine.

Net: the draft is broadly fair but **overstates safe-change/rollback and connection-state sync**, and **understates the subscription TCO and the proprietary lock-in**. Fix those four cells and it's honest.

## 2. Roadmap, ranked

1. **Pair-view `routerctl ha --json` with actionable drift (S/M).** Why: the single biggest operational gap is "why is the BACKUP not ready / are the two nodes actually in sync." FortiGate's per-table checksum is the model. Acceptance: extend the existing HA VM test to assert the pair view reports peer visibility, conntrackd resync freshness, Kea HA state, DNS zone serial match, and a named reason when a member is unready; add an eval check that the JSON schema is stable. Size M.
2. **Standby-first, health-gated pair upgrade (M).** Why: this is the highest-value *safety* feature and it's the one FortiGate genuinely does well (`upgrade-mode`). It also directly serves the single-maintainer risk. Acceptance: a two-node VM test where deploying a deliberately broken generation to the BACKUP fails the readiness check and the MASTER keeps serving; a second test where a good generation rolls through BACKUP→handover→MASTER with a download surviving. Size M.
3. **WAN quality timeline + decision history (S/M).** Why: the live drills already produce the data; users need to *see* why the MASTER yielded and when IPv4/IPv6 recovered. This is the observability counterpart to the HA work and is cheap because Prometheus/Vector already exist. Acceptance: a VM test that injects link loss and asserts the timeline records probe failure, yield reason, and recovery timestamps; `routerctl ha --json` exposes the last N events. Size S/M.
4. **Inspection profiles attached to zone/forward rules, alert-only first (M).** Why: Suricata wiring exists but "attach a named profile to a policy" is the FortiGate ergonomic that makes IDS usable. Must include the flowtable-bypass check the other agent flagged. Acceptance: eval check that a profile can be attached to a forward rule; VM test that flowtable-offloaded traffic is still inspected (or that offload is disabled for inspected flows); failover test that inspection survives handover. Size M.
5. **Explicit public-service HA story (S).** Why: Pangolin/gerbil on the preferred member only is a real user-visible gap; document and test it rather than pretend it's HA. Acceptance: a VM test asserting the single-active unit moves and the service is reachable after failover, plus a doc section. Size S.
6. **Config-drift fingerprint for expected per-node differences (S).** Why: without it, the pair view in (1) will cry wolf on every legitimate per-node difference (node id, priority). Acceptance: eval check that the fingerprint excludes declared per-node fields and flags an undeclared difference. Size S.
7. **Release/stability promise hardening (S).** Why: the chart honestly says 🟡 0.x. A written deprecation policy and a `routerctl version --json` with option-schema hash would let users pin. Acceptance: eval check that the schema hash changes only on breaking option changes. Size S.

I would **not** put security profiles above (1)–(3); readiness and upgrade safety are the project's differentiators and its biggest single-maintainer risk.

## 3. Reject list

- **Active-active FGCP.** Meaningless for a single residential WAN and a single public IPv4; adds complexity with no user benefit. Reject.
- **VDOMs.** Multi-tenancy for an appliance; this project's tenancy is the Nix module boundary. Reject.
- **Proprietary ASIC offload.** Not reproducible, not testable in VMs, and the project's value is software-defined reproducibility. Reject (flowtable offload already covers the practical case).
- **Paid threat-intel subscriptions / TLS inspection as a default.** TLS inspection breaks things, needs a CA users must distribute, and the subscription model is antithetical to the project. Offer hooks, not a product.
- **Full GUI configuration.** The chart already says read-mostly; keep it. A config GUI would duplicate Nix and undermine atomic rollback.
- **Vendor-style "uninterruptible upgrade" as a black box.** Adopt the *pattern* (standby-first), not a proprietary mechanism.

## 4. Critique of the other agent's proposal

- **Ranking is wrong.** It puts "HA sync status" first (good) but then "standby-first upgrades" second and "WAN quality" third — I agree with that order, but it buries the **drift fingerprint** as a sub-bullet of (1) when it's a prerequisite for (1) to be usable. Make it explicit.
- **Missing:** the **public-service HA** point is tacked on as an afterthought; it should be its own item because it's a correctness/documentation gap, not a nice-to-have.
- **Missing:** a **release/stability** item. The chart's 🟡 on releases is the weakest cell in the project's own column and nothing in the proposal addresses it.
- **Overreach in (4):** "security profiles attached to policy" is right, but "alert-only first" needs a concrete acceptance test for the flowtable-bypass concern — the proposal names the risk but doesn't specify how to prove it. Require a VM test, not just a code review.
- **(3) is right to gate SLA-based path choice on an independent uplink** — good catch; keep that constraint explicit.
- **Misordered detail:** it says "It would put readiness + standby-first upgrades first" — that matches my (1)+(2), so we agree; the disagreement is only that the fingerprint and public-service HA need to be first-class.

## 5. Other columns now wrong?

- **OPNsense "Connection-state sync ✅ pfsync, years of field use"** — still fair, but the chart should note pfsync does **not** cover offloaded flows by default either; the project's flowtable-inclusive conntrackd is a genuine differentiator and the OPNsense cell slightly overstates parity. Consider 🟡 with a note.
- **OPNsense "DHCP server HA 🟡"** — fine.
- **VyOS "DHCPv6 server not supported with HA (1.4, forum)"** — dated; verify against current VyOS before publishing, or mark ❓.
- **Nix router repos "Config sync n/a"** — fine, but "n/a" reads as "not applicable" when it means "not needed because same expression"; the project's own cell says that, so make the Nix column consistent.
- **"Automated tests 378 eval checks"** vs. the brief's "~380" — pick one number and use it everywhere.
- **"Where it trails, and the open work:"** is an empty heading in the attached chart — that's the most visible defect; fill it (it's exactly the roadmap above).

[verdict: Fix the four overstated FortiGate cells (safe-change, session sync, subscriptions, lock-in), then build pair-view HA status with a drift fingerprint, standby-first health-gated upgrades, and a WAN decision timeline before touching security profiles; reject active-active, VDOMs, ASIC offload, and subscription-gated defaults.]

</details>

<details>
<summary>Copilot</summary>

# FortiGate Column Review and Roadmap

## 1. FortiGate column corrections

| Concern | Correction |
| --- | --- |
| Configuration model | ✅ fine as drafted. |
| Safe change and rollback | ✅ fine, but note: `cfg-save revert` is a *session* safety net tied to the CLI/GUI session timing out, not an automatic health-check-driven revert like `router-apply`. Clarify wording: "auto-revert on session timeout (not health-checked)". |
| Gateway redundancy | ✅ correct. |
| Two nodes sharing one DHCP-assigned WAN address | 🟡 not ✅. DHCP/PPPoE client on cluster interfaces is supported, but Fortinet's own docs say HA does **not** fail over the DHCP/PPPoE session itself — the new primary re-negotiates. That's a materially different mechanism from this project's "no RELEASE, cloned MAC, shared identity" approach, which is explicitly designed to keep the *same* lease. Downgrade to 🟡 and say "re-acquires lease on failover; cloned MAC helps continuity but lease identity isn't preserved the way nix-router-optimized does it."
| IPv6 RAs across failover | ❓ is right — don't guess, this wasn't in the facts given. Leave as ❓. |
| Fail-back control | ✅ correct (override/priority). |
| Connection-state sync | ✅ wording should emphasize "off by default" more — this is a real gap vs. OPNsense/pfsync and this project, which sync by default. Consider 🟡: "available but opt-in; UDP/ICMP need a separate flag; sessions terminated on the unit itself never fail over." That's a meaningful asterisk, not a clean ✅.
| DHCP server HA | ✅ reasonable (config-synced), but it's a shared/replicated config, not an independent HA protocol like Kea HA hot-standby with its own state machine — note the difference in wording, not the mark.
| Services that must run on one node | ✅ fine — FGCP is active-passive at the box level so this is structurally true, good catch keeping it ✅. |
| Config sync between nodes | ✅ correct, and arguably stronger than this project's "n/a" entry — worth noting FortiGate's checksum-based drift detection is a genuine strength to borrow (see roadmap #1). |
| Monitoring and alerting | ✅ is fair for logging/FortiView, but FortiAnalyzer (the good long-term analytics/alerting) is a **separate paid product**. Mark as 🟡: "strong built-in logging; fleet-wide alerting/analytics needs FortiAnalyzer (extra)." |
| Web UI | ✅ correct, and this is a real asset — nix-router-optimized's dashboard is explicitly read-mostly, so don't undersell the gap. |
| Breadth | ✅ correct, but flag clearly that IPS/AV/web-filtering degrade without a paid subscription — the draft already notes this, keep it prominent, maybe bold it since it's a recurring cost model difference worth calling out next to the project's "no subscription" breadth. |
| Automated tests | ❓ correct — don't downgrade to ❌, Fortinet almost certainly has internal QA, it's just not public. ❓ is honest. |
| Releases and stability promise | ✅ is fair, but "LTS-like mature branches" undersells how aggressive Fortinet's CVE/patch cadence is (frequent PSIRT advisories against a closed stack). Neutral factual note, not a mark change: "frequent security patches typical of appliance vendors; faster CVE turnaround expected but not independently verifiable here."
| Who it suits | Fine, maybe add "...and is willing to pay for subscriptions and support." |

Net: two mark downgrades (two-node shared WAN address: ✅→🟡; connection-state sync: ✅→🟡), one clarifying note each on monitoring/alerting and DHCP server HA.

## 2. Roadmap — top picks, ranked

**1. Pair-aware HA status with drift detection (S/M)**
Why: FortiGate's per-table checksum view is a genuine, provable strength this project lacks — today `routerctl ha --json` is single-node. Users (and the maintainer, solo-operating a live pair) need "is my backup actually ready" without SSHing into both boxes.
Acceptance: extend `routerctl ha --json` to report peer reachability, conntrackd resync freshness (timestamp/age), Kea HA state, DNS zone serial match, and a derived `ready: bool`. Eval check that the schema is stable; VM test asserting `ready: false` when conntrackd is deliberately stopped on the peer.
Size: S–M.

**2. Standby-first rolling upgrade (M/L)**
Why: this is the single biggest operational gap vs. FortiGate's uninterruptible upgrade mode. Right now fleet-deploy has no pair awareness — a bad deploy could hit MASTER first. This directly reduces outage risk for the only production pair that exists.
Acceptance: VM test with two nodes; deploy a config to BACKUP, assert MASTER still serves traffic throughout, assert deploy aborts (and MASTER is untouched) if BACKUP fails a post-deploy health check, only then promote/deploy former MASTER.
Size: M–L (touches fleet-deploy in the homelab repo too, so cross-repo coordination).

**3. WAN health decision history/timeline (S/M)**
Why: live drills already produce great numbers (2.2s/5.7s/6.0s) but today that's observed by watching, not queried. A timeline of "why did MASTER yield" is the natural next step and reusable for post-incident review and future SLA-based steering (item 4 below becomes much easier once this exists).
Acceptance: `routerctl ha --json` (or new `routerctl wan-history`) returns a bounded ring buffer of health-check transitions with timestamps and reason codes; eval check for schema; VM test that forces a yield and asserts an entry appears.
Size: S–M.

**4. Shared-WAN-address honesty check / regression guard (S)**
Why: this is this project's flagship differentiator (explicitly called out as "where it leads"). Given FortiGate and OPNsense both reportedly regress this across upgrades, the highest-value defensive move is a mutation-checked test that would catch *this project* regressing it — not a new feature, but protecting the existing crown jewel.
Acceptance: confirm the existing HA VM tests mutation-check the no-RELEASE/cloned-MAC path specifically (not just general failover); if not, add one. This is cheap insurance with outsized payoff.
Size: S.

**5. Security profile attachment to policy, alert-only first (M)**
Why: the other agent's #4 is reasonable but should stay low priority and strictly opt-in/alert-only — Suricata wiring already exists (router-network-security), so this is "attach a named profile to a zone/rule" rather than building IDS from scratch. Real risk: flowtable offload bypassing inspection, which must be tested before shipping.
Acceptance: VM test with offload enabled, assert a specific flagged flow is still inspected (or explicitly and visibly excluded from offload); eval check that an attached profile is rejected if flowtable offload is unconditionally enabled on that zone.
Size: M.

**6. Config-sync checksum/drift fingerprint across the pair (S)**
Why: since both nodes build from the same Nix expression there's no sync protocol to build, but there's real value in *detecting* drift (e.g., one node didn't switch to the new generation, or local overrides diverged). This is the Nix-native analog of FortiGate's per-table checksums and folds naturally into item 1.
Acceptance: `routerctl` reports the active NixOS generation/store path hash per node; VM test that flags mismatch.
Size: S. (Could merge with #1 into one PR.)

**7. Documented IPv6 RA behavior under PPPoE/non-cable WAN (S)**
Why: lower priority, but the chart's own ❓ for FortiGate plus this project's strength here (virtual link-local RA) is worth hardening docs/tests beyond the cable-ISP case the live drills cover, since consumers may not all be cable.
Size: S, docs + maybe one eval check.

## 3. Reject list

- **VDOMs (virtual firewalls):** solves multi-tenant appliance consolidation; irrelevant to a single-site home/SOHO router built from one Nix expression. Zones already give logical separation.
- **Proprietary NP/CP ASIC offload:** hardware-specific, not replicable on commodity NICs (ConnectX-4 Lx / igc); flowtable offload is this project's equivalent at the right layer.
- **FortiGuard subscription-gated signature/category feeds:** adopting a paid-subscription model is antithetical to an open-source homelab project; Suricata + open rule sources are the right fit, not a vendor feed dependency.
- **GUI-driven full configuration editing:** conflicts with the "one Nix expression is the source of truth" model; a read-write GUI invites config drift the architecture is designed to prevent. Keep dashboard read-mostly.
- **FortiAnalyzer-style separate paid analytics appliance:** Prometheus/Grafana/Alertmanager already covers this for free; don't rebuild a second product.
- **SD-WAN SLA-based path steering as a near-term goal:** explicitly noted as needing an independent uplink, which the consumer topology doesn't have (single ISP). Correctly deprioritized by the other agent too — agree it's not actionable yet.

## 4. Critique of the other agent's proposal

Reasonable picks, mostly right instincts, but: (a) its ranking buries the cheapest, highest-leverage item — protecting the existing shared-WAN-address drill result via mutation-checked regression tests — under flashier new features; it should be top-2, not absent. (b) "standby-first fleet-deploy" is correctly ranked high but is sized as a simple pair-aware wrapper; in reality it spans two repos (this one + nix-clan-homelab's fleet-deploy) and needs a real post-deploy health-check contract, so it's M–L, not a quick win — flag that scope risk explicitly. (c) SD-WAN/SLA item is appropriately caveated but still listed third; given the single-uplink reality, it should be explicitly deferred/parked, not ranked. (d) The security-profile item correctly calls out flowtable-offload bypass risk — good catch, keep it, but it undersells that this should ship alert-only with an explicit opt-in default, not just "test failover behaviour" as an afterthought. (e) The "gateway HA vs. public-service HA differ" point is good and should be folded into the HA status work (item 1/6) as a reported field, not a separate initiative.

## 5. Other chart columns — anything now wrong?

- OPNsense "Two nodes sharing one DHCP-assigned WAN address" and "DHCP server HA" 🟡 marks look fine and consistent with cited forum reports; no change needed.
- VyOS row is sparse (several ❓/🟡) — nothing in the new facts touches VyOS, leave as-is.
- Nix router repos (§3) column: unchanged, no new evidence provided.
- The "Where it leads" prose should add one sentence acknowledging FortiGate's config-sync checksum/drift detection and standby-first upgrade mode as genuinely ahead-of-this-project capabilities, to keep the comparison honest given the new column.

[verdict: ship the pair-aware HA status + drift/readiness view (`routerctl ha --json` extended) first — it's the cheapest FortiGate-inspired capability, directly reuses existing data sources (conntrackd, Kea HA, DNS serials), and is the prerequisite for both the standby-first upgrade and the "gateway vs. service HA" distinction the other agent raised; pair it with a mutation-checked regression test protecting the existing no-RELEASE/cloned-MAC WAN-sharing behavior, since that's the project's actual crown jewel and currently the most FortiGate/OPNsense-fragile area by their own docs.]

</details>

<details>
<summary>OpenCode (big-pickle, enrichment seat)</summary>

## 1. FortiGate column, cell by cell

The draft is broadly right, but it overstates safe change, session sync, DHCP server HA, monitoring and breadth, and understates IPv6 RAs. It also needs a provenance note: every ✅ in this column is vendor-documented, not independently tested like the project's live drills.

| Concern | Draft | Correction |
| --- | --- | --- |
| Configuration model | ✅ GUI + CLI, revisions | Keep ✅. Say "monolithic config tree; local revisions; not declarative or git-native." |
| Safe change and rollback | ✅ `cfg-save revert` | **🟡.** `cfg-save revert` protects against losing management access in a session (default 600 s); it is not whole-config rollback. A bad saved config syncs to both nodes, and revisions are manual restores. Firmware A/B is separate. |
| Gateway redundancy | ✅ FGCP | Keep ✅. A-P/A-A with virtual MACs; proprietary, not VRRP. |
| Shared DHCP WAN | ✅ | Keep ✅, but add: PPPoE is A-P only; the DHCP/PPPoE *session* is not failed over, it re-establishes. The address is retained by the virtual MAC. |
| IPv6 RAs | ❓ | Likely **✅**, not absent: FortiOS has per-interface IPv6 RA and FGCP moves the virtual MAC. Keep ❓ only as "not sourced" and say so; don't let it read as ❌. |
| Fail-back control | ✅ override/priority | Keep ✅. Add "no `preemptDelay` equivalent; override-off is how preempt is suppressed." |
| Connection-state sync | ✅ session pickup | **🟡.** Off by default; TCP only; UDP/ICMP need `session-pickup-connectionless`; locally terminated sessions (management, most VPN) never move; no flowtable-offload analogue. This is the biggest overstatement. |
| DHCP server HA | ✅ config-synced | **🟡.** Server config syncs, but there is no Kea-style lease-backup/HA state machine; a takeover restarts the server and clients may renew. No load-balancing peer. |
| Services on one node | ✅ primary-only | **🟡/✅.** "Primary-only by design" is false in active-active. The cluster is one logical device, with features unsupported in HA and per-unit/reserved-management exceptions. It is not a typed ownership model. |
| Config sync | ✅ automatic/checksums | Keep ✅, but "most config; selective sync; some per-unit settings do not sync; checksums expose drift." |
| Monitoring and alerting | ✅ logs/FortiView | **🟡.** Logs and FortiView are visibility, not alerting. Real alerting needs FortiAnalyzer/FortiManager, SNMP/syslog, or automation stitches; local retention is limited. |
| Web UI | ✅ full GUI | Keep ✅. Add "full configuration GUI; not comparable to the read-mostly dashboard." |
| Breadth | ✅ NGFW | **🟡.** Breadth is subscription-gated: without UTP/Enterprise, IPS signatures go stale, web categories stop, app control is limited, FortiGuard updates stop. Base firewall, SD-WAN, VPN and VDOM remain. |
| Automated tests | ❓ | Keep ❓; wording "vendor QA exists but is not public." |
| Releases and stability | ✅ vendor trains | Keep ✅ but "support contracts, no formal LTS; upgrade path is branch-dependent." **Add** the genuine strength: uninterruptible HA firmware upgrade, secondaries first, primary last. |
| Who it suits | ✅ | Keep ✅; add "with subscription and support budget; wants GUI/vendor, not git/declarative." |

Add a column footnote: FortiGate ✅ means "vendor-documented", not "proven in this project's drills." Otherwise the legend lies.

## 2. Roadmap

**1. Partition and split-brain guard — M/L.** A two-node VRRP pair with one shared WAN and DHCP can dual-master if the heartbeat/sync path fails; both would offer DHCP and fight over the WAN MAC. Standby-first rollouts widen that window. FortiGate has heartbeat/split-brain handling; this project has none. *Test:* two-node VM, drop the VRRP/conntrack path while both nodes are healthy; assert exactly one WAN owner, or both enter a documented safe mode (WAN down, DHCP suppressed) and alert; restore and assert clean re-election. Mutation check removes the guard and reproduces dual ownership.

**2. Pair readiness and drift view — M.** Extend `routerctl ha --json` to a pair view with typed readiness: peer visible, conntrackd counters/freshness, Kea HA state, DNS zone serial lag, WAN health, why a member is unready. Add `routerctl ha --wait-ready` as the contract for automation. *Test:* VM test injects four faults (stop conntrackd; stop Kea; roll a zone serial back; break WAN), asserts `ready_to_take_over: false` with a reason per subsystem and nonzero `--wait-ready`; eval-check the schema and docs.

**3. Standby-first pair rollout — M/L.** Deploy the BACKUP, verify it can take over, hand over deliberately, verify forwarding externally, then deploy the former MASTER. This mirrors FortiGate's upgrade ordering with Nix generations. *Test:* VM test where the standby fails readiness (Kea stopped): no handover, MASTER still forwards. On success: handover, packet check, deploy former MASTER. A failed post-switch check must auto-roll-back the standby and quarantine it, not merely stop. Include a reboot/canary boot, not just `switch`.

**4. WAN decision timeline and quality metrics — M.** Users need to know whether a failover was ISP, probe, lease, or PD related. Export latency/jitter/loss, link state, lease and /56 events, and the yield reason to Prometheus and a bounded local timeline. Do not build SLA steering while there is one uplink. *Test:* netem/link-flap VM test produces the timeline and metrics; assert IPv4/IPv6 recovery events; eval-check metric names.

**5. Inspection profiles attached to policy — L.** Named Suricata profiles per zone/forward rule, alert-only first, and an invariant that a flowtable-offloaded path cannot silently bypass inspection. *Test:* eval check profile attachment; VM test a signature matches a flow that would otherwise be offloaded; assert no offload or actual inspection; repeat after failover. Document fail-open versus fail-closed, because Suricata flow state does not sync.

**6. Service HA classification — S.** Every enabled service declares gateway-HA, single-active, or none; `routerctl` reports it. Pangolin/gerbil are the concrete example: public-service HA is not gateway HA. *Test:* eval check every service has a class; VM test Pangolin runs only on the preferred member.

**7. Fault-injection and degraded-mode matrix — M.** A suite for kill conntrackd, stop Kea, break DNS replication, cut heartbeat, pull WAN, reboot standby; each asserts data-plane behaviour and recovery, with mutation checks. This is what makes the other six credible.

## 3. Reject list

- **VDOMs / multi-tenancy:** no SOHO need; zones and modules already cover separation.
- **Active-active HA:** complexity without a second uplink; A-P VRRP is right.
- **Appliance/ASIC hardware and throughput chasing:** out of scope; don't imply the software router matches NP/CP offload without benchmarks.
- **Full browser configuration GUI:** conflicts with declarative Nix; the read-mostly dashboard is the correct boundary.
- **Paid feeds, TLS interception, category filtering:** privacy and PKI liability; keep DNS blocklists and alert-only IDS.
- **FortiAnalyzer/FortiView clone:** Prometheus/Grafana/Alertmanager already fit the fleet.
- **Monolithic config sync:** both nodes already build from one expression; don't replicate config.
- **Proprietary session sync:** conntrackd is enough.
- **Vendor-style LTS promise:** keep the honest 0.x stability policy.
- **In-place "uninterruptible" NixOS upgrade:** not possible; standby-first is the honest analogue.

## 4. Critique of the other agent's proposal

The four items are the right feature list, and readiness plus standby-first are correctly at the top *of that list*. But:

- **It omits split-brain, which belongs above readiness.** A pair view that shows both nodes healthy while both are MASTER is not safe.
- **"Fingerprint the shared policy" is the wrong primitive.** Both nodes build from the same Nix expression, so config drift is not the usual failure; runtime state, secrets, per-node overlays and rollout phase are. Use a typed allowlist of expected per-node fields (priority, WAN MAC, node name) plus toplevel/closure-hash parity. A whole-policy hash either hides real drift or alarms during an intentional standby-first mismatch.
- **Peer access is unspecified.** Don't add a daemon; use a restricted SSH command or a read-only authenticated endpoint, degrade gracefully, and never expose secrets or leases.
- **"Synced" is not binary.** Define conntrackd freshness (counters, table age), Kea HA state, and DNS serial lag. Technitium returns HTTP 200 on errors, so check `.status`.
- **Standby-first is underspecified.** "A failed readiness check stops the rollout" is not enough: auto-roll-back and quarantine the half-switched standby, hold preempt, handle kernel/firmware reboots, and verify forwarding from an external probe.
- **Item 4 is not a small add.** The offload-versus-inspection invariant and fail-open/closed choice after failover are design decisions; Suricata state does not sync. It is L, not S.
- **The Pangolin point is documentation and inventory, not a feature.** Fold it into readiness as a per-service ownership class rather than ranking it separately.

## 5. Other columns now wrong

- **Provenance:** the FortiGate ✅s are vendor claims; add the footnote and do not reuse "proven."
- **OPNsense shared DHCP WAN:** "reported to break across upgrades" is the least-sourced claim in a chart that uses ❓ liberally; cite an issue or soften it. **OPNsense config sync ✅ XMLRPC** also overstates: XMLRPC does not sync every setting; make it 🟡 or footnote it.
- **OPNsense/VyOS IPv6 RAs ❓:** radvd/CARP and VyOS VRRP+RA likely support this; research before leaving it unknown.
- **VyOS DHCP HA:** the note cites 1.4/forum; re-check the current LTS, or it will go stale.
- **Project counts:** 378 → ~380 eval checks, v0.11.0. "Breadth ✅" is module count, not depth. The monitoring cell includes homelab deployment facts; label them as such.
- **The closing "Where it trails" section is empty/truncated.** Adding a column without updating the lead/trail prose and the legend leaves the document internally inconsistent. Also add a hardware-offload/throughput note or row: FortiGate's ASIC is a real advantage, and with no benchmarks the chart must not imply parity.

[verdict: build the split-brain guard first, then the pair readiness/drift view and standby-first rollout; add FortiGate with 🟡 on safe change, session sync, DHCP server HA, monitoring and breadth, plus a vendor-documentation footnote.]

</details>

