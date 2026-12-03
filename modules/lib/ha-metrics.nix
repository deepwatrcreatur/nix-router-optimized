/**
  Canonical HA observability identifiers: Prometheus metric names, journald
  structured-event syslog tag, and HA alert names shared across
  `modules/router-ha.nix`, `modules/router-alerting.nix`, and
  `pkgs/router-diag/routerctl.py`.

  Import with `import ./lib/ha-metrics.nix`.

  # Metric catalog

  - `vrrpRole`: `router_ha_vrrp_role{role}` — `1` for current VRRP role, `0` otherwise.
  - `dualMaster`: `router_ha_dual_master` — `1` when both local and peer report MASTER.
  - `peerReachable`: `router_ha_peer_reachable` — `1` when out-of-band `pairStatus` peer responds, `0` otherwise.
  - `wanPinned`: `router_ha_wan_pinned` — `1` when WAN health check has pinned priority low.
  - `conntrackSyncAgeSeconds`: `router_ha_conntrack_sync_age_seconds` — age in seconds of the last conntrackd sync.
  - `keaPartnerDown`: `router_ha_kea_partner_down` — `1` when Kea HA is in `partner-down` state.
  - `partitionGuardActive`: `router_ha_partition_guard_active` — `1` when split-brain partition guard is latched.
  - `vrrpTransitionsTotal`: `router_ha_vrrp_transitions_total{role,reason}` — total VRRP role transitions.
  - `vrrpLastTransitionTimestampSeconds`: `router_ha_vrrp_last_transition_timestamp_seconds{role,reason}` — Unix timestamp of last VRRP transition.
  - `wanProbeRttSeconds`: `router_ha_wan_probe_rtt_seconds{target,family}` — latest WAN probe RTT in seconds.
  - `wanProbeLossRatio`: `router_ha_wan_probe_loss_ratio{target,family}` — latest WAN probe loss (`0` = reply, `1` = loss).
  - `wanLeaseTimestampSeconds`: `router_ha_wan_lease_timestamp_seconds{family}` — Unix timestamp of last acquired WAN lease/PD.
  - `wanPdPrefixCount`: `router_ha_wan_pd_prefix_count` — number of delegated IPv6 prefixes on WAN.
  - `forwardingRecoveredTimestampSeconds`: `router_ha_forwarding_recovered_timestamp_seconds{family}` — Unix timestamp when per-family forwarding recovered after promotion.
  - `forwardingRecoveryDurationSeconds`: `router_ha_forwarding_recovery_duration_seconds{family}` — seconds from MASTER promotion to per-family forwarding recovery.
  - `preferredNodeServiceUp`: `router_ha_preferred_node_service_up{service,preferred_node}` — `1` when a `preferred-node-only` service is active on its preferred node, `0` when the node is down or the unit is inactive.
*/
{
  eventSyslogTag = "router-ha-event";

  metrics = {
    vrrpRole = "router_ha_vrrp_role";
    dualMaster = "router_ha_dual_master";
    peerReachable = "router_ha_peer_reachable";
    wanPinned = "router_ha_wan_pinned";
    conntrackSyncAgeSeconds = "router_ha_conntrack_sync_age_seconds";
    keaPartnerDown = "router_ha_kea_partner_down";
    partitionGuardActive = "router_ha_partition_guard_active";
    vrrpTransitionsTotal = "router_ha_vrrp_transitions_total";
    vrrpLastTransitionTimestampSeconds = "router_ha_vrrp_last_transition_timestamp_seconds";
    wanProbeRttSeconds = "router_ha_wan_probe_rtt_seconds";
    wanProbeLossRatio = "router_ha_wan_probe_loss_ratio";
    wanLeaseTimestampSeconds = "router_ha_wan_lease_timestamp_seconds";
    wanPdPrefixCount = "router_ha_wan_pd_prefix_count";
    forwardingRecoveredTimestampSeconds = "router_ha_forwarding_recovered_timestamp_seconds";
    forwardingRecoveryDurationSeconds = "router_ha_forwarding_recovery_duration_seconds";
    preferredNodeServiceUp = "router_ha_preferred_node_service_up";
  };

  alerts = {
    dualMaster = "RouterHaDualMaster";
    peerDown = "RouterHaPeerDown";
    wanPinned = "RouterHaWanPinned";
    conntrackSyncStale = "RouterHaConntrackSyncStale";
    keaPartnerDown = "RouterHaKeaPartnerDown";
    partitionGuardActive = "RouterHaPartitionGuardActive";
    preferredNodeServiceUnavailable = "RouterHaPreferredNodeServiceUnavailable";
  };
}
