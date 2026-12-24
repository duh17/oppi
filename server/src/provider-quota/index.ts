/**
 * Provider usage quotas for Model Providers + model picker.
 *
 * Extension path (next provider):
 * - Implement `ProviderQuotaAdapter` in `adapters/<id>.ts`
 * - Append it in `adapters/registry.ts`
 * - Match `providerId` to model/provider-auth ids
 * - Apple detail shows all windows; picker shows the tightest window
 */

export type { ProviderQuota, ProviderQuotaAdapter, ProviderQuotasStatus } from "./types.js";
export type { ProviderQuotaPacing, ProviderQuotaWindow } from "../shared/provider-quota/reading.js";

export { deriveProviderQuotaPacing, normalizeProviderQuotaWindows } from "./shared.js";

export { fetchProviderQuotas, quotaAdaptersForProviders } from "./fetch.js";
export { defaultProviderQuotaAdapters } from "./adapters/registry.js";
export { fetchCodexProviderQuota } from "./adapters/codex.js";
export { fetchOpenAIProviderQuota } from "./adapters/openai.js";
export { fetchOpenCodeGoProviderQuota } from "./adapters/opencode-go.js";
export { fetchOpenRouterProviderQuota } from "./adapters/openrouter.js";
export { fetchXaiProviderQuota } from "./adapters/xai.js";
