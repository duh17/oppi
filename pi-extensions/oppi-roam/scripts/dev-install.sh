#!/usr/bin/env bash
# Development only: links the installed Pi Roam and the server's Node types until @earendil-works/p4 is on npm.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
p4="${PI_ROAM_P4:-$HOME/Library/Application Support/Pi/Install/current/node_modules/@earendil-works/p4}"
[[ -f "$p4/package.json" ]] || { echo "no Pi Roam at $p4 (set PI_ROAM_P4)" >&2; exit 1; }
mkdir -p "$here/node_modules/@earendil-works" "$here/node_modules/@types"
ln -sfn "$p4" "$here/node_modules/@earendil-works/p4"
ln -sfn "$here/../../server/node_modules/@types/node" "$here/node_modules/@types/node"
