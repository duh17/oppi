import { VaultError } from "./errors.js";
import type { VaultRuntimeHandle } from "./runtime.js";
import type { VaultProviderStatus, VaultStatus } from "./types.js";

export interface VaultStatusInput {
  vault?: VaultRuntimeHandle;
  /** Provider ids the running model runtime knows, including extension providers. */
  providerIds?: () => readonly string[];
  /** Providers migrated from auth.json in this vault session (prompts owner to replace keys). */
  migratedProviders?: readonly string[];
}

function standardStatus(providerIds: readonly string[]): VaultStatus {
  return {
    mode: "standard",
    available: true,
    providers: [...new Set(providerIds)].sort().map((providerId) => ({
      providerId,
      state: "not_protected",
      detail: "Standard mode: credentials in auth.json or the environment",
    })),
    routes: [],
    waitingRoutes: [],
  };
}

/** Mode, per-provider coverage and approved/waiting routes as the app and CLI read them. */
export async function readVaultStatus(input: VaultStatusInput): Promise<VaultStatus> {
  const runtime = input.vault;
  if (!runtime) return standardStatus(input.providerIds?.() ?? []);
  if (runtime.configError) {
    return {
      mode: "vault",
      available: false,
      error: runtime.configError,
      providers: [],
      routes: [],
      waitingRoutes: [],
    };
  }
  try {
    const broker = await runtime.client.status();
    const authEntries = await runtime.credentials.authJsonStateEntries();
    const known = new Set(broker.knownProviders);
    const stored = new Set(broker.credentials.map((credential) => credential.providerId));
    const authByProvider = new Map(authEntries.map((entry) => [entry.providerId, entry]));
    const waitingByProvider = new Map<string, (typeof broker.waitingRoutes)[number]>();
    for (const waiting of broker.waitingRoutes) {
      if (waiting.providerId && !waitingByProvider.has(waiting.providerId)) {
        waitingByProvider.set(waiting.providerId, waiting);
      }
    }
    const ids = new Set<string>([
      ...broker.knownProviders,
      ...(input.providerIds?.() ?? []),
      ...authEntries.map((entry) => entry.providerId),
    ]);
    const providers: VaultProviderStatus[] = [...ids].sort().map((providerId) => {
      // A refused request never hides that a credential is stored: any caller can make one.
      if (stored.has(providerId)) {
        // A literal left in auth.json (kept by the migration, or written later by terminal pi)
        // is readable by any agent, whatever the vault holds.
        const plainCopy = authByProvider.get(providerId);
        if (plainCopy && !plainCopy.managedElsewhere) {
          return {
            providerId,
            state: "not_protected",
            detail: "Stored in the vault, but a copy in auth.json is readable by agents",
          };
        }
        return {
          providerId,
          state: "protected",
          detail: "Credential stored in the vault broker; the server holds only a placeholder",
        };
      }
      const waiting = waitingByProvider.get(providerId);
      if (waiting) {
        return {
          providerId,
          state: "waiting_for_approval",
          detail: "Approve the request under Waiting for Approval",
        };
      }
      const auth = authByProvider.get(providerId);
      if (auth?.managedElsewhere) {
        return {
          providerId,
          state: "managed_elsewhere",
          detail: "Command or template key stays in auth.json",
        };
      }
      if (auth?.withEnvironment) {
        return {
          providerId,
          state: "not_protected",
          detail: "API key with environment settings stays in auth.json",
        };
      }
      if (auth?.incompatibleFormat) {
        return {
          providerId,
          state: "not_protected",
          detail: "Extension provider credential format stays in auth.json",
        };
      }
      if (!known.has(providerId) && auth) {
        return {
          providerId,
          state: "not_protected",
          // An extension provider, or one newer than the broker's own pi-ai copy.
          detail: "Provider the vault does not hold; its credential stays in auth.json",
        };
      }
      if (auth) {
        return {
          providerId,
          state: "not_protected",
          detail: "Key in auth.json that the vault has not taken",
        };
      }
      return {
        providerId,
        state: "not_protected",
        detail: "No vault credential (environment variable or not configured)",
      };
    });
    const migratedProviders = [
      ...new Set([...(broker.migratedProviders ?? []), ...(input.migratedProviders ?? [])]),
    ].sort();
    return {
      mode: "vault",
      available: true,
      ...(migratedProviders.length > 0 ? { rekeyRecommended: true, migratedProviders } : {}),
      providers,
      routes: broker.routes,
      waitingRoutes: broker.waitingRoutes,
      recentChanges: broker.recentChanges,
      changeCount: broker.changeCount,
      approverCount: broker.approverCount,
      approvalsGated: broker.approvalsGated,
      ...(broker.approversError ? { approversError: broker.approversError } : {}),
      pendingApprovalCount: broker.pendingApprovalCount,
    };
  } catch (error) {
    return {
      mode: "vault",
      available: false,
      error:
        error instanceof VaultError && error.code === "unavailable" && error.message
          ? error.message
          : "Credential vault unavailable",
      providers: [],
      routes: [],
      waitingRoutes: [],
    };
  }
}
