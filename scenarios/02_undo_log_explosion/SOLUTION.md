# Scenario 2 — The Undo Log Silent Explosion (History List Length) · Post-mortem

**Symptom:** disk usage and memory creep up relentlessly, reads get slower, and
`SHOW ENGINE INNODB STATUS` reports a **History list length** in the hundreds of
thousands or millions — yet no single query looks expensive and writes are "normal."

## Root cause

InnoDB is an MVCC engine: every `UPDATE`/`DELETE` keeps the **old** row version in the
**undo log** so that transactions with an older **read view** still see a consistent
snapshot. A background **purge** thread reclaims undo records once *no* read view still
needs them.

One transaction broke that contract:

- It ran under **REPEATABLE READ** and issued a `SELECT`, which created a **read view**
  pinned to that moment in time. (Important: the read view is created on the **first
  consistent read**, *not* on `BEGIN`/`START TRANSACTION`.)
- It then went **idle but never committed**. Purge cannot advance past the oldest active
  read view, so **every** undo record generated system-wide after that point becomes
  unpurgeable.
- The churn workload hammered **completely different tables** (the `churn` database).
  Purge is **global, not per-table**, so their undo piled up too. The **History List
  Length (HLL)** — the count of unpurged undo "history" records — exploded.

Left unchecked this fills the undo tablespace (disk), bloats the buffer pool with old
versions, and slows every read that now has to walk long version chains.

## Diagnosis

### 1. Watch the History List Length
```sql
SELECT NAME, COUNT
FROM information_schema.innodb_metrics
WHERE NAME = 'trx_rseg_history_len';
```
…and the same number in context:
```sql
SHOW ENGINE INNODB STATUS\G
-- TRANSACTIONS section:  "History list length 842913"
```
A healthy idle system sits near single/double digits. Hundreds of thousands and climbing
= purge is stalled.

### 2. Find the transaction blocking purge
```sql
SELECT trx_id, trx_state, trx_started,
       TIMESTAMPDIFF(SECOND, trx_started, NOW()) AS age_s,
       trx_mysql_thread_id, trx_rows_modified
FROM information_schema.innodb_trx
ORDER BY trx_started
LIMIT 5;
```
The culprit is the **oldest** transaction: large `age_s`, `trx_rows_modified = 0` (it
only read), and it is just sitting there. `SHOW ENGINE INNODB STATUS` shows it as
`---TRANSACTION … ACTIVE 300 sec` with `MySQL thread id …`.

Tie it to a connection and see that it is idle:
```sql
SELECT p.ID, p.USER, p.HOST, p.COMMAND, p.TIME, p.STATE
FROM information_schema.processlist p
JOIN information_schema.innodb_trx t ON t.trx_mysql_thread_id = p.ID
ORDER BY t.trx_started LIMIT 5;
-- COMMAND='Sleep' / 'Query: User sleep' with a big TIME = idle-in-transaction
```

### 3. Confirm purge is the lagging subsystem (optional, since we enabled all metrics)
```sql
SELECT NAME, COUNT FROM information_schema.innodb_metrics
WHERE NAME IN ('trx_rseg_history_len','purge_undo_no','purge_dml_delay_usec',
               'trx_undo_slots_used') ;
```

## Resolution (stop the bleeding)

End the offending transaction so purge can catch up:
```sql
KILL <trx_mysql_thread_id>;     -- or have the app COMMIT / ROLLBACK it
```
Within seconds the purge thread drains the backlog and `trx_rseg_history_len` falls back
toward zero. (In this lab the idle reader also self-releases when its `SLEEP(600)`
finishes — exactly how these incidents "resolve themselves" overnight.)

## Prevention

- **Kill idle-in-transaction sessions.** Don't leave `BEGIN; SELECT …` open. Set a
  conservative session/`innodb_rollback_on_timeout` policy and an app-side idle
  transaction timeout. From 8.0 you can bound them with `KILL` automation or proxies.
- **Alert on HLL.** Monitor `trx_rseg_history_len` (and undo tablespace size). A common
  threshold is "alert above ~100k–1M depending on write rate." Percona Monitoring and
  Management (PMM) graphs this out of the box.
- **Cap the damage:** size/auto-truncate undo (`innodb_undo_log_truncate = ON`,
  `innodb_max_undo_log_size`) so that a runaway can't silently consume the volume —
  though note **truncation can't happen while the read view pins the history**; the real
  fix is ending the transaction.
- **Tune purge throughput** for write-heavy systems: `innodb_purge_threads`,
  `innodb_max_purge_lag`, `innodb_max_purge_lag_delay` to throttle writers before HLL
  runs away.
- **Watch long-running reporting/ETL transactions** — the usual real-world source of a
  pinned read view.

## Deviations from the brief

- The brief said to enable metrics with **`innodb_metrics = 'all'`**. **No such variable
  exists.** The correct setting is **`innodb_monitor_enable = all`** (in `my.cnf` or
  `SET GLOBAL innodb_monitor_enable = all;`). The HLL counter itself
  (`trx_rseg_history_len`) is **on by default**, so HLL is observable even without it.
- The brief's holder was `BEGIN; SELECT * FROM transactions LIMIT 1;` then sleep. That is
  correct **because** the `SELECT` (not the `BEGIN`) creates the read view — but it only
  works if a consistent read is actually issued before going idle. A bare `BEGIN;` left
  idle pins **nothing**. The attack issues the `SELECT` first, then sleeps.

## Reset
```bash
./harness.sh stop 2
./harness.sh start 2
```
