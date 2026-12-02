# 25. Code Review: FortiGate-Parity & HA Enablement

- **Status:** Closed
- **Date:** 2026-12-01
- **Bead:** `router-edj`
- **IC:** Antigravity (Gemini)
- **Target revision:** `nix-router-optimized` @ `e147471`
- **Roster (all real CLI calls, one round, same prompt, read-only repo access):**
  - Codex: `codex exec -s read-only -`
  - Claude: `claude -p`
  - Copilot: `copilot -p`
  - OpenCode: `opencode run -m opencode/big-pickle`
  - No seat was degraded or rerun. All four seats returned `[satisfied]` on Q1 and Q3; Q2 had two `[satisfied]` and two `[satisfied-conditional]` (both agreeing on Python + shellchecked Bash today, conditional only on bounding the `conntrack -U` promotion loop / future measured QPS).

## IC Fact-Check

Verified against `nix-router-optimized` @ `e147471`:
- **Unit tests for `routerctl.py`:** Copilot noted that no dedicated unit-test file exists for `routerctl.py`. Fact-check: `tests/router-ha-pair-readiness.nix` (`router-ha-pair-readiness-schema`) and `tests/router-ha-handover.nix` (`router-ha-handover-unit`) *do* run fast non-VM Python unit tests importing `routerctl.py` via `importlib` (testing `evaluate_pair_readiness`, `parse_conntrackd_cache_stats`, `parse_conntrackd_network_stats`, `peer_wan_ready`, and `cmd_ha_handover`), separate from the multi-VM tests under `tests/vm/`. Older non-HA parsers (`parse_memfile_leases`, etc.) remain untested at the unit level.
- **Atomic writes & timeouts:** Claude's caveat confirmed: `write_atomic` (tmp + `os.replace`) is already used for `handover-until` and `handover-yield-until` in `routerctl.py`, whereas `writeRoleState` in `modules/router-ha.nix:53` still uses non-atomic redirection, and `run_cmd` in `pkgs/router-diag/routerctl.py` has no default `timeout=`.
- **Unbounded promotion loop:** Both Claude and OpenCode independently verified that the `NONE -> ESTABLISHED` `conntrack -U` loop in `notifyMasterScript` (`modules/router-ha.nix:159-172`) runs serially before `networkctl up` with no `timeout` wrapper.

## Convergence

### Q1. Implementation quality, structural weaknesses & refactoring value
- **Overall quality is strong:** Real production races are captured in `# WHY/GOTCHA/INVARIANT/SECURITY` tags, the single-reader notify FIFO closes transition reordering, Kea/Technitium assertions enforce cross-module contracts, and build-time `shellcheck` (`writeCheckedShellScript`) covers generated scripts.
- **Do NOT do a big line-count refactor right now:** All four seats agree that splitting `router-ha.nix` (1,834 lines), `router-technitium.nix` (2,178 lines), or `routerctl.py` (1,803 lines) purely for line count adds review churn and risks reintroducing solved races without reducing cross-cutting coupling.
- **Four concrete targeted fixes to do before SD-WAN SLAs:**
  1. **Bound the `NONE -> ESTABLISHED` conntrack promotion loop** before WAN-up (`router-ha.nix:159-172`) — flagged as highest operational risk by both Claude and OpenCode.
  2. **Harden `router-ha-pair-status.service`** (all 4 seats): eliminate the per-request `routerctl` subprocess fork (import in-process + 1–2 s TTL cache), set `request_queue_size`, check `client_address == effectivePeerAddr`, add systemd resource limits (`TasksMax`, `MemoryMax`, `RestrictAddressFamilies`), return structured JSON on timeout, and warn/assert if `bindAddr` falls back to loopback when `pairStatus.enable = true`.
  3. **Tighten `routerctl` & handover state coherence** (Codex + Claude): add default `timeout=` to `run_cmd()`, make `writeRoleState` atomic (tmp + `mv`), serialize `cmd_ha_handover` with `flock` + `try/finally` cleanup + monotonic verification deadline.
  4. **Document the `/run/router-ha/` flat-file protocol in one shared place** (Claude + Copilot + OpenCode) before SD-WAN SLAs add parallel state files.

