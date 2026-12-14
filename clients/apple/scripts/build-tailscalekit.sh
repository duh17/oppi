#!/usr/bin/env bash
# Builds the official TailscaleKit.xcframework (github.com/tailscale/libtailscale,
# swift/) for iOS device + simulator and places it where project.yml links it:
#   clients/apple/Vendor/TailscaleKit/TailscaleKit.xcframework
#
# Shared host cache (xcframework + BUILD_ID + LICENSE):
#   ~/Library/Caches/oppi-tailscalekit/<build-id>/
# Override the cache root with OPPI_TAILSCALEKIT_CACHE. Xcode checks linked
# XCFrameworks before any Run Script phase, so the Oppi preBuild phase cannot
# restore a missing copy; ensure-prebuilt-frameworks.sh runs this script before
# xcodebuild starts.
#
# Reuse order (cache/vendor hits do not require go, make, or xcodebuild):
#   1. Vendor stamp matches the pin → exit 0 (seed the cache if it is missing)
#   2. Else the shared cache matches the pin → copy into Vendor
#   3. Else build the Go c-archives with OMIT_FEATURES, make ios and ios-sim,
#      assemble the xcframework with each slice's dSYM, write Vendor and the
#      shared cache
#
# Every build adds Oppi's plain WireGuard tunnel to the pinned checkout:
# tailscalekit-wireguard.go becomes libtailscale's wireguard.go (same Go
# runtime and c-archive) and tailscalekit-wireguard.patch declares its
# tailscale_wg_* C entries in tailscale.h and the framework's TailscaleKit.h.
# The checkout is reset each build, so both are re-applied each time.
#
# Each slice carries its dSYM (xcodebuild -create-xcframework -debug-symbols),
# so an archive that embeds the framework copies the dSYM into its dSYMs folder
# and crashes inside TailscaleKit symbolicate.
#
# The output is not tracked: the Go c-archive makes it far larger than the
# repository's 5 MB file limit. A cache miss needs Go (cgo) and Xcode. Go
# module and build caches stay under clients/apple/.build/tailscalekit, and
# GOTOOLCHAIN=local prevents toolchain downloads, so nothing is installed
# outside the checkout.
#
# The frameworks are built unsigned (CODE_SIGNING_ALLOWED=NO). The Oppi target
# embeds them with codeSign: true, so Xcode signs them with the app identity.
#
# Usage: clients/apple/scripts/build-tailscalekit.sh [--force]
set -euo pipefail

LIBTAILSCALE_REPO="https://github.com/tailscale/libtailscale.git"
# Bump deliberately; the stamp file forces a rebuild when this changes.
# d1dc45d = libtailscale 0.2.0 (tailscale.com v1.104.1).
LIBTAILSCALE_COMMIT="d1dc45d039edb7759ecbee6ba2aea0c4bca884b8"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Bump a suffix whenever OMIT_FEATURES or GO_MODULE_FIXES change so stale
# vendor/cache copies rebuild. The wg- suffix is a hash of the WireGuard files,
# so any edit to them rebuilds on its own.
WG_HASH="$(cat "$SCRIPT_DIR/tailscalekit-wireguard.go" "$SCRIPT_DIR/tailscalekit-wireguard.patch" | shasum | cut -c1-12)"
# mods-v3 forced a rebuild after the Go 1.27.5 upgrade (net/http, encoding/json,
# mime/multipart fixes); a build below that floor fails (see GO_MIN_VERSION).
BUILD_ID="$LIBTAILSCALE_COMMIT-omit-v2-mods-v3-dsym-v1-wg-$WG_HASH"

# libtailscale d1dc45d still requires dependency versions with published Go
# advisories (x/net HTTP/2, html and IDNA, klauspost/compress frame panic,
# x/crypto openpgp, pkg/sftp request race). These are raised past libtailscale's
# go.mod after checkout; drop an entry once the pinned libtailscale commit
# requires at least that version.
GO_MODULE_FIXES=(
  golang.org/x/net@v0.64.0
  golang.org/x/crypto@v0.60.0
  github.com/klauspost/compress@v1.20.2
  github.com/pkg/sftp@v1.13.13
)

