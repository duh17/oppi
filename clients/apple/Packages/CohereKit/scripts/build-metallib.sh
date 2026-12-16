#!/usr/bin/env bash
# Compiles CohereKit/Sources/CohereKit/*.metal with Metal language 4.0 into a
# separate Cohere.metallib so each host's default.metallib stays compatible with
# pre-Metal-4 devices (e.g. A13 running SSHTerminalMetal.metal).
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../Sources/CohereKit" && pwd)"
OUT_PATH="${1:-$BUILT_PRODUCTS_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Cohere.metallib}"
# Outside Xcode (no DERIVED_FILE_DIR), intermediates go in the package's SwiftPM build dir.
WORK_DIR="${DERIVED_FILE_DIR:-$SRC_DIR/../../.build}/cohere-metal"

mkdir -p "$WORK_DIR" "$(dirname "$OUT_PATH")"

IOS_DEPLOY="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}"
MACOS_DEPLOY="${MACOSX_DEPLOYMENT_TARGET:-26.0}"

case "${PLATFORM_NAME:-macosx}" in
  iphoneos)
    METAL_SDK="iphoneos"
    METAL_TARGET="air64-apple-ios${IOS_DEPLOY}"
    ;;
  iphonesimulator)
    METAL_SDK="iphonesimulator"
    METAL_TARGET="air64-apple-ios${IOS_DEPLOY}-simulator"
    ;;
  macosx)
    METAL_SDK="macosx"
    if [ "${IS_MACCATALYST:-NO}" = "YES" ]; then
      METAL_TARGET="air64-apple-ios${IOS_DEPLOY}-macabi"
    else
      METAL_TARGET="air64-apple-macos${MACOS_DEPLOY}"
    fi
    ;;
  *)
    METAL_SDK="macosx"
    METAL_TARGET="air64-apple-macos${MACOS_DEPLOY}"
    ;;
esac

METAL_FILES=()
for f in "$SRC_DIR"/*.metal; do
  [ -f "$f" ] && METAL_FILES+=("$f")
done

if [ "${#METAL_FILES[@]}" -eq 0 ]; then
  echo "error: no .metal files found in $SRC_DIR" >&2
  exit 1
fi

TARGET_STAMP="$WORK_DIR/target.stamp"
TARGET_KEY="${METAL_SDK}:${METAL_TARGET}"

needs_build=0
if [ ! -f "$OUT_PATH" ] || [ ! -f "$TARGET_STAMP" ] || [ "$(cat "$TARGET_STAMP")" != "$TARGET_KEY" ]; then
  needs_build=1
elif [ "$0" -nt "$OUT_PATH" ]; then
  needs_build=1
else
  for f in "${METAL_FILES[@]}"; do
    if [ "$f" -nt "$OUT_PATH" ]; then
      needs_build=1
      break
    fi
  done
fi

if [ "$needs_build" -eq 0 ]; then
  echo "note: Cohere.metallib up to date ($METAL_SDK, $METAL_TARGET -> $OUT_PATH)"
  exit 0
fi

AIR_FILES=()
for f in "${METAL_FILES[@]}"; do
  base="$(basename "$f" .metal)"
  air="$WORK_DIR/${base}.air"
  xcrun -sdk "$METAL_SDK" metal -std=metal4.0 -target "$METAL_TARGET" -O2 -c "$f" -o "$air"
  AIR_FILES+=("$air")
done

xcrun -sdk "$METAL_SDK" metallib "${AIR_FILES[@]}" -o "$OUT_PATH"
printf '%s' "$TARGET_KEY" > "$TARGET_STAMP"
echo "note: Built Cohere.metallib ($METAL_SDK, $METAL_TARGET) -> $OUT_PATH"
