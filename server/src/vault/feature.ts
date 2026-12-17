import { credentialVaultFlagOn } from "../settings/config-settings.js";
import type { ServerConfig } from "../types.js";
import { productionVaultPaths, vaultMarkerPresent, type VaultPaths } from "./paths.js";

/** The one line `oppi vault ...` and the vault routes answer while the vault is off. */
export const CREDENTIAL_VAULT_FLAG_OFF_MESSAGE =
  "Credential vault is experimental and off. Turn it on with: oppi config set experimental.credentialVault true";

/**
 * Whether this server shows and runs the credential vault: the experimental flag turns the
 * feature on, or the root-owned installed marker keeps it on. Security: config.json is
 * owner-writable, so an agent can turn the flag off; once the vault is installed the marker
 * keeps vault mode enforced and fail-closed, and the vault stays on and visible regardless of
 * the flag.
 */
export function credentialVaultServerEnabled(
  config: Pick<ServerConfig, "experimental"> | undefined,
  paths: VaultPaths = productionVaultPaths(),
): boolean {
  return credentialVaultFlagOn(config) || vaultMarkerPresent(paths);
}
