/**
 * Model catalog — SDK model resolution and context window management.
 *
 * Wraps the pi SDK ModelRegistry to provide:
 * - Model ID → context window resolution (tolerant matching)
 * - Session context window healing (stale fallback repair)
 * - REST-friendly model list for iOS picker
 */

import type { ModelRegistry } from "@earendil-works/pi-coding-agent";
import { getSupportedThinkingLevels } from "@earendil-works/pi-ai";
import type { Api, Model } from "@earendil-works/pi-ai";
import type { Storage } from "./storage.js";
import type { Session } from "./types.js";
import type { ModelInfo } from "./shared/types/protocol.js";
import { createLogger } from "./logger.js";
import { modelCandidatesFromRegistry, type ModelResolutionCandidate } from "./model-resolution.js";
import { addressNeedsAuth, modelRecipient, type RequestModels } from "./shared/ai-sharing.js";
import { destinationForProvider, endpointHost } from "./shared/provider-destination.js";

// ─── Types ───

const log = createLogger({ base: { component: "model_catalog" } });

export type { ModelInfo };

type ModelAllowlist = string[] | (() => string[] | undefined);

export type DefaultModelRef = {
  provider?: string;
  modelId?: string;
};

/** Global Pi default only. Merged `getDefaultModel()` can follow a project override. */
export function defaultModelRefFromGlobalSettings(settings: {
  getGlobalSettings(): { defaultProvider?: string; defaultModel?: string };
}): DefaultModelRef {
  const global = settings.getGlobalSettings();
  return {
    provider: global.defaultProvider,
    modelId: global.defaultModel,
  };
}

// ─── Helpers ───

/** Normalize model labels/IDs for tolerant matching (e.g. "GPT-5.3 Codex" ~= "gpt-5.3-codex"). */
function normalizeModelToken(value: string): string {
  return value.toLowerCase().replace(/[^a-z0-9]/g, "");
}

/**
 * Whether this row is the model Pi's settings default names. Pi needs both halves:
 * a `defaultModel` without its `defaultProvider` is no default, and several providers
 * can serve the same short id.
 */
function matchesDefaultModel(
  candidate: ModelResolutionCandidate,
  defaultModel?: DefaultModelRef,
): boolean {
  const modelId = defaultModel?.modelId?.trim();
  const provider = defaultModel?.provider?.trim();
  if (!modelId || !provider || provider !== candidate.provider) return false;
  return candidate.modelId === modelId || candidate.canonicalId === modelId;
}

function candidateToModelInfo(
  candidate: ModelResolutionCandidate,
  defaultModel?: DefaultModelRef,
  requests?: RequestModels,
): ModelInfo {
  const model = candidate.model as Model<Api>;
  const thinkingLevels = getSupportedThinkingLevels(model);
  const baseUrl = (model as { baseUrl?: string }).baseUrl;
  // `getListed` adds the hosts that take a sign-in to know.
  const host = requests && addressNeedsAuth(requests, model) ? undefined : endpointHost(baseUrl);
  return {
    id: candidate.canonicalId,
    name: candidate.name,
    provider: candidate.provider,
    contextWindow: candidate.contextWindow || 200000,
    ...(candidate.authKind ? { authKind: candidate.authKind } : {}),
    ...(thinkingLevels.length > 0 ? { thinkingLevels } : {}),
    ...(matchesDefaultModel(candidate, defaultModel) ? { isDefault: true } : {}),
    destination: destinationForProvider(candidate.provider, { baseUrl }),
    ...(host ? { endpointHost: host } : {}),
  };
}

// ─── ModelCatalog ───

export class ModelCatalog {
  private catalog: ModelInfo[] = [];
  /** Per model id, until the catalog changes: every session row asks, and few ids exist. */
  private readonly contextWindowByModelId = new Map<string, number>();
  /** Listed models whose host only their provider's sign-in or settings say, by id. */
  private signedInModels = new Map<string, Model<Api>>();
  private updatedAt = 0;
  private refreshInFlight?: Promise<void>;
  constructor(
    private registry: ModelRegistry,
    private storage: Storage,
    private allowlist?: ModelAllowlist,
    private getDefaultModel?: () => DefaultModelRef | undefined,
    private requests?: RequestModels,
  ) {}

