/**
  Shared `/run/router-ha` runtime state paths and flat-file protocol constants
  used by `modules/router-ha.nix` and verified against `pkgs/router-diag/routerctl.py`.

  Import with `import ./lib/ha-state.nix`.

  # Runtime flat-file protocol

  All transient HA state lives under `/run/router-ha` (`tmpfs`, recreated on boot):

  - `role`: atomic single-line `"master"` or `"backup"` written by keepalived
    notify transitions (`writeRoleState`, tmp + `mv`). Read by `routerctl ha`.
  - `master-pending`: transient marker held while `notifyMasterScript` is
    promoting WAN/conntrack; removed when promotion finishes or demotes.
  - `notify.fifo`: FIFO created by keepalived and drained serially by
    `router-ha-notify-reader.service` so transitions cannot reorder.
  - `wan-penalty`: atomic single-line `"0"` or `"1"` written by the WAN health
    check; keepalived's track script lowers VRRP priority when `"1"`.
  - `conntrack-last-sync`: epoch timestamp of the last confirmed conntrackd sync.
  - `handover-until`: atomic epoch deadline written by `routerctl ha handover`
    (under `handover.lock`) while waiting for the peer to take MASTER.
  - `handover-yield-until`: atomic epoch deadline written alongside
    `handover-until` so the local track script yields VRRP priority.
  - `partition-guard`: atomic single-line `"pending"` or `"latched"` written by
    `notifyMasterScript` / `router_ha_partition_guard` when
    `services.router-ha.partitionGuard` detects the peer is still MASTER over
    the out-of-band link; cleared automatically once VRRP adverts resume or the
    peer is no longer MASTER.
  - `wan-yield-reason`: atomic single-line reason (`wan_ipv4_loss`,
    `wan_ipv6_loss`, `wan_health_loss`, `wan_gateway_unreachable`) written when
    the WAN health check pins priority low.
  - `wan-probe.json`: latest per-target WAN probe RTT/loss snapshot written by
    the WAN health check.
  - `recovery.json`: latest per-family (`ipv4`/`ipv6`) lease, PD, and
    forwarding-recovered timestamps written after MASTER promotion.
  - `transitions.json`: cumulative VRRP transition counters and last-transition
    timestamps keyed by `role` and `reason`.
  - `peer-services.json`: cached peer HA service classification inventory saved
    from the last reachable `pairStatus` poll so preferred-node-only services
    declared only on the peer are still reported unavailable after peer failure.
  - `/var/lib/router-ha/fenced` (`fenceFile`, persistent, not under
    `/run`): the abort fence marker written by `routerctl ha fence` and
    removed by `unfence`. While it exists keepalived does not start and the
    `router_ha_fence` track script holds a running keepalived in FAULT.
  - `/etc/router-ha/pair.json`: static pair metadata (`peer_address`,
    `pair_status_port`, etc.) rendered at activation time and read by
    `routerctl ha --pair`.
*/
let
  runtimeDir = "/run/router-ha";
in
{
  inherit runtimeDir;

  files = {
    role = "${runtimeDir}/role";
    masterPending = "${runtimeDir}/master-pending";
    notifyFifo = "${runtimeDir}/notify.fifo";
    wanPenalty = "${runtimeDir}/wan-penalty";
    wanYieldReason = "${runtimeDir}/wan-yield-reason";
    wanProbeJson = "${runtimeDir}/wan-probe.json";
    recoveryJson = "${runtimeDir}/recovery.json";
    transitionsJson = "${runtimeDir}/transitions.json";
    peerServicesJson = "${runtimeDir}/peer-services.json";
    conntrackLastSync = "${runtimeDir}/conntrack-last-sync";
    handoverUntil = "${runtimeDir}/handover-until";
    handoverYieldUntil = "${runtimeDir}/handover-yield-until";
    partitionGuard = "${runtimeDir}/partition-guard";
  };

  # SECURITY: persistent on purpose, so a fenced node stays out across reboots.
  fenceFile = "/var/lib/router-ha/fenced";

  pairConfigFile = "/etc/router-ha/pair.json";
}
