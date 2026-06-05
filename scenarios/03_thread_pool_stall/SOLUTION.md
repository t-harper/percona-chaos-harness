# Scenario 3 — Percona Thread Pool Stall vs AHI Latch · Post-mortem

**Symptom:** a flood of cheap point-lookups arrives; latency balloons and throughput
plateaus, but the host's CPUs are **not** saturated. Is the bottleneck the **thread
pool** (too few workers, requests queued) or the **Adaptive Hash Index rw-latch**
(internal memory-structure contention)? They look similar from the app; the cure is
opposite.

## The two suspects

**Percona Thread Pool** (`thread_handling = pool-of-threads`): instead of one OS thread
per connection, connections are multiplexed over a small set of worker threads grouped
into `thread_pool_size` thread groups. Sized at **4** here, only ~4 statements execute at
once no matter how many connections pile in. If work is queued while CPU sits idle,
you're **scheduling-bound**.

**Adaptive Hash Index (AHI)**: InnoDB builds an in-memory hash over hot B-tree pages so
point lookups skip tree traversal. The hash is protected by rw-latches
(`btr_search_latch`, partitioned by `innodb_adaptive_hash_index_parts`). When *many*
threads pound the *same* hot pages, they serialize on that latch — you're
**latch-bound**, and ironically the "optimization" becomes the bottleneck.

## Diagnosis

### 1. Thread-pool occupancy (Percona-native, GPL — no Enterprise tables)
```sql
SHOW GLOBAL STATUS LIKE 'Threadpool%';
-- Threadpool_threads        = worker threads currently alive
-- Threadpool_idle_threads   = of those, how many are idle
```
With `thread_pool_size = 4` and a heavy storm you'll see only a handful of threads doing
all the work while hundreds/thousands of connections exist — the signature of a
**scheduling** cap.

### 2. Internal latch contention
```sql
SHOW ENGINE INNODB STATUS\G
```
Read the **`SEMAPHORES`** section. Genuine AHI contention shows **`RW-excl`** waiters and
threads parked in `btr_search latch` / `rw_lock` with high spin counts. If that section
is **quiet** while connections queue, the AHI is **not** your problem — believe it (see
the experiment below, where it stays quiet even at 2000 threads).

### 3. Queue depth
```sql
SELECT COMMAND, STATE, COUNT(*) FROM information_schema.processlist GROUP BY 1,2;
SELECT * FROM sys.session WHERE conn_id IS NOT NULL\G   -- richer per-thread view
```

## The distinguishing experiment (this is the lesson)

Your instinct under a point-select storm might be to blame the AHI and disable it. **Let
the evidence decide** — and here the evidence *exonerates* the AHI.

**Step 1 — confirm it's the pool (pool of 4, as shipped).** Few active
`Threadpool_threads`, ~2000 connections, host CPUs not saturated, and a quiet
`SEMAPHORES` section → **scheduling-bound**. Give the pool room and throughput rises:
```sql
SET GLOBAL thread_pool_size = 64;          -- ~match vCPU count
SET GLOBAL thread_pool_oversubscribe = 3;
```
Re-running the storm in this lab takes point-select throughput from **~120k QPS
(pool=4)** to **~160k QPS (pool=64)** — a real scheduling win.

**Step 2 — prove the AHI is innocent (don't disable it on a hunch).** Even at
`thread_pool_size = 64` with 2000 threads hammering the hot range:
- `SHOW ENGINE INNODB STATUS\G` → the `SEMAPHORES` section stays **empty/quiet** (no
  `btr_search_latch` / RW waiters). Point-selects take the AHI's **shared** latch, and
  shared-with-shared does not block.
- A/B the AHI: `SET GLOBAL innodb_adaptive_hash_index = OFF;` and re-run. Throughput is
  **statistically unchanged** (measured here: ~160k with AHI on vs ~159k with it off). If
  turning it off doesn't move the needle, it was never the bottleneck — leave it on.

**Decision rule:** queued work + idle CPU + quiet `SEMAPHORES` ⇒ raise `thread_pool_size`
(this scenario). Saturated CPU **with** `btr_search_latch` / RW-excl waiters piling up in
`SEMAPHORES` ⇒ *then* the AHI is real — partition or disable it.

### When the AHI latch *is* the villain
AHI rw-latch contention appears when the hash is being **maintained**, not merely read:
high-concurrency workloads with inserts/updates/range scans on hot secondary indexes
force AHI rebuilds that take the **exclusive** latch, which serialises. There you *would*
see `btr_search latch` / RW-excl waiters and high "RW-excl spins" in `SEMAPHORES`; the
cures are `innodb_adaptive_hash_index_parts` (more latch partitions) or disabling the AHI.
This lab's pure point-select pattern is deliberately *not* that case — telling the two
apart from the evidence is the skill.

## Tuning knobs reference

| Knob | Effect |
|------|--------|
| `thread_pool_size` | number of thread groups ≈ max concurrent statements |
| `thread_pool_oversubscribe` | extra threads allowed per group before stalls count |
| `thread_pool_stall_limit` | how quickly a stalled group spawns a helper thread (ms) |
| `innodb_adaptive_hash_index` | AHI on/off |
| `innodb_adaptive_hash_index_parts` | partitions the AHI latch to reduce contention |

## Deviations from the brief

- The brief told the DBA to query **`INFORMATION_SCHEMA.THREAD_POOL_STATUS`** and
  **`THREAD_POOL_WAITS`**. **Those tables do not exist in Percona Server.** They belong to
  **Oracle MySQL Enterprise Edition's** thread pool plugin — which we deliberately do not
  use. The Percona-native equivalents are **`SHOW GLOBAL STATUS LIKE 'Threadpool%'`**
  (`Threadpool_threads`, `Threadpool_idle_threads`) plus `SHOW ENGINE INNODB STATUS` and
  `sys.session` / `performance_schema`.
- The brief specified **Percona Server 5.7**. We use **8.0** per the "most recent
  technology" requirement; the Percona Thread Pool and the AHI both exist in 8.0, and the
  diagnosis is identical. (5.7 is end-of-life.)

## Reset
```bash
./harness.sh stop 3
./harness.sh start 3
```
