# Scenario 1 — The Metadata Lock (MDL) Poison Pill · Post-mortem

**Symptom:** the application froze. Every query against `chaos.users` hangs, new
connections pile up, yet there is **no deadlock, no row-lock contention, and CPU is idle.**

## Root cause

MySQL/Percona takes a **metadata lock (MDL)** on every table a statement touches, and
holds it **until the surrounding transaction ends** — not until the statement ends.

1. The poison-pill transaction ran `SELECT … FROM users …`, acquiring a
   **`SHARED_READ`** MDL on `chaos.users`, then sat on `SELECT SLEEP(60)`. The shared
   lock is compatible with other readers, so nothing looked wrong yet.
2. The `ALTER TABLE` needs an **`EXCLUSIVE`** MDL. It cannot get it while the
   `SHARED_READ` is held, so it waits — state **`Waiting for table metadata lock`**.
3. The MDL queue is **roughly FIFO and favours the pending writer**: once the
   `EXCLUSIVE` request is waiting, *new* `SHARED_READ` requests (your fast SELECTs)
   queue **behind** it to avoid writer starvation. So a single blocked DDL turns into a
   total stall of all traffic to that table.

The cruel detail: `ADD COLUMN … NULL` at the end of the table is an **`INSTANT`**
operation in 8.0 — the DDL itself would finish in well under a millisecond. The outage
isn't the DDL doing work; it's the DDL **waiting to acquire a lock** an idle
transaction refuses to release.

## Diagnosis

### 1. See the pile-up
```sql
SHOW PROCESSLIST;
```
You will see one thread `User sleep` (the holder), one `ALTER TABLE … Waiting for table
metadata lock`, and a growing wall of SELECTs in the same `Waiting for table metadata
lock` state.

### 2. Confirm it is metadata locking, and find who holds it
```sql
SELECT OBJECT_TYPE, OBJECT_SCHEMA, OBJECT_NAME,
       LOCK_TYPE, LOCK_DURATION, LOCK_STATUS, OWNER_THREAD_ID
FROM performance_schema.metadata_locks
WHERE OBJECT_SCHEMA = 'chaos' AND OBJECT_NAME = 'users'
ORDER BY LOCK_STATUS, LOCK_TYPE;
```
Expected shape:

| LOCK_TYPE        | LOCK_STATUS | meaning                                  |
|------------------|-------------|------------------------------------------|
| `SHARED_READ`    | `GRANTED`   | the poison-pill holder                    |
| `EXCLUSIVE`      | `PENDING`   | the blocked `ALTER`                       |
| `SHARED_READ`    | `PENDING`   | every fast SELECT now stuck behind the ALTER |

Map the holder's `OWNER_THREAD_ID` to a killable connection id:
```sql
SELECT t.PROCESSLIST_ID, t.PROCESSLIST_INFO, ml.LOCK_TYPE, ml.LOCK_STATUS
FROM performance_schema.metadata_locks ml
JOIN performance_schema.threads t ON t.THREAD_ID = ml.OWNER_THREAD_ID
WHERE ml.OBJECT_SCHEMA='chaos' AND ml.OBJECT_NAME='users';
```

### 3. The one-query shortcut (sys schema)
```sql
SELECT * FROM sys.schema_table_lock_waits\G
```
This view resolves the whole chain for you and even hands you the remediation in the
**`sql_kill_blocking_connection`** column (e.g. `KILL 14`).

### 4. The Percona extended slow log (the forensic trail)
We ran with `log_slow_verbosity = full` and `long_query_time = 0`. After the event:
```bash
podman exec pc-chaos-01-db tail -n 60 /var/lib/mysql/slow.log
```
The blocked statements appear with a large **`Query_time`** but a **near-zero
`Lock_time`**, e.g.:
```
# Query_time: 26.723501  Lock_time: 0.000020  Rows_sent: 0  Rows_examined: 0
```
That signature — many seconds of wall-clock with essentially **no** lock time — is
itself the tell of a *metadata*-lock (or other non-row-lock) wait. Row-lock contention
would instead inflate **`Lock_time`**; here the time is spent in
`Waiting for table metadata lock`, which the slow log rolls into `Query_time`. Correlate
it with the processlist state. Because `log_slow_admin_statements = ON`, the `ALTER`
itself is logged too.

## Resolution (stop the bleeding)

Kill the **holder** (not the ALTER). From `sys.schema_table_lock_waits` use the supplied
`KILL` statement, or:
```sql
KILL <PROCESSLIST_ID of the SHARED_READ GRANTED holder>;
```
The instant the holder's transaction ends, the `ALTER` acquires its `EXCLUSIVE` lock,
completes in microseconds, and the queued SELECTs drain immediately.

In this lab the holder also self-releases after `SLEEP(60)` commits — so if you just
wait ~60s it clears on its own, which is exactly how these incidents "mysteriously"
resolve right as the DBA logs in.

## Prevention

- **Bound the wait:** set a small `lock_wait_timeout` for DDL sessions (e.g.
  `SET SESSION lock_wait_timeout = 5;`) so an `ALTER` fails fast instead of forming the
  barrier that freezes reads.
- **Never run blocking DDL behind long transactions.** Hunt idle-in-transaction
  sessions first: `SELECT * FROM information_schema.innodb_trx` and the long-running
  threads in `performance_schema`.
- **Use online schema-change tooling** for big/by-hand changes:
  `pt-online-schema-change` (Percona Toolkit, in the client container) or `gh-ost`. They
  copy into a shadow table and swap with a brief lock, instead of holding one DDL behind
  app traffic.
- **Prefer `ALGORITHM=INSTANT`/`INPLACE`** where supported and run DDL in low-traffic
  windows; even an INSTANT change needs a momentary exclusive MDL.
- **Alert on it:** monitor `performance_schema.metadata_locks` for `PENDING` `EXCLUSIVE`
  locks and on threads in `Waiting for table metadata lock`.

## Deviations from the brief

- The brief named `INFORMATION_SCHEMA.METADATA_LOCKS`. **There is no such table** — the
  metadata-lock view is **`performance_schema.metadata_locks`** (plus the `sys`
  convenience views built on it).
- The brief's attack was "a transaction that selects from users and sleeps for 60
  seconds." A bare autocommit `SELECT SLEEP(60)` references **no table**, takes **no MDL
  on `users`**, and the `ALTER` would *not* block. The attack here uses an explicit
  transaction whose **first statement reads `users`** (acquiring the MDL) and only then
  sleeps — which is what actually holds the lock for the transaction's lifetime.
- `log_slow_verbosity` was given as `'full', 'innodb'`. The value is a single token set;
  **`full` already includes `innodb`** (and `microtime` + `query_plan`), so `my.cnf`
  sets `log_slow_verbosity = full`.
- The `wait/lock/metadata/sql/mdl` instrument is **enabled by default in 8.0** (it was
  OFF by default only in 5.7), so no manual enabling is required; it is asserted in
  `my.cnf` purely for clarity.

## Reset
```bash
./harness.sh stop 1     # removes containers + the data volume
./harness.sh start 1    # fresh 100k-row users table
```