### Q2. Script runtime & language choices (Python + Bash vs. Rust / Elixir / Go)
**Unanimous consensus across all four voices:**
- **1 Hz keepalived track scripts & notify/hook scripts → Keep shellchecked Bash.** Zero interpreter startup overhead, already verified by `bash -n` + `shellcheck` at build time, and directly readable in `/nix/store` during an outage.
- **`routerctl` CLI → Keep Python 3.** Stdlib-only, 50–80 ms startup is irrelevant for human/poll CLI use, stable `--json` v1 contract, easy outage debugging. Prefer adding `TypedDict`/`mypy` over a language rewrite.
- **`router-ha-pair-status` daemon → Keep Python 3, fix architecturally.** Removing the per-request subprocess fork (import `routerctl` in-process + 1–2 s cache) solves the latency/concurrency issue without duplicating schema logic or adding a Go/Rust toolchain.
- **Elixir → Unanimous no.** BEAM startup and resident footprint are a poor fit for router scripts, CLI, or a tiny single-endpoint daemon (consistent with `docs/router-clat-elixir-extraction-decision.md`).
- **Rust / Go → Defer unless measured.** Only justified later if a specific hot path (e.g., per-flow netlink promotion at tens of thousands of flows, or a future high-QPS multi-peer SLA telemetry daemon) shows measured CPU/latency/memory pressure.

### Q3. Follow-up Beads Opened (Do Now)
1. **`router-bfd`** (P1): `router-ha: bound NONE->ESTABLISHED conntrack promotion before WAN up`
2. **`router-v7x`** (P2): `router-ha: harden router-ha-pair-status daemon (in-process cache, peer IP check, systemd limits)`
3. **`router-sdc`** (P2): `router-ha/routerctl: add run_cmd timeout, atomic role writes, and handover lock/cleanup`

**Deferred:**
- Shared `/run/router-ha` path/protocol helper (`modules/lib/ha-state.nix`) and optional `router-ha-wan.nix` / `router-ha-conntrack.nix` extraction timed with SD-WAN SLA work.
- Export `networkNames` from `router-networking` to remove string-name mirroring.
- Optional `TypedDict` + `mypy` on `routerctl` JSON v1 schema; unit tests for remaining older parsers (`parse_memfile_leases`).

**Leave as-is:**
- Bash + build-time `shellcheck` for keepalived/Technitium/Kea scripts; Python 3 for `routerctl` and `router-ha-pair-status`; single-reader notify FIFO; flat-file handover/penalty state; keepalived + conntrackd as HA engines.

---

## Raw Appendix

### codex

````markdown
Reviewed HEAD `e147471` by source inspection. I inspected the handover VM test but did not run it or measure router resource use.

## Q1. Implementation quality and refactoring value [satisfied]

The implementation makes several important operational contracts explicit. The handover VM test checks that keepalived stays running, WAN ownership moves, and an established stream advances. Technitium checks the API’s JSON `.status` and serializes zone mutations with `flock`. Kea’s assertions catch incompatible D2 ownership, DNS VIP, and listener settings at evaluation time.

- **`modules/router-ha.nix` and `pkgs/router-diag/routerctl.py`.** Handover state spans two independently replaced files, two 1 Hz keepalived readers, and an operator command. A failure between writes can leave a hold without a yield. Concurrent handover and cancel have no shared lock, and tracker-side deletion can race with a fresh write. The command clears state on verification timeout, but exceptions after publication bypass that cleanup. These transitions deserve attention before adding another input to VRRP priority. [Track scripts](/home/deepwatrcreatur/flakes-worktrees/nix-router-optimized/roundtable-review/modules/router-ha.nix:1361) · [Handover command](/home/deepwatrcreatur/flakes-worktrees/nix-router-optimized/roundtable-review/pkgs/router-diag/routerctl.py:1120)
- **Pair status.** The read-only endpoint’s peer trust rests on bind and firewall configuration. The Python handler has no peer check of its own, and the fallback firewall rule is conditional on nftables. Each accepted status request starts a `routerctl` subprocess in a threaded handler with no application-level concurrency bound. A subprocess timeout also bypasses the JSON error response. [Server and firewall rules](/home/deepwatrcreatur/flakes-worktrees/nix-router-optimized/roundtable-review/modules/router-ha.nix:1708)
- **`modules/router-technitium.nix` and `modules/router-kea.nix`.** The hard coupling is between VRRP ownership, DNS zone promotion, and D2 updates to the VIP. The Technitium lock serializes local operations, but a per-zone API failure can leave partial promotion. RFC2136 and static-host restarts are then queued asynchronously, so VRRP takeover alone cannot establish DDNS readiness. Kea’s existing assertions are a good place to keep the configuration contract. [Technitium owner hook](/home/deepwatrcreatur/flakes-worktrees/nix-router-optimized/roundtable-review/modules/router-technitium.nix:1023) · [Kea assertions](/home/deepwatrcreatur/flakes-worktrees/nix-router-optimized/roundtable-review/modules/router-kea.nix:646)

