#!/usr/bin/env bash
# lib/common.sh — shared helpers + scenario registry for the Percona Chaos Harness.
# Sourced by harness.sh (and indirectly relied on by the per-scenario attack.sh
# scripts via the environment the harness exports). Not meant to be run directly.

# --- repo root (this file lives in <root>/lib) -------------------------------
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$LIB_DIR/.." && pwd)"

# --- tunables (env-overridable) ----------------------------------------------
# PERCONA_IMAGE is the SINGLE knob for the server version. Flip to
# percona/percona-server:8.4 to modernise — but read scenario 04's SOLUTION.md
# first: 8.4 removed binlog_transaction_dependency_tracking.
: "${PERCONA_IMAGE:=docker.io/percona/percona-server:8.0}"
: "${DB_PASS:=chaos}"                       # MYSQL_ROOT_PASSWORD, identical across scenarios
export PERCONA_IMAGE DB_PASS

# --- compose front-end (prefer the standalone python tool that is installed) -
if command -v podman-compose >/dev/null 2>&1; then
  PODMAN_COMPOSE=(podman-compose)
elif podman compose version >/dev/null 2>&1; then
  PODMAN_COMPOSE=(podman compose)
else
  PODMAN_COMPOSE=()
fi

# --- colored logging (auto-off when stderr is not a TTY) ---------------------
if [[ -t 2 ]]; then
  C_R=$'\033[31m'; C_G=$'\033[32m'; C_Y=$'\033[33m'; C_B=$'\033[34m'; C_D=$'\033[2m'; C_0=$'\033[0m'
else
  C_R=''; C_G=''; C_Y=''; C_B=''; C_D=''; C_0=''
fi
info(){ printf '%s[*]%s %s\n' "$C_B" "$C_0" "$*" >&2; }
ok(){   printf '%s[+]%s %s\n' "$C_G" "$C_0" "$*" >&2; }
warn(){ printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
err(){  printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; }
die(){  local rc="$1"; shift; err "$*"; exit "$rc"; }
hr(){   printf '%s%s%s\n' "$C_D" "----------------------------------------------------------------------" "$C_0" >&2; }

# --- scenario registry -------------------------------------------------------
declare -A SC_DIR SC_PROJ SC_DBSVC SC_DBCTR SC_CLIENTCTR SC_NAME
SC_DIR=(
  [1]=01_mdl_poison_pill
  [2]=02_undo_log_explosion
  [3]=03_thread_pool_stall
  [4]=04_mts_starvation
  [5]=05_oom_connection
)
SC_NAME=(
  [1]="MDL Poison Pill"
  [2]="Undo Log / History List Length Explosion"
  [3]="Thread Pool Stall vs Adaptive Hash Index latch"
  [4]="Multi-Threaded Replica dependency starvation"
  [5]="OOM Killer connection spike"
)
for _n in 1 2 3 4 5; do
  _pad="$(printf '%02d' "$_n")"
  SC_PROJ[$_n]="pc-chaos-${_pad}"
  if [[ "$_n" == 4 ]]; then SC_DBSVC[$_n]="primary"; else SC_DBSVC[$_n]="db"; fi
  SC_DBCTR[$_n]="pc-chaos-${_pad}-${SC_DBSVC[$_n]}"
  SC_CLIENTCTR[$_n]="pc-chaos-${_pad}-client"
done
unset _n _pad

scenario_dir(){ echo "$ROOT_DIR/scenarios/${SC_DIR[$1]}"; }
compose_file(){ echo "$ROOT_DIR/scenarios/${SC_DIR[$1]}/compose.yml"; }

# compose wrapper: always pairs the right project name + file for scenario N.
pc(){ local n="$1"; shift; "${PODMAN_COMPOSE[@]}" -p "${SC_PROJ[$n]}" -f "$(compose_file "$n")" "$@"; }

# --- guards ------------------------------------------------------------------
require_podman(){
  command -v podman >/dev/null 2>&1 || die 10 "podman not found on PATH"
  (( ${#PODMAN_COMPOSE[@]} > 0 )) || die 10 "neither 'podman-compose' nor 'podman compose' is available"
}
validate_scenario(){
  [[ "${1:-}" =~ ^[1-5]$ ]] || die 2 "scenario must be an integer 1-5 (got '${1:-}')"
}
container_running(){   # $1 = container name → 0 if up
  podman container exists "$1" 2>/dev/null \
    && [[ "$(podman inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]
}
require_running(){
  local n="$1"
  container_running "${SC_DBCTR[$n]}" \
    || die 11 "scenario $n is not running. Start it first:  ./harness.sh start $n"
}

# --- readiness: poll mysqladmin ping until the REAL server answers -----------
# Probes over TCP (-h 127.0.0.1) so the entrypoint's socket-only init/temp server
# does not register as "ready". Bounded; fails fast if the container dies mid-boot
# (important for scenario 5, which can OOM at startup if misconfigured).
wait_for_ready(){
  local ctr="$1" max="${2:-60}" interval="${3:-2}" i=0
  info "waiting for Percona in '$ctr' to answer ping (≤ $((max*interval))s)…"
  while true; do
    if podman exec "$ctr" mysqladmin ping -h 127.0.0.1 -uroot -p"$DB_PASS" \
         --connect-timeout=2 --silent >/dev/null 2>&1; then
      printf '\n' >&2; ok "'$ctr' is accepting connections"; return 0
    fi
    if ! container_running "$ctr"; then
      printf '\n' >&2; err "container '$ctr' exited during startup — last 40 log lines:"
      podman logs --tail 40 "$ctr" 2>&1 | sed 's/^/    /' >&2 || true
      return 1
    fi
    i=$((i+1))
    if (( i >= max )); then
      printf '\n' >&2; err "'$ctr' did not become ready after $((max*interval))s — last 40 log lines:"
      podman logs --tail 40 "$ctr" 2>&1 | sed 's/^/    /' >&2 || true
      return 1
    fi
    printf '.' >&2; sleep "$interval"
  done
}
