#!/usr/bin/env bash
# Extended suite runner: everything the push/land gate no longer runs, so a nightly red names the
# failing tests and the change that caused them. Runs against one commit on a machine with time to
# spare. A driver on another machine pushes the commit there, sends this file over, starts it, and
# reads the result back with --status.
#
#   run.sh --start <run-id> <sha>   start a detached run; exits 3 when one is already in flight
#   run.sh --status [<run-id>]      print {"inFlight": <current.json>|null, "run": <run row>|null}
#   run.sh <run-id> <sha>           the run itself (what --start detaches)
#
# One run at a time: --start creates $STATE/current.json exclusively (ln) before it detaches. A
# current.json counts as in flight only while its pid is alive and that process's command names the
# run id, so a record left by a reboot (its pid since reused) does not block the next start.
#
# The commit is checked out detached in a worktree of its own ($STATE/worktree), never in the
# repo's main checkout. Lanes run one after another in the order named by OPPI_EXTENDED_SUITE_LANES
# (default "harness server-bun server-coverage ios-release ios-unit e2e"), where one
# applies through scripts/heavy.sh's slot class (sim-pool takes its own slots for the Apple lanes),
# so a run never competes with itself: the full server suites boot VMs that time out under load.
#   harness         .githooks/pre-push --self-test: every script test and the hook's own fixtures.
#   server-bun      full `npm run test:bun` from server/ in the server-full slot, then the two
#                   built-in plugins' bun test suites (background-jobs, subagents).
#   server-coverage the full Node suite (npm run test:gate:ci-coverage) in the server-full slot.
#   ios-release     unsigned Release device-SDK compile, then its DerivedData is deleted.
#   ios-unit        the full OppiTests suite via unit-shards --scheme Oppi, so e2e reuses its build.
#   e2e             e2e.sh --native --group full-regression, last; when it fails with 1-5 tests the
#                   runner retries just those tests once with --native --only-testing each, and
#                   passes with "flaked" when they all pass. One rerun, never more; a rerun that
#                   names no failing test (a crash) keeps the first run's ids.
# The e2e lane starts e2e.sh without this machine's provider credentials (every *_API_KEY,
# *_AUTH_TOKEN, *_OAUTH_TOKEN, *_IDENTITY_TOKEN and AWS_* variable, COPILOT_GITHUB_TOKEN, HF_TOKEN
# and GOOGLE_APPLICATION_CREDENTIALS, but OPENCODE_API_KEY when the lane model is OpenCode Go's):
# any other provider credential reaching the E2E server makes the app refuse sends. The lane model is
# e2e.sh's default unless OPPI_EXTENDED_SUITE_E2E_MODEL names one (<provider>/<model>, passed on
# as E2E_MODEL); a model from this machine's Pi models.json brings its key as written there.
#
# Results: each lane and each run appends one row to $STATE/results.jsonl
#   {"kind":"lane"|"run","runId","sha","name"?,"status","startedAt","finishedAt","seconds","log",
#    "reason"?,"failed"?,"flaked"?}
# and $STATE/runs/<run-id>/run.json holds the run row. A failed lane's row carries "failed": [test
# ids] read from its log (a log naming no test: up to five unique 'error:' lines, worktree path stripped);
# a failed lane with none gets [] (an e2e rerun that names none keeps the first run's ids). An e2e
# lane whose failed tests all passed on the one rerun passes and carries "flaked": [ids]. A lane
# that cannot run here is "skipped" with its reason. Run status:
# "fail" when a lane failed; "pass" only when every lane passed; "partial" when lanes passed and
# others were skipped (its reason names them); "error" when no lane ran. The newest 10 run folders
# are kept.
#
# Disk: a step (the checkout, then each lane) starts only when free space covers its estimated growth
# plus a margin of OPPI_EXTENDED_SUITE_MARGIN_GB (default 20) GB, so the machine keeps about that much
# free. There is no other floor. Each compile lane removes its own DerivedData when it ends, so a
# night's compiles do not eat into the later lanes' room.
#
# OPPI_EXTENDED_SUITE_APP_LOCK names the lock of this machine's app runs (scripts/app-run.ts, `lock` in its
# configuration; below the home folder unless absolute): each Apple lane holds it, so they take turns.
#
# Env: OPPI_EXTENDED_SUITE_REPO (default ~/workspace/oppi), OPPI_EXTENDED_SUITE_STATE (default
# <repo>/.pi/extended-suite), OPPI_EXTENDED_SUITE_MARGIN_GB, OPPI_EXTENDED_SUITE_LANES (default
# "harness server-bun server-coverage ios-release ios-unit e2e"),
# OPPI_EXTENDED_SUITE_E2E_MODEL, OPPI_EXTENDED_SUITE_APP_LOCK,
# OPPI_EXTENDED_SUITE_APP_LOCK_WAIT (seconds, default 3600; then the lane is skipped).
set -uo pipefail
# The pinned Bun lives in ~/.bun/bin; /opt/homebrew/bin's bun can be older, so keep it after.
export PATH="$HOME/.bun/bin:$PATH"
case ":$PATH:" in *:/opt/homebrew/bin:*) ;; *) export PATH="$PATH:/opt/homebrew/bin" ;; esac
# Like the push gate, let sim-pool wait for its machine-wide slots (first boot, ui-suite) instead of
# failing after the 60 s developer default when this run's own shards queue behind each other.
export OPPI_SIM_POOL_GATE=1

