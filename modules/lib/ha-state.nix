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
  - `partition-guard`: atomic single-line `"1"` written by `notifyMasterScript`
    when `services.router-ha.partitionGuard` detects the peer is still MASTER
    over the out-of-band link; cleared automatically once VRRP adverts resume
    or the peer is no longer MASTER.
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
    conntrackLastSync = "${runtimeDir}/conntrack-last-sync";
    handoverUntil = "${runtimeDir}/handover-until";
    handoverYieldUntil = "${runtimeDir}/handover-yield-until";
    partitionGuard = "${runtimeDir}/partition-guard";
  };

  pairConfigFile = "/etc/router-ha/pair.json";
}
