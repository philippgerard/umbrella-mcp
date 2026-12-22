#!/bin/sh

set -u

watchdog_containerboot_bin=${MCP_TS_CONTAINERBOOT_BIN:-/usr/local/bin/containerboot}
watchdog_tailscale_bin=${MCP_TS_TAILSCALE_BIN:-tailscale}
watchdog_startup_grace=${MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS:-60}
watchdog_probe_interval=${MCP_TS_WATCHDOG_INTERVAL_SECONDS:-30}
watchdog_probe_failures_limit=${MCP_TS_WATCHDOG_FAILURE_THRESHOLD:-3}
watchdog_window_seconds=${MCP_TS_WATCHDOG_WINDOW_SECONDS:-180}
watchdog_derp_limit=${MCP_TS_WATCHDOG_DERP_THRESHOLD:-12}
watchdog_endpoint_limit=${MCP_TS_WATCHDOG_ENDPOINT_TIMEOUT_THRESHOLD:-3}
watchdog_health_url=${MCP_TS_WATCHDOG_HEALTH_URL:-http://127.0.0.1:9002/healthz}
# /healthz answers before the Console request logger (McpWeb.Plugs.Healthz), so
# probing every 30s does not drown the container log it is meant to help debug.
watchdog_console_url=${MCP_TS_WATCHDOG_CONSOLE_URL:-http://127.0.0.1:4001/healthz}
watchdog_serve_target=${MCP_TS_WATCHDOG_SERVE_TARGET:-http://127.0.0.1:4001}
watchdog_containerboot_pid=
watchdog_monitor_pid=
watchdog_probe_pid=
watchdog_sleep_pid=

watchdog_log() {
  printf '%s\n' "tailscale-watchdog: $*" >&2
}

# Installed once, as the first act of each background subshell — never around a
# fork. An earlier version installed a trap inside the sleep helper instead,
# which left a window where the subshell had already forked its `sleep` but had
# no handler yet.
watchdog_child_exit() {
  if [ -n "$watchdog_sleep_pid" ]; then
    kill "$watchdog_sleep_pid" 2>/dev/null || true
  fi

  exit 0
}

# Interruptible sleep for the background monitor/probe subshells.
#
# The sleep gets its own file descriptors. If it is ever orphaned — and the
# bounded teardown below can orphan it deliberately — an orphan still holding
# the wrapper's stdout would keep that pipe open for the rest of its duration,
# long after the wrapper exited, stranding anything that reads the wrapper's
# output to EOF. With a startup grace measured in minutes that is a minutes-long
# hang. `sleep` writes nothing, so the redirect costs nothing.
watchdog_sleep() {
  watchdog_sleep_duration=$1
  sleep "$watchdog_sleep_duration" >/dev/null 2>&1 &
  watchdog_sleep_pid=$!
  wait "$watchdog_sleep_pid"
  watchdog_sleep_status=$?
  watchdog_sleep_pid=
  return "$watchdog_sleep_status"
}

# Stop a background subshell without trusting signal delivery to be observed.
#
# TERM alone is not enough: under load a subshell can miss it and go on to sleep
# out a startup grace of several minutes, and an unbounded `wait` then holds the
# whole wrapper — and its stdout — open for exactly that long. This is what made
# the wrapper hang intermittently in CI. Escalate to KILL on a deadline instead,
# so teardown takes bounded time whatever the child was doing.
watchdog_stop() {
  watchdog_stop_pid=$1
  [ -n "$watchdog_stop_pid" ] || return 0

  kill -TERM "$watchdog_stop_pid" 2>/dev/null || true

  watchdog_stop_waited=0
  while kill -0 "$watchdog_stop_pid" 2>/dev/null; do
    if [ "$watchdog_stop_waited" -ge 5 ]; then
      kill -KILL "$watchdog_stop_pid" 2>/dev/null || true
      break
    fi

    sleep 1
    watchdog_stop_waited=$((watchdog_stop_waited + 1))
  done

  wait "$watchdog_stop_pid" 2>/dev/null || true
}

require_positive_integer() {
  watchdog_name=$1
  watchdog_value=$2

  case "$watchdog_value" in
    ''|*[!0-9]*|0)
      watchdog_log "$watchdog_name must be a positive integer, got '$watchdog_value'"
      exit 64
      ;;
  esac
}

require_positive_integer MCP_TS_WATCHDOG_STARTUP_GRACE_SECONDS "$watchdog_startup_grace"
require_positive_integer MCP_TS_WATCHDOG_INTERVAL_SECONDS "$watchdog_probe_interval"
require_positive_integer MCP_TS_WATCHDOG_FAILURE_THRESHOLD "$watchdog_probe_failures_limit"
require_positive_integer MCP_TS_WATCHDOG_WINDOW_SECONDS "$watchdog_window_seconds"
require_positive_integer MCP_TS_WATCHDOG_DERP_THRESHOLD "$watchdog_derp_limit"
require_positive_integer MCP_TS_WATCHDOG_ENDPOINT_TIMEOUT_THRESHOLD "$watchdog_endpoint_limit"

request_recovery() {
  watchdog_reason=$1
  watchdog_log "requesting container restart: $watchdog_reason"

  if [ -n "$watchdog_containerboot_pid" ]; then
    kill -TERM "$watchdog_containerboot_pid" 2>/dev/null || true
  fi

  return 75
}

monitor_log_stream() {
  watchdog_window_started=$(date +%s)
  watchdog_derp_failures=0
  watchdog_endpoint_failures=0

  while IFS= read -r watchdog_line || [ -n "$watchdog_line" ]; do
    watchdog_now=$(date +%s)

    if [ $((watchdog_now - watchdog_window_started)) -ge "$watchdog_window_seconds" ]; then
      watchdog_window_started=$watchdog_now
      watchdog_derp_failures=0
      watchdog_endpoint_failures=0
    fi

    case "$watchdog_line" in
      *"does not know about peer"*)
        watchdog_derp_failures=$((watchdog_derp_failures + 1))
        ;;
    esac

    case "$watchdog_line" in
      *"CreateEndpoint error for "*" -> "*":443: operation timed out"*)
        watchdog_endpoint_failures=$((watchdog_endpoint_failures + 1))
        ;;
    esac

    if [ "$watchdog_endpoint_failures" -ge "$watchdog_endpoint_limit" ]; then
      request_recovery \
        "$watchdog_endpoint_failures Console endpoint timeouts within ${watchdog_window_seconds}s"
      return $?
    fi

    if [ "$watchdog_derp_failures" -ge "$watchdog_derp_limit" ] &&
      [ "$watchdog_endpoint_failures" -ge 1 ]; then
      request_recovery \
        "$watchdog_derp_failures missing-peer relay errors followed by a Console endpoint timeout"
      return $?
    fi
  done

  return 0
}

