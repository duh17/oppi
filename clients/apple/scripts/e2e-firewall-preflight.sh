#!/usr/bin/env bash
# Fails an E2E run at once when macOS's application firewall blocks the node its server runs on.
#
# The firewall keeps one rule per resolved binary path, and a Homebrew node upgrade lands a new path
# (/opt/homebrew/Cellar/node/<version>/bin/node) that the rule for the old one does not cover.
# Nothing looks wrong then: pairing over loopback still works, the server stays healthy, and every
# UI test spends its ~23 s timeout failing to pair against the LAN invite host (58 red tests a night
# for three nights, 2026-11-25..27).
#
# Usage: e2e-firewall-preflight.sh [--host HOST] [--node PATH] | self-test
# Exit 0 when pairing can reach the server; 1 with the fix on stderr when the firewall blocks it.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: e2e-firewall-preflight.sh [--host HOST] [--node PATH] | self-test

Fails when the macOS application firewall blocks incoming connections to the node an E2E server
serves from. Loopback regardless: the firewall does not filter it, so an invite host of 127.0.0.1
pairs however node is listed.

  --host HOST   Invite host the app pairs against (default: ipconfig's en0, like e2e.sh).
  --node PATH   Server's node binary (default: `node` on PATH). Resolved through symlinks first.
  self-test     Fixture cases over a stubbed socketfilterfw; needs no root and no firewall change.
EOF
}

# socketfilterfw's own answer for one binary. Looked up on PATH first so the self-test can stub it;
# the real one lives in /usr/libexec, which is not on PATH.
socketfilterfw_path() {
    local found
    found="$(command -v socketfilterfw || true)"
    [[ -n "$found" ]] || found=/usr/libexec/ApplicationFirewall/socketfilterfw
    [[ -x "$found" ]] || return 1
    printf '%s\n' "$found"
}

