#!/usr/bin/env bash
# Scenario 4 setup — wire up GTID replication after both servers are ready.
# Exported by harness.sh: DB_CTR(=primary) CLIENT_CTR DB_PASS PROJECT SCENARIO ROOT_DIR
set -uo pipefail
PASS="${DB_PASS:?}"
PRIMARY="pc-chaos-04-primary"
REPLICA="pc-chaos-04-replica"

pm(){ podman exec -i -e MYSQL_PWD="$PASS" "$PRIMARY" mysql -uroot "$@"; }
rm_(){ podman exec -i -e MYSQL_PWD="$PASS" "$REPLICA" mysql -uroot "$@"; }

# Idempotent: already replicating? done.
if rm_ -e 'SHOW REPLICA STATUS\G' 2>/dev/null | grep -q 'Replica_IO_Running: Yes'; then
  echo "[setup] replication already running"; exit 0
fi

# The entrypoint created each node's own root@'%' etc. as GTID transactions with that
# node's server_uuid. Clear both gtid histories so AUTO_POSITION replicates only the
# (post-setup) attack — not each node's divergent entrypoint operations. The seed/users
# already exist identically on both nodes (loaded with sql_log_bin=0).
echo "[setup] clearing divergent GTID histories (RESET MASTER on both nodes)…"
pm  -e "RESET MASTER;"
rm_ -e "STOP REPLICA; RESET REPLICA ALL; RESET MASTER;"

echo "[setup] pointing replica → primary (GTID auto-position)…"
rm_ <<'SQL'
CHANGE REPLICATION SOURCE TO
  SOURCE_HOST='primary',
  SOURCE_PORT=3306,
  SOURCE_USER='repl',
  SOURCE_PASSWORD='replpass',
  SOURCE_AUTO_POSITION=1,
  GET_SOURCE_PUBLIC_KEY=1;
START REPLICA;
SQL

echo "[setup] waiting for replica I/O + SQL threads…"
for _ in $(seq 1 30); do
  out="$(rm_ -e 'SHOW REPLICA STATUS\G' 2>/dev/null || true)"
  if grep -q 'Replica_IO_Running: Yes' <<<"$out" && grep -q 'Replica_SQL_Running: Yes' <<<"$out"; then
    echo "[setup] replication threads running"
    exit 0
  fi
  ioerr="$(awk -F': ' '/Last_IO_Error:/{print $2}' <<<"$out")"
  [ -n "$ioerr" ] && echo "[setup]   Last_IO_Error: $ioerr"
  sleep 2
done
echo "[setup] WARNING: replica threads not confirmed running — inspect: ./harness.sh connect 4 replica → SHOW REPLICA STATUS\\G" >&2
exit 0