if [ "${1:-}" = "--evaluate-log" ]; then
  if [ "$#" -ne 2 ] || [ ! -r "$2" ]; then
    watchdog_log "usage: watchdog.sh --evaluate-log <readable-log-file>"
    exit 64
  fi

  monitor_log_stream <"$2"
  exit $?
fi

probe_once() {
  wget -q -T 5 -O /dev/null "$watchdog_health_url" || return 1
  wget -q -T 5 -O /dev/null "$watchdog_console_url" || return 1

  watchdog_serve_status=$(timeout 5 "$watchdog_tailscale_bin" serve status --json 2>/dev/null) ||
    return 1

  printf '%s' "$watchdog_serve_status" | grep -Fq "$watchdog_serve_target"
}

monitor_daemon_logs() {
  trap watchdog_child_exit TERM INT

  while kill -0 "$watchdog_containerboot_pid" 2>/dev/null; do
    "$watchdog_tailscale_bin" debug daemon-logs 2>&1 | monitor_log_stream
    watchdog_monitor_status=$?

    if [ "$watchdog_monitor_status" -eq 75 ]; then
      return 0
    fi

    watchdog_sleep 5
  done
}

probe_forever() {
  trap watchdog_child_exit TERM INT

  watchdog_consecutive_failures=0

  watchdog_sleep "$watchdog_startup_grace"

  while kill -0 "$watchdog_containerboot_pid" 2>/dev/null; do
    if probe_once; then
      watchdog_consecutive_failures=0
    else
      watchdog_consecutive_failures=$((watchdog_consecutive_failures + 1))
      watchdog_log \
        "health probe failed (${watchdog_consecutive_failures}/${watchdog_probe_failures_limit})"

      if [ "$watchdog_consecutive_failures" -ge "$watchdog_probe_failures_limit" ]; then
        request_recovery \
          "$watchdog_consecutive_failures consecutive daemon, Serve, or Console probe failures"
        return 0
      fi
    fi

    watchdog_sleep "$watchdog_probe_interval"
  done
}

shutdown() {
  if [ -n "$watchdog_containerboot_pid" ]; then
    kill -TERM "$watchdog_containerboot_pid" 2>/dev/null || true
  fi
}

trap shutdown TERM INT

"$watchdog_containerboot_bin" &
watchdog_containerboot_pid=$!

monitor_daemon_logs &
watchdog_monitor_pid=$!

probe_forever &
watchdog_probe_pid=$!

wait "$watchdog_containerboot_pid"
watchdog_status=$?

watchdog_stop "$watchdog_monitor_pid"
watchdog_stop "$watchdog_probe_pid"

# A shell blocked in a child command can report the watchdog's deliberate
# SIGTERM as 128 + SIGTERM even when it has a TERM trap. Treat that shutdown as
# clean while preserving every other unexpected containerboot exit status.
if [ "$watchdog_status" -eq 143 ]; then
  watchdog_status=0
fi

exit "$watchdog_status"