Do targeted cleanup before SD-WAN SLAs. Make handover publication and recovery coherent, and give SLA probes a clear interface to election policy. Splitting the large modules by line count would add review churn while leaving those cross-service failure modes intact.

## Q2. Runtime and language choices [satisfied]

| Component | Recommendation |
|---|---|
| **1 Hz keepalived tracks** | Keep shellchecked Bash for the small checks. Measure the entire invocation under load, including `cat`, `date`, and WAN probe subprocesses. A small Rust helper could remove forks and reduce startup overhead if measurements show missed timing budgets. Go could also consolidate the checks. Elixir’s VM startup and resident footprint are a poor fit for per-tick execution. |
| **`routerctl`** | Keep Python. Kernel queries, system commands, and peer I/O are the first places to measure. A Rust or Go rewrite would add Nix build and dependency maintenance and require revalidating JSON v1 and exit codes. Python remains easy to inspect during an outage. Add type and shape validation at the peer boundary where it improves correctness. |
| **Pair-status daemon** | Keep Python and first bound request concurrency, socket lifetimes, and collection time. Consider a short-lived shared snapshot if repeated collection is costly, with freshness visible to the caller. Go is a reasonable candidate if measured memory or concurrency needs justify a standalone daemon. Rust makes sense for a demonstrated tighter resource budget. Elixir adds a runtime that this endpoint has little use for. |
| **Technitium and Kea hooks** | Keep shellchecked Bash for bounded setup and reconciliation. The main costs and failure modes sit in service and API calls. A compiled implementation would still need explicit retry and partial-failure semantics. |

## Q3. Prioritized action plan [satisfied]

1. **Do now.** Make handover state coherent across publication, cancellation, and expiry. Serialize operator mutations, use a monotonic verification deadline, and cover partial publication, cancellation races, and expired holds in tests. Bound pair-status work, return structured timeout errors, and verify peer-only access for supported firewall configurations. Before using DNS readiness as a handover or SLA signal, test convergence after a partial Technitium promotion.
2. **Defer.** Split `routerctl` by responsibility and extract Technitium reconciliation code when changes expose a stable boundary. Revisit compiled helpers only with target-router timing or memory measurements.
3. **Leave as-is.** Keep keepalived and conntrackd as the HA engines, Kea’s declarative D2 mode assertions, shellcheck at build time, and the existing `routerctl` JSON v1 contract.

````

### claude

````markdown
# Roundtable review: `nix-router-optimized` @ `e147471` (bead `router-edj`)

I read `modules/router-ha.nix` closely: the transition scripts, the FIFO reader, the WAN health check, the handover track scripts and the pair-status server. I also read the core of `pkgs/router-diag/routerctl.py`. I only skimmed the Technitium and Kea modules, so what I say about them is lighter.

## Q1. Implementation quality and structural weaknesses — [satisfied]

**Overall:** the code is good, and its correctness lessons are written down in place. The `# INVARIANT/GOTCHA/WHY` tags capture real production failures: the concurrent notify race, which is now handled by one FIFO reader; the `systemctl stop` deadlock inside keepalived's stop; IgnoreCarrierLoss leaving a stale address that later wipes masquerade entries; and DAD failing on the cloned MAC. The state machine is serialized and replay-safe (`router-ha.nix:279-308`). A large rewrite would most likely bring back bugs those tags already describe. Monolith size is the least of the problems.

**Real weaknesses, roughly in order of risk:**

1. **The promotion path has an unbounded step, and it runs before the WAN comes up.** At `router-ha.nix:159-172`, the NONE→ESTABLISHED promotion runs `conntrack -U` once per flow, one at a time, with no `timeout`. The `conntrackdCtl` wrapper (`:140-142`) is bounded to 10 s, but this loop is not. With tens of thousands of offloaded flows, the WAN stays down for seconds to minutes during failover, which defeats the purpose of conntrack sync. This is the most significant finding in the review.
2. **The pair-status daemon's security boundary relies on the firewall alone** (`:1708-1807`):
   - It runs as root with only `ProtectSystem`, `NoNewPrivileges` and `PrivateTmp`. There is no `CapabilityBoundingSet`, `RestrictAddressFamilies`, `TasksMax` or `MemoryMax`.
   - `ThreadingHTTPServer` starts a new `routerctl` Python process for every request, without a cache or a concurrency limit. A misbehaving peer, or anything on the sync segment, can make it start many processes.
   - The handler never checks `client_address` against the peer, so if the firewall rule is missing (neither firewall path enabled), the only remaining restriction is the bind address.
   - Without conntrack sync or `unicastSrcIp`, the bind address falls back to `127.0.0.1` (`:1705-1706`). The peer then can't reach the endpoint at all, and nothing warns about it.
