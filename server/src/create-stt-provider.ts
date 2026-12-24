/**
 * Choose the STT adapter for a dictation take.
 *
 * Yuwp keeps the stateful session API. xAI STT and OpenAI-compatible dictation use
 * existing Pi/Oppi provider credentials (`ModelRuntime.getAuth`, same store as models);
 * their base URL is the provider's, as Pi resolves it from `models.json` and its built-in
 * catalog. An OpenAI-compatible endpoint with no `modelProvider` is a keyless local
 * server.
 */

import { readStoredCredential } from "@earendil-works/pi-coding-agent";
import { resolveAsrProvider, type DictationConfig } from "./dictation-types.js";
import { OpenAiSttProvider } from "./openai-stt-provider.js";
import { StreamingSttProvider, SttSessionCreateError, type SttProvider } from "./stt-provider.js";
import { xaiAddressRefusal, type VoiceConfig } from "./xai-address.js";
import {
  DEFAULT_XAI_STT_ENDPOINT,
  DEFAULT_XAI_STT_MODEL,
  XaiSttProvider,
  type SttWebSocketFactory,
} from "./xai-stt-provider.js";

/** Voice providers that authenticate with the server's model-provider credentials. */
export type SttAuthProviderId = string;

/**
 * Environment-variable keys the voice adapters read directly, for when Pi's `getAuth`
 * is not available (CLI tests, a fresh process). Pi's own provider catalog also knows
 * each provider's env key, so the server resolves those through `getAuth` first.
 */
const ENV_API_KEYS: Record<string, string> = {
  xai: "XAI_API_KEY",
  openrouter: "OPENROUTER_API_KEY",
};

export type SttGetAuth = (
  providerId: SttAuthProviderId,
) => Promise<{ auth?: { apiKey?: string } } | undefined>;

/** A Pi model provider's base URL, as the runtime resolves `models.json` over its defaults. */
export type SttGetProviderBaseUrl = (providerId: SttAuthProviderId) => string | undefined;

export interface CreateSttProviderDeps {
  fetchFn?: typeof globalThis.fetch;
  resolveApiKey?: (
    providerId: SttAuthProviderId,
  ) => string | undefined | Promise<string | undefined>;
  getAuth?: SttGetAuth;
  providerBaseUrl?: SttGetProviderBaseUrl;
  createWebSocket?: SttWebSocketFactory;
  /** Every voice job's settings, to recognize an address set for Yuwp; defaults to dictation's. */
  voice?: VoiceConfig;
}

function storedBearer(providerId: string): string | undefined {
  const stored = readStoredCredential(providerId);
  if (!stored) return undefined;
  if (stored.type === "api_key") {
    const key = stored.key?.trim();
    return key || undefined;
  }
  if (stored.type === "oauth") {
    const access = stored.access?.trim();
    return access || undefined;
  }
  return undefined;
}

export function resolveSttProviderApiKey(providerId: SttAuthProviderId): string | undefined {
  const primary = storedBearer(providerId);
  if (primary) return primary;
  const envKey = ENV_API_KEYS[providerId];
  return envKey ? process.env[envKey]?.trim() || undefined : undefined;
}

/** Pi/Oppi provider auth first (API key or refreshed OAuth access token), then stored/env fallback. */
export async function resolveSttBearerToken(
  providerId: SttAuthProviderId,
  deps: {
    getAuth?: SttGetAuth;
    fallback?: (providerId: SttAuthProviderId) => string | undefined;
  } = {},
): Promise<string | undefined> {
  if (deps.getAuth) {
    try {
      const auth = await deps.getAuth(providerId);
      const key = auth?.auth?.apiKey?.trim();
      if (key) return key;
    } catch {
      // Fall through to stored API key / env.
    }
  }
  return (deps.fallback ?? resolveSttProviderApiKey)(providerId);
}

/**
 * Whether a configured voice provider has its credentials: a sign-in, stored key, or one
 * of the fixed API-key environment variables above. `VoiceBackendHealth` reports a cloud
 * backend without one as `needs_credentials`, so the app never shows a voice control that
 * would fail for a missing login.
 */
export async function hasVoiceProviderCredential(
  providerId: SttAuthProviderId,
  getAuth?: SttGetAuth,
): Promise<boolean> {
  return (await resolveSttBearerToken(providerId, { getAuth })) !== undefined;
}

export function createSttProvider(
  config: DictationConfig,
  deps: CreateSttProviderDeps = {},
): SttProvider {
  const provider = resolveAsrProvider(config);
  if (!provider) throw new Error("STT provider must be http, openai, or xai");
  const resolveApiKey = (
    providerId: SttAuthProviderId,
  ): string | undefined | Promise<string | undefined> => {
    if (deps.resolveApiKey) return deps.resolveApiKey(providerId);
    return resolveSttBearerToken(providerId, { getAuth: deps.getAuth });
  };

  if (provider === "xai") {
    return new XaiSttProvider({
      endpoint: config.sttEndpoint || DEFAULT_XAI_STT_ENDPOINT,
      model: config.sttModel || DEFAULT_XAI_STT_MODEL,
      resolveApiKey: async () => {
        const refusal = await xaiAddressRefusal(
          "asr",
          deps.voice ?? { asr: config },
          deps.fetchFn ?? globalThis.fetch,
        );
        if (refusal) throw new SttSessionCreateError({ category: "config", message: refusal });
        return resolveApiKey("xai");
      },
      createWebSocket: deps.createWebSocket,
    });
  }

  if (provider === "openai") {
    const modelProvider = config.modelProvider?.trim();
    // Resolved at each take: health refuses an unknown provider, and a manager built
    // before the model runtime was ready must not throw inside the WebSocket upgrade.
    return new OpenAiSttProvider({
      baseUrl: () =>
        modelProvider ? deps.providerBaseUrl?.(modelProvider) : config.sttEndpoint?.trim(),
      model: config.sttModel,
      language: config.language,
      ...(modelProvider ? { resolveApiKey: async () => resolveApiKey(modelProvider) } : {}),
      fetchFn: deps.fetchFn,
    });
  }

  const endpoint = config.sttEndpoint?.trim();
  if (!endpoint) {
    throw new Error("STT http provider requires asr.sttEndpoint");
  }
  return new StreamingSttProvider({ endpoint, model: config.sttModel }, deps.fetchFn);
}
