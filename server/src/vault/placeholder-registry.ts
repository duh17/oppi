import type { VaultPaths } from "./paths.js";

export interface VaultProxyTarget {
  paths: VaultPaths;
  expectedPeerUid?: number;
  testMode?: boolean;
}

export interface VaultPlaceholderRoute {
  target: VaultProxyTarget;
  providerId: string;
}

interface RegistryEntry extends VaultPlaceholderRoute {
  owner: object;
}

/**
 * Process-wide registry mapping active vault placeholder strings to their broker proxy target
 * and provider id. Every VaultCredentialStore (server, classic sessions, durable harness, CLI)
 * updates this registry on read/modify/delete so globalThis.fetch, globalThis.WebSocket, and
 * ws https.Agent routing work regardless of which store instance read the credential.
 */
const entries = new Map<string, RegistryEntry>();

export function registerVaultPlaceholder(
  placeholder: string,
  entry: { target: VaultProxyTarget; providerId: string; owner: object },
): void {
  if (placeholder.length === 0) return;
  entries.set(placeholder, entry);
}

export function unregisterVaultPlaceholdersForOwner(owner: object, providerId?: string): void {
  for (const [placeholder, entry] of entries) {
    if (entry.owner !== owner) continue;
    if (providerId !== undefined && entry.providerId !== providerId) continue;
    entries.delete(placeholder);
  }
}

export function unregisterVaultPlaceholdersForPaths(paths: VaultPaths): void {
  for (const [placeholder, entry] of entries) {
    if (
      entry.target.paths.mode === paths.mode &&
      entry.target.paths.proxySocketPath === paths.proxySocketPath &&
      entry.target.paths.caCertPath === paths.caCertPath
    ) {
      entries.delete(placeholder);
    }
  }
}

export function hasRegisteredVaultPlaceholders(): boolean {
  return entries.size > 0;
}

export function lookupVaultPlaceholderRoute(
  values: readonly string[],
): VaultPlaceholderRoute | undefined {
  if (entries.size === 0 || values.length === 0) return undefined;
  for (const [placeholder, entry] of entries) {
    if (values.some((value) => value.includes(placeholder))) {
      return { target: entry.target, providerId: entry.providerId };
    }
  }
  return undefined;
}