# The path the firewall keeps its rule under: the binary the kernel execs, not the PATH symlink.
# (Homebrew's /opt/homebrew/bin/node is a symlink into the Cellar, and only the Cellar path is listed.)
# /bin/realpath fails on a path that does not exist, and the firewall has no rule for one either;
# an unresolved path is the same answer as an allowed one, so it never fails the run.
resolved_path() {
    local path="$1"
    case "$path" in
        */*) ;;
        *) path="$(command -v "$path" || printf '%s' "$path")" ;;
    esac
    realpath "$path" 2>/dev/null || printf '%s\n' "$path"
}

# 0 with the setup error when pairing will fail on the firewall, 1 when it will not.
firewall_blocks_pairing() {
    local host="$1" node="$2" tool state answer real
    case "$host" in
        127.*|localhost|::1|\[::1\]) return 1 ;;
    esac
    [[ -n "$node" ]] || return 1
    tool="$(socketfilterfw_path)" || return 1
    state="$("$tool" --getglobalstate 2>/dev/null || true)"
    case "$state" in
        *"State = 1"*|*"is enabled"*) ;;
        # Off, or a state this cannot read: never fail a run on a firewall that is not filtering.
        *) return 1 ;;
    esac
    real="$(resolved_path "$node")"
    answer="$("$tool" --getappblocked "$real" 2>/dev/null || true)"
    case "$answer" in
        *"is blocked"*) ;;
        *) return 1 ;;
    esac
    cat >&2 <<EOF
[e2e] ERROR: the macOS application firewall blocks incoming connections to the node this E2E server runs on:
[e2e]   $real
[e2e] The server itself pairs over loopback, so no setup step fails; instead every UI test spends
[e2e] ~23 s timing out while pairing against $host. Allow it and rerun:
[e2e]   sudo /usr/libexec/ApplicationFirewall/socketfilterfw --unblockapp "$real"
[e2e] or let it in System Settings > Network > Firewall > Options.
EOF
    return 0
}

run_self_test() {
    local real status case_failed=0
    SELF_TEST_TMP="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/oppi-e2e-firewall.XXXXXX")" && pwd -P)"
    local tmp="$SELF_TEST_TMP"
    trap 'rm -rf "${SELF_TEST_TMP:-}"' EXIT

    # A node the way Homebrew installs it: a real binary in the Cellar, a symlink on PATH. The
    # firewall lists the Cellar path, which is the bug this preflight exists for.
    mkdir -p "$tmp/cellar/node/bin" "$tmp/homebrew/bin" "$tmp/fw"
    printf '#!/bin/sh\n' > "$tmp/cellar/node/bin/node"
    chmod +x "$tmp/cellar/node/bin/node"
    ln -s "$tmp/cellar/node/bin/node" "$tmp/homebrew/bin/node"
    real="$tmp/cellar/node/bin/node"
    printf '%s\n' "$real" > "$tmp/fw/blocked"
    cat > "$tmp/fw/socketfilterfw" <<'STUB'
#!/bin/sh
# Stands in for /usr/libexec/ApplicationFirewall/socketfilterfw in the self-test only.
dir="$(cd "$(dirname "$0")" && pwd -P)"
case "${1:-}" in
    --getglobalstate) cat "$dir/state" ;;
    --getappblocked)
        if grep -qxF -- "${2:-}" "$dir/blocked" 2>/dev/null; then
            echo "Incoming connection to ${2:-} is blocked."
        else
            echo "Incoming connection to ${2:-} is permitted."
        fi
        ;;
    *) echo "stub: unsupported $*" >&2; exit 2 ;;
esac
STUB
    chmod +x "$tmp/fw/socketfilterfw"
    local stub_path="$tmp/fw:$PATH"

    # check <name> <expected exit> <PATH> <host> <node> <setup error expected: yes|no>
    check() {
        local name="$1" expected="$2" path="$3" host="$4" node="$5" error_expected="$6"
        local out
        set +e
        out="$(PATH="$path" "$0" --host "$host" --node "$node" 2>&1)"
        status=$?
        set -e
        if [[ "$status" -ne "$expected" ]]; then
            echo "self-test: $name: expected exit $expected, got $status: $out" >&2
            case_failed=1
            return
        fi
        if [[ "$error_expected" == "yes" ]]; then
            if [[ "$out" != *"$real"* || "$out" != *"--unblockapp \"$real\""* ]]; then
                echo "self-test: $name: the setup error must name the blocked path and its fix: $out" >&2
                case_failed=1
            fi
        elif [[ -n "$out" ]]; then
            echo "self-test: $name: a run the firewall does not block must print nothing: $out" >&2
            case_failed=1
        fi
    }

    echo "Firewall is enabled. (State = 1)" > "$tmp/fw/state"
    check "blocked holds the real path, passed as the Homebrew symlink" 1 "$stub_path" "192.168.68.66" "$tmp/homebrew/bin/node" yes
    check "a blocked app is fine on loopback" 0 "$stub_path" "127.0.0.1" "$tmp/homebrew/bin/node" no
    check "a blocked app is fine on localhost" 0 "$stub_path" "localhost" "$tmp/homebrew/bin/node" no
    check "a node the block list does not name" 0 "$stub_path" "192.168.68.66" "$tmp/homebrew/bin/other-node" no
    echo "Firewall is disabled. (State = 0)" > "$tmp/fw/state"
    check "a blocked app is fine when the firewall is off" 0 "$stub_path" "192.168.68.66" "$tmp/homebrew/bin/node" no
    echo "Firewall is enabled. (State = 1)" > "$tmp/fw/state"
    # The real socketfilterfw, unfaked: a binary no block list names pairs normally.
    check "real socketfilterfw with an allowed binary" 0 "$PATH" "192.168.68.66" "/bin/cat" no

    [[ "$case_failed" -eq 0 ]] || exit 1
    echo "e2e firewall preflight self-test passed."
}

main() {
    local host="" node=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            self-test)
                [[ $# -eq 1 ]] || { usage >&2; exit 2; }
                run_self_test
                return 0
                ;;
            --host)
                [[ $# -ge 2 ]] || { usage >&2; exit 2; }
                host="$2"
                shift 2
                ;;
            --node)
                [[ $# -ge 2 ]] || { usage >&2; exit 2; }
                node="$2"
                shift 2
                ;;
            -h|--help) usage; return 0 ;;
            *) usage >&2; return 2 ;;
        esac
    done
    [[ -n "$host" ]] || host="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo 127.0.0.1)"
    [[ -n "$node" ]] || node="$(command -v node || true)"
    if firewall_blocks_pairing "$host" "$node"; then
        return 1
    fi
    return 0
}

main "$@"
