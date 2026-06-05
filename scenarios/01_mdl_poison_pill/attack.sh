#!/usr/bin/env bash
# Scenario 1 — MDL Poison Pill: attack driver.
# Exported by harness.sh: DB_CTR CLIENT_CTR DB_PASS PROJECT SCENARIO ROOT_DIR
#
# Three concurrent workloads, all driven through the persistent client container
# against the `db` service:
#   1. a stream of fast SELECTs on chaos.users        (normal app traffic)
#   2. a transaction that grabs a SHARED_READ MDL on  (the poison pill)
#      users and then sleeps, holding the lock ~60s
#   3. an ALTER TABLE 2s later that needs an EXCLUSIVE MDL and queues — and every
#      new query then queues behind the ALTER, so the table "freezes".
set -uo pipefail
CLIENT="${CLIENT_CTR:?}"
PASS="${DB_PASS:?}"

# Run interactive SQL in the client, password supplied via MYSQL_PWD (no -p on the
# command line, no caching_sha2 dance).
csql(){ podman exec -i -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h db -uroot -N chaos; }
# Launch a detached workload inside the client.
cbg(){  podman exec -d -e MYSQL_PWD="$PASS" "$CLIENT" bash -lc "$1"; }

echo "[*] sanity: chaos.users row count"
echo "SELECT COUNT(*) FROM users;" | csql || { echo "[x] cannot reach the db service"; exit 1; }

echo "[*] (1/3) fast SELECT stream on chaos.users (detached, ~70s)"
cbg '
  end=$((SECONDS+70))
  while [ "$SECONDS" -lt "$end" ]; do
    mysql -h db -uroot -N chaos \
      -e "SELECT id,username FROM users WHERE id=FLOOR(1+RAND()*100000);" >/dev/null 2>&1 &
    sleep 0.3
  done
  wait'

echo "[*] (2/3) POISON PILL: a transaction takes a metadata lock on users and holds it ~60s"
cbg '
  mysql -h db -uroot chaos <<"SQL"
BEGIN;
SELECT COUNT(*) FROM users WHERE id < 10;   /* acquires SHARED_READ MDL on chaos.users */
SELECT SLEEP(60);                            /* keep the transaction (and the MDL) open */
COMMIT;
SQL'

echo "[*] waiting 2s, then firing the DDL..."
sleep 2

echo "[*] (3/3) ALTER TABLE users ADD COLUMN last_login  (queues on the EXCLUSIVE MDL)"
cbg '
  mysql -h db -uroot chaos \
    -e "ALTER TABLE users ADD COLUMN last_login DATETIME NULL;" >/tmp/pc_alter.log 2>&1 || true'

cat <<'EON'

[!] POISON PILL ACTIVE  (≈60s window)
    - One transaction holds SHARED_READ on chaos.users and is sleeping.
    - The ALTER is BLOCKED waiting for an EXCLUSIVE metadata lock.
    - Every new query on chaos.users now queues BEHIND the ALTER → the app freezes.
      (Note: ADD COLUMN here is itself an INSTANT, sub-millisecond change — yet it still
       froze everything, because it could not *acquire* the lock.)

    Investigate now:
      ./harness.sh connect 1
        SHOW PROCESSLIST;                       -- look for "Waiting for table metadata lock"
        SELECT OBJECT_NAME,LOCK_TYPE,LOCK_STATUS,OWNER_THREAD_ID
          FROM performance_schema.metadata_locks WHERE OBJECT_NAME='users';
        SELECT * FROM sys.schema_table_lock_waits\G   -- gives sql_kill_blocking_connection

    Then read the worked answer:
      ./harness.sh solve 1
EON
