#!/usr/bin/env bash
# Extended suite runner: the deeper lanes no push or land gate runs (server coverage, which runs the
# full Node suite, an unsigned Release compile, the full E2E lane) against one commit, on a machine
# with time to spare. A driver on another machine pushes the commit there, sends this file over,
# starts it, and reads the result back with --status.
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
# repo's main checkout. Lanes run one after another, each through scripts/heavy.sh's slot class
# where one applies (sim-pool takes its own slots for E2E), so a run never competes with itself; the
# full server suite also boots VMs that time out under load. Each lane runs once. The e2e lane starts
# e2e.sh without this machine's provider credentials (every *_API_KEY, *_AUTH_TOKEN, *_OAUTH_TOKEN,
# *_IDENTITY_TOKEN and AWS_* variable, COPILOT_GITHUB_TOKEN, HF_TOKEN and
# GOOGLE_APPLICATION_CREDENTIALS, but OPENCODE_API_KEY when the lane model is OpenCode Go's): any
# other provider credential reaching the E2E server makes the app refuse sends. The lane model is
# e2e.sh's default unless OPPI_EXTENDED_SUITE_E2E_MODEL names one (<provider>/<model>, passed on
# as E2E_MODEL); a model from this machine's Pi models.json brings its key as written there.
#
# Results: each lane and each run appends one row to $STATE/results.jsonl
#   {"kind":"lane"|"run","runId","sha","name"?,"status","startedAt","finishedAt","seconds","log","reason"?,...}
# and $STATE/runs/<run-id>/run.json holds the run row. A lane that cannot run here is "skipped"
# with its reason. Run status: "fail" when a lane failed; "pass" only when every lane passed;
# "partial" when lanes passed and others were skipped (its reason names them); "error" when no lane
# ran. The newest 10 run folders are kept.
#
# Disk: a step (the checkout, then each lane) starts only when free space covers its estimated growth
# plus a margin of OPPI_EXTENDED_SUITE_MARGIN_GB (default 20) GB, so the machine keeps about that much
# free. There is no other floor.
#
# Env: OPPI_EXTENDED_SUITE_REPO (default ~/workspace/oppi), OPPI_EXTENDED_SUITE_STATE (default
# <repo>/.pi/extended-suite), OPPI_EXTENDED_SUITE_MARGIN_GB, OPPI_EXTENDED_SUITE_LANES (default
# "server-coverage ios-release e2e"), OPPI_EXTENDED_SUITE_E2E_MODEL.
set -uo pipefail
export PATH="/opt/homebrew/bin:$PATH"

REPO="${OPPI_EXTENDED_SUITE_REPO:-$HOME/workspace/oppi}"
STATE="${OPPI_EXTENDED_SUITE_STATE:-$REPO/.pi/extended-suite}"
WT="$STATE/worktree"
MARGIN_GB="${OPPI_EXTENDED_SUITE_MARGIN_GB:-20}"
LANES="${OPPI_EXTENDED_SUITE_LANES:-server-coverage ios-release e2e}"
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

lane_row() { # name status startedAt finishedAt seconds log [reason]
  local reason="" row
  [[ -n "${7:-}" ]] && reason=",\"reason\":$(json_str "$7")"
  row="{\"kind\":\"lane\",\"runId\":$(json_str "$RUN_ID"),\"sha\":$(json_str "$SHA"),\"name\":$(json_str "$1"),\"status\":$(json_str "$2"),\"startedAt\":$(json_str "$3"),\"finishedAt\":$(json_str "$4"),\"seconds\":$5,\"log\":$(json_str "$6")$reason}"
  printf '%s\n' "$row" >>"$STATE/results.jsonl"
  LANES_JSON+="${LANES_JSON:+,}$(json_str "$1"):{\"status\":$(json_str "$2"),\"seconds\":$5$reason}"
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

run_lane() { # name need_gb command...
  local name="$1" need="$2" reason started t0 status rc note=""
  shift 2
  reason="$(disk_block "$need")" || reason="disk: check failed"
  [[ -z "$reason" ]] || { skip_lane "$name" "$reason"; return; }
  started="$(now)"; t0=$SECONDS
  echo "[extended-suite] $name: started $started"
  (cd "$WT" && "$@") >"$DIR/$name.log" 2>&1
  rc=$?
  if [[ $rc -eq 0 ]]; then
    status=pass; ANY_PASS=1
  else
    status=fail; ANY_FAIL=1; note="exit $rc"
  fi
  lane_row "$name" "$status" "$started" "$(now)" $((SECONDS - t0)) "$DIR/$name.log" "$note"
}

# The Release device-SDK compile the pre-push hook's ios-release lane runs, unsigned, in a
# DerivedData of its own.
ios_release() {
  cd clients/apple || return 1
  source scripts/xcode-toolchain.sh && oppi_use_xcode_toolchain || return 1
  scripts/generate-project.sh || return 1
  scripts/ensure-prebuilt-frameworks.sh || return 1
  mkdir -p .build/extended-release
  ../../scripts/heavy.sh xcode-build -- xcodebuild -project Oppi.xcodeproj -scheme Oppi -configuration Release \
    -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath .build/extended-release CODE_SIGNING_ALLOWED=NO build
}

# Runs in run_lane's subshell, so the unset credentials stay set for the rest of the run. The
# names are the provider credentials Pi reads; only OpenCode Go's key, for its lane model, reaches
# the test server.
e2e() {
  local key
  for key in $(compgen -e); do
    case "$key" in
      OPENCODE_API_KEY) [[ $LANE_IS_OPENCODE_GO -eq 1 ]] || unset "$key" ;;
      *_API_KEY | *_AUTH_TOKEN | *_OAUTH_TOKEN | *_IDENTITY_TOKEN | AWS_* | COPILOT_GITHUB_TOKEN | HF_TOKEN | GOOGLE_APPLICATION_CREDENTIALS) unset "$key" ;;
    esac
  done
  [[ -n "$E2E_MODEL_REF" ]] && export E2E_MODEL="$E2E_MODEL_REF"
  E2E_ARTIFACT_DIR="$DIR/e2e" clients/apple/scripts/e2e.sh --native --group full-regression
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

xcode_app="$(head -n 1 "$WT/clients/apple/scripts/xcode-toolchain.txt" | tr -d '[:space:]')"
for lane in $LANES; do
  case "$lane" in
    server-coverage) run_lane server-coverage 1 bash -c 'cd server && ../scripts/heavy.sh server-full -- npm run test:gate:ci-coverage' ;;
    ios-release)
      if [[ ! -d "$xcode_app" ]]; then skip_lane ios-release "no $xcode_app on this machine"
      else run_lane ios-release 10 ios_release; fi
      ;;
    e2e)
      if [[ ! -d "$xcode_app" ]]; then skip_lane e2e "no $xcode_app on this machine"
      elif [[ $LANE_IS_OPENCODE_GO -eq 1 && -z "${OPENCODE_API_KEY:-}" ]] && ! jq -e '."opencode-go"' "$HOME/.pi/agent/auth.json" >/dev/null 2>&1; then
        skip_lane e2e "no OpenCode Go credential on this machine (the E2E model lane needs one)"
      else run_lane e2e 15 e2e; fi
      ;;
    *) skip_lane "$lane" "unknown lane" ;;
  esac
done

if [[ $ANY_FAIL -eq 1 ]]; then finish fail
elif [[ $ANY_PASS -eq 0 ]]; then finish error "no lane ran"
elif [[ -n "$SKIPPED" ]]; then finish partial "skipped: $SKIPPED"
else finish pass; fi
