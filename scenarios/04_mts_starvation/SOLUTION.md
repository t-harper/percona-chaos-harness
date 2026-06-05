# Scenario 4 — Multi-Threaded Replica (MTS) Dependency Starvation · Post-mortem

**Symptom:** the replica has 16 parallel applier workers and normally keeps up fine, but
during a nightly purge it falls **tens of seconds behind** — then mysteriously catches up
all at once. CPU on the replica is mostly idle the whole time.

## Root cause

The replica runs **parallel replication** (`replica_parallel_workers = 16`,
`replica_parallel_type = LOGICAL_CLOCK`) with **WRITESET** dependency tracking on the
primary, so independent transactions can be applied by different workers concurrently.
But two hard rules cap that parallelism:

1. **A transaction is the unit of parallelism — it cannot be split.** One worker applies
   one transaction start to finish. The purge ran as a **single** statement,
   `DELETE FROM logs WHERE created_at < NOW() - INTERVAL 30 DAY` (~920k rows), which is
   **one** transaction. Exactly **one** worker can apply it; it takes as long on the
   replica as it did on the primary.
2. **`replica_preserve_commit_order = ON`** means a later transaction may not *commit*
   before an earlier one. The thousands of tiny `INSERT`s (and the heartbeat) that came
   *after* the DELETE in the binlog therefore cannot commit until the DELETE does — even
   though they're independent and the other 15 workers are free.

So while the one giant DELETE applies, **15 of 16 workers starve**, and the replica falls
further behind every second. The moment the DELETE commits, the backlog of small
transactions all become eligible at once and **all 16 workers fire** to drain it — which
is the "caught up all at once" behaviour. This is a single-large-transaction
**serialization barrier**, not a tuning deficiency.

### What the lab actually shows
```
 phase                       pt-heartbeat   Seconds_Behind_Source   appliers busy
 DELETE applying             4 → 44s  ↑     24 → 64s  ↑             1 / 16   (15 idle)
 barrier lifts, drains       → 0            → 1                     16 / 16
```

## Diagnosis

### 1. Measure true lag with pt-heartbeat (from the client container)
```bash
pt-heartbeat 'h=replica,u=root,p=chaos' --database chaos --table heartbeat --check
```
The heartbeat row is written on the primary and **replicates through the same pipeline**,
so its staleness is the real, end-to-end data lag — climbing to ~40s+ here.

### 2. Compare with SHOW REPLICA STATUS — and distrust it
```sql
SHOW REPLICA STATUS\G   -- Seconds_Behind_Source
```
Note it read **higher** than pt-heartbeat (64s vs 44s). `Seconds_Behind_Source` is
computed from the timestamp of the event currently being applied; during a long single
transaction it reflects how *old* that transaction is, so it **over-reports**. This is
exactly why the brief specifies `pt-heartbeat` for real lag.

### 3. Catch the starving workers (the smoking gun)
```sql
SELECT WORKER_ID, SERVICE_STATE, APPLYING_TRANSACTION
FROM performance_schema.replication_applier_status_by_worker;
```
During the barrier, **one** worker shows a non-empty `APPLYING_TRANSACTION` (the DELETE's
GTID) and the other 15 are `ON` but idle (empty `APPLYING_TRANSACTION`). Aggregate it:
```sql
SELECT COUNT(*) AS workers,
       SUM(APPLYING_TRANSACTION <> '') AS busy   -- 1 during the barrier, 16 while draining
FROM performance_schema.replication_applier_status_by_worker;
```
The coordinator's view corroborates the queue:
```sql
SELECT * FROM performance_schema.replication_applier_status_by_coordinator\G
```

## Remediation

**Chunk the purge.** Replace the one-shot DELETE with many small, committed
transactions so the 16 workers can actually parallelise them:
```sql
-- batched delete loop (each batch is its own transaction)
DELETE FROM logs WHERE created_at < NOW() - INTERVAL 30 DAY LIMIT 5000;
-- repeat until 0 rows affected
```
Or use **`pt-archiver`** (Percona Toolkit, already in the client) which does exactly this
— bounded batches with `--limit`, optional `--sleep` to pace replication:
```bash
pt-archiver --source h=primary,D=chaos,t=logs --purge \
  --where "created_at < NOW() - INTERVAL 30 DAY" --limit 5000 --commit-each --sleep 0.1
```
Batched, the purge becomes thousands of independent transactions; WRITESET lets the
replica spread them across workers and the lag spike disappears.

**Other levers:**
- Keep `binlog_transaction_dependency_tracking = WRITESET` on the primary — it *maximises*
  the parallelism the replica can find; the barrier here was the single big txn, not the
  tracking.
- `replica_preserve_commit_order = ON` is what serialises commits. Turning it OFF allows
  out-of-order commit (more parallelism) but breaks the guarantee that the replica passes
  through the same states as the primary — only acceptable for some workloads. Prefer
  fixing the transaction shape.
- Avoid giant single-statement writes on the primary generally (huge `UPDATE`/`DELETE`,
  `INSERT … SELECT` of millions): they are barriers for replication, long-running undo
  for MVCC (see scenario 2), and big binlog events.

## Deviations from the brief

- **`replica_parallel_workers`** (not `slave_parallel_workers`, the deprecated alias) is
  the correct 8.0 name; `replica_parallel_type = LOGICAL_CLOCK` and
  `replica_preserve_commit_order = ON` complete the parallel-applier config.
- Replication is bootstrapped with the **modern GTID syntax**: `CHANGE REPLICATION SOURCE
  TO … SOURCE_AUTO_POSITION = 1; START REPLICA;` (`CHANGE MASTER TO` / `START SLAVE` are
  deprecated and removed in 8.4). Worker state is read from
  `performance_schema.replication_applier_status_by_worker`.
- **Version pin:** `binlog_transaction_dependency_tracking = WRITESET` is set on the
  primary. It is **deprecated in 8.0.35+** (a harmless warning on the 8.0.45 image) and
  **removed in 8.4**, where WRITESET behaviour is the unconditional default. If you run
  this scenario on `:8.4`, **delete that line** from `primary.cnf` or mysqld won't start.
- **Implementation note:** both nodes are seeded **identically and deterministically**
  (fixed base date, no `RAND`/`NOW`) with `sql_log_bin = 0`, and the bootstrap does
  `RESET MASTER` on both before starting replication. This makes the ROW-based DELETE's
  before-images match on the replica and keeps GTID auto-position clean, so replication
  carries only the attack — not each node's own entrypoint/seed.

## Reset
```bash
./harness.sh stop 4     # the purge already deleted the old rows — reset to re-run
./harness.sh start 4
```
