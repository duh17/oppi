#!/usr/bin/env bash
# Fake `xcrun simctl` for sim-pool-lifecycle.test.ts, installed as <root>/bin/xcrun.
# A shell script on purpose: a pool command makes a dozen simctl calls, and a Bun script costs a
# runtime start per call (about 0.6 s when the temp directory holds hundreds of thousands of
# entries, far more on a loaded host).
#
# State lives in <root>/devices.tsv, one row per device: udid, name, state, device type, runtime,
# and CoreSimulator's lastUsedAt (empty until the device is used). Every call is appended to
# <root>/calls.log as "<subcommand> <args...>".
#
# `dataPathSize` is measured from the device's own data directory, the way simctl reports it, so a
# pass that clears caches sees the device shrink: <root> doubles as HOME for the pool.
dir="$(cd "$(dirname "$0")/.." && pwd)"
tool=$1
shift
sub=${1:-}
shift || true
{
  printf '%s' "$sub"
  for arg in "$@"; do printf ' %s' "$arg"; done
  printf '\n'
} >>"$dir/calls.log"
[ "$tool" = simctl ] || exit 127
devices="$dir/devices.tsv"

set_state() {
  awk -F'\t' -v OFS='\t' -v udid="$1" -v state="$2" '$1 == udid { $3 = state } 1' "$devices" >"$devices.tmp" &&
    mv "$devices.tmp" "$devices"
}

case "$sub" in
  list)
    if [ "${1:-}" = runtimes ]; then
      cat "$dir/runtimes.json"
      exit 0
    fi
    sizes="$dir/sizes.tsv"
    : >"$sizes"
    while IFS=$'\t' read -r udid _rest; do
      [ -n "$udid" ] || continue
      kib=$(du -sk "$dir/Library/Developer/CoreSimulator/Devices/$udid/data" 2>/dev/null | awk '{print $1}')
      printf '%s\t%s\n' "$udid" "${kib:-0}" >>"$sizes"
    done <"$devices"
    awk -F'\t' '
      BEGIN { printf "{\"devices\":{" }
      FILENAME == ARGV[1] { size[$1] = $2 * 1024; next }
      {
        if (!($5 in seen)) { seen[$5] = ++n; order[n] = $5 }
        row = sprintf("{\"udid\":\"%s\",\"name\":\"%s\",\"state\":\"%s\",\"isAvailable\":true,\"deviceTypeIdentifier\":\"%s\",\"dataPathSize\":%d", $1, $2, $3, $4, size[$1] + 0)
        if ($6 != "") row = row sprintf(",\"lastUsedAt\":\"%s\"", $6)
        row = row "}"
        rows[$5] = rows[$5] (rows[$5] == "" ? "" : ",") row
      }
      END {
        for (i = 1; i <= n; i++) printf "%s\"%s\":[%s]", (i > 1 ? "," : ""), order[i], rows[order[i]]
        printf "}}"
      }
    ' "$sizes" "$devices"
    ;;
  create)
    printf 'UDID-%s\t%s\tShutdown\t%s\t%s\t\n' "$1" "$1" "$2" "$3" >>"$devices"
    echo "UDID-$1"
    ;;
  boot) set_state "$1" Booted ;;
  shutdown)
    # FAKE_SIMCTL_REBOOT_AFTER_SHUTDOWN: another client boots the device again before the next list.
    [ -n "${FAKE_SIMCTL_REBOOT_AFTER_SHUTDOWN:-}" ] || set_state "$1" Shutdown
    ;;
  delete)
    [ -n "${1:-}" ] || exit 1
    awk -F'\t' -v OFS='\t' -v udid="$1" '$1 != udid' "$devices" >"$devices.tmp" && mv "$devices.tmp" "$devices"
    rm -rf "${dir:?}/Library/Developer/CoreSimulator/Devices/$1"
    ;;
  bootstatus | spawn | uninstall | keychain | privacy) ;;
  *) exit 127 ;;
esac
