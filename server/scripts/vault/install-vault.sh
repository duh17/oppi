#!/bin/bash
# Root-only installer for the Oppi credential vault. Run by the signed package's
# postinstall or explicitly with sudo. Creates the hidden role user, root-owned
# folders, root-owned admin entrypoint, broker LaunchDaemon and installed marker/config.
# Credentials never live here: the broker creates its encrypted store later.
set -euo pipefail

PERSISTENT_ROOT="/Library/Application Support/OppiVault"
BROKER_HOME="/var/oppi-vault"
# Persistent across reboots: macOS empties /var/run at boot (see paths.ts).
RUNTIME_ROOT="/private/var/oppi-vault-run"
RUN_DIR="$RUNTIME_ROOT/run"
ROLE_USER="_oppi-vault"
ROLE_GROUP="oppi-vault"
PLIST="/Library/LaunchDaemons/com.oppi.vault.plist"
APP_DIR="$PERSISTENT_ROOT/app"
BIN_DIR="$PERSISTENT_ROOT/bin"
ADMIN_BIN="$BIN_DIR/oppi-vault-admin"

if [ "$(id -u)" -ne 0 ]; then
  echo "install-vault.sh must run as root (sudo)" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Bun reads bunfig.toml and .env from the current folder: run every root step from /.
cd /

OWNER_NAME="${OPPI_VAULT_OWNER:-${SUDO_USER:-}}"
# macOS Installer invokes postinstall with 4 positional args ($1=pkg, $2=dst, $3=vol, $4=root).
# Accept those positional args gracefully while still supporting --owner <name> for direct runs.
if [ "$#" -gt 0 ] && [[ "$1" == -* ]]; then
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --owner) OWNER_NAME="$2"; shift 2 ;;
      --owner=*) OWNER_NAME="${1#--owner=}"; shift ;;
      *) echo "Unknown argument: $1" >&2; exit 1 ;;
    esac
  done
fi

if [ -z "$OWNER_NAME" ] || [ "$OWNER_NAME" = "root" ]; then
  OWNER_NAME="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
fi
if [ -z "$OWNER_NAME" ] || [ "$OWNER_NAME" = "root" ] || ! id "$OWNER_NAME" >/dev/null 2>&1; then
  echo "Pass --owner <macOS user name> (the Oppi server owner)" >&2
  exit 1
fi
OWNER_UID="$(id -u "$OWNER_NAME")"
OWNER_HOME="$(dscl . -read "/Users/$OWNER_NAME" NFSHomeDirectory | awk '{print $2}')"
[ -n "$OWNER_HOME" ] || { echo "Cannot resolve home for $OWNER_NAME" >&2; exit 1; }
OWNER_GROUP="$(id -g "$OWNER_NAME")"

# Allocate hidden system GID and UID in the < 500 system range with collision checks.
# If a prior disable left _oppi-vault behind (e.g. macOS TCC refused user deletion over SSH),
# reuse its PrimaryGroupID for oppi-vault when free so group ownership stays aligned.
if ! dscl . -read "/Groups/$ROLE_GROUP" >/dev/null 2>&1; then
  EXISTING_USER_GID=""
  if id "$ROLE_USER" >/dev/null 2>&1; then
    EXISTING_USER_GID="$(id -g "$ROLE_USER" 2>/dev/null || true)"
  fi
  if [ -n "$EXISTING_USER_GID" ] && ! dscl . -list /Groups PrimaryGroupID | awk '{print $2}' | grep -qx "$EXISTING_USER_GID"; then
    CANDIDATE_GID="$EXISTING_USER_GID"
  else
    CANDIDATE_GID=380
    while dscl . -list /Groups PrimaryGroupID | awk '{print $2}' | grep -qx "$CANDIDATE_GID"; do
      CANDIDATE_GID=$((CANDIDATE_GID + 1))
      if [ "$CANDIDATE_GID" -ge 500 ]; then
        echo "No free system PrimaryGroupID available under 500" >&2
        exit 1
      fi
    done
  fi
  dscl . -create "/Groups/$ROLE_GROUP"
  dscl . -create "/Groups/$ROLE_GROUP" PrimaryGroupID "$CANDIDATE_GID"
fi
ROLE_GROUP_ID="$(dscl . -read "/Groups/$ROLE_GROUP" PrimaryGroupID | awk '{print $2}')"