# tailscale.com feature tags compiled out (ts_omit_<name>; list them with
# `go run tailscale.com/cmd/featuretags --list` in the libtailscale checkout).
# Oppi's node is a userspace tsnet client: interactive login, IPN bus, status,
# the loopback SOCKS5 proxy, and tailscale_dial to tailnet peers by MagicDNS
# name or tailnet IP. Everything below is unused on that path.
#
# Must stay compiled in:
# - netstack, outboundproxy: the userspace stack and the loopback SOCKS5 proxy.
# - ipnbus: TailnetNodeController reads login URLs and run state from the bus.
# - udptransport, nattraversal: direct UDP to peers and hole punching through
#   NAT; without them a phone reaches most peers only through DERP relays.
# - peerapiclient: tsnet.Server.Close panics ("unreachable") without it.
# - tailnetlock: without it the node silently skips Tailnet Lock signature
#   checks, removing Lock's protection in tailnets that enable it.
# - clientmetrics, acme, serve: netstack and tsnet do not compile without them.
# MagicDNS names still resolve without `dns`: tsdial reads them from the netmap.
OMIT_FEATURES=(
  # Daemon, CLI, and host-integration features with no tsnet/iOS consumer.
  cli cliconndiag completion qrcodes doctor hujsonconf clientupdate
  desktop_sessions debug debugeventbus debugportmapper
  # Linux, cloud, and hardware integrations.
  iptables linuxdnsfight linkspeed listenrawdisco networkmanager resolved
  dbus sdnotify synology systray bird aws kube cloud tpm tap
  # Serving and advertising from this node.
  webclient ssh taildrop drive peerapiserver relayserver appconnectors
  advertiseexitnode advertiseroutes portlist wakeonlan capture netlog
  # Auth-key and policy sources Oppi does not use (it signs in interactively).
  oauthkey identityfederation syspolicy posture
  # Client extras: OS DNS config and split DNS, system HTTP proxies for control,
  # NAT-PMP/UPnP (the peer's tailscaled still maps ports), exit-node use,
  # health/captive-portal warnings and user metrics Oppi never reads, and log
  # upload to log.tailscale.com.
  dns useproxy portmapper useexitnode health captiveportal usermetrics logtail
)

APPLE_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK_DIR="$APPLE_ROOT/.build/tailscalekit"
SRC_DIR="$WORK_DIR/libtailscale"
OUT_DIR="$APPLE_ROOT/Vendor/TailscaleKit"
STAMP_FILE="$OUT_DIR/BUILD_ID"
CACHE_ROOT="${OPPI_TAILSCALEKIT_CACHE:-$HOME/Library/Caches/oppi-tailscalekit}"
CACHE_DIR="$CACHE_ROOT/$BUILD_ID"

fail() {
  echo "error: $*" >&2
  exit 1
}

copy_tree() {
  local src="$1"
  local dest="$2"
  if cp -cR "$src" "$dest" 2>/dev/null; then
    return
  fi
  cp -R "$src" "$dest"
}

# $1 = source dir containing TailscaleKit.xcframework and LICENSE
install_product() {
  local from="$1"
  local to="$2"
  local parent tmp
  parent="$(dirname "$to")"
  tmp="$parent/.$(basename "$to").$$"
  mkdir -p "$parent"
  rm -rf "$tmp"
  mkdir -p "$tmp"
  copy_tree "$from/TailscaleKit.xcframework" "$tmp/"
  cp "$from/LICENSE" "$tmp/LICENSE"
  echo "$BUILD_ID" >"$tmp/BUILD_ID"
  rm -rf "$to"
  mv "$tmp" "$to"
}