  private getAllowlist(): string[] | undefined {
    return typeof this.allowlist === "function" ? this.allowlist() : this.allowlist;
  }

  private defaultModelRef(): DefaultModelRef | undefined {
    return this.getDefaultModel?.();
  }

  /** Start an SDK refresh without blocking callers, serving the current registry snapshot meanwhile. */
  refresh(): Promise<void> {
    if (this.refreshInFlight) {
      this.populateFromRegistry();
      return Promise.resolve();
    }

    try {
      // Keep the existing snapshot available synchronously while Pi reloads its
      // asynchronous model runtime. The second population captures refreshed
      // configured and dynamic provider catalogs.
      const reload = this.registry.refresh();
      this.populateFromRegistry();
      const tracked = reload
        .then((result) => {
          if (result.aborted) {
            log.debug("models.refresh.aborted");
          }
          for (const [provider, error] of result.errors) {
            log.warn("models.refresh.provider_failed", {
              provider,
              error: error.message,
            });
          }
          this.populateFromRegistry();
        })
        .catch((err: unknown) => {
          const message = err instanceof Error ? err.message : String(err);
          log.warn("models.refresh.failed", { error: message });
        })
        .finally(() => {
          if (this.refreshInFlight === tracked) {
            this.refreshInFlight = undefined;
          }
        });
      this.refreshInFlight = tracked;
      return Promise.resolve();
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : String(err);
      log.warn("models.refresh.failed", { error: message });
      return Promise.resolve();
    }
  }

  /**
   * The background refresh `refresh()` started, if one is still running; never rejects. Pi's
   * refresh reads `auth.json` under a lock that creates it and writes `models-store.json`, so a
   * stop waits for it rather than leave those writes behind.
   */
  settled(): Promise<void> {
    return this.refreshInFlight ?? Promise.resolve();
  }

  private populateFromRegistry(): void {
    const defaultModel = this.defaultModelRef();
    const { requests } = this;
    const candidates = modelCandidatesFromRegistry(this.registry, this.getAllowlist());
    this.catalog = candidates.map((candidate) =>
      candidateToModelInfo(candidate, defaultModel, requests),
    );
    this.signedInModels = new Map(
      candidates.flatMap(({ canonicalId, model }) =>
        requests && addressNeedsAuth(requests, model as Model<Api>)
          ? [[canonicalId, model as Model<Api>] as const]
          : [],
      ),
    );
    this.contextWindowByModelId.clear();
    this.updatedAt = Date.now();

    if (this.catalog.length > 0) {
      return;
    }

    const allCount = this.registry.getAll().length;
    if (allCount > 0) {
      log.warn("models.no_authenticated_models_available", {
        hiddenModelCount: allCount,
      });
      return;
    }

    log.warn("models.registry_returned_zero", { availableModelCount: 0 });
  }

  /** Return the current model catalog. */
  getAll(): ModelInfo[] {
    return this.catalog;
  }

  /** The catalog as apps list it: with the hosts that take a provider's sign-in to know. */
  async getListed(): Promise<ModelInfo[]> {
    const { catalog, signedInModels, requests } = this;
    if (!requests || signedInModels.size === 0) return catalog;
    // One read per provider and address: a sign-in names the address of all of them.
    const hosts = new Map<string, Promise<string | undefined>>();
    return Promise.all(
      catalog.map(async (info) => {
        const model = signedInModels.get(info.id);
        if (!model) return info;
        const key = `${model.provider} ${model.baseUrl}`;
        let host = hosts.get(key);
        if (!host) {
          // Listed without a host while its sign-in is slow; a send is checked again.
          host = modelRecipient(requests, model).then(
            (recipient) => recipient.host,
            () => undefined,
          );
          hosts.set(key, host);
        }
        const endpointHost = await host;
        return endpointHost ? { ...info, endpointHost } : info;
      }),
    );
  }

