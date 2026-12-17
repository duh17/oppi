import { PRODUCTION_VAULT_ADMIN_BIN } from "./paths.js";

const SHELL_SAFE = /^[A-Za-z0-9_@%+=:,./-]+$/;

/** One shell word: bare when it holds only safe characters, else single-quoted. */
export function shellQuote(value: string): string {
  if (SHELL_SAFE.test(value)) return value;
  return `'${value.replace(/'/g, `'\\''`)}'`;
}

/**
 * The command an owner pastes to run the root-owned admin binary: absolute paths, so no PATH
 * entry picks a different `sudo` or admin binary, and every argument quoted as one word.
 */
export function vaultAdminCommand(args: readonly string[]): string {
  return ["/usr/bin/sudo", PRODUCTION_VAULT_ADMIN_BIN, ...args].map(shellQuote).join(" ");
}

/** Developer ID team that signs OppiVault.pkg (DEVELOPMENT_TEAM in clients/apple/project.yml). */
export const VAULT_PACKAGE_TEAM_ID = "AZAQMY4SPZ";

/**
 * The command that installs the vault package. As root it copies the package into a fresh
 * root-owned folder in the sticky `/private/tmp` (never `$TMPDIR`, which a sudoers setting can
 * keep pointing into the owner's own temp folder, where the owner could swap the folder), so the
 * file checked is the file installed, then requires an Apple
 * distribution signature whose leaf is a Developer ID Installer certificate of Oppi's team: any
 * other valid signature is refused.
 */
export function vaultInstallCommand(pkg: string): string {
  const team = VAULT_PACKAGE_TEAM_ID;
  const script = [
    "set -euo pipefail",
    "dir=$(/usr/bin/mktemp -d /private/tmp/oppi-vault.XXXXXX)",
    'trap "/bin/rm -rf $dir" EXIT',
    '/bin/cp -- "$1" "$dir/OppiVault.pkg"',
    'out=$(/usr/sbin/pkgutil --check-signature "$dir/OppiVault.pkg") || { echo "OppiVault.pkg is not signed" >&2; exit 1; }',
    `if ! /usr/bin/grep -q "Status: signed by a developer certificate issued by Apple for distribution" <<< "$out" || ! /usr/bin/grep -Eq "^ +1\\. Developer ID Installer: .+ \\(${team}\\)$" <<< "$out"; then echo "OppiVault.pkg is not signed by Oppi's Developer ID team ${team}" >&2; exit 1; fi`,
    '/usr/sbin/installer -pkg "$dir/OppiVault.pkg" -target /',
  ].join("; ");
  return ["/usr/bin/sudo", "/bin/bash", "-c", script, "oppi-vault-install", pkg]
    .map(shellQuote)
    .join(" ");
}