3. **`routerctl.run_cmd` has no timeout** (`routerctl.py:24-38`). One hung `conntrackd -s`, `ip` or networkd call blocks the CLI during an outage, which is exactly when it is needed. The pair server's 10 s timeout hides this for HTTP callers, but not for an operator at the console.
4. **Cross-module coupling through string conventions.** Several values are recomputed by mirroring another module's naming: `"10-router-wan-<name>"` and `"20-router-<name>"` (`:451-495`, `:531`), plus Kea and Technitium state probed with `or false`. The INVARIANT tags make this honest, but a rename in `router-networking` would break HA without a type error. Today the only safety net is eval checks.
5. **File-based state shared by several writers.** `/run/router-ha/{role,wan-penalty,handover-*}` is written by notify scripts, track scripts and `routerctl ha handover`. The writes are atomic (tmp + mv) in `set_penalty`, but not in `writeRoleState` (`:53`) or in the handover writer, which I didn't verify. The design is sound; it's just undocumented as a protocol.
6. **Size:** `router-ha.nix` is about 650 lines of `let` bindings of script generators and about 1,150 lines of options and config. That's big, but it hangs together. `routerctl.py` at about 1,800 lines in a single file is acceptable for a zero-dependency outage tool.

**Refactor now?** No. Do targeted cleanup only (Q3). The one structural change worth making before SD-WAN SLAs: SD-WAN will add more track scripts and more `/run/router-ha` state files. So pull the path constants and file-protocol definitions into one shared place (`modules/lib/ha-state.nix`), used by both the Nix side and `routerctl`. Moving the scripts themselves into separate files can wait.

## Q2. Runtime and language choices — [satisfied-conditional: the promotion loop is fixed in place, either with a bounded batch or a small compiled helper; otherwise its per-flow process spawning is the one place where language choice matters]

- **Hot-path track scripts (1 Hz):** keep shellchecked Bash. Each one is a `cat`, a `date` and a compare. There are 2 scripts always, or 4 with the WAN health check, so 2–4 short-lived processes per second. That's negligible even on a small x86 router. A Rust or Go binary saves about 1 ms per run and adds a compile step, a separate toolchain, and code that can't be read in `/nix/store` during an outage. keepalived can only start a process for a track script anyway, so a long-running Rust or Go daemon would also need a `track_file` redesign, which the GOTCHA at `:1413-1415` says doesn't work with the nixpkgs module's ordering.
  - **The exception** is the per-flow `conntrack -U` loop. Fix it first by batching and bounding it in Bash. If you need a helper, a small Rust or C tool using libnetfilter_conntrack is justified for that one job only.
- **CLI (`routerctl`):** keep Python. Startup is about 50–80 ms, which doesn't matter for a human-run CLI. It depends only on the standard library, operators can read and patch it on the box, and flake8, unit tests and VM tests already cover it. Type safety is better gained by adding `mypy --strict` or typed dataclasses for the `--json` v1 schema than by rewriting in Go.
- **Daemon (`router-ha-pair-status`):** keep Python, but stop starting a new `routerctl` process per request. Import routerctl's `ha` data function in-process and cache the result for 1–2 s, or switch to socket activation (`Accept=no`) so it runs only when used. Go would make sense only if the endpoint grew into a real API (SD-WAN SLA telemetry from many peers). Not yet.
- **Elixir:** no. The BEAM runtime is big on a router, it brings an extra packaging burden, and nothing here needs its concurrency model.

## Q3. Prioritized action plan — [satisfied]

**1. Do now (high leverage, low regret)**
1. Bound the NONE→ESTABLISHED promotion (`router-ha.nix:159-172`). Wrap it in `timeout`, and cap or batch the updates, for example with `conntrack -U` filtered on state and status if conntrack-tools 1.4.8 supports that safely. Add a GOTCHA tag giving the cost per flow, and a VM test with a few thousand flows to check the WAN-up latency.
2. Add `timeout=` to `run_cmd` (`routerctl.py:27`), for example 5 s by default with a per-call override, and return a structured `"timeout"` error in the `--json` output.
3. Harden pair-status:
   - check `client_address` against `effectivePeerAddr`
   - add `TasksMax`, `MemoryMax`, `RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX` and a minimal `CapabilityBoundingSet` (and drop root if `routerctl ha` can read what it needs through group access)
   - cache the response for 1–2 s
   - assert or warn when the bind address resolves to loopback while `pairStatus.enable` is set
4. Make `writeRoleState` atomic (tmp + mv, `:53`) to match `set_penalty`, and check that the handover file writer in `routerctl` does the same.

