#!/usr/bin/env bash
# Scenario 5 — OOM Killer connection spike: attack driver.
# Exported by harness.sh: DB_CTR CLIENT_CTR DB_PASS PROJECT SCENARIO ROOT_DIR
#
# Open ~2500 connections at once, each running a heavy unindexed JOIN + GROUP BY +
# ORDER BY that grabs a join_buffer + sort_buffer + a temp table. The sum blows past
# the container's hard 2 GiB limit and the cgroup OOM killer drops mysqld.
#
# Driver: a burst of backgrounded `mysql` clients inside the client container (one
# process = one live connection). A pure-python ThreadPoolExecutor over a MySQL
# driver works equally well; this needs nothing beyond the mysql client.
set -uo pipefail
CLIENT="${CLIENT_CTR:?}"
DBCTR="${DB_CTR:?}"
PASS="${DB_PASS:?}"
CONC="${CONC:-2500}"
HEAVY="SELECT a.grp, COUNT(*) c FROM chaos.big a JOIN chaos.big b ON a.grp=b.grp GROUP BY a.grp ORDER BY c DESC"

db_state(){ podman inspect -f '{{.State.Running}} {{.State.OOMKilled}} {{.State.ExitCode}}' "$DBCTR" 2>/dev/null; }

echo "[*] container memory ceiling:"
podman exec "$DBCTR" sh -c 'printf "    memory.max=%s  memory.current=%s\n" "$(cat /sys/fs/cgroup/memory.max)" "$(cat /sys/fs/cgroup/memory.current)"' 2>/dev/null || true

echo "[*] the memory footprint the DBA must audit:"
podman exec -e MYSQL_PWD="$PASS" "$CLIENT" mysql -h db -uroot -N -e "
  SELECT CONCAT('    buffer_pool=', @@innodb_buffer_pool_size DIV 1048576, 'M   ',
    'max_connections=', @@max_connections, '   ',
    'per_conn(sort+join)=', (@@sort_buffer_size+@@join_buffer_size) DIV 1048576, 'M   ',
    'theoretical_max=', (@@innodb_buffer_pool_size + @@max_connections*(@@sort_buffer_size+@@join_buffer_size)) DIV 1073741824, 'G   >>  2G container cap');" 2>/dev/null

echo "[*] launching $CONC concurrent heavy unindexed JOIN+GROUP BY+sort queries (background)…"
podman exec -d -e MYSQL_PWD="$PASS" "$CLIENT" bash -lc '
  for i in $(seq 1 '"$CONC"'); do
    mysql -h db -uroot --connect-timeout=8 chaos -e "'"$HEAVY"'" >/dev/null 2>&1 &
  done
  wait' >/dev/null 2>&1

echo "[*] watching the container climb toward its 2 GiB ceiling (OOM expected within ~30s)…"
DIED=0
for i in $(seq 1 40); do
  sleep 2
  read -r RUN _OOM _CODE <<<"$(db_state)"
  if [ "${RUN:-false}" != "true" ]; then DIED=1; break; fi
  CUR=$(podman exec "$DBCTR" cat /sys/fs/cgroup/memory.current 2>/dev/null || echo 0)
  OK=$(podman exec "$DBCTR" sh -c 'awk "/^oom_kill /{print \$2}" /sys/fs/cgroup/memory.events 2>/dev/null' 2>/dev/null)
  CONN=$(podman exec -e MYSQL_PWD="$PASS" "$DBCTR" mysql -uroot -N --connect-timeout=2 -e "SELECT COUNT(*) FROM information_schema.processlist;" 2>/dev/null || echo "?")
  printf '   t+%2ds  mem.current=%5sMB / 2048MB   connected~%s   cgroup oom_kill=%s\n' \
    $((i*2)) "$(( CUR/1048576 ))" "${CONN:-?}" "${OK:-0}"
done

echo
if [ "$DIED" = "1" ]; then
  read -r RUN OOM CODE <<<"$(db_state)"
  echo "[!] DB CONTAINER DIED — ExitCode=${CODE}  (137 = 128 + SIGKILL(9) ⇒ OOM-killed)."
  echo "    State.OOMKilled=${OOM}  (racy on rootless cgroup v2 — trust the 137, not this flag)"
else
  echo "[!] container still up after the spike. Re-run with a bigger spike:  CONC=3500 ./harness.sh attack 5"
fi

cat <<'EON'

    Diagnose (rootless cgroup v2 — dmesg is NOT readable here: RHEL9 dmesg_restrict=1):
      podman inspect pc-chaos-05-db --format 'exit={{.State.ExitCode}} oomkilled={{.State.OOMKilled}}'
        # exit 137 is the definitive OOM signature; .OOMKilled is racy (may read true OR false)
      podman logs --tail 6 pc-chaos-05-db      # error log ends abruptly — NO graceful shutdown
      # live, before death: mem.current races to mem.max (printed above)

    Worked answer:
      ./harness.sh solve 5
EON