if ! id "$ROLE_USER" >/dev/null 2>&1; then
  ROLE_UID=380
  while dscl . -list /Users UniqueID | awk '{print $2}' | grep -qx "$ROLE_UID"; do
    ROLE_UID=$((ROLE_UID + 1))
    if [ "$ROLE_UID" -ge 500 ]; then
      echo "No free system UniqueID available under 500" >&2
      exit 1
    fi
  done
  dscl . -create "/Users/$ROLE_USER"
  dscl . -create "/Users/$ROLE_USER" UserShell /usr/bin/false
  dscl . -create "/Users/$ROLE_USER" RealName "Oppi Vault Broker"
  dscl . -create "/Users/$ROLE_USER" UniqueID "$ROLE_UID"
  dscl . -create "/Users/$ROLE_USER" PrimaryGroupID "$ROLE_GROUP_ID"
  dscl . -create "/Users/$ROLE_USER" NFSHomeDirectory "$BROKER_HOME"
  dscl . -create "/Users/$ROLE_USER" IsHidden 1
  dscl . -create "/Users/$ROLE_USER" Password '*'
fi
# A failed earlier run may have created the record before setting Password; fill it in.
if ! dscl . -read "/Users/$ROLE_USER" Password 2>/dev/null | grep -q '^Password:'; then
  dscl . -create "/Users/$ROLE_USER" Password '*'
fi
if [ "$(id -g "$ROLE_USER")" != "$ROLE_GROUP_ID" ]; then
  dscl . -create "/Users/$ROLE_USER" PrimaryGroupID "$ROLE_GROUP_ID"
fi
ROLE_UID="$(id -u "$ROLE_USER")"

# The owner is in the broker group so it can connect to sockets and read the public CA.
OWNER_WAS_MEMBER=0
if id -Gn "$OWNER_NAME" | tr ' ' '\n' | grep -qx "$ROLE_GROUP"; then
  OWNER_WAS_MEMBER=1
fi
dseditgroup -o edit -a "$OWNER_NAME" -t user "$ROLE_GROUP" >/dev/null 2>&1 || true

install -d -o root -g wheel -m 0755 "$PERSISTENT_ROOT"
install -d -o root -g wheel -m 0755 "$BIN_DIR"
install -d -o "$ROLE_UID" -g "$ROLE_GROUP_ID" -m 0700 "$BROKER_HOME"
install -d -o "$ROLE_UID" -g "$ROLE_GROUP_ID" -m 0700 "$BROKER_HOME/store"
install -d -o "$ROLE_UID" -g "$ROLE_GROUP_ID" -m 0700 "$BROKER_HOME/logs"
touch "$BROKER_HOME/logs/broker.log"
chown "$ROLE_UID:$ROLE_GROUP_ID" "$BROKER_HOME/logs/broker.log"
chmod 0600 "$BROKER_HOME/logs/broker.log"

# Exclude the encrypted store and vault key from Time Machine backups.
if command -v tmutil >/dev/null 2>&1; then
  tmutil addexclusion "$BROKER_HOME/store" >/dev/null 2>&1 || true
fi

# Runtime root is root-owned; the socket folder is owned by the role user, group includes the
# owner, mode 0750 so the owner can connect but cannot unlink or replace the folder/sockets.
install -d -o root -g wheel -m 0755 "$RUNTIME_ROOT"
install -d -o "$ROLE_UID" -g "$ROLE_GROUP_ID" -m 0750 "$RUN_DIR"

# Broker code and standalone Bun runtime: every parent is root-owned and not writable by admin.
install -d -o root -g wheel -m 0755 "$APP_DIR"
if [ -d "$SCRIPT_DIR/payload" ]; then
  cp -R "$SCRIPT_DIR/payload/." "$APP_DIR/"
fi
if [ ! -x "$APP_DIR/runtime/bun" ] || [ ! -f "$APP_DIR/server/dist/src/vault/broker-main.js" ] || [ ! -f "$APP_DIR/server/dist/src/vault/admin-main.js" ] || [ ! -f "$APP_DIR/bin/oppi-vault-admin" ]; then
  echo "Broker payload missing under $APP_DIR" >&2
  exit 1