REPO="${OPPI_EXTENDED_SUITE_REPO:-$HOME/workspace/oppi}"
STATE="${OPPI_EXTENDED_SUITE_STATE:-$REPO/.pi/extended-suite}"
WT="$STATE/worktree"
MARGIN_GB="${OPPI_EXTENDED_SUITE_MARGIN_GB:-20}"
LANES="${OPPI_EXTENDED_SUITE_LANES:-harness server-bun server-coverage ios-release ios-unit e2e}"
E2E_MODEL_REF="${OPPI_EXTENDED_SUITE_E2E_MODEL:-}"
# e2e.sh's default lane model is OpenCode Go's.
LANE_IS_OPENCODE_GO=0
[[ -z "$E2E_MODEL_REF" || "$E2E_MODEL_REF" == opencode-go/* ]] && LANE_IS_OPENCODE_GO=1
KEEP_RUNS=10

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'\n'/ }"; s="${s//$'\t'/ }"
  printf '"%s"' "$s"
}
free_gb() { df -g "$STATE" | awk 'NR == 2 { print $4 }'; }
# current.json names a live run: its pid is alive and that process's command names its run id.
in_flight() {
  local pid id command
  [[ -f "$STATE/current.json" ]] || return 1
  pid="$(sed -nE 's/.*"pid":([0-9]+).*/\1/p' "$STATE/current.json")"
  id="$(sed -nE 's/.*"runId":"([^"]+)".*/\1/p' "$STATE/current.json")"
  [[ -n "$pid" && -n "$id" ]] && command="$(ps -o command= -p "$pid" 2>/dev/null)" && [[ "$command" == *"$id"* ]]
}

mkdir -p "$STATE/runs"

case "${1:-}" in
  --status)
    printf '{"inFlight":'
    if in_flight; then cat "$STATE/current.json"; else printf 'null'; fi
    printf ',"run":'
    if [[ -n "${2:-}" && -f "$STATE/runs/$2/run.json" ]]; then cat "$STATE/runs/$2/run.json"; else printf 'null'; fi
    printf '}\n'
    exit 0
    ;;
  --start)
    run_id="${2:?run id}"; sha="${3:?sha}"
    [[ "$run_id" =~ ^[A-Za-z0-9._-]+$ && "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "run.sh: bad run id or sha" >&2; exit 2; }
    record() { # pid
      printf '{"runId":%s,"sha":%s,"pid":%s,"startedAt":%s,"log":%s}\n' "$(json_str "$run_id")" "$(json_str "$sha")" "$1" \
        "$(json_str "$(now)")" "$(json_str "$STATE/runs/$run_id/run.log")"
    }
    # Claim the slot under this starter's pid (its command names the run id too), then hand it to
    # the detached run. ln creates current.json with its content in one step, or fails when it
    # exists. A record whose process is gone is stale and is replaced once.
    tmp="$STATE/current.json.$$"
    record $$ >"$tmp"
    if ! ln "$tmp" "$STATE/current.json" 2>/dev/null; then
      if in_flight; then rm -f "$tmp"; echo "run.sh: a run is already in flight: $(cat "$STATE/current.json")" >&2; exit 3; fi
      rm -f "$STATE/current.json"
      ln "$tmp" "$STATE/current.json" 2>/dev/null || { rm -f "$tmp"; echo "run.sh: another start won the slot" >&2; exit 3; }
    fi
    rm -f "$tmp"
    mkdir -p "$STATE/runs/$run_id"
    nohup bash "$0" "$run_id" "$sha" </dev/null >"$STATE/runs/$run_id/run.log" 2>&1 &
    record $! >"$tmp" && mv -f "$tmp" "$STATE/current.json"
    cat "$STATE/current.json"
    exit 0
    ;;
esac

RUN_ID="${1:?usage: run.sh --start <run-id> <sha> | --status [<run-id>]}"
SHA="${2:?sha}"
DIR="$STATE/runs/$RUN_ID"
mkdir -p "$DIR"
RUN_STARTED="$(now)"
LANES_JSON=""
ANY_PASS=0
ANY_FAIL=0
SKIPPED=""
echo "[extended-suite] run $RUN_ID: $SHA, lanes: $LANES"

lane_row() { # name status startedAt finishedAt seconds log [reason] [extra json]
  local reason="" extra="${8:-}" row
  [[ -n "${7:-}" ]] && reason=",\"reason\":$(json_str "$7")"
  row="{\"kind\":\"lane\",\"runId\":$(json_str "$RUN_ID"),\"sha\":$(json_str "$SHA"),\"name\":$(json_str "$1"),\"status\":$(json_str "$2"),\"startedAt\":$(json_str "$3"),\"finishedAt\":$(json_str "$4"),\"seconds\":$5,\"log\":$(json_str "$6")$reason$extra}"
  printf '%s\n' "$row" >>"$STATE/results.jsonl"
  LANES_JSON+="${LANES_JSON:+,}$(json_str "$1"):{\"status\":$(json_str "$2"),\"seconds\":$5$reason$extra}"
  echo "[extended-suite] $1: $2${7:+ ($7)} in ${5}s, log $6"
}

skip_lane() {
  local t; t="$(now)"
  SKIPPED+="${SKIPPED:+; }$1 ($2)"
  lane_row "$1" skipped "$t" "$t" 0 "" "$2"
}

# Why a step needing $1 GB more may not run here, or nothing. A failed check blocks too.
disk_block() {
  local free
  free="$(free_gb)" && [[ "$free" =~ ^[0-9]+$ ]] || { echo "disk: could not read free space"; return; }
  if (( free < $1 + MARGIN_GB )); then
    echo "disk: ${free} GB free; this step needs about $1 GB plus a ${MARGIN_GB} GB margin"
  fi
}

# Test ids a lane's log names as failing, as a JSON array; empty for a log that names none.
test_failed_json() { # log
  local out
  out="$(cd "$WT" && bun scripts/gate-report.ts failed-tests "$1" 2>/dev/null)" || out=""
  [[ "$out" == \[*\] ]] || out="[]"
  printf '%s' "$out"
}

# A compile lane's log: the first five unique 'error:' lines, worktree path stripped, as JSON.
compile_failed_json() { # log
  local line seen="" out="" sep="" count=0
  while IFS= read -r line; do
    line="${line//$WT\//}"
    if printf '%s\n' "$seen" | grep -Fxq -e "$line"; then continue; fi
    seen+="$line"$'\n'
    out+="$sep$(json_str "$line")"
    sep=","
    count=$((count + 1))
    (( count >= 5 )) && break
  done < <(grep -E 'error:' "$1" 2>/dev/null || true)
  printf '[%s]' "$out"
}

# A lane that failed before naming a test (e2e.sh's model check) names its error lines instead.
lane_failed_json() { # lane log
  local out="[]"
  case "$1" in ios-release) ;; *) out="$(test_failed_json "$2")" ;; esac
  [[ "$out" != "[]" ]] || out="$(compile_failed_json "$2")"
  printf '%s' "$out"
}

run_lane() { # name need_gb command...
  local lock="${OPPI_EXTENDED_SUITE_APP_LOCK:-}"
  [[ "$1" == ios-* || "$1" == e2e ]] || lock=""
  if [[ -n "$lock" ]]; then
    [[ "$lock" == /* ]] || lock="$HOME/$lock"
    { exec 7>>"$lock"; } 2>/dev/null || { skip_lane "$1" "cannot open the app lock $lock"; return; }
    # Longer than the longest app run (scripts/app-run.ts, FULL_LIMIT).
    lockf -s -t "${OPPI_EXTENDED_SUITE_APP_LOCK_WAIT:-3600}" 7 || { exec 7>&-; skip_lane "$1" "app runs held $lock for ${OPPI_EXTENDED_SUITE_APP_LOCK_WAIT:-3600}s"; return; }
  fi
  # The lane's processes do not inherit the lock, so none that outlives the lane keeps it.
  run_lane_now "$@" 7>&-
  exec 7>&-
}

run_lane_now() { # name need_gb command...
  local name="$1" need="$2" reason started t0 status rc note="" extra="" failed="" flaked="" rerun_failed=""
  shift 2
  reason="$(disk_block "$need")" || reason="disk: check failed"
  [[ -z "$reason" ]] || { skip_lane "$name" "$reason"; return; }
  started="$(now)"; t0=$SECONDS
  echo "[extended-suite] $name: started $started"
  (cd "$WT" && "$@") >"$DIR/$name.log" 2>&1
  rc=$?
  if [[ $rc -ne 0 && "$name" == e2e ]]; then
    failed="$(test_failed_json "$DIR/e2e.log")"
    local count id sep="" ids_text=""
    count="$(printf '%s' "$failed" | jq 'length' 2>/dev/null)" || count=0
    if [[ "$count" =~ ^[0-9]+$ ]] && (( count >= 1 && count <= 5 )); then
      local -a rerun_args=()
      while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        rerun_args+=(--only-testing "$id")
        ids_text+="$sep$id"; sep=", "
      done < <(printf '%s' "$failed" | jq -r '.[]')
      echo "[extended-suite] e2e: rerunning $count failed test(s) once: $ids_text"
      (cd "$WT" && with_e2e_env env E2E_ARTIFACT_DIR="$DIR/e2e-rerun" "clients/apple/scripts/e2e.sh" --native "${rerun_args[@]}") >"$DIR/e2e-rerun.log" 2>&1
      local rerun_rc=$?
      {
        printf '\n===== e2e rerun (%s): %s =====\n' "$rerun_rc" "$ids_text"
        cat "$DIR/e2e-rerun.log"
      } >>"$DIR/$name.log"
      if [[ $rerun_rc -eq 0 ]]; then
        rc=0
        flaked="$failed"
      else
        rc=$rerun_rc
        rerun_failed="$(test_failed_json "$DIR/e2e-rerun.log")"
        # A crash names no test: keep the first run's failed ids.
        [[ "$rerun_failed" == "[]" ]] || failed="$rerun_failed"
      fi
    fi
  fi
  if [[ $rc -eq 0 ]]; then
    status=pass; ANY_PASS=1
    [[ -n "$flaked" ]] && extra=",\"flaked\":$flaked"
  else
    status=fail; ANY_FAIL=1; note="exit $rc"
    [[ -n "$failed" && "$failed" != "[]" ]] || failed="$(lane_failed_json "$name" "$DIR/$name.log")"
    extra=",\"failed\":$failed"
  fi
  lane_row "$name" "$status" "$started" "$(now)" $((SECONDS - t0)) "$DIR/$name.log" "$note" "$extra"
}

harness() { bash .githooks/pre-push --self-test; }

server_bun() {
  local rc=0 plugin
  # Half width on the 14-core mini keeps a test's 10 s timeout from starving under the full
  # Vitest fan-out; an explicit value wins.
  (cd server && OPPI_VITEST_MAX_WORKERS="${OPPI_VITEST_MAX_WORKERS:-4}" ../scripts/heavy.sh server-full -- npm run test:bun) || rc=1
  for plugin in background-jobs subagents; do
    (cd "server/plugins/$plugin" && bun test --silent) || rc=1
  done
  return $rc
}

ios_unit() { bun clients/apple/scripts/unit-shards.ts --scheme Oppi; }

# One compile lane under the pinned Xcode, in a heavy.sh xcode-build slot and a DerivedData of its
# own (created first: xcodebuild resolves an existing path through the .build link but keeps a
# missing one as spelled, and switching between spellings made it discard GhosttyVt's products as
# stale). The caller removes the DerivedData when the lane ends.
compile_lane() { # derived-data-folder xcodebuild args...
  local derived_data="$1"; shift
  (cd "$WT/clients/apple" || exit 1
   source scripts/xcode-toolchain.sh && oppi_use_xcode_toolchain || exit 1
   scripts/generate-project.sh || exit 1
   scripts/ensure-prebuilt-frameworks.sh || exit 1
   mkdir -p ".build/$derived_data" || exit 1
   ../../scripts/heavy.sh xcode-build -- xcodebuild -project Oppi.xcodeproj "$@" \
     -derivedDataPath ".build/$derived_data" CODE_SIGNING_ALLOWED=NO build)
}

ios_release() {
  compile_lane extended-release -scheme Oppi -configuration Release -sdk iphoneos -destination 'generic/platform=iOS'
}

# Runs in run_lane's subshell, so the unset credentials stay set for the rest of the run. The
# names are the provider credentials Pi reads; only OpenCode Go's key, for its lane model, reaches
# the test server.
with_e2e_env() {
  local key
  for key in $(compgen -e); do
    case "$key" in
      OPENCODE_API_KEY) [[ $LANE_IS_OPENCODE_GO -eq 1 ]] || unset "$key" ;;
      *_API_KEY | *_AUTH_TOKEN | *_OAUTH_TOKEN | *_IDENTITY_TOKEN | AWS_* | COPILOT_GITHUB_TOKEN | HF_TOKEN | GOOGLE_APPLICATION_CREDENTIALS) unset "$key" ;;
    esac
  done
  [[ -n "$E2E_MODEL_REF" ]] && export E2E_MODEL="$E2E_MODEL_REF"
  "$@"
}

e2e() {
  with_e2e_env env E2E_ARTIFACT_DIR="$DIR/e2e" clients/apple/scripts/e2e.sh --native --group full-regression
}

finish() { # status [reason]
  local reason="" row
  [[ -n "${2:-}" ]] && reason=",\"reason\":$(json_str "$2")"
  row="{\"kind\":\"run\",\"runId\":$(json_str "$RUN_ID"),\"sha\":$(json_str "$SHA"),\"status\":$(json_str "$1"),\"startedAt\":$(json_str "$RUN_STARTED"),\"finishedAt\":$(json_str "$(now)"),\"lanes\":{$LANES_JSON},\"log\":$(json_str "$DIR/run.log")$reason}"
  printf '%s\n' "$row" >"$DIR/run.json"
  printf '%s\n' "$row" >>"$STATE/results.jsonl"
  echo "[extended-suite] run $RUN_ID: $1${2:+ ($2)}"
  rm -f "$STATE/current.json"
  ls -1d "$STATE"/runs/*/ 2>/dev/null | sort -r | tail -n +$((KEEP_RUNS + 1)) | while IFS= read -r old; do rm -rf "$old"; done
  exit 0
}

skip_all() { local lane; for lane in $LANES; do skip_lane "$lane" "$1"; done; finish error "$1"; }

# Checkout and server dependencies (about 2 GB the first time).
reason="$(disk_block 2)" || reason="disk: check failed"
[[ -z "$reason" ]] || skip_all "$reason"
git -C "$REPO" cat-file -e "$SHA^{commit}" 2>/dev/null || skip_all "setup: $SHA is not in $REPO"
if [[ -e "$WT/.git" ]]; then
  git -C "$WT" checkout --quiet --detach --force "$SHA" || skip_all "setup: checkout failed"
else
  git -C "$REPO" worktree add --quiet --detach "$WT" "$SHA" || skip_all "setup: worktree add failed"
fi
(cd "$WT/server" && node scripts/ensure-installed-deps.mjs) >"$DIR/setup.log" 2>&1 || skip_all "setup: npm ci failed (see $DIR/setup.log)"
# The worktree's own TypeScript (server/node_modules/.bin/tsc); the mini has no global tsc, and
# the harness self-test runs `tsc --noEmit -p clients/apple/scripts/tsconfig.json`.
export PATH="$WT/server/node_modules/.bin:$PATH"

xcode_app="$(head -n 1 "$WT/clients/apple/scripts/xcode-toolchain.txt" | tr -d '[:space:]')"
if [[ -z "${DEVELOPER_DIR:-}" && -d "$xcode_app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="$xcode_app/Contents/Developer"
fi
for lane in $LANES; do
  case "$lane" in
    harness) run_lane harness 1 harness ;;
    server-bun) run_lane server-bun 2 server_bun ;;
    server-coverage) run_lane server-coverage 2 bash -c 'cd server && ../scripts/heavy.sh server-full -- npm run test:gate:ci-coverage' ;;
    ios-release)
      if [[ ! -d "$xcode_app" ]]; then skip_lane ios-release "no $xcode_app on this machine"
      else
        run_lane ios-release 6 ios_release
        rm -rf "$WT/clients/apple/.build/extended-release"
      fi
      ;;
    ios-unit)
      if [[ ! -d "$xcode_app" ]]; then skip_lane ios-unit "no $xcode_app on this machine"
      else run_lane ios-unit 6 ios_unit; fi
      ;;
    e2e)
      if [[ ! -d "$xcode_app" ]]; then skip_lane e2e "no $xcode_app on this machine"
      elif [[ $LANE_IS_OPENCODE_GO -eq 1 && -z "${OPENCODE_API_KEY:-}" ]] && ! jq -e '."opencode-go"' "$HOME/.pi/agent/auth.json" >/dev/null 2>&1; then
        skip_lane e2e "no OpenCode Go credential on this machine (the E2E model lane needs one)"
      else run_lane e2e 4 e2e; fi
      ;;
    *) skip_lane "$lane" "unknown lane" ;;
  esac
done

if [[ $ANY_FAIL -eq 1 ]]; then finish fail
elif [[ $ANY_PASS -eq 0 ]]; then finish error "no lane ran"
elif [[ -n "$SKIPPED" ]]; then finish partial "skipped: $SKIPPED"
else finish pass; fi
