# Scenario 5 — The OOM Killer Connection Spike · Post-mortem

**Symptom:** under a burst of traffic the whole database **vanishes** — the container
exits, connections drop, and there is no clean shutdown in the error log (the last lines
just stop). It "works fine" at idle and at moderate load.

## Root cause

MySQL's memory budget is **global buffers + (per-connection buffers × connections)**. The
per-connection buffers (`sort_buffer_size`, `join_buffer_size`, read buffers, plus
in-memory temp tables) are allocated **on demand** when a query actually sorts/joins —
they're invisible at idle.

This server was configured to **over-commit**:

```
innodb_buffer_pool_size                       = 768 MB
max_connections                               = 4000
sort_buffer_size + join_buffer_size           = 16 MB  per connection (when sorting/joining)

worst-case  = 768MB + 4000 × 16MB  ≈  62 GB     ← far beyond the 2 GiB container limit
```

The attack opened ~2500 connections that each ran a heavy **unindexed** `JOIN` +
`GROUP BY` + `ORDER BY`, so each one simultaneously grabbed a `join_buffer`, a
`sort_buffer`, and a temp table. Resident memory shot past the container's hard **2 GiB**
cgroup limit. With **no swap** to fall back on, the kernel's **cgroup OOM killer** picked
the biggest task in the cgroup — `mysqld` (PID 1 of the container) — and `SIGKILL`ed it.
The container died with exit code **137** (= 128 + signal 9).

This is a **capacity-planning / configuration** failure, not a bug: the configured
maximum footprint exceeded physical containment.

## Diagnosis (rootless-friendly)

> The brief said "review `dmesg`." On this host that **doesn't work**: rootless users
> can't read the kernel ring buffer (`kernel.dmesg_restrict = 1` on RHEL 9), and you have
> no host root. Use the container/cgroup signals instead.

### 1. Confirm it was an OOM kill, not a crash
```bash
podman inspect pc-chaos-05-db --format 'exit={{.State.ExitCode}} oomkilled={{.State.OOMKilled}}'
# → exit=137 ...
```
**Exit code 137** (= 128 + SIGKILL 9) is the definitive signature: `mysqld` was *killed*,
not shut down. Corroborate with the error log, which ends **abruptly** with no graceful
shutdown lines:
```bash
podman logs --tail 8 pc-chaos-05-db    # last line is mid-operation; no "Shutdown complete"
```
A genuine bug/crash would instead leave a different exit code plus a stack trace /
assertion in the log.

> **Rootless cgroup-v2 caveat (this host):** `.State.OOMKilled` is **racy** — for the
> *same* OOM it reads `true` on some runs and `false` on others, because conmon does not
> always observe the cgroup OOM event before podman tears the cgroup down. Likewise
> `podman events --filter event=oom` often does **not** fire (you see `container died`
> instead). **Trust exit 137**, not `OOMKilled`.

### 2. Catch it live (the reliable live signal)
While the spike runs, resident memory pins to the ceiling right before the container dies
— which is exactly what `./harness.sh attack 5` prints (`mem.current=2047MB / 2048MB`):
```bash
watch -n0.5 'podman exec pc-chaos-05-db sh -c "cat /sys/fs/cgroup/memory.current; echo /; cat /sys/fs/cgroup/memory.max"'
```
The cgroup `memory.events` `oom_kill` counter does increment, but the cgroup is removed
the instant `mysqld` dies, so it is only visible in that final moment — don't rely on
reading it after the fact.

### 3. Audit the arithmetic (the real lesson)
```sql
SELECT @@innodb_buffer_pool_size/1024/1024            AS bp_mb,
       @@max_connections                              AS max_conn,
       (@@sort_buffer_size+@@join_buffer_size)/1024/1024 AS per_conn_mb,
       (@@innodb_buffer_pool_size + @@max_connections *
         (@@sort_buffer_size+@@join_buffer_size))/1024/1024/1024 AS worst_case_gb;
```
If `worst_case_gb` dwarfs the container/host RAM, you are one traffic spike away from an
OOM. (Tools like `pt-mysql-summary` from Percona Toolkit summarise this footprint too.)

## Remediation

**1. Don't let connections multiply memory — pool them.** Put a connection pooler in
front (e.g. **ProxySQL**, open-source, Percona-friendly — *not* Oracle) or use
application-side pooling, so a few hundred backend connections serve thousands of clients.
This is the single highest-leverage fix.

**2. Right-size the budget to containment.** Pick numbers whose worst case fits:
```ini
max_connections         = 300        # bounded; pair with a pooler
innodb_buffer_pool_size = 768M
sort_buffer_size        = 1M         # raise per-session only for queries that need it
join_buffer_size        = 1M
```
`300 × 2M + 768M ≈ 1.4 GB` — comfortably inside 2 GiB.

**3. Fix the queries.** The per-thread blow-up came from **unindexed** joins/sorts. Add
indexes on the join/sort columns so the planner stops allocating big `join_buffer`s and
filesorts in the first place.

**4. Set guardrails.** `max_connections` as a hard ceiling, per-user
`MAX_USER_CONNECTIONS`, statement timeouts (`MAX_EXECUTION_TIME`), and a memory monitor.
On modern Percona/MySQL, consider `connection_memory_limit` /
`global_connection_memory_limit` to cap per-connection and total connection memory so the
server rejects rather than gets OOM-killed.

**5. Give the container headroom or honest limits.** Match `mem_limit` to the configured
worst case, and remember the in-container view: a tool reading `/proc/meminfo` sees the
host's RAM, not the cgroup limit — size InnoDB to the **cgroup**, not the host.

## Deviations from the brief

- The brief set `innodb_buffer_pool_size = 1.5G` inside a 2 GiB container. **mysqld will
  not reliably boot** like that: InnoDB needs ~10% over the pool for control structures,
  plus the base server RSS — it OOMs at startup (failing for the *wrong* reason). We use
  **`innodb_buffer_pool_size = 768M`** so the server starts cleanly and the OOM is driven
  by the **connection spike**, which is the lesson. (We also set `performance_schema =
  OFF`, since at `max_connections = 4000` P_S autosizing alone would eat hundreds of MB.)
- The brief said to "review `dmesg`." A rootless container on RHEL 9 **cannot** read the
  kernel ring buffer (`dmesg_restrict = 1`). The OOM is diagnosed via the container
  **exit code 137** plus the abruptly-truncated error log. (On rootless cgroup v2,
  `.State.OOMKilled` is racy and `podman events … oom` may not fire — see the caveat
  above; exit 137 is the dependable signal.)
- `--memory-swap` is set equal to `--memory` in the fallback launcher to disable swap for
  a crisp OOM. On this host it's effectively a no-op (no swap exists), but it documents
  intent. (`--oom-kill-disable` is **not** supported on cgroup v2 and is intentionally
  unused.)

## Reset
```bash
./harness.sh stop 5     # the db container is already dead; this clears it + the volume
./harness.sh start 5
```