fi
chown -R root:wheel "$APP_DIR"
chmod -R go-w "$APP_DIR"

# Install the packaged root-owned admin entrypoint inside /Library/Application Support/OppiVault/bin.
install -o root -g wheel -m 0755 "$APP_DIR/bin/oppi-vault-admin" "$ADMIN_BIN.tmp.$$"
mv -f "$ADMIN_BIN.tmp.$$" "$ADMIN_BIN"

ROUTES_PATH="$PERSISTENT_ROOT/routes.json"
if [ ! -f "$ROUTES_PATH" ]; then
  printf '{"version":1,"routes":[]}\n' > "$ROUTES_PATH.tmp.$$"
  chown root:wheel "$ROUTES_PATH.tmp.$$"
  chmod 0644 "$ROUTES_PATH.tmp.$$"
  mv -f "$ROUTES_PATH.tmp.$$" "$ROUTES_PATH"
else
  chown root:wheel "$ROUTES_PATH"
  chmod 0644 "$ROUTES_PATH"
fi

# Write config.json atomically via the packaged Bun runtime (no shell-interpolated JSON), with a
# clean environment and no bunfig.toml or .env loading.
CONFIG_TMP="$PERSISTENT_ROOT/config.json.tmp.$$"
/usr/bin/env -i HOME=/var/empty PATH=/usr/bin:/bin \
  OWNER_UID="$OWNER_UID" ROLE_UID="$ROLE_UID" OWNER_GROUP="$OWNER_GROUP" \
  ROLE_GROUP_ID="$ROLE_GROUP_ID" OWNER_NAME="$OWNER_NAME" OWNER_HOME="$OWNER_HOME" \
  "$APP_DIR/runtime/bun" --no-env-file --config=/dev/null -e '
    const payload = {
      ownerUid: Number(process.env.OWNER_UID),
      roleUid: Number(process.env.ROLE_UID),
      ownerGroup: Number(process.env.OWNER_GROUP),
      roleGroup: Number(process.env.ROLE_GROUP_ID),
      ownerUser: process.env.OWNER_NAME,
      ownerHome: process.env.OWNER_HOME,
    };
    process.stdout.write(`${JSON.stringify(payload, null, 2)}\n`);
  ' > "$CONFIG_TMP"
chown root:wheel "$CONFIG_TMP"
chmod 0644 "$CONFIG_TMP"
mv -f "$CONFIG_TMP" "$PERSISTENT_ROOT/config.json"

PLIST_TMP="$PLIST.tmp.$$"
cat > "$PLIST_TMP" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.oppi.vault</string>
  <key>UserName</key><string>$ROLE_USER</string>
  <key>GroupName</key><string>$ROLE_GROUP</string>
  <key>Umask</key><integer>63</integer>
  <key>WorkingDirectory</key><string>/</string>
  <key>ProgramArguments</key>
  <array>
    <string>$APP_DIR/runtime/bun</string>
    <string>--no-env-file</string>
    <string>--config=/dev/null</string>
    <string>$APP_DIR/server/dist/src/vault/broker-main.js</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$BROKER_HOME/logs/broker.log</string>
  <key>StandardErrorPath</key><string>$BROKER_HOME/logs/broker.log</string>
</dict>
</plist>
PLIST
chown root:wheel "$PLIST_TMP"
chmod 0644 "$PLIST_TMP"
mv -f "$PLIST_TMP" "$PLIST"

launchctl bootout system/com.oppi.vault >/dev/null 2>&1 || true
launchctl bootstrap system "$PLIST"

# Root-owned marker last: once present the server fails closed if the broker is not available.
MARKER_TMP="$PERSISTENT_ROOT/installed.tmp.$$"
printf 'installed\n' > "$MARKER_TMP"
chown root:wheel "$MARKER_TMP"
chmod 0644 "$MARKER_TMP"
mv -f "$MARKER_TMP" "$PERSISTENT_ROOT/installed"

echo "Oppi vault installed (owner $OWNER_NAME uid $OWNER_UID, role $ROLE_USER uid $ROLE_UID)."
if [ "$OWNER_WAS_MEMBER" -eq 0 ]; then
  echo "Note: $OWNER_NAME was added to group $ROLE_GROUP. Restart the Oppi server (and open a fresh login/terminal session) so its process group list includes $ROLE_GROUP."
fi
