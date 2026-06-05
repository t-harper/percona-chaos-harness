#!/usr/bin/env bash
# Scenario 3 — Thread Pool Stall vs AHI latch: attack driver.
# Exported by harness.sh: DB_CTR CLIENT_CTR DB_PASS PROJECT SCENARIO ROOT_DIR
#
# Fire ~2000 concurrent point-SELECTs at a tiny, fully-cached row range through a
# 4-thread Percona Thread Pool. Two bottlenecks compete:
#   * thread-pool scheduling  — only 4 workers, so connections queue
#   * AHI rw-latch contention — every lookup pounds the same hot pages
# The trainee's job is to tell which one dominates (and it changes once you widen
# the pool — see SOLUTION.md).
set -uo pipefail
CLIENT="${CLIENT_CTR:?}"
PASS="${DB_PASS:?}"
THREADS="${THREADS:-2000}"
TIME="${TIME:-60}"
TABLE_SIZE=10000

dbq(){ podman exec -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h db -uroot -N -e "$1" 2>/dev/null; }
sbprep(){
  podman exec -e MYSQL_PWD="$PASS" "$CLIENT" sysbench \
    --db-driver=mysql --mysql-host=db --mysql-user=root --mysql-password="$PASS" \
    --mysql-db=bench /usr/share/sysbench/oltp_point_select.lua \
    --tables=1 --table-size="$TABLE_SIZE" "$@"
}

echo "[*] config:"
dbq "SELECT CONCAT('thread_handling=',@@thread_handling,'  thread_pool_size=',@@thread_pool_size,
                   '  thread_pool_oversubscribe=',@@thread_pool_oversubscribe,
                   '  AHI=',IF(@@innodb_adaptive_hash_index,'ON','OFF'));"

echo "[*] preparing the hot table (1 x $TABLE_SIZE rows, fits entirely in the buffer pool)…"
sbprep cleanup >/dev/null 2>&1 || true
sbprep prepare 2>&1 | tail -1

echo "[*] firing $THREADS concurrent point-SELECTs for ${TIME}s (background)…"
podman exec -d "$CLIENT" bash -lc "
  sysbench --db-driver=mysql --mysql-host=db --mysql-user=root --mysql-password='$PASS' \
    --mysql-db=bench /usr/share/sysbench/oltp_point_select.lua \
    --tables=1 --table-size=$TABLE_SIZE --threads=$THREADS --time=$TIME \
    --rand-type=uniform --report-interval=10 run > /tmp/pc_s3_sysbench.log 2>&1"

echo "[*] live sampling — thread-pool occupancy, queue depth, AHI rw-latch waits:"
for i in $(seq 1 6); do
  sleep 8
  TPT=$(dbq "SHOW GLOBAL STATUS LIKE 'Threadpool_threads'"      | awk '{print $2}')
  TPI=$(dbq "SHOW GLOBAL STATUS LIKE 'Threadpool_idle_threads'" | awk '{print $2}')
  CONN=$(dbq "SELECT COUNT(*) FROM information_schema.processlist")
  QPS=$(podman exec "$CLIENT" sh -c 'grep -oE "qps: [0-9.]+" /tmp/pc_s3_sysbench.log 2>/dev/null | tail -1' 2>/dev/null)
  RW=$(podman exec -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h db -uroot -e 'SHOW ENGINE INNODB STATUS\G' 2>/dev/null \
        | sed -n '/SEMAPHORES/,/^----------/p' \
        | grep -iE 'RW-shared spins|RW-excl spins|spin waits' | head -1 | sed 's/^ *//')
  printf '   t+%2ds  pool_threads=%s idle=%s  conns=%s  %s  | %s\n' \
    $((i*8)) "${TPT:-?}" "${TPI:-?}" "${CONN:-?}" "${QPS:-qps: ?}" "${RW:-(no notable rw-latch waits)}"
done

cat <<'EON'

[!] CONNECTION STORM AGAINST A 4-THREAD POOL
    Is the bottleneck thread scheduling or AHI latching? Gather the evidence:

    ./harness.sh connect 3
      SHOW GLOBAL STATUS LIKE 'Threadpool%';     -- how many workers actually run?
      SHOW ENGINE INNODB STATUS\G                -- SEMAPHORES: btr_search_latch / RW waits?
      SELECT COMMAND,STATE,COUNT(*) FROM information_schema.processlist GROUP BY 1,2;

    The distinguishing experiment (see solve 3):
      SET GLOBAL thread_pool_size = 64;          -- widen the pool, re-run the attack
      SET GLOBAL innodb_adaptive_hash_index=OFF; -- then toggle AHI, re-run again

    Worked answer:
      ./harness.sh solve 3
EON