vendor_is_current() {
  [[ -d "$OUT_DIR/TailscaleKit.xcframework" && -f "$STAMP_FILE" ]] &&
    [[ "$(cat "$STAMP_FILE")" == "$BUILD_ID" ]]
}

cache_is_current() {
  [[ -d "$CACHE_DIR/TailscaleKit.xcframework" && -f "$CACHE_DIR/BUILD_ID" && -f "$CACHE_DIR/LICENSE" ]] &&
    [[ "$(cat "$CACHE_DIR/BUILD_ID")" == "$BUILD_ID" ]]
}

seed_cache_from_vendor() {
  if cache_is_current; then
    return
  fi
  if [[ ! -f "$OUT_DIR/LICENSE" ]]; then
    return
  fi
  install_product "$OUT_DIR" "$CACHE_DIR" ||
    echo "warning: TailscaleKit cache not updated at $CACHE_DIR" >&2
}

force=0
case "${1:-}" in
  "") ;;
  --force) force=1 ;;
  *) fail "unknown argument: $1 (usage: $0 [--force])" ;;
esac

if [[ $force -eq 0 ]]; then
  if vendor_is_current; then
    seed_cache_from_vendor
    echo "TailscaleKit.xcframework is current ($BUILD_ID)."
    exit 0
  fi
  if cache_is_current; then
    install_product "$CACHE_DIR" "$OUT_DIR"
    echo "Reused TailscaleKit.xcframework from $CACHE_DIR."
    exit 0
  fi
fi

command -v go >/dev/null 2>&1 || fail "Go is required to build libtailscale (cgo c-archive)."
# The framework links Go's standard library, and BUILD_ID does not name the Go
# version, so an older Go would stamp an unpatched build as current. Every Go
# before this floor carries standard-library advisories; ci_post_clone.sh keeps
# the same floor for Xcode Cloud. Bump both together.
GO_MIN_VERSION="1.27.5"
go_version="$(GOTOOLCHAIN=local go env GOVERSION)"
[[ "$go_version" =~ ^go([0-9]+)\.([0-9]+)(\.([0-9]+))? ]] || fail "cannot read the Go version ($go_version); need Go >= $GO_MIN_VERSION."
IFS=. read -r min_major min_minor min_patch <<<"$GO_MIN_VERSION"
(( BASH_REMATCH[1] * 1000000 + BASH_REMATCH[2] * 1000 + ${BASH_REMATCH[4]:-0} >= min_major * 1000000 + min_minor * 1000 + min_patch )) \
  || fail "$go_version is older than Go $GO_MIN_VERSION, whose standard library would ship in TailscaleKit with known advisories; upgrade Go."
# shellcheck source=xcode-toolchain.sh
source "$SCRIPT_DIR/xcode-toolchain.sh"
oppi_use_xcode_toolchain
command -v xcodebuild >/dev/null 2>&1 || fail "Xcode is required to build TailscaleKit."

mkdir -p "$WORK_DIR"
if [[ ! -d "$SRC_DIR/.git" ]]; then
  git init --quiet "$SRC_DIR"
  git -C "$SRC_DIR" remote add origin "$LIBTAILSCALE_REPO"
fi
git -C "$SRC_DIR" fetch --quiet --depth 1 origin "$LIBTAILSCALE_COMMIT"
git -C "$SRC_DIR" checkout --quiet --force "$LIBTAILSCALE_COMMIT"
git -C "$SRC_DIR" clean --quiet -fdx
git -C "$SRC_DIR" apply "$SCRIPT_DIR/tailscalekit-wireguard.patch"
cp "$SCRIPT_DIR/tailscalekit-wireguard.go" "$SRC_DIR/wireguard.go"

