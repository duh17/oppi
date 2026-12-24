import { asRecord } from "../../shared/json-shape.js";
import { safeErrorMessage } from "../../log-utils.js";
import type { FetchProviderQuotasOptions, ProviderQuota, ProviderQuotaAdapter } from "../types.js";
import {
  credentialType,
  emptyProviderQuota,
  finalizeProviderQuota,
  parseUpstreamErrorMessage,
  readResponseText,
  resolveQuotaFetchDeps,
  UPSTREAM_TIMEOUT_MS,
} from "../shared.js";
import {
  OPENCODE_GO_USAGE_URL,
  parseOpenCodeGoUsage,
} from "../../shared/provider-quota/opencode-go.js";
import { parseMaybeJson, readString } from "../../shared/provider-quota/reading.js";

const OPENCODE_GO_PROVIDER_ID = "opencode-go";

export async function fetchOpenCodeGoProviderQuota(
  options: FetchProviderQuotasOptions,
): Promise<ProviderQuota> {
  const { readCredential, fetchImpl, fetchedAt } = resolveQuotaFetchDeps(options);
  const displayName = "OpenCode Go";
  const credential = readCredential(OPENCODE_GO_PROVIDER_ID);

  if (!credential) {
    return finalizeProviderQuota(
      emptyProviderQuota(OPENCODE_GO_PROVIDER_ID, displayName, fetchedAt, false),
    );
  }

  // OpenCode Go ships an API key; no OAuth token refresh path exists.
  if (credentialType(credential) !== "api_key") {
    return finalizeProviderQuota(
      emptyProviderQuota(
        OPENCODE_GO_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        "OpenCode Go quota fetch failed: unexpected credential type; API key expected.",
      ),
    );
  }
  const apiKey = readString(asRecord(credential)?.key);
  if (!apiKey) {
    return finalizeProviderQuota(
      emptyProviderQuota(
        OPENCODE_GO_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        "OpenCode Go credential is present, but no API key is available.",
      ),
    );
  }

  try {
    const response = await fetchImpl(OPENCODE_GO_USAGE_URL, {
      method: "GET",
      headers: new Headers({
        Authorization: `Bearer ${apiKey}`,
        Accept: "application/json",
        "User-Agent": "OppiServer/1.0",
      }),
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const text = await readResponseText(response);
    const payload = parseMaybeJson(text);

    if (!response.ok) {
      // A valid key without an active Go plan also lands here (upstream 401).
      return finalizeProviderQuota(
        emptyProviderQuota(
          OPENCODE_GO_PROVIDER_ID,
          displayName,
          fetchedAt,
          true,
          parseUpstreamErrorMessage(displayName, response.status, payload, text),
        ),
      );
    }

    const windows = parseOpenCodeGoUsage(payload);
    if (!windows) {
      return finalizeProviderQuota(
        emptyProviderQuota(
          OPENCODE_GO_PROVIDER_ID,
          displayName,
          fetchedAt,
          true,
          "OpenCode Go quota fetch failed: invalid response payload.",
        ),
      );
    }

    return finalizeProviderQuota({
      providerId: OPENCODE_GO_PROVIDER_ID,
      displayName,
      authenticated: true,
      planType: "Go",
      windows,
      credits: null,
      prepaidBalanceCents: null,
      fetchedAt,
    });
  } catch (error) {
    return finalizeProviderQuota(
      emptyProviderQuota(
        OPENCODE_GO_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        `OpenCode Go quota fetch failed: ${safeErrorMessage(error)}`,
      ),
    );
  }
}

export const openCodeGoProviderQuotaAdapter: ProviderQuotaAdapter = {
  providerId: OPENCODE_GO_PROVIDER_ID,
  displayName: "OpenCode Go",
  fetch: fetchOpenCodeGoProviderQuota,
};
