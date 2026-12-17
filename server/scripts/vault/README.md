# Credential vault install (slice 1)

The credential vault is **experimental and off by default**. Standard mode (`~/.pi/agent/auth.json`, no `sudo`) stays the default.

Turn the feature on with:

```bash
oppi config set experimental.credentialVault true
```

and restart the Oppi server. The flag turns the experimental feature on. While it is off and no vault marker is installed, the app hides the vault section, enrollment/approval UI and vault push alerts, `oppi vault enable|disable|route|status` refuse with the flag's one-line message, the server runs no broker, migration, combined store or gateway, and every `/vault/*` route refuses. The root-owned `oppi-vault-admin` binary is not gated.

Security: `config.json` is owner-writable, so an agent can flip the flag. Once the vault is installed (the root-owned `/Library/Application Support/OppiVault/installed` marker exists), the vault stays on and visible regardless of the flag: the server keeps vault mode and fails closed even if the flag is off or removed, the vault section, `vault_changed` push alerts and `oppi vault` keep working, and `GET /vault/status` still reports it. Disabling the vault stays an explicit root-owned `oppi-vault-admin disable` action.

Known limit when turned on: the terminal `pi` CLI no longer finds keys the vault moved out of `~/.pi/agent/auth.json` — it must sign in separately, which stores a readable key in `auth.json` again. No `pi` CLI change is part of this work.

## Layout installed by `install-vault.sh`

- `/Library/Application Support/OppiVault` — `root:wheel 0755`; `installed` marker, `config.json` and `routes.json` are `root:wheel 0644`.
- `/Library/Application Support/OppiVault/bin/oppi-vault-admin` — `root:wheel 0755`; the sole root-owned admin CLI for approving/removing routes and disabling the vault. Never run owner-writable `oppi` under `sudo`. It starts the packaged Bun from `/` with a clean environment, `--no-env-file` and `--config=/dev/null`, so a `bunfig.toml` or `.env` in the folder you run it from is never loaded as root; the broker LaunchDaemon runs with the same flags.
- `/Library/Application Support/OppiVault/app` — `root:wheel` broker code, clean production `node_modules`, and a pinned standalone Bun runtime (verified at package build time with `otool -L` to link only `/usr/lib/*`; the installer does not rerun that check); no parent is writable by `admin`.
- `/var/oppi-vault` — role user `_oppi-vault` home, `0700`; encrypted store/key and CA key live under `store/` (`0700`, files `0600`, excluded from Time Machine via `tmutil addexclusion`); `logs/` is `0700`, `broker.log` is `0600`.
- `/private/var/oppi-vault-run` — `root:wheel 0755`, persistent across reboots (macOS empties `/var/run` at boot, and the role user could not recreate a folder there); `run/` is `_oppi-vault:oppi-vault 0750` (group includes the owner). Sockets are `0660` and the public CA cert is read from `run/ca.pem`; the owner can connect but cannot unlink or replace them.
- `/Library/LaunchDaemons/com.oppi.vault.plist` — `UserName` `_oppi-vault`, `GroupName` `oppi-vault`, `Umask` `63` (`0077`), `KeepAlive`, runs `broker-main.js` with the packaged standalone Bun runtime.

The broker (packaged Bun) accepts only the configured `ownerUid` on every Unix socket via `LOCAL_PEERCRED` (`getpeereid` through `bun:ffi` against `/usr/lib/libSystem.B.dylib`). The server, which runs on Node by default or on Bun, verifies the peer before connecting without a native addon: every parent of `run/` is root-owned and not group/other-writable, `run/` is owned by `roleUid` and not group/other-writable (only owner write, group `r-x`), and the socket is a real socket owned by `roleUid` (`lstat`, symlinks refused). Only the role user or root can then have bound it, and the owner cannot unlink or replace it between the check and connect; on Bun the server also checks the connected peer's uid with `getpeereid`.

## Install / update

`server/scripts/vault/build-vault-pkg.sh` builds the payload (verifying `otool -L` on the standalone Bun binary) and runs `productsign` with the Developer ID Installer identity (set `DEVELOPER_ID_INSTALLER`). On the Mac, install with the command `oppi vault enable --package <path>` prints. As root it copies the package into a fresh root-owned folder under the sticky `/private/tmp` (never `$TMPDIR`), accepts it only when `/usr/sbin/pkgutil --check-signature` reports an Apple distribution signature whose leaf is a Developer ID Installer certificate of team `AZAQMY4SPZ` (any other valid signature is refused), and runs `/usr/sbin/installer` on that copy, so the file checked is the file installed. A fork that signs with its own team changes `VAULT_PACKAGE_TEAM_ID` in `server/src/vault/admin-command.ts`.

The package postinstall creates the role user (with `Password '*'`, so it cannot log in), root-owned folders, root-owned `oppi-vault-admin`, LaunchDaemon, config and root-owned marker, and is safe to rerun. It does not run `otool` (a fresh Mac has no developer tools): the build recipe rejects a bundled Bun that links non-system dylibs before the package is signed. If the owner was newly added to group `oppi-vault`, restart the Oppi server (or re-login) so its process group list includes `oppi-vault`; the next server start migrates literal known-provider credentials under Pi's lock. The broker remembers which providers were migrated until each is replaced or signed in again, so the rekey reminder survives server restarts and reboots.

## Routes and opt-out

Always use the root-owned admin entrypoint through `/usr/bin/sudo` (never `sudo oppi`). The approval commands the app, `oppi vault status` and a refused request show are already in this form, with every argument quoted. `--credential-header` names the one header the route accepts the credential in, taken from the refused request; the proxy refuses the credential in any other header on that route. A refusal's first suggested command names the request's exact path, method and credential header (from the server gateway's request hints); when those cannot be known without guessing, the refusal says what to approve and emits no command instead of a `/` wildcard or a default header:

```bash
/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' route add \
  --provider anthropic --origin https://gateway.example.com --path /v1/messages \
  --methods POST --credential-header x-api-key --reason 'local gateway'

/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' route remove \
  --provider anthropic --origin https://gateway.example.com

/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' disable
/usr/bin/sudo '/Library/Application Support/OppiVault/bin/oppi-vault-admin' disable --restore-credentials
```

Both forms wait for the broker daemon to exit, remove all vault files and folders, remove the LaunchDaemon plist, forget the `com.oppi.vault` package receipt, and delete the `oppi-vault` group. Deleting the hidden `_oppi-vault` role user is best effort (macOS may require an "administer your computer" approval and refuse or stall without it); if the user remains, `disable` still finishes cleanly and prints `/usr/bin/sudo /usr/bin/dscl . -delete /Users/_oppi-vault`, and a later enable reuses the leftover user. Without `--restore-credentials`, `disable` removes the broker/store/app/marker and all vault folders so you sign in again; with `--restore-credentials`, it stops the broker first, reads the store as root, and hands the credentials to a child process that switches to the owner's user and group (from `config.json`) before it writes `~/.pi/agent/auth.json` (mode `0600`, refusing a symlinked file) under Pi's lock; root itself never writes in the owner's home. Deleting or editing any owner-writable file neither disables the vault nor exports a key.