export GOMODCACHE="$WORK_DIR/gomodcache"
export GOCACHE="$WORK_DIR/gocache"
export GOFLAGS="-modcacherw"
export GOTOOLCHAIN="local"
# Newer Go toolchains enable the jsonv2 experiment by default. tailscale.com
# v1.94 did not compile with it (its github.com/go-json-experiment/json pin
# switched to an alias file that no longer matched encoding/json/v2). v1.104.1
# compiles either way; keep the Go 1.25 default so encoding/json behavior does
# not change with a toolchain bump.
export GOEXPERIMENT="nojsonv2"

(cd "$SRC_DIR" && go get "${GO_MODULE_FIXES[@]}")

# The upstream Makefile hardcodes `-tags ios` and command-line tags override
# GOFLAGS, so build its three c-archive targets here with the omit tags (same
# flags and CC wrappers otherwise). -trimpath keeps this machine's module-cache
# paths out of the shipped binary. Unlike upstream, keep Go's DWARF (no
# `-ldflags -w`): the Darwin linker leaves it in the archive's object, so only
# the framework's dSYM carries it and the shipped binary does not grow. Its
# archive rules have no prerequisites, so `make ios` and `make ios-sim` keep
# these files and only build the frameworks.
go_tags="ios"
for feature in "${OMIT_FEATURES[@]}"; do
  go_tags+=",ts_omit_$feature"
done
build_archive() {
  local out="$1" goarch="$2" cc="$3"
  (cd "$SRC_DIR" && CGO_ENABLED=1 GOOS=ios GOARCH="$goarch" CC="$SRC_DIR/swift/script/$cc" \
    go build -v -trimpath -tags "$go_tags" -o "$out" -buildmode=c-archive)
}
build_archive libtailscale_ios.a arm64 clangwrap-ios.sh
build_archive libtailscale_ios_sim_arm64.a arm64 clangwrap-ios-sim-arm.sh
build_archive libtailscale_ios_sim_x86_64.a amd64 clangwrap-ios-sim-x86.sh

(cd "$SRC_DIR/swift" && make ios-sim ios)

products="$SRC_DIR/swift/build/Build/Products"
built="$products/Release-iphonefat/TailscaleKit.xcframework"
xcframework_args=()
for sdk in iphoneos iphonesimulator; do
  framework="$products/Release-$sdk/TailscaleKit.framework"
  dsym="$products/Release-$sdk/TailscaleKit.framework.dSYM"
  [[ -d "$framework" ]] || fail "make did not produce $framework"
  # Release builds with dwarf-with-dsym; dsymutil ran at link time, before the strip below.
  [[ -d "$dsym" ]] || fail "make did not produce $dsym"
  # Fail if an upstream Makefile change rebuilt the archives without the omit tags.
  if grep -q "github.com/aws/aws-sdk-go-v2" "$framework/TailscaleKit"; then
    fail "TailscaleKit still contains omitted features; check libtailscale's Makefile archive rules"
  fi
  grep -q " _tailscale_wg_start$" <(nm -gU "$framework/TailscaleKit") ||
    fail "TailscaleKit does not export tailscale_wg_start; check the WireGuard patch"
  # Xcode does not strip prebuilt frameworks it embeds. Drop local and debug
  # symbols (~2 MB); the dSYM keeps them, Go tracebacks use pclntab, and
  # exported C/Swift symbols stay. Stripping keeps the UUID the dSYM matches.
  strip -x -S "$framework/TailscaleKit"
  xcframework_args+=(-framework "$framework" -debug-symbols "$dsym")
done
rm -rf "$built"
mkdir -p "$(dirname "$built")"
xcodebuild -create-xcframework "${xcframework_args[@]}" -output "$built"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
copy_tree "$built" "$OUT_DIR/"
cp "$SRC_DIR/LICENSE" "$OUT_DIR/LICENSE"
echo "$BUILD_ID" >"$STAMP_FILE"
install_product "$OUT_DIR" "$CACHE_DIR" ||
  echo "warning: TailscaleKit cache not updated at $CACHE_DIR" >&2
echo "Built $OUT_DIR/TailscaleKit.xcframework ($BUILD_ID)."
