#!/usr/bin/env bash
# Machine-wide counting semaphore for heavy commands, so ten agents cannot start ten cold
# Xcode builds and three full server suites at once (load 100-175 on a 32-core Mac Studio).
#
#   scripts/heavy.sh <class> -- <command...>
#
# Classes and slot counts (env override in parentheses):
#   xcode-build  2   build / build-for-testing phases      (OPPI_HEAVY_XCODE_BUILD)
#   server-full  2   full vitest suite, plugin checks      (OPPI_HEAVY_SERVER_FULL)
#   ui-suite     8   simulator test phases (sim-pool takes it) (OPPI_HEAVY_UI_SUITE)
#   sim-first-boot 1 sim-pool's first boot of a new or erased simulator (OPPI_HEAVY_SIM_FIRST_BOOT)
# ui-suite matches the default iPhone pool's 8 run slots, so a land gate's 6 unit shards fit beside
# two other simulator test runs.
#
# Other env: OPPI_HEAVY_DIR (slot files, default ~/Library/Caches/oppi-heavy),
# OPPI_HEAVY_POLL (seconds between retries while every slot is busy, default 5),
# OPPI_HEAVY_PARENT_PID (a waiting job gives up with status 143 once this process is gone, so
# a killed pre-push hook does not leave queued jobs that later run for nobody; a waiting job
# also gives up when it has been orphaned to init). A free slot runs regardless, except behind a
# waiting gate job (see Fairness) or on a busy machine (see Load admission).
#
# Fairness: there is no queue. A waiter retries every OPPI_HEAVY_POLL seconds and a newcomer
# tries at once, so a newcomer can take a slot that freed between a waiter's polls. The land gate
# comes first: a waiting job with LAND_QUEUE_BATCH set (the pre-push hook and batch-gate.ts export
# it) leaves a marker next to the slot files, and while that marker's pid is alive a non-gate
# newcomer for the same class takes no slot and waits behind it. Stale markers are ignored, gate
# jobs never defer to each other or to themselves, and a held class still runs nested use directly.
#
# Load admission: a non-gate job takes no slot while the 1-minute load average is above
# OPPI_HEAVY_MAX_LOAD (default twice the core count, `sysctl hw.ncpu`: at a load of 48 on 32 cores
# 40% of the processor was idle) or the memory pressure level
# (`kern.memorystatus_vm_pressure_level`) is not 1, normal: the land queue's memory rule, with load
# in place of its CPU-idle sample, which takes seconds to read. A reading that fails never blocks.
# Like the land queue, a job that has waited OPPI_HEAVY_LOAD_WAIT seconds (default 1800) for the
# machine to settle starts regardless; 0 turns admission off. Gate jobs and nested use skip it.
#
# Status, for whoever shows the machine's heavy work: each job that is not nested keeps
# $OPPI_HEAVY_DIR/status/<class>.<pid>.json, {pid, class, state: "waiting"|"holding",
# reason?: "slots"|"gate"|"load" (waiting only), since (epoch s), session
# ($OPPI_CALLER_SESSION_ID or null), cwd, gate (bool), cmd (its first 200 characters)}. It is
# rewritten when the state or reason changes and removed when the job exits; a killed job leaves
# it behind, so a reader ignores a file whose pid is dead (and the next job removes it, as it does
# one whose live pid now runs a command that does not contain the file's cmd). Each wait
# that ends with a slot appends one line to $OPPI_HEAVY_DIR/waits.jsonl, {class, pid, session,
# cwd, gate, reason (the one that held it longest), start, end, waitedSec}, and the job prints
# the seconds it waited to stderr as it starts.
#
# sim-pool takes xcode-build, sim-first-boot and ui-suite slots itself (clients/apple/scripts/sim-pool-build.ts:
# flock(2) on these same slot files, the same env knobs, gate markers, load admission, status
# files and wait log), so `sim-pool run` needs no heavy.sh wrapper. Its ui-suite slot covers the
# test phase only (ui-shards, unit-shards and e2e.sh all run their tests through `sim-pool run`).
# sim-pool's wait for a ui-suite slot gives up after OPPI_SIM_POOL_WAIT seconds (default 1800, the
# gate wait, even for a plain run).
#
# The kernel holds each slot through lockf(1) exactly as long as the command runs; a crashed
# holder frees its slot at once, so there is no stale-lock takeover logic. The command's exit
# status is passed through. Nested use of a class already held by an ancestor runs directly.
set -euo pipefail
[[ $# -ge 1 ]] || { echo "usage: heavy.sh <class> -- <command...>" >&2; exit 2; }
class="$1"; shift
[[ "${1:-}" == "--" ]] && shift
[[ $# -ge 1 ]] || { echo "heavy.sh: missing command" >&2; exit 2; }
case "$class" in
  xcode-build) slots="${OPPI_HEAVY_XCODE_BUILD:-2}" ;;
  server-full) slots="${OPPI_HEAVY_SERVER_FULL:-2}" ;;
  ui-suite) slots="${OPPI_HEAVY_UI_SUITE:-8}" ;;
  sim-first-boot) slots="${OPPI_HEAVY_SIM_FIRST_BOOT:-1}" ;;
  *) echo "heavy.sh: unknown class $class" >&2; exit 2 ;;
