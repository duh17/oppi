# The app tests of one commit in a folder of their own: the second half of scripts/app-run.ts, which pushes the
# commit to $FOLDER/repo, sends this text to `bash -s` (over ssh, or here) after the variables it needs, and keeps
# stdin open. When stdin ends, the caller is gone and everything here stops.
#
#   FOLDER LOCK   below the home folder unless absolute; one app run at a time holds LOCK (flock)
#   SHA TREE      the commit under test, and its tree, compared before and after
#   REF           the ref it was pushed to, deleted at the end
#   COMMAND       run from clients/apple
#   WAIT RUN      seconds to wait for the turn; seconds for the run once it came
#   FLOOR_GB      free disk space needed before and during the run
#   OWN_SLOTS     1: use simulators of its own (Oppi-App-Run-N, beside the machine's pool) and delete them afterwards
#   FLAKES        the rerun ledger so far, base64
#
# Exits with the command's code; 75 and an `app-run-not-run <why>` line when it could not run or proves nothing.
# `app-run-turn` says that the turn came: the caller counts RUN from there, and stops the job when it is over.
# `app-run-file <name> <base64>` lines hand back what the run wrote: result, flakes, timings.
{
set -uo pipefail
not_run() { echo "app-run-not-run $*"; exit 75; }
tree_of() { local child; for child in $(pgrep -P "$1"); do tree_of "$child"; done; echo "$1"; }
free_gb() { df -g "$FOLDER" | awk 'NR == 2 { print $4 }'; }
# simctl can hang for good, and bash would wait for it with the lock in hand.
simctl() { perl -e '$limit = shift; $pid = fork; exec @ARGV unless $pid; $SIG{ALRM} = sub { kill 9, $pid; exit 124 }; alarm $limit; waitpid $pid, 0; exit($? >> 8 || $? & 127)' "${SIMCTL_LIMIT:-60}" xcrun simctl "$@"; }
# Only an app run makes simulators of this name, and one runs at a time: every one of them is ours to delete.
delete_simulators() {
  local device
  for device in $(simctl list devices | sed -nE 's/^ +Oppi-App-Run-[0-9]+ \(([0-9A-F-]{36})\).*/\1/p'); do
    simctl shutdown "$device" >/dev/null 2>&1
    simctl delete "$device" || echo "[app-run] could not delete simulator $device; the next run tries again" >&2
  done
}
others() { pgrep -x xcodebuild >/dev/null || pgrep -f 'extended-suite/run.sh' >/dev/null; }
CHILD="" SIMULATORS=0
finish() {
  trap - EXIT
  local pids i
  if [[ -n "$CHILD" ]]; then
    pids="$(tree_of "$CHILD")"
    kill -TERM $pids 2>/dev/null
    for ((i = 0; i < 60; i++)); do kill -0 $pids 2>/dev/null || break; sleep 0.5; done
    kill -KILL $pids 2>/dev/null
  fi
  [[ "$SIMULATORS" == 0 ]] || delete_simulators
  git -C "$FOLDER/repo" update-ref -d "$REF" 2>/dev/null
  # The products: gigabytes, and the machine's compile cache makes the next build a warm one.
  [[ -e clients/apple/.build ]] && rm -rf "$(cd -P clients/apple/.build && pwd)" clients/apple/.build
  kill "$WATCH" 2>/dev/null
}
# Ends the job when nobody waits for it any more, or its time is up.
still_wanted() {
  kill -0 "$WATCH" 2>/dev/null || exit 143 # Silent: nobody holds the other end of our output.
  ((SECONDS < LIMIT)) || not_run "its time is up"
}
room() { [[ "$(free_gb)" -ge "$FLOOR_GB" ]] || not_run "only $(free_gb) GB free $1; it needs $FLOOR_GB"; }

LIMIT=$((WAIT + RUN))
exec 9<&0 </dev/null
cat <&9 >/dev/null & WATCH=$!
trap finish EXIT
trap 'exit 143' HUP INT TERM
cd && FOLDER="$(cd -P "$FOLDER" && pwd -P)" || not_run "no folder $FOLDER"
exec 8>>"$LOCK" || not_run "cannot open the lock $LOCK"
while true; do
  if lockf -s -t 2 8; then
    [[ "$OWN_SLOTS" == 1 ]] && others || break
    # Not every job there takes the lock, and the extended suite takes it for its app lanes only: let it go meanwhile.
    BUSY="another build or suite was running"
    exec 8>&-; exec 8>>"$LOCK"
    sleep 5
  else
    BUSY="another app run held the machine"
  fi
  still_wanted
  ((SECONDS < WAIT)) || not_run "its turn did not come within the wait limit of ${WAIT}s: $BUSY"
done
echo "app-run-turn"
# The caller stops the job in time and says why; this later limit is for a lost connection.
LIMIT=$((SECONDS + RUN + 60))
cd "$FOLDER/repo" || not_run "no folder $FOLDER/repo"
# The machine's compile cache saves a few minutes and grows by gigabytes: it goes before the tests do, and a full run,
# which takes about 11 GB with a new cache and 6 without, then makes none.
SHARDS=2
# Half of the tests take 780 to 1,000 s there, all of them in one shard more, and the runner's own cap is 900 s.
export OPPI_UNIT_SHARD_TIMEOUT=1800
if [[ "$OWN_SLOTS" == 1 && "$(free_gb)" -lt $((FLOOR_GB + 8)) ]]; then
  echo "[app-run] emptying the compile cache: only $(free_gb) GB free"
  rm -rf "${OPPI_XCODE_CACHE_DIR:-$HOME/Library/Caches/oppi-xcode}"/*/cas/*
  # Each simulator takes about 3 GB while tests run, so with little room there is one, and the run takes longer.
  [[ "$(free_gb)" -ge $((FLOOR_GB + 12)) ]] || { export OPPI_SIM_POOL_COMPILATION_CACHE=0; SHARDS=1; }
fi
room "before the run"
git checkout --quiet --detach --force "$SHA" && git clean -fdxq -e server/node_modules -e clients/apple/Vendor || not_run "could not check out $SHA"
same_tree() { [[ "$(git rev-parse 'HEAD^{tree}')" == "$TREE" && -z "$(git status --porcelain)" ]]; }
same_tree || not_run "the checkout is not the tree $TREE before the run"
node server/scripts/ensure-installed-deps.mjs || not_run "could not install the server dependencies"
if [[ "$OWN_SLOTS" == 1 ]]; then
  export OPPI_SIM_POOL_NAME=Oppi-App-Run OPPI_SIM_POOL_SLOT_START=14 OPPI_SIM_POOL_COUNT=2 OPPI_UNIT_SHARDS="$SHARDS" OPPI_UI_SHARDS=2
  SIMULATORS=1
  delete_simulators # What a run that was cut off left behind.
fi
export OPPI_SIM_POOL_GATE=1 OPPI_SIM_POOL_IDLE_MINUTES=0
LEDGERS=.git/oppi
mkdir -p "$LEDGERS"
base64 -d <<< "$FLAKES" > "$LEDGERS/test-flakes.jsonl"
KNOWN="$(wc -l < "$LEDGERS/test-flakes.jsonl")"
rm -f "$LEDGERS/unit-shard-seconds.json"

(cd clients/apple && exec nice -n 10 bash -c "$COMMAND") 8>&- 9<&- & CHILD=$!
while kill -0 "$CHILD" 2>/dev/null; do
  sleep 2
  still_wanted
  room "during the run"
done
wait "$CHILD"; CODE=$?
CHILD=""
hand_back() { [[ -s "$2" ]] && echo "app-run-file $1 $(base64 < "$2" | tr -d '\n')"; }
tail -n "+$((KNOWN + 1))" "$LEDGERS/test-flakes.jsonl" > "$LEDGERS/new-flakes.jsonl"
hand_back flakes "$LEDGERS/new-flakes.jsonl"
hand_back result clients/apple/.build/unit-shards-last.json
hand_back timings "$LEDGERS/unit-shard-seconds.json"
if [[ "$CODE" -eq 0 ]]; then same_tree || not_run "the checkout is not the tree $TREE after the run"; fi
exit "$CODE"
}
