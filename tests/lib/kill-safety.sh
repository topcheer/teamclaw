#!/usr/bin/env bash
# Shared-workstation process hygiene for the test harnesses (#252).
#
# NEVER kill by port scan or by name pattern. lsof ORs its selectors unless -a is
# given: the common `lsof -ti -iTCP:PORT -sTCP:LISTEN` idiom parses `-ti` as a bare
# `-i` (every socket), so it lists every listener on the machine (measured on this
# host: dozens of PIDs instead of the one listener). `pkill -f` / `killall` match
# anyone's command line. On 2026-12-10 such a sweep killed every ggcode instance,
# tunnel and dev server on this host.
#
# Rules implemented here:
#   - A port owned by someone else is REPORTED, never killed: fail and ask for
#     another port.
#   - The only PIDs we kill are this harness family's own stale processes (a
#     crashed S2 run leaves detached gateways/workers behind), re-verified right
#     before the kill: the command line is still an openclaw process AND its
#     OPENCLAW_HOME sits under a teamclaw-s<test> temp root that only these
#     harnesses create.

TEAMCLAW_TEST_TMP_ROOT="${TMPDIR:-/tmp}"
TEAMCLAW_TEST_TMP_ROOT="${TEAMCLAW_TEST_TMP_ROOT%/}"

# Is $1 an OPENCLAW_HOME created by a teamclaw test harness?
_teamclaw_test_home() {
  local home="$1" dir
  dir="${home%/*}"
  case "$dir" in
    "$TEAMCLAW_TEST_TMP_ROOT" | "$TEAMCLAW_TEST_TMP_ROOT"/) ;;
    *) return 1 ;;
  esac
  case "${home##*/}" in
    teamclaw-s[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

# Print the PIDs of openclaw processes started from a teamclaw test temp root.
teamclaw_test_stray_pids() {
  ps -axo pid=,command= 2>/dev/null | awk 'tolower($0) ~ /[o]penclaw/ {print $1}' | while read -r pid; do
    local env_home
    env_home="$(ps eww -o command= -p "$pid" 2>/dev/null | grep -oE "OPENCLAW_HOME=[^ ]+" | head -1 | cut -d= -f2- || true)"
    if [ -n "$env_home" ] && _teamclaw_test_home "$env_home"; then
      printf "%s\n" "$pid"
    fi
  done
}

# Kill only our own stale harness processes. Safe to call from an EXIT trap.
sweep_teamclaw_test_strays() {
  local pid cmd
  for pid in $(teamclaw_test_stray_pids); do
    cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
    case "$cmd" in
      *openclaw*) kill -9 "$pid" 2>/dev/null || true ;;
    esac
  done
}

# PID of the process listening on TCP $1 (empty when the port is free).
# -a ANDs the selectors; without it lsof ORs them, so a stray `-ti` widens the
# selection to every socket on the host.
port_listener_pid() {
  lsof -a -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | head -1
}

# Fail (return 1) and name the owner when TCP $1 is taken. Never touches the owner.
# A container that is shutting down can hold the port for a moment, so wait up to 5s
# before failing. $2 (optional) is a hint for picking another port.
require_port_free() {
  local port="$1" hint="${2:-}" pid="" cmd=""
  if ! command -v lsof >/dev/null 2>&1; then
    return 0
  fi
  pid="$(port_listener_pid "$port")"
  if [ -n "$pid" ]; then
    local _attempt
    for _attempt in 1 2 3 4 5; do
      sleep 1
      pid="$(port_listener_pid "$port")"
      [ -z "$pid" ] && break
    done
  fi
  [ -z "$pid" ] && return 0
  cmd="$(ps -p "$pid" -o command= 2>/dev/null || echo "?")"
  echo "  ERROR: port ${port} is owned by another process (PID ${pid}: ${cmd}) - refusing to touch it." >&2
  if [ -n "$hint" ]; then
    echo "  Tip: ${hint}" >&2
  fi
  return 1
}