esac
[[ "$slots" =~ ^[1-9][0-9]*$ ]] || { echo "heavy.sh: invalid slot count '$slots' for $class" >&2; exit 2; }
# Nested use (a command inside a job that already holds this class) must not deadlock.
if [[ "${OPPI_HEAVY_HELD:-}" == *":$class:"* ]]; then exec "$@"; fi
load_wait="${OPPI_HEAVY_LOAD_WAIT:-1800}"
[[ "$load_wait" =~ ^[0-9]+$ ]] || { echo "heavy.sh: invalid OPPI_HEAVY_LOAD_WAIT '$load_wait'" >&2; exit 2; }
max_load="${OPPI_HEAVY_MAX_LOAD:-}"
[[ -z "$max_load" || "$max_load" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "heavy.sh: invalid OPPI_HEAVY_MAX_LOAD '$max_load'" >&2; exit 2; }
dir="${OPPI_HEAVY_DIR:-$HOME/Library/Caches/oppi-heavy}"; mkdir -p "$dir"
export OPPI_HEAVY_HELD="${OPPI_HEAVY_HELD:-:}$class:"
started="$(mktemp -u -t oppi-heavy)"
# Gate priority (see Fairness): LAND_QUEUE_BATCH marks a land-gate job. While it waits it keeps
# $gate_waiting_dir/$class.$$ fresh, and a non-gate newcomer that sees a live pid there stands aside.
gate_waiting_dir="$dir/gate-waiting"
gate_marker="$gate_waiting_dir/$class.$$"
is_gate=0
if [[ -n "${LAND_QUEUE_BATCH:-}" ]]; then is_gate=1; fi
# True while a gate job waits for this class. A marker whose pid is gone is a killed waiter: not a
# hold, and removed here so the directory cannot grow with them.
gate_waiting() {
  local marker name pid
  for marker in "$gate_waiting_dir/$class".*; do
    if [[ ! -e "$marker" ]]; then continue; fi
    name="${marker##*/}"; pid="${name#"$class".}"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then return 0; fi
    rm -f "$marker"
  done
  return 1
}

# Status file and wait log (see Status).
status_dir="$dir/status"
status_file="$status_dir/$class.$$.json"
waits_log="$dir/waits.jsonl"
mkdir -p "$status_dir"
json_string() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  printf '"%s"' "${s//[[:cntrl:]]/}"
}
# A killed job's file names a dead pid: remove it, as gate_waiting does its markers. A pid reused
# by another process keeps its file until that process exits; readers that need certainty check
# the pid themselves.
for stale in "$status_dir"/*.json; do
  [[ -e "$stale" ]] || continue
  stale_pid="${stale%.json}"; stale_pid="${stale_pid##*.}"
  [[ "$stale_pid" =~ ^[0-9]+$ ]] || continue
  kill -0 "$stale_pid" 2>/dev/null && continue
  rm -f "$stale"
done
gate_json=false; [[ $is_gate -eq 1 ]] && gate_json=true
session_json=null; [[ -n "${OPPI_CALLER_SESSION_ID:-}" ]] && printf -v session_json '%s' "$(json_string "$OPPI_CALLER_SESSION_ID")"
cmd_text="$*"
printf -v cwd_json '%s' "$(json_string "$PWD")"
printf -v cmd_json '%s' "$(json_string "${cmd_text:0:200}")"
# status_json <state> <since> [reason]
status_json() {
  local reason_field=""
  [[ -n "${3:-}" ]] && reason_field=",\"reason\":\"$3\""
  printf '{"pid":%d,"class":"%s","state":"%s"%s,"since":%d,"session":%s,"cwd":%s,"gate":%s,"cmd":%s}' \
    "$$" "$class" "$1" "$reason_field" "$2" "$session_json" "$cwd_json" "$gate_json" "$cmd_json"
}
write_status() {
  status_json "$@" > "$status_file.tmp" && mv "$status_file.tmp" "$status_file"
}
trap 'rm -f "$started" "$gate_marker" "$status_file" "$status_file.tmp"' EXIT
parent_gone() {
  if [[ -n "${OPPI_HEAVY_PARENT_PID:-}" ]]; then ! kill -0 "$OPPI_HEAVY_PARENT_PID" 2>/dev/null; return; fi
  [[ "$(ps -o ppid= -p $$ | tr -d ' ')" == "1" ]]
}
# Prints why the machine is too busy to start a job, or returns 1 (see Load admission).
pressure_reason() {
  local load level reasons=""
  load="$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')" || load=""
  if [[ -n "$max_load" && "$load" =~ ^[0-9]+([.][0-9]+)?$ ]] && awk -v l="$load" -v m="$max_load" 'BEGIN { exit !(l > m) }'; then
    reasons="1-minute load $load > $max_load"
  fi
  level="$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null)" || level=""
  if [[ "$level" =~ ^[0-9]+$ && "$level" != 1 ]]; then
    reasons="${reasons:+$reasons, }memory pressure level $level (normal is 1)"
  fi
  [[ -n "$reasons" ]] || return 1
  echo "$reasons"
}

admission=0
if [[ $is_gate -eq 0 && "$load_wait" -gt 0 ]]; then
  admission=1
  [[ -n "$max_load" ]] || { max_load="$(sysctl -n hw.ncpu 2>/dev/null || true)"; [[ -z "$max_load" ]] || max_load=$((max_load * 2)); }
fi
wait_start=""; last_reason=""; last_tick=0; status_reason=""; announced=" "
waited_slots=0; waited_gate=0; waited_load=0
# Charge the seconds since the last round to the reason that held the job then.
charge() {
  local now="$1" spent
  [[ -n "$last_reason" ]] || return 0
  spent=$((now - last_tick))
  case "$last_reason" in
    slots) waited_slots=$((waited_slots + spent)) ;;
    gate) waited_gate=$((waited_gate + spent)) ;;
    load) waited_load=$((waited_load + spent)) ;;
  esac
}
while true; do
  reason=""
  busy=""
  if [[ $is_gate -eq 1 ]]; then
    # A gate job announces itself before it looks for a slot and refreshes the marker each round.
    mkdir -p "$gate_waiting_dir"
    printf '%s\n' "$$" > "$gate_marker"
  elif [[ $admission -eq 1 ]] && busy="$(pressure_reason)"; then
    reason=load
  elif gate_waiting; then
    # A gate job waits for this class: the next free slot is its turn, not ours.
    reason=gate
  fi
  if [[ -z "$reason" ]]; then
    now="$(date +%s)"
    holding="$(status_json holding "$now")"
    wait_line=""; wait_note=""
    if [[ -n "$wait_start" ]]; then
      charge "$now"
      # The reason with the most seconds; the latest one on a tie (a wait shorter than a second).
      top="$last_reason"
      case "$top" in slots) top_spent=$waited_slots ;; gate) top_spent=$waited_gate ;; *) top_spent=$waited_load ;; esac
      if [[ $waited_slots -gt $top_spent ]]; then top=slots; top_spent=$waited_slots; fi
      if [[ $waited_gate -gt $top_spent ]]; then top=gate; top_spent=$waited_gate; fi
      if [[ $waited_load -gt $top_spent ]]; then top=load; fi
      wait_line="$(printf '{"class":"%s","pid":%d,"session":%s,"cwd":%s,"gate":%s,"reason":"%s","start":%d,"end":%d,"waitedSec":%d}' \
        "$class" "$$" "$session_json" "$cwd_json" "$gate_json" "$top" "$wait_start" "$now" "$((now - wait_start))")"
      wait_note="[heavy] waited $((now - wait_start))s for a '$class' slot (mostly $top)"
    fi
    for ((i = 0; i < slots; i++)); do
      # -t 0: try without waiting. lockf exits 75 when the slot is busy, but the command may
      # also exit 75, so the command marks that it started before running. Inside the lock it also
      # drops the gate marker (a gate that holds a slot no longer makes newcomers wait), marks the
      # job holding, and logs the wait it ended.
      set +e
      /usr/bin/lockf -s -k -t 0 "$dir/$class.$i" /bin/bash -c '
        : > "$0"; rm -f "$1"
        { printf "%s\n" "$2" > "$3.tmp" && mv "$3.tmp" "$3"; } 2>/dev/null || true
        if [[ -n "$4" ]]; then printf "%s\n" "$4" >> "$5" 2>/dev/null || true; printf "%s\n" "$6" >&2; fi
        shift 6; exec "$@"' \
        "$started" "$gate_marker" "$holding" "$status_file" "$wait_line" "$waits_log" "$wait_note" "$@"
      rc=$?
      set -e
      if [[ $rc -eq 75 && ! -e "$started" ]]; then continue; fi
      exit $rc
    done
    reason=slots
  fi
  now="$(date +%s)"
  [[ -n "$wait_start" ]] || wait_start="$now"
  charge "$now"
  last_reason="$reason"; last_tick="$now"
  if [[ "$reason" != "$status_reason" ]]; then
    write_status waiting "$wait_start" "$reason"
    status_reason="$reason"
  fi
  if [[ "$announced" != *" $reason "* ]]; then
    case "$reason" in
      gate) echo "[heavy] a land-gate job is waiting for '$class'; waiting behind it" >&2 ;;
      load) echo "[heavy] the machine is busy ($busy); waiting to start '$class'" >&2 ;;
      *) echo "[heavy] all $slots '$class' slots busy; waiting" >&2 ;;
    esac
    announced+="$reason "
  fi
  if [[ $admission -eq 1 && $waited_load -ge $load_wait ]]; then
    echo "[heavy] starting '$class' anyway after waiting ${waited_load}s for the machine to settle" >&2
    admission=0
  fi
  # Checked only after a full round of slot attempts failed (or a gate job, or the load, took our
  # turn): a free slot always runs, and only a job that would keep waiting gives up.
  if parent_gone; then echo "[heavy] caller is gone; not starting '$class' job" >&2; exit 143; fi
  sleep "${OPPI_HEAVY_POLL:-5}"
done
