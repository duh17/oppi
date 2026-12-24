import { safeErrorMessage } from "../../log-utils.js";
import type {
  FetchLike,
  FetchProviderQuotasOptions,
  ProviderQuota,
  ProviderQuotaAdapter,
} from "../types.js";
import {
  emptyProviderQuota,
  finalizeProviderQuota,
  parseUpstreamErrorMessage,
  readResponseText,
  resolveProviderAccessToken,
  resolveQuotaFetchDeps,
  UPSTREAM_TIMEOUT_MS,
} from "../shared.js";
import {
  OPENROUTER_CREDITS_URL,
  OPENROUTER_KEY_URL,
  parseOpenRouterBalanceCents,
  parseOpenRouterKey,
} from "../../shared/provider-quota/openrouter.js";
import { parseMaybeJson } from "../../shared/provider-quota/reading.js";

const OPENROUTER_PROVIDER_ID = "openrouter";

type OpenRouterFetchResult =
  | { kind: "network"; error: unknown }
  | { kind: "http"; status: number; payload: unknown; text: string }
  | { kind: "ok"; payload: unknown };

async function fetchOpenRouterData(
  fetchImpl: FetchLike,
  url: string,
  headers: Headers,
): Promise<OpenRouterFetchResult> {
  try {
    const response = await fetchImpl(url, {
      method: "GET",
      headers,
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const text = await readResponseText(response);
    const payload = parseMaybeJson(text);
    if (!response.ok) {
      return { kind: "http", status: response.status, payload, text };
    }
    return { kind: "ok", payload };
  } catch (error) {
    return { kind: "network", error };
  }
}

function openRouterKeyFailureQuota(
  fetchedAt: number,
  result: OpenRouterFetchResult,
): ProviderQuota {
  const displayName = "OpenRouter";
  if (result.kind === "network") {
    return emptyProviderQuota(
      OPENROUTER_PROVIDER_ID,
      displayName,
      fetchedAt,
      true,
      `OpenRouter quota fetch failed: ${safeErrorMessage(result.error)}`,
    );
  }
  if (result.kind === "http") {
    return emptyProviderQuota(
      OPENROUTER_PROVIDER_ID,
      displayName,
      fetchedAt,
      true,
      parseUpstreamErrorMessage(displayName, result.status, result.payload, result.text),
    );
  }
  return emptyProviderQuota(
    OPENROUTER_PROVIDER_ID,
    displayName,
    fetchedAt,
    true,
    "OpenRouter quota fetch failed: invalid response payload.",
  );
}

export async function fetchOpenRouterProviderQuota(
  options: FetchProviderQuotasOptions,
): Promise<ProviderQuota> {
  const { readCredential, fetchImpl, fetchedAt } = resolveQuotaFetchDeps(options);
  const displayName = "OpenRouter";

  // Pi's getAuth resolves API keys, `!command`/`$ENV` references, and OAuth alike.
  const resolved = await resolveProviderAccessToken(
    OPENROUTER_PROVIDER_ID,
    options.modelRuntime,
    readCredential,
    fetchedAt,
    displayName,
  );
  if ("quota" in resolved) return finalizeProviderQuota(resolved.quota);

  const headers = new Headers({
    Authorization: `Bearer ${resolved.token}`,
    Accept: "application/json",
    "User-Agent": "OppiServer/1.0",
  });

  try {
    const [keyResult, creditsResult] = await Promise.all([
      fetchOpenRouterData(fetchImpl, OPENROUTER_KEY_URL, headers),
      fetchOpenRouterData(fetchImpl, OPENROUTER_CREDITS_URL, headers),
    ]);
    // /credits needs a management or admin key and returns 403 otherwise: omit silently.
    const balanceCents =
      creditsResult.kind === "ok" ? parseOpenRouterBalanceCents(creditsResult.payload) : null;

    const key = keyResult.kind === "ok" ? parseOpenRouterKey(keyResult.payload, fetchedAt) : null;
    if (!key) {
      return finalizeProviderQuota({
        ...openRouterKeyFailureQuota(fetchedAt, keyResult),
        prepaidBalanceCents: balanceCents,
      });
    }

    return finalizeProviderQuota({
      providerId: OPENROUTER_PROVIDER_ID,
      displayName,
      authenticated: true,
      planType: key.planType,
      windows: key.windows,
      credits: null,
      prepaidBalanceCents: balanceCents,
      fetchedAt,
      ...(key.note ? { note: key.note } : {}),
    });
  } catch (error) {
    return finalizeProviderQuota(
      emptyProviderQuota(
        OPENROUTER_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        `OpenRouter quota fetch failed: ${safeErrorMessage(error)}`,
      ),
    );
  }
}

export const openRouterProviderQuotaAdapter: ProviderQuotaAdapter = {
  providerId: OPENROUTER_PROVIDER_ID,
  displayName: "OpenRouter",
  fetch: fetchOpenRouterProviderQuota,
};
