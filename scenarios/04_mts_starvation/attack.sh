#!/usr/bin/env bash
# Scenario 4 — MTS dependency starvation: attack driver.
# Exported by harness.sh: DB_CTR(=primary) CLIENT_CTR DB_PASS PROJECT SCENARIO ROOT_DIR
#
# One massive single-transaction DELETE on the primary becomes a serialization barrier
# on the replica: with commit order preserved, the trailing flood of tiny INSERTs (and
# the heartbeat) can't commit until the giant DELETE finishes applying on ONE worker —
# so 15 of the 16 parallel appliers sit idle and the replica lags.
set -uo pipefail
CLIENT="${CLIENT_CTR:?}"
PASS="${DB_PASS:?}"
EVENTS="${EVENTS:-5000}"

pm(){  podman exec -i -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h primary -uroot "$@"; }
rmq(){ podman exec -i -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h replica -uroot "$@"; }
lag(){ podman exec "$CLIENT" pt-heartbeat "h=replica,u=root,p=$PASS" --database chaos --table heartbeat --check 2>/dev/null | tr -d ' '; }

echo "[*] primary.logs row count: $(pm -N -e 'SELECT COUNT(*) FROM chaos.logs;')"

echo "[*] starting pt-heartbeat --update on the primary (background, 1s interval)…"
podman exec -d "$CLIENT" pt-heartbeat "h=primary,u=root,p=$PASS" \
  --database chaos --table heartbeat --create-table --update --interval=1
sleep 5   # let the heartbeat table replicate and a baseline establish
echo "[*] baseline replica lag (pt-heartbeat): $(lag)s"

PURGE=$(pm -N -e "SELECT COUNT(*) FROM chaos.logs WHERE created_at < NOW() - INTERVAL 30 DAY;")
echo "[*] (1/2) firing the MASSIVE single-transaction DELETE (~${PURGE} rows in ONE txn)…"
podman exec -d -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h primary -uroot chaos \
  -e "DELETE FROM logs WHERE created_at < NOW() - INTERVAL 30 DAY;"

echo "[*] (2/2) firing ${EVENTS} tiny independent INSERTs right behind it…"
podman exec -d -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h primary -uroot chaos \
  -e "CALL gen_events(${EVENTS});"

echo "[*] watching replica lag + applier workers (expect lag to spike, 1 worker busy / 15 idle):"
for i in $(seq 1 24); do
  sleep 3
  read -r TOT BUSY <<<"$(rmq -N -e "
    SELECT COUNT(*), COALESCE(SUM(APPLYING_TRANSACTION<>''),0)
    FROM performance_schema.replication_applier_status_by_worker;" 2>/dev/null)"
  SBM=$(rmq -e 'SHOW REPLICA STATUS\G' 2>/dev/null | awk -F': ' '/Seconds_Behind_Source:/{gsub(/ /,"",$2); print $2}')
  LG=$(lag)
  printf '   t+%2ds  lag(pt-heartbeat)=%-5ss  Seconds_Behind_Source=%-4s  appliers busy=%s/%s\n' \
    $((i*3)) "${LG:-?}" "${SBM:-?}" "${BUSY:-?}" "${TOT:-?}"
done

cat <<'EON'

[!] REPLICA IS LAGGING ON A SINGLE-TRANSACTION BARRIER
    Investigate:
      ./harness.sh connect 4 replica
        SHOW REPLICA STATUS\G                                   -- Seconds_Behind_Source
        SELECT WORKER_ID, SERVICE_STATE, APPLYING_TRANSACTION
          FROM performance_schema.replication_applier_status_by_worker;   -- 1 busy, 15 idle
        SELECT * FROM performance_schema.replication_applier_status_by_coordinator\G

      # true, replication-independent lag from the client:
      podman exec pc-chaos-04-client pt-heartbeat 'h=replica,u=root,p=chaos' \
        --database chaos --table heartbeat --check

    Worked answer:
      ./harness.sh solve 4
EON