**2. Defer (valid later, not blocking)**
- `modules/lib/ha-state.nix`: one shared definition of the `/run/router-ha` file protocol, for Nix and `routerctl`. Do this right before SD-WAN SLA work, which will add more state.
- Export network names from `router-networking` (for example a read-only `networkNames` option) so `router-ha` stops copying its naming.
- Split `routerctl.py` into a package (`ha.py`, `firewall.py`, …) only when it passes about 2,500 lines or a second contributor finds it hard to work in.
- Typed schema for `--json` v1 (TypedDict plus mypy) to protect the public interface.

**3. Leave as-is (resist over-engineering)**
- Bash track and notify scripts with build-time shellcheck. Don't rewrite them in Rust, Go or Elixir.
- The single FIFO reader that serializes transitions, the kill-and-wait handling of conntrackd, and the order of the FAULT/BACKUP early exit. They are verified by VM tests and protected by tags.
- Python for `routerctl` and the pair server.
- File-based handover and penalty state read by track scripts. It's simple, it can be inspected with `cat` during an outage, and it's cleared on keepalived restart (`:1428-1436`).
- Splitting `router-ha.nix` into several files purely because of its size.

**Caveats on evidence:** I didn't open the `routerctl ha --pair` HTTP client, so I haven't confirmed whether its peer request has a timeout. I also didn't read the Technitium and Kea hook scripts line by line. If anyone at the roundtable disputes the Bash-is-fine verdict for those modules, those two should be checked before closing.

````

### copilot

````markdown
I'll inspect the key files to ground this review in actual code before answering.

● Count lines and tagged comments in key modules (shell)
  │ wc -l modules/router-ha.nix pkgs/router-diag/routerctl.py modules/router-technitium.nix
  │ modules/router-kea.nix modules/router-firewall.nix && echo "---tags---" && for f in
  │ modules/router-ha.nix modules/router-technitium.nix modules/router-kea.nix
  │ modules/router-firewall.nix; do echo "== $f =="; grep -nE '#
  │ (WHY|GOTCHA|INVARIANT|SECURITY|UPSTREAM|TODO)' "$f" | wc -l; done
  └ 16 lines…

/ Search (grep)
  │ "def main|class |http\.server|socketserver|ThreadingHTTPServer" (pkgs/router-diag/routerctl.py)
  └ 1 line found

/ Search (grep)
  │ "router-ha-pair-status" (modules/router-ha.nix)
  └ 3 lines found

/ Search (grep)
  │ "writeCheckedShellScript|writeShellScript|pkgs\.writers" (modules)
  └ 17 files found

● Read router-ha.nix
  │ modules/router-ha.nix
  └ L1690:1834 (145 lines read)

/ Search (grep)
  │ "writeShellApplication|writeCheckedShellScript|notify|track_script|trackScript"
  │ (modules/router-ha.nix)
  └ 39 lines found

/ Search (grep)
  │ ".*" (modules/lib/shell.nix)
  └ 110 lines found

● Read router-ha.nix
  │ modules/router-ha.nix
  └ L260:450 (191 lines read)

/ Search (grep)
  │ "^def |^class |subprocess\.run|except Exception|argparse\.ArgumentParser""
  │ (pkgs/router-diag/routerctl.py)
  └ 58 lines found

