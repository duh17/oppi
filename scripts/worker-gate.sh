#!/usr/bin/env bash
# The land gate, run on a worker's own branch before it asks to land: the batch gate the land
# queue runs (scripts/batch-gate.ts --with-pre-push, which runs .githooks/pre-push and its lanes
# beside its own), for HEAD against local main, with the --tests and --profiles the queue entry
# will carry. Exit 0 means the queue's gate would pass on this HEAD (rebased onto main, it tests the
# same paths unless main moved under them).
#
#   scripts/worker-gate.sh [--tests <filter>]... [--profiles <p>[,<p>]]...
#
# --tests and --profiles are land-queue `add`'s flags, passed to the gate as the queue passes them:
# each filter becomes `--test <filter>@<profiles>` (`--test <filter>` without --profiles).
#
# It is the gate's own code, so its plan and lanes are the gate's. The one difference is priority:
# this is not a land-queue batch (no LAND_QUEUE_BATCH), so every heavy.sh and sim-pool job it starts
# waits behind a waiting gate job and for load admission (scripts/heavy.sh). A run that only has a
# server lane holds the machine's one server-full slot for its whole run, so worker checks of the
# server take turns rather than starve one another; a run with Apple lanes does not hold it across
# the Apple build.
#
# Prints the plan, the lanes as they finish, each lane's verdict, and the log path; the full output
# is in <git common dir>/oppi/worker-gate-logs/.
set -euo pipefail

usage() { echo "usage: scripts/worker-gate.sh [--tests <filter>]... [--profiles <p>[,<p>]]..." >&2; exit 2; }
tests=()
profiles=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tests) [[ $# -ge 2 && -n "$2" ]] || usage; tests+=("$2"); shift 2 ;;
    --profiles)
      [[ $# -ge 2 && -n "$2" ]] || usage
      IFS=',' read -r -a parts <<< "$2"
      for part in "${parts[@]}"; do part="${part// /}"; [[ -n "$part" ]] && profiles+=("$part"); done
      shift 2
      ;;
    -h|--help) usage ;;
    *) echo "worker-gate: unknown argument $1" >&2; usage ;;
  esac
done

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# The land queue strips Git's variables from the gate (land-queue.ts gateCommand), and this run
# is no batch of its own.
while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(GIT_[A-Za-z0-9_]*\)=.*/\1/p' | grep -vx GIT_TERMINAL_PROMPT || true)
unset LAND_QUEUE_BATCH LAND_QUEUE_BRANCHES LAND_QUEUE_QUEUED_AT

# The gate tests a commit: the land queue's checkout is clean, so this one must be too.
if [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
  echo "worker-gate: commit or move the uncommitted changes first; the gate tests HEAD:" >&2
  git status --short >&2
  exit 2
fi
head="$(git rev-parse HEAD)"
base="$(git merge-base HEAD main)"
if [[ "$head" == "$base" ]]; then
  echo "worker-gate: HEAD has no commits that main lacks; nothing to gate."
  exit 0
fi
behind="$(git rev-list --count HEAD..main)"
[[ "$behind" -eq 0 ]] || echo "worker-gate: main has $behind commits this branch lacks; the queue tests HEAD rebased onto them."

# The queue's gate arguments (land-queue.ts runGate and gateTestArgs, scoped: this gate prints
# "batch-gate: profile-scope"). The push row is the queue's, with this branch's ref: a
# refs/heads/land-queue/ ref would make the hook export LAND_QUEUE_BATCH.
branch="$(git symbolic-ref --short -q HEAD || echo detached)"
scope=""
if [[ ${#profiles[@]} -gt 0 ]]; then scope="@$(IFS=','; echo "${profiles[*]}")"; fi
gate_args=(--worktree "$repo_root" --target main)
for filter in ${tests[@]+"${tests[@]}"}; do gate_args+=(--test "$filter$scope"); done
if [[ ${#profiles[@]} -gt 0 && ${#tests[@]} -eq 0 ]]; then
  echo "worker-gate: --profiles without --tests scopes nothing; the queue passes none either."
fi
gate_args+=(--with-pre-push "refs/heads/${branch#refs/heads/} $head refs/heads/main $base")

# The hook's own planner, for the server-full decision and the printed plan.
paths="$(mktemp -t oppi-worker-gate.XXXXXX)"
trap 'rm -f "$paths"' EXIT
git diff --name-only --diff-filter=ACMRD -z "$base" "$head" > "$paths"
plan="$(bun scripts/pre-push-plan.ts --paths0-file "$paths" --ranges "$base:$head" --format shell)"
server_mode="$(sed -n 's/^SERVER_MODE=//p' <<< "$plan")"
apple_mode="$(sed -n 's/^APPLE_MODE=//p' <<< "$plan")"
echo "worker-gate: plan for ${base:0:9}..${head:0:9}: $(grep -v '^APPLE_RELEASE_WHY=' <<< "$plan" | tr '\n' ' ')"
[[ ${#tests[@]} -eq 0 ]] || echo "worker-gate: named tests: ${tests[*]}${scope:+ (profiles ${scope#@})}"

gate=(bun scripts/batch-gate.ts "${gate_args[@]}")
if [[ "$server_mode" != "none" && "$apple_mode" == "none" ]]; then
  gate=(scripts/heavy.sh server-full -- "${gate[@]}")
fi

log_dir="$(git rev-parse --path-format=absolute --git-common-dir)/oppi/worker-gate-logs"
mkdir -p "$log_dir"
log="$log_dir/${branch//\//-}-$(date +%Y%m%d-%H%M%S)-${head:0:9}.log"
echo "worker-gate: log $log"
# Keep the last 20 logs.
while IFS= read -r old; do rm -f "$old"; done < <(ls -t "$log_dir"/*.log 2>/dev/null | tail -n +21)

started="$SECONDS"
set +e
"${gate[@]}" 2>&1 | tee "$log" \
  | grep --line-buffered -E '^\[pre-push\] (pre-push: [0-9]+ changed paths|\[[a-z-]+\] (passed|cache hit|FAILED|stopped|not run)|Pre-push gate)|^\[heavy\]|^\[batch-gate\] (pre-push|[a-z0-9-]+): (PASS|FAIL|CANCELLED|NOT RUN)'
status="${PIPESTATUS[0]}"
set -e

lanes="$(sed -nE 's/^\[pre-push\] \[([a-z-]+)\] (passed|cache hit|FAILED|stopped).*/\1 (\2)/p; s/^\[batch-gate\] ([a-z0-9-]+): (PASS|FAIL|CANCELLED|NOT RUN).*/\1 (\2)/p' "$log" | sort -u | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
verdict=PASS
[[ "$status" -eq 0 ]] || verdict="FAIL (exit $status)"
echo "worker-gate: $verdict in $((SECONDS - started))s; lanes: ${lanes:-none}"
echo "worker-gate: log $log"
exit "$status"
