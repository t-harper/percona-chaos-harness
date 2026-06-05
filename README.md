# Percona Server Chaos Engineering Training Harness

A self-contained lab that throws junior DBAs into five realistic **Percona Server for
MySQL** outages, lets them reproduce each failure on demand, and teaches them to
diagnose it with **Percona-native** instrumentation (extended slow log,
`INFORMATION_SCHEMA.INNODB_METRICS`, `performance_schema`, the Percona Thread Pool
status counters, Percona Toolkit) — then fix the root cause.

Everything runs in **rootless Podman**. No Oracle MySQL Community/Enterprise images,
no MySQL Enterprise-only features, nothing installed on the host.

```
┌─────────────────────────────────────────────────────────────────────┐
│ ./harness.sh start 1   →  stand up scenario 1 (waits for Percona)    │
│ ./harness.sh attack 1  →  unleash the failure workload              │
│ ./harness.sh connect 1 →  mysql root shell to investigate           │
│ ./harness.sh solve 1   →  read the post-mortem once you give up     │
│ ./harness.sh stop 1    →  tear it down + purge volumes              │
└─────────────────────────────────────────────────────────────────────┘
```

## The scenarios

| # | Name | Engine theme | What breaks | Key diagnostic |
|---|------|--------------|-------------|----------------|
| 1 | **MDL Poison Pill** | Metadata locking | A slow transaction + a queued `ALTER` freeze every query on the table | `performance_schema.metadata_locks`, `sys.schema_table_lock_waits`, extended slow log |
| 2 | **Undo Log / HLL Explosion** | InnoDB MVCC & purge | One idle `REPEATABLE READ` transaction stalls purge; History List Length skyrockets | `INFORMATION_SCHEMA.INNODB_METRICS` (`trx_rseg_history_len`), `SHOW ENGINE INNODB STATUS` |
| 3 | **Thread Pool Stall vs AHI latch** | Percona Thread Pool + Adaptive Hash Index | 2 000 point-selects starve an undersized pool and contend on AHI rw-latches | `SHOW GLOBAL STATUS LIKE 'Threadpool%'`, INNODB STATUS `SEMAPHORES` |
| 4 | **MTS Replica dependency starvation** | Parallel replication (WRITESET) | One giant `DELETE` becomes a dependency barrier; 15 of 16 workers idle, replica lags | `pt-heartbeat`, `replication_applier_status_by_worker`, `SHOW REPLICA STATUS` |
| 5 | **OOM Killer connection spike** | Memory sizing under cgroup limits | 2 500 heavy connections blow a 2 GiB container limit; the kernel OOM-kills mysqld | `podman inspect .OOMKilled` / exit 137, cgroup `memory.events`, the memory-footprint audit |

Each scenario lives under `scenarios/0N_*/` and is fully described in its own
`SOLUTION.md` (printed by `./harness.sh solve N`).

## Requirements

- **Rootless Podman** (developed on 5.8.2) + **`podman-compose`** (1.5.0) *or* `podman compose`.
- **cgroup v2 with the `memory` controller delegated** to your user — required for
  scenario 5's hard memory limit to be enforced. Check:
  ```bash
  podman info --format '{{.Host.CgroupsVersion}}'        # want: v2
  cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers
  # the list must contain 'memory'
  ```
- Outbound network access on first run (pulls `percona/percona-server:8.0` and builds
  the AlmaLinux-based client image once; both are then cached).
- A few GiB of free disk for images and volumes.

No host packages are required (the `mysql` client, `sysbench`, and Percona Toolkit all
live inside containers).

## Quick start

```bash
./harness.sh start 1      # first run also builds the client image (a few minutes)
./harness.sh attack 1     # in one terminal — kicks off the failure
./harness.sh connect 1    # in another — investigate live
#   …diagnose…
./harness.sh solve 1      # the worked answer
./harness.sh stop 1       # clean up (removes containers AND volumes)
./harness.sh status       # see what's running across all scenarios
```

Run scenarios one at a time. Each is an isolated podman-compose **project**
(`pc-chaos-0N`) with pinned container names (`pc-chaos-0N-db`, `pc-chaos-0N-client`;
scenario 4 adds `pc-chaos-04-primary` / `pc-chaos-04-replica`).

## How it is wired

- **`harness.sh`** — the CLI. Validates input, guards that a scenario is running
  before `attack`/`connect`, owns the `mysqladmin ping` readiness loop (compose
  `depends_on` is start-order only, not health-gated), and purges volumes on `stop`.
- **`lib/common.sh`** — the single source of truth: the scenario→{dir, project,
  container, creds} map, logging helpers, and `PERCONA_IMAGE` / `DB_PASS` tunables.
- **`client/Containerfile`** — one reusable load + diagnostics image (Percona client,
  sysbench, Percona Toolkit, python3), run as a persistent `sleep infinity` service and
  driven via `podman exec`.
- **`scenarios/0N_*/`** — per-scenario `compose.yml`, `my.cnf` (mounted over
  `/etc/my.cnf`), first-boot `init/*.sql`, `attack.sh`, and `SOLUTION.md`.

### Choosing the Percona version

The server version is centralized in one variable. To try the latest LTS:

```bash
PERCONA_IMAGE=percona/percona-server:8.4 ./harness.sh start 4
```

⚠️ **Scenario 4 caveat:** MySQL/Percona **8.4 removed**
`binlog_transaction_dependency_tracking`; its `primary.cnf` sets that variable and will
be rejected on 8.4. On 8.4, WRITESET dependency tracking is the unconditional default —
remove the line if you switch. Scenarios 1–3 and 5 run unchanged on 8.0 or 8.4.

## Notes on fidelity to the original brief

This harness was built from a written specification that contained several
Percona/MySQL technical inaccuracies (e.g. an `innodb_metrics` variable that doesn't
exist, `INFORMATION_SCHEMA.THREAD_POOL_*` tables that are Oracle Enterprise-only and
absent from Percona, a buffer-pool size that won't boot inside the target memory limit,
and a `dmesg`-based OOM check that a rootless user can't run on RHEL-family hosts). Each
scenario was corrected so it actually reproduces, and **every deviation from the brief is
documented in that scenario's `SOLUTION.md`** under "Deviations from the brief," so the
correct Percona behavior is what gets taught.

## Cleaning up

`./harness.sh stop N` removes scenario N's containers and named volumes. The pulled
Percona image and the built client image remain cached; remove them manually if you want
a pristine host:

```bash
podman image rm localhost/pc-chaos-01_client percona/percona-server:8.0   # names may vary
```
