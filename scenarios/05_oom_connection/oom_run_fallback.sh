#!/usr/bin/env bash
# Scenario 5 — fallback launcher.
#
# podman-compose 1.5.0 maps `mem_limit: 2g` to `podman -m 2g`, which works on this
# host (rootless cgroup v2 with the memory controller delegated). If you are on a
# host where compose does NOT honor the memory limit, start the database directly
# with an explicit hard cap using this script, then drive it with the same attack.
#
# This is a reference/belt-and-suspenders path; the normal flow is `./harness.sh
# start 5`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${PERCONA_IMAGE:-docker.io/percona/percona-server:8.0}"
PASS="${DB_PASS:-chaos}"

podman rm -f pc-chaos-05-db >/dev/null 2>&1 || true
podman run -d --name pc-chaos-05-db --hostname db \
  --memory=2g --memory-swap=2g \
  -e MYSQL_ROOT_PASSWORD="$PASS" -e MYSQL_ROOT_HOST='%' -e MYSQL_DATABASE=chaos \
  -v "$HERE/my.cnf:/etc/my.cnf.d/zz-chaos.cnf:ro" \
  -v "$HERE/init:/docker-entrypoint-initdb.d:ro" \
  "$IMAGE"

echo "Started pc-chaos-05-db with a hard 2g cap and swap disabled (--memory-swap=2g)."
echo "Watch boot:   podman logs -f pc-chaos-05-db"
echo "Confirm cap:  podman exec pc-chaos-05-db cat /sys/fs/cgroup/memory.max   # expect 2147483648"