  /** Every connected model, before `enabledModels` scopes the catalog. */
  getConnected(): ModelInfo[] {
    const defaultModel = this.defaultModelRef();
    return modelCandidatesFromRegistry(this.registry).map((candidate) =>
      candidateToModelInfo(candidate, defaultModel),
    );
  }

  /** Image or classifier models whose provider is connected, as Pi resolves auth. */
  getAvailableOfType(type: "image" | "classifier"): Promise<readonly { provider: string }[]> {
    return this.registry.getAvailableOfType(type);
  }

  /** Timestamp of the last successful refresh. */
  getUpdatedAt(): number {
    return this.updatedAt;
  }

  /**
   * Resolve the context window size for a model ID.
   *
   * Uses tolerant matching: exact ID, tail segment, normalized tokens.
   * Falls back to parsing "...NNNk" suffixes, then 200k default.
   */
  getContextWindow(modelId: string): number {
    const cached = this.contextWindowByModelId.get(modelId);
    if (cached !== undefined) return cached;
    const resolved = this.resolveContextWindow(modelId);
    this.contextWindowByModelId.set(modelId, resolved);
    return resolved;
  }

  private resolveContextWindow(modelId: string): number {
    const trimmed = modelId.trim();
    const tail = trimmed.includes("/") ? trimmed.substring(trimmed.lastIndexOf("/") + 1) : trimmed;

    const candidates = new Set<string>([trimmed, tail].filter((v) => v.length > 0));
    const normalizedCandidates = new Set(
      Array.from(candidates)
        .map((v) => normalizeModelToken(v))
        .filter((v) => v.length > 0),
    );

    const known = this.catalog.find((m) => {
      if (candidates.has(m.id) || candidates.has(m.name)) {
        return true;
      }

      for (const candidate of candidates) {
        if (m.id.endsWith(`/${candidate}`)) {
          return true;
        }
      }

      const normalizedId = normalizeModelToken(m.id);
      const normalizedName = normalizeModelToken(m.name);
      const normalizedTail = normalizeModelToken(m.id.substring(m.id.lastIndexOf("/") + 1));

      for (const candidate of normalizedCandidates) {
        if (
          candidate === normalizedId ||
          candidate === normalizedName ||
          candidate === normalizedTail
        ) {
          return true;
        }
      }

      return false;
    })?.contextWindow;

    if (known) {
      return known;
    }

    // Generic model-id fallback, e.g. "...-272k" / "..._128k".
    const match = trimmed.match(/(\d{2,4})k\b/i);
    if (match) {
      const thousands = Number.parseInt(match[1], 10);
      if (Number.isFinite(thousands) && thousands > 0) {
        return thousands * 1000;
      }
    }

    return 200000;
  }

  /**
   * Ensure a session has a valid context window value.
   * Persists the fix if the value changed.
   */
  ensureSessionContextWindow(session: Session): Session {
    let changed = false;

    const resolved = this.getContextWindow(session.model || "");
    const current = session.contextWindow;

    if (!current || current <= 0) {
      session.contextWindow = resolved;
      changed = true;
    } else if (current !== resolved && current === 200000) {
      // Heal stale fallback values after model-ID normalization fixes.
      session.contextWindow = resolved;
      changed = true;
    }

    if (changed) {
      this.storage.saveSession(session);
    }

    return session;
  }

  /**
   * Heal stale context window fallbacks across all persisted sessions.
   * Called once at startup before clients connect.
   */
  healPersistedSessionContextWindows(): void {
    const sessions = this.storage.listSessions();
    let healedCount = 0;

    for (const session of sessions) {
      const before = session.contextWindow;
      this.ensureSessionContextWindow(session);
      if (session.contextWindow !== before) {
        healedCount += 1;
      }
    }

    if (healedCount > 0) {
      log.info("models.context_windows.healed", {
        healedCount,
      });
    }
  }
}
