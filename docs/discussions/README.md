# Router Discussions

This directory contains deliberative transcripts on complex architectural or protocol-related problems.

| ID | Title | Date | Status |
|----|-------|------|--------|
| [01](./01-ipv6-vpn-redirection.md) | IPv6 VPN Redirection & Dynamic Prefix Handling | 2026-05-02 | Closed |
| [02](./02-ipv6-redirection-standards-vs-pragmatism.md) | Standards vs. Pragmatism in IPv6 Redirection | 2026-05-02 | Closed |
| [03](./03-router-backup-standby-and-shared-wan.md) | Router-Backup Standby and Shared-WAN Failure Mode | 2026-05-09 | Closed |
| [04](./04-router-security-zones-recovery-review.md) | Recovered Security/Zones Work Review | 2026-05-09 | Closed |
| [05](./05-router-bgp-support-boundary.md) | Whether BGP Should Be a Supported Flake Option | 2026-05-16 | Closed |
| [06](./06-recent-work-code-review-and-refactor-boundary.md) | Recent Work Code Review and Refactor Boundary | 2026-05-17 | Closed |
| [07](./07-styx46-incorporation-boundary.md) | Whether `styx46` Should Enter the Flake Boundary | 2026-05-18 | Closed |
| [08](./08-styx46-incorporation-strategy-and-project-identity.md) | Best Incorporation Strategy for `styx46`-Style Functionality | 2026-05-18 | Closed |
| [09](./09-declarative-clat-design-review-and-first-slice-boundary.md) | Declarative CLAT Design Review and First-Slice Boundary | 2026-05-18 | Closed |
| [10](./10-clat-first-slice-lessons-cleanup-and-refinement.md) | CLAT First-Slice Lessons, Cleanup, and Refinement | 2026-05-20 | Closed |
| [11](./11-phpipam-vs-repo-native-host-inventory.md) | Whether `phpIPAM` Should Organize IP-to-Host Inventory | 2026-05-19 | Closed |
| [12](./12-phpipam-borrowing-vs-repo-native-inventory-browser.md) | Borrowing from `phpIPAM` for Router Dashboard Inventory Browsing | 2026-05-21 | Closed |
| [13](./13-ipv6-reliance-in-an-upgraded-homelan.md) | Whether an Upgraded Homelan Should Lean More on IPv6 | 2026-05-23 | Closed |
| [14](./14-lock-kernel-modules-for-router-vms.md) | Whether Router VMs Should Lock Kernel Module Loading | 2026-05-24 | Closed |
| [15](./15-ndp-proxy-tool-inclusion-boundary.md) | Whether to Add `ndppd`, `ndpresponder`, `ndproxy`, and `ndp-proxy-go` as Flake Options | 2026-05-29 | Closed |
| [16](./16-openbsd-ansible-router-comparison-and-borrowing-boundary.md) | What Can `nix-router-optimized` Borrow from `francis-io/OpenBSD-Ansible-Router`? | 2026-06-08 | Closed |
| [17](./17-bgp-router-id-guidance-for-ipv6-native-ha.md) | How Should `nix-router-optimized` Recommend BGP Router IDs for IPv6-Native HA Deployments? | 2026-06-13 | Closed |
| [18](./18-router-ha-lab-backend-and-scope.md) | What Should Be the First Safe HA Lab Backend for `nix-router-optimized`? | 2026-07-18 | Closed |
| [19](./19-dhcpv6-ula-rfc9686-and-option108-464xlat-strategy.md) | DHCPv6 Host Registration, ULA (RFC 9686), and DHCP Option 108 / 464XLAT Strategy | 2026-08-16 | Closed |
| [20](./20-critique-synthesis-and-framework-roadmap.md) | External Architectural Critique Synthesis, Positioning, and Maturation Roadmap | 2026-09-16 | Closed |
| [21](./21-ecosystem-plan-review.md) | Review of the Ecosystem Research and Improvement Plan | 2026-11-19 | Closed |
| [22](./22-vyos-parity-plan-review.md) | Review of the VyOS Feature Parity Plan | 2026-11-20 | Closed |
| [23](./23-clan-inventory-integration.md) | Clan Integration Through Clan's Inventory, and What Would Attract Users | 2026-11-25 | Closed |
| [24](./24-fortigate-comparison-and-roadmap.md) | FortiGate in the Comparison, and a Roadmap From It | 2026-11-30 | Closed |


## Methodology

These discussions are conducted using a multi-agent deliberation protocol:
1.  **DeepSeek**: Focuses on protocol-level traps and network engineering realities.
2.  **Gemini**: Focuses on user-centric use cases (e.g., travel routers) and high-level UX.
3.  **GitHub Copilot**: Focuses on developer experience and integration patterns.
4.  **Codex**: Focuses on the low-level implementation details (nftables, systemd-networkd, kernel hooks).

Results from these discussions are used to generate declarative work items in `docs/work-items/`.
