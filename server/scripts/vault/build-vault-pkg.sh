#!/bin/bash
# Recipe for the Developer ID-signed OppiVault installer package.
# Builds a root-owned payload with a pinned standalone Bun runtime (verified with otool -L
# to link only /usr/lib/* system libraries), the compiled broker and admin entrypoints,
# clean production node_modules built from package-lock.json, and the postinstall script.
# Nothing in the package comes from the owner's home or a repo node_modules tree.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)" # server/
OUT_DIR="${OUT_DIR:-$ROOT/dist/vault-pkg}"
BUN_BIN="${BUN_BIN:-$(command -v bun)}"
SIGN_ID="${DEVELOPER_ID_INSTALLER:-Developer ID Installer: Oppi}"

if [ -z "$BUN_BIN" ] || [ ! -x "$BUN_BIN" ]; then
  echo "Standalone bun binary not found; set BUN_BIN to a pinned standalone bun binary." >&2
  exit 1
fi

# Reject any runtime that links owner-writable or non-system dylibs (e.g. /opt/homebrew, @rpath).
NON_SYSTEM_LIBS="$(otool -L "$BUN_BIN" | tail -n +2 | awk '{print $1}' | grep -vE '^/usr/lib/' || true)"
if [ -n "$NON_SYSTEM_LIBS" ]; then
  echo "Refusing to package $BUN_BIN: links non-system dynamic libraries:" >&2
  echo "$NON_SYSTEM_LIBS" >&2
  exit 1
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/payload/server/dist" "$OUT_DIR/payload/runtime" "$OUT_DIR/payload/bin" "$OUT_DIR/scripts"

(cd "$ROOT" && npm run build)
cp -R "$ROOT/dist/." "$OUT_DIR/payload/server/dist/"
rm -rf "$OUT_DIR/payload/server/dist/vault-pkg"
install -m 0755 "$BUN_BIN" "$OUT_DIR/payload/runtime/bun"

# Build clean production-only node_modules from package-lock.json.
cp "$ROOT/package.json" "$ROOT/package-lock.json" "$OUT_DIR/payload/server/"
(cd "$OUT_DIR/payload/server" && npm ci --omit=dev --ignore-scripts)

# Root-owned admin entrypoint; postinstall copies it to /Library/Application Support/OppiVault/bin.
install -m 0755 "$ROOT/scripts/vault/oppi-vault-admin" "$OUT_DIR/payload/bin/oppi-vault-admin"

cp "$ROOT/scripts/vault/install-vault.sh" "$OUT_DIR/scripts/postinstall"
cat > "$OUT_DIR/scripts/preinstall" <<'SH'
#!/bin/bash
set -e
launchctl bootout system/com.oppi.vault >/dev/null 2>&1 || true
SH
chmod +x "$OUT_DIR/scripts/postinstall" "$OUT_DIR/scripts/preinstall"

# Single component package carrying both the root-owned payload and pre/postinstall scripts.
pkgbuild --root "$OUT_DIR/payload" \
  --scripts "$OUT_DIR/scripts" \
  --identifier "com.oppi.vault" \
  --version "${OPPI_VERSION:-0.0.0}" \
  --ownership recommended \
  --install-location "/Library/Application Support/OppiVault/app" \
  "$OUT_DIR/OppiVault-component.pkg"
productbuild --package "$OUT_DIR/OppiVault-component.pkg" \
  "$OUT_DIR/OppiVault-unsigned.pkg"
productsign --sign "$SIGN_ID" "$OUT_DIR/OppiVault-unsigned.pkg" "$OUT_DIR/OppiVault.pkg"
pkgutil --check-signature "$OUT_DIR/OppiVault.pkg"
echo "Signed package: $OUT_DIR/OppiVault.pkg"
