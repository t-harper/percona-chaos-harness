#!/usr/bin/env bash
# harness.sh — Percona Server Chaos Engineering Training Harness
#
#   ./harness.sh start   <N>   build + start scenario N, wait until Percona answers
#   ./harness.sh attack  <N>   unleash scenario N's workload against the live env
#   ./harness.sh connect <N>   interactive mysql root shell in scenario N's db
#   ./harness.sh solve   <N>   print the post-mortem + remediation for scenario N
#   ./harness.sh stop    <N>   tear scenario N down and purge its volumes
#   ./harness.sh status        show the state of every scenario
#
# Designed for rootless Podman + podman-compose on a cgroup-v2 host.
set -Eeuo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HARNESS_DIR/lib/common.sh"

trap 'err "unexpected failure at ${BASH_SOURCE[0]##*/}:${LINENO} (rc=$?)"' ERR

usage(){
  cat >&2 <<EOF
${C_B}Percona Chaos Harness${C_0} — train DBAs on emergent Percona Server outages.

Usage: ./harness.sh <command> <scenario 1-5>

Commands:
  ${C_G}start${C_0}   <N>   Build + start scenario N in the background; wait until Percona answers ping
  ${C_G}attack${C_0}  <N>   Launch scenario N's workload/attack against the running environment
  ${C_G}connect${C_0} <N>   Open an interactive mysql root shell in scenario N's database
                (scenario 4: '${C_D}connect 4 replica${C_0}' targets the replica)
  ${C_G}solve${C_0}   <N>   Print the technical post-mortem + remediation for scenario N
  ${C_G}stop${C_0}    <N>   Tear scenario N down and purge its volumes
  ${C_G}status${C_0}        Show the state of every scenario

Scenarios:
  1  MDL Poison Pill                  2  Undo Log / History List Length Explosion
  3  Thread Pool Stall vs AHI latch   4  MTS Replica dependency starvation
  5  OOM Killer connection spike

Server image: ${PERCONA_IMAGE}      Root password: ${DB_PASS}
EOF
}

# --- start -------------------------------------------------------------------
cmd_start(){
  local n="$1"
  info "Scenario $n — ${SC_NAME[$n]}"
  info "building & starting project ${SC_PROJ[$n]} (image ${PERCONA_IMAGE})…"
  pc "$n" up -d --build || die 13 "compose up failed for scenario $n"
  wait_for_ready "${SC_DBCTR[$n]}" || die 12 "scenario $n database failed to become ready"
  if [[ "$n" == 4 ]]; then
    wait_for_ready "pc-chaos-04-replica" || die 12 "scenario 4 replica failed to become ready"
  fi
  # Optional per-scenario post-readiness setup (e.g. scenario 4 wires up replication).
  local setup; setup="$(scenario_dir "$n")/setup.sh"
  if [[ -f "$setup" ]]; then
    info "running scenario $n setup…"
    DB_CTR="${SC_DBCTR[$n]}" CLIENT_CTR="${SC_CLIENTCTR[$n]}" DB_PASS="$DB_PASS" \
      PROJECT="${SC_PROJ[$n]}" SCENARIO="$n" ROOT_DIR="$ROOT_DIR" \
      bash "$setup" || die 14 "scenario $n setup failed"
  fi
  hr
  ok "Scenario $n is READY."
  info "Next:  ./harness.sh attack $n      (observe with: ./harness.sh connect $n)"
}

# --- attack ------------------------------------------------------------------
cmd_attack(){
  local n="$1" script
  script="$(scenario_dir "$n")/attack.sh"
  [[ -f "$script" ]] || die 3 "attack script not found: $script"
  warn "Launching attack for scenario $n — ${SC_NAME[$n]}"
  hr
  DB_CTR="${SC_DBCTR[$n]}" CLIENT_CTR="${SC_CLIENTCTR[$n]}" DB_PASS="$DB_PASS" \
    PROJECT="${SC_PROJ[$n]}" SCENARIO="$n" ROOT_DIR="$ROOT_DIR" \
    bash "$script"
}

# --- connect -----------------------------------------------------------------
cmd_connect(){
  local n="$1" target="${2:-}" ctr
  ctr="${SC_DBCTR[$n]}"
  if [[ "$n" == 4 && "$target" == "replica" ]]; then ctr="pc-chaos-04-replica"; fi
  container_running "$ctr" || die 11 "container '$ctr' is not running. Start it:  ./harness.sh start $n"
  info "Opening mysql root shell in '$ctr' (Ctrl-D to exit)…"
  exec podman exec -it "$ctr" mysql -uroot -p"$DB_PASS"
}

# --- solve -------------------------------------------------------------------
cmd_solve(){
  local n="$1" md
  md="$(scenario_dir "$n")/SOLUTION.md"
  [[ -f "$md" ]] || die 4 "no SOLUTION.md for scenario $n"
  if   command -v glow >/dev/null 2>&1; then glow "$md"
  elif command -v bat  >/dev/null 2>&1; then bat --style=plain --paging=never "$md"
  else cat "$md"
  fi
}

# --- stop --------------------------------------------------------------------
cmd_stop(){
  local n="$1"
  warn "Scenario $n — stopping containers & purging volumes (down -v)…"
  pc "$n" down -v --remove-orphans -t 10 || warn "compose down returned non-zero (continuing cleanup)"
  # Belt-and-suspenders: sweep any project-prefixed volumes a crashed 'up' may have left.
  local vols
  vols="$(podman volume ls -q 2>/dev/null | grep -E "^${SC_PROJ[$n]}_" || true)"
  [[ -n "$vols" ]] && xargs -r podman volume rm -f <<<"$vols" >/dev/null 2>&1 || true
  ok "Scenario $n torn down."
}

# --- status ------------------------------------------------------------------
cmd_status(){
  info "Scenario status:"
  local n ctr st
  for n in 1 2 3 4 5; do
    ctr="${SC_DBCTR[$n]}"
    if   container_running "$ctr";                 then st="${C_G}running${C_0}"
    elif podman container exists "$ctr" 2>/dev/null; then st="${C_Y}exited${C_0} "
    else st="${C_D}down${C_0}   "
    fi
    printf '  [%b]  scenario %s  %-28s  %s\n' "$st" "$n" "${SC_PROJ[$n]}" "${SC_NAME[$n]}" >&2
  done
}

# --- dispatch ----------------------------------------------------------------
main(){
  local cmd="${1:-}" n="${2:-}" extra="${3:-}"
  case "$cmd" in
    -h|--help|help) usage; exit 0 ;;
    "")             usage; exit 2 ;;
  esac
  require_podman
  case "$cmd" in
    start)   validate_scenario "$n"; cmd_start   "$n" ;;
    attack)  validate_scenario "$n"; require_running "$n"; cmd_attack "$n" ;;
    connect) validate_scenario "$n"; cmd_connect "$n" "$extra" ;;
    solve)   validate_scenario "$n"; cmd_solve   "$n" ;;
    stop)    validate_scenario "$n"; cmd_stop    "$n" ;;
    status)  cmd_status ;;
    *)       err "unknown command: $cmd"; usage; exit 2 ;;
  esac
}
main "$@"
