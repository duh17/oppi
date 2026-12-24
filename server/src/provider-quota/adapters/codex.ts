import type { FetchProviderQuotasOptions, ProviderQuota, ProviderQuotaAdapter } from "../types.js";
import {
  emptyProviderQuota,
  extractAccountId,
  finalizeProviderQuota,
  parseUpstreamErrorMessage,
  readResponseText,
  resolveProviderAccessToken,
  resolveQuotaFetchDeps,
  UPSTREAM_TIMEOUT_MS,
} from "../shared.js";
import { safeErrorMessage } from "../../log-utils.js";
import {
  CODEX_ACCOUNT_HEADER,
  CODEX_USAGE_URL,
  parseCodexUsage,
} from "../../shared/provider-quota/codex.js";
import { parseMaybeJson } from "../../shared/provider-quota/reading.js";

const CODEX_PROVIDER_ID = "openai-codex";

export async function fetchCodexProviderQuota(
  options: FetchProviderQuotasOptions,
): Promise<ProviderQuota> {
  const { readCredential, fetchImpl, fetchedAt } = resolveQuotaFetchDeps(options);
  const displayName = "Codex";

  const resolved = await resolveProviderAccessToken(
    CODEX_PROVIDER_ID,
    options.modelRuntime,
    readCredential,
    fetchedAt,
    displayName,
  );
  if ("quota" in resolved) return finalizeProviderQuota(resolved.quota);

  const accountId = extractAccountId(resolved.credential);
  const headers = new Headers({
    Authorization: `Bearer ${resolved.token}`,
    Accept: "application/json",
    "User-Agent": "OppiServer/1.0",
  });
  if (accountId) {
    headers.set(CODEX_ACCOUNT_HEADER, accountId);
  }

  try {
    const response = await fetchImpl(CODEX_USAGE_URL, {
      method: "GET",
      headers,
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const text = await readResponseText(response);
    const payload = parseMaybeJson(text);

    if (!response.ok) {
      return finalizeProviderQuota(
        emptyProviderQuota(
          CODEX_PROVIDER_ID,
          displayName,
          fetchedAt,
          true,
          parseUpstreamErrorMessage(displayName, response.status, payload, text),
        ),
      );
    }

    const usage = parseCodexUsage(payload);
    if (!usage) {
      return finalizeProviderQuota(
        emptyProviderQuota(
          CODEX_PROVIDER_ID,
          displayName,
          fetchedAt,
          true,
          "Codex quota fetch failed: invalid response payload.",
        ),
      );
    }

    return finalizeProviderQuota({
      providerId: CODEX_PROVIDER_ID,
      displayName,
      authenticated: true,
      ...usage,
      prepaidBalanceCents: null,
      fetchedAt,
    });
  } catch (error) {
    return finalizeProviderQuota(
      emptyProviderQuota(
        CODEX_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        `Codex quota fetch failed: ${safeErrorMessage(error)}`,
      ),
    );
  }
}

export const codexProviderQuotaAdapter: ProviderQuotaAdapter = {
  providerId: CODEX_PROVIDER_ID,
  displayName: "Codex",
  fetch: fetchCodexProviderQuota,
};