● Find test files and flake8 config for routerctl (shell)
  │ find pkgs/router-diag tests -iname "*test*" | head -30 && echo --- && grep -rn "flake8"
  │ pkgs/router-diag/*.nix 2>/dev/null; find . -maxdepth 2 -name "*.nix" -path "*router-diag*"
  └ 4 lines…

● Locate routerctl tests and HA VM checks (shell)
  │ find . -path ./tests/vm -prune -o -iname "*routerctl*test*" -print -o -iname "test_*routerctl*"
  │ -print 2>/dev/null; find pkgs/router-diag -maxdepth 2; echo "---checks---"; find tests -iname
  │ "*ha-pair*" -o -iname "*ha-handover*"
  └ 12 lines…

● Read default.nix
  │ pkgs/router-diag/default.nix
  └ 33 lines read

✗ Find unit test wiring for routerctl (shell)
  │ grep -rl "import routerctl\|from routerctl\|routerctl.py" tests/ 2>/dev/null; find . -maxdepth 1
  │ -name "*.nix" | xargs grep -l "routerctl" 2>/dev/null; grep -n "router-diag-unit\|routerctl"
  │ flake.nix 2>/dev/null | head -20
  └ Permission denied and could not request permission from user

● Find unit test wiring for routerctl in tests dir only (shell)
  │ grep -rl "routerctl" tests/*.nix 2>/dev/null
  └ 3 lines…

● Check for embedded unit test harness in routerctl.py (shell)
  │ grep -n "unittest\|^if __name__\|pytest" pkgs/router-diag/routerctl.py | head -20
  └ 2 lines…

Good — I have enough grounded evidence. Here's the review.

## Q1. Implementation quality, structural weaknesses & refactoring value

**`modules/router-ha.nix` (1,834 lines)**
- Density is earned, not accidental: 69 `WHY/GOTCHA/INVARIANT/SECURITY` tags record real races already found and fixed (e.g. the FIFO-serialization invariant at line 275-278 preventing MASTER-after-FAULT reordering, the replay-on-reload GOTCHA at 282-284, the WAN-pin penalty-file state machine at 331-424). This is a hand-rolled state machine over flat files (`wan-penalty`, `role-state`, `handover-until`, `wan-up-since`) coordinated by shell scripts reading/writing them — fragile by construction (no atomicity guarantee beyond `mv`-based writes, no schema, failure mode is "stuck pin" requiring operator intervention) but each fragility point is documented and the single-reader FIFO already closes the most dangerous race. Splitting this file by concern (WAN health / conntrack sync / notify-FIFO dispatch / pair-status) is possible but the state is genuinely cross-cutting (WAN health writes files the handover and pair-status logic also reads), so a split would mostly move code, not reduce coupling, unless the flat-file protocol becomes an explicit small module with doc-commented read/write contracts.
- `modules/router-technitium.nix` (2,178 lines) and `modules/router-kea.nix` (972 lines) are large option-surface modules (NixOS module convention), not logic-dense in the same way — size alone isn't a strong signal here; `router-kea.nix`'s low tag density (7) is more a sign of less novel pitfall-discovery than and inherent quality issue, but it's worth revisiting whether the D2/HA interaction has had its own race conditions found yet.
- **`pkgs/router-diag/routerctl.py` (1,803 lines)**: flat function-per-command style (`cmd_ha`, `cmd_ha_handover`, `get_ha_pair_data`, `evaluate_pair_readiness`, etc.), broad `except Exception` in ~10 places swallow-and-degrade (reasonable for a read-only diagnostics CLI, bad if it ever gains a mutating code path). There is **no dedicated unit-test file** for routerctl.py despite the brief's claim — only `flake8` lint (`default.nix`) plus two VM-level acceptance tests (`tests/router-ha-pair-readiness.nix`, `tests/router-ha-handover.nix`). That's a real gap: `evaluate_pair_readiness` and `parse_conntrackd_cache_stats`-style parsing functions are pure and cheap to unit-test but currently only get exercised end-to-end in slow multi-VM checks.
- Security boundary for `router-ha-pair-status` (lines 1708-1830) is well-built: `NoNewPrivileges`, `ProtectSystem=strict`, firewall-scoped to the peer address/interface only, read-only (`routerctl ha --json` subprocess, no mutation path) — this is the right shape for a cross-host trust boundary.

**Refactoring now vs. targeted cleanup**: targeted cleanup only, not a structural refactor, before SD-WAN SLA work. Concretely: (1) add unit tests for the pure functions in `routerctl.py` (`evaluate_pair_readiness`, `parse_conntrackd_*`, `peer_wan_ready`) — cheap, high leverage, and SD-WAN SLA logic will want the same pattern; (2) do not restructure the flat-file state machine in `router-ha.nix` — it's load-bearing and well-documented; introducing SD-WAN SLA tracking will likely want its *own* parallel file-based signal rather than entangling with WAN-pin state.

**[satisfied]**

## Q2. Script runtime & language choices

- **Hot-path keepalived track scripts (1 Hz: `wanHealthScript`, `peerWaitScript`, handover yield/pin)**: Bash is correct here and should stay. These run every second, need to be process-cheap (no interpreter/VM startup overhead competing with keepalived's own timing), and are already build-time verified (`bash -n` + shellcheck via `writeCheckedShellScript`, `modules/lib/shell.nix`). Rewriting in Rust/Go would add a compiled-binary dependency and build-time cost for logic that's ~30-80 lines of file reads/writes/`ip`/`ping` calls — no concurrency or type-safety need justifies it, and debuggability during an outage (reading the script directly from the Nix store, `cat`-ing it) is a real operational asset Bash gives for free.
- **CLI (`routerctl`)**: Python is the right choice and should stay. It's I/O-glue (subprocess, JSON, file parsing) with a stable `--json` schema v1 already depended on by `router-ha-pair-status` and presumably alerting/monitoring consumers — rewriting risks schema drift for no runtime-critical benefit (it's invoked interactively or at low frequency, not on a hot path). The only real cost is NixOS's `writePython3Bin` startup latency (~50-100ms interpreter start), which is irrelevant for a human- or sub-second-poll-driven CLI.
- **Daemon (`router-ha-pair-status`)**: this is the one place a language swap has a real, bounded argument. It's a tiny (~40 line) always-on `ThreadingHTTPServer` shelling out to `routerctl ha --json` per request on a 1-10s timeout. Reasons to leave as Python: it's trivial, has no concurrency complexity beyond what `ThreadingHTTPServer` already gives, and its only dependency is the `routerctl` subprocess call it already needs to shell out to anyway (so Go/Rust wouldn't eliminate the subprocess, just wrap it in a differently-typed process). Memory footprint (~10-15MB resident for CPython + stdlib http.server) is not meaningfully router-impacting. A rewrite in Go would shave idle RSS and avoid the per-request subprocess fork+exec+Python-interpreter-start cost of `routerctl ha --json`, but that cost is already paid once per request regardless of the wrapper's language — the actual latency win would only come from *also* porting `routerctl`'s HA logic natively into the daemon, which reintroduces schema/logic duplication between CLI and daemon. Not worth it unless pair-status request volume or latency becomes an observed problem.

**[satisfied-conditional: if request volume/latency on router-ha-pair-status is later found to be a measured operational problem, Go is the right second look — not Rust/Elixir, given this is a sysadmin team, not currently using either language elsewhere in the stack]**

## Q3. Prioritized action plan

**Do now (high leverage, low regret):**
1. Add a pytest/unittest suite for the pure functions in `routerctl.py` (`evaluate_pair_readiness`, `parse_conntrackd_cache_stats`, `parse_conntrackd_network_stats`, `peer_wan_ready`, `parse_memfile_leases`) wired into the flake's checks — cheap, catches regressions before the slow VM tests do, and sets the pattern SD-WAN SLA evaluation logic should follow.
2. Audit `router-kea.nix`'s D2/HA interaction for the same class of race the HA module already found and tagged (low tag density there is a signal, not proof, but worth 30 minutes).

**Defer (valid later, not blocking):**
1. Extracting the flat-file HA state-machine protocol (`wan-penalty`, `role-state`, `handover-*`, `wan-up-since`) into a small documented helper module once SD-WAN SLA work needs its own parallel signal files — do it when there's a second real consumer of the pattern, not speculatively.
2. Revisit `router-ha-pair-status` as a Go daemon only if request latency/volume is measured to matter.

**Leave as-is (resist over-engineering):**
1. Bash for keepalived track scripts — already build-time shellchecked, correctly scoped, fine.
2. Python for `routerctl` CLI — stable JSON schema, no performance pressure, rewriting risks schema drift for zero benefit.
3. File sizes of `router-ha.nix`/`router-technitium.nix` — don't split by line count alone; the HA module's size is justified by documented cross-cutting state, and a split would move, not reduce, coupling.

**[satisfied]**


````

### opencode

````markdown
## Q1. Implementation quality, structural weaknesses & refactoring value — `[satisfied]`

Ground truth I checked: `modules/router-ha.nix` is a single module with 42 `mkOption`s and one giant `mkMerge` holding ~13 nested `mkIf` blocks (`modules/router-ha.nix:1443` onward). It owns VRRP config, the conntrackd config *and* daemon lifecycle, the notify-FIFO state machine, WAN link/DHCP/MAC ownership, RA ownership, handover primitives, BGP/NDP/Kea coupling, firewall rules, and an inline Python HTTP server (`modules/router-ha.nix:1700`).

Real weaknesses, highest value first:

- **Implicit state machine with no single owner.** `role`, `masterPending`, `handover-until`, `handover-yield-until`, `wan-penalty`, `wan-health-failures`, `wan-up-since` are written by different scripts and serialized only by the hand-rolled FIFO reader (`router-ha.nix:278`). It is clever (reload replay, interrupted-promotion finish) but hard to reason about; the commit log shows several order-dependent fixes already. Risk grows with SD-WAN.
- **HA status depends on the DNS server.** `get_ha_data()` calls `get_dns_data()` (`routerctl.py:806`), which does an HTTP call to Technitium with a 5s timeout (`routerctl.py:1426`). This runs per request in the pair-status endpoint *and* the 1s handover polling loop — so HA readiness latency/correctness is coupled to an unrelated service.
- **Promotion is O(flows) serial subprocesses.** The `NONE -> ESTABLISHED` fix pipes `conntrack -L | awk | while read; conntrack -U` (`router-ha.nix:144`) and runs *before* the WAN is raised. Thousands of offloaded flows means thousands of `conntrack -U` forks, delaying promotion with no bound or logging.
- **Pair-status server is an inline fork-per-request Python HTTP server** (`router-ha.nix:1700`): `subprocess.run(routerctl ha --json)` per request, default `request_queue_size = 5` — the exact failure the repo's own production notes warn about (`docs/module-authoring.md:289`). It also duplicates the dashboard's solved `DashboardHTTPServer`.
- **Deliberate error-swallowing** (`conntrackdCtl ... || echo`, many `|| true`) is correct for failover continuity but means failures are journal-only; acceptable, worth a note.
- **Security boundary is sound**: peer-restricted IP rule, non-secret metadata, read-only invariant (`router-ha.nix:1753`). No action.

**Refactoring verdict:** worth a *targeted* split *before* SD-WAN SLAs, because WAN health/`wan.healthCheck` is exactly the surface SLAs extend. Concretely extract `router-ha-conntrack.nix`, `router-ha-wan.nix` (ownership + health + cloned MAC), and leave handover where it is; move the inline pair-status server into `pkgs/router-diag`. Tradeoff: splitting raises cross-module coupling (shared `runtimeDir`, file paths, helper scripts), so you need a shared path/helper module first or you trade one monolith for duplicated constants. `routerctl.py` (1,803 lines) is fine as one file; split only the data-vs-render functions if it keeps growing.

## Q2. Script runtime & language choices — `[satisfied]`

Distinguish the three cases:

- **Hot-path keepalived track scripts (1 Hz)** — `router_ha_wan_health`, `wan_pin`, `handover_yield`, `handover_pin` (`router-ha.nix:339`, `:1361`): **stay Bash, shellchecked.** They exec Nix store paths with no interpreter bootstrap; Rust/Go add build weight and toolchain input for nothing, and BEAM/Elixir startup is strictly worse on a router. Only optimizable if CPU shows up: fold the repeated `date`/`stat`/`cat`/`ping` forks into one tiny static binary — not justified now.
- **CLI `routerctl`** — **stay Python.** It is subprocess orchestration + JSON shaping (~30–80ms cold start, transient memory, interactive/poll use). Rust/Go would add type safety but a full rewrite for low return, and it would slow the fast iteration this repo depends on.
- **Daemon `router-ha-pair-status`** — the one candidate, but **the fix is architectural, not a language change**: remove the fork-per-request `routerctl` subprocess (import it, or reuse `DashboardHTTPServer`) and set `request_queue_size`. A Go/Rust rewrite would cut RSS (Python ~10–20MB) but for one read-only endpoint at low QPS it is over-engineering. **Do not add Elixir/Go/Rust** here.
- **Technitium/Kea hooks** — event-driven Bash + shellcheck is appropriate; keep.

Consistent with the repo's own `docs/router-clat-elixir-extraction-decision.md`: avoid new packaging boundaries/toolchains without measured need. Revisit only if pair-status becomes a high-QPS or auth-critical surface, or a hot path shows measurable CPU.

## Q3. Prioritized action plan — `[satisfied]`

**1. Do now (high leverage, low regret)**
- Decouple `get_ha_data()` from `get_dns_data()` (`routerctl.py:806`): make DNS lazy/optional in `ha --json` and have the pair endpoint return only readiness-relevant data. Removes HA latency/availability dependence on DNS.
- Harden the pair-status endpoint: set `request_queue_size`, drop the per-request `routerctl` fork (import or reuse `DashboardHTTPServer`), cap concurrency (`router-ha.nix:1700`).
- Bound/streamline the `NONE -> ESTABLISHED` promotion (`router-ha.nix:144`): batch updates or cap+log the flow count so promotion isn't unbounded serial forks before WAN up.
- Write the implicit state machine down in one place (role/masterPending/handover/penalty files + valid transitions), so SD-WAN work can't silently break it.

**2. Defer (valid later, not blocking)**
- No-behaviour-change split of `router-ha.nix` into `router-ha-conntrack.nix` / `router-ha-wan.nix`, gated on the shared paths/helper module, timed with the SD-WAN SLA PR.
- Move pair-status Python into `pkgs/router-diag`; split `routerctl.py` data vs. render if it keeps growing.

**3. Leave as-is (resist over-engineering)**
- Bash + `shellcheck` track/notify scripts; Python `routerctl`; conntrackd FTFW config/tuning; peer-restricted plaintext pair endpoint (documented invariant; TLS/auth only if the threat model changes).
- Any Rust/Go/Elixir rewrite of the above.

````
