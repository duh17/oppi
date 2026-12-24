import type {
  FetchLike,
  FetchProviderQuotasOptions,
  ProviderQuota,
  ProviderQuotaAdapter,
} from "../types.js";
import {
  credentialType,
  emptyProviderQuota,
  finalizeProviderQuota,
  parseUpstreamErrorMessage,
  readResponseText,
  resolveProviderAccessToken,
  resolveQuotaFetchDeps,
  UPSTREAM_TIMEOUT_MS,
} from "../shared.js";
import { safeErrorMessage } from "../../log-utils.js";
import {
  parseXaiPlanType,
  readXaiBilling,
  XAI_BILLING_CREDITS_URL,
  XAI_BILLING_PLAIN_URL,
  XAI_HEADERS,
  XAI_SETTINGS_URL,
  xaiBillingConfig,
} from "../../shared/provider-quota/xai.js";
import { parseMaybeJson } from "../../shared/provider-quota/reading.js";

const XAI_PROVIDER_ID = "xai";

type XaiBillingFetchResult =
  | { kind: "network"; error: unknown }
  | { kind: "http"; status: number; payload: unknown; text: string }
  | { kind: "invalid" }
  | { kind: "ok"; config: Record<string, unknown> };

async function fetchXaiBillingConfig(
  fetchImpl: FetchLike,
  url: string,
  headers: Headers,
): Promise<XaiBillingFetchResult> {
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
    const config = xaiBillingConfig(payload);
    if (!config) return { kind: "invalid" };
    return { kind: "ok", config };
  } catch (error) {
    return { kind: "network", error };
  }
}

function xaiBillingFailureQuota(
  fetchedAt: number,
  displayName: string,
  results: XaiBillingFetchResult[],
): ProviderQuota {
  const network = results.find((result) => result.kind === "network");
  if (network && network.kind === "network") {
    return emptyProviderQuota(
      XAI_PROVIDER_ID,
      displayName,
      fetchedAt,
      true,
      `xAI quota fetch failed: ${safeErrorMessage(network.error)}`,
    );
  }

  const http = results.find((result) => result.kind === "http");
  if (http && http.kind === "http") {
    return emptyProviderQuota(
      XAI_PROVIDER_ID,
      displayName,
      fetchedAt,
      true,
      parseUpstreamErrorMessage(displayName, http.status, http.payload, http.text),
    );
  }

  return emptyProviderQuota(
    XAI_PROVIDER_ID,
    displayName,
    fetchedAt,
    true,
    "xAI quota fetch failed: invalid response payload.",
  );
}

/** Optional enrichment: never rejects, null when the settings call fails. */
async function fetchXaiPlanType(fetchImpl: FetchLike, headers: Headers): Promise<string | null> {
  try {
    const response = await fetchImpl(XAI_SETTINGS_URL, {
      method: "GET",
      headers,
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const text = await readResponseText(response);
    if (!response.ok) return null;
    return parseXaiPlanType(parseMaybeJson(text));
  } catch {
    return null;
  }
}

export async function fetchXaiProviderQuota(
  options: FetchProviderQuotasOptions,
): Promise<ProviderQuota> {
  const { readCredential, fetchImpl, fetchedAt } = resolveQuotaFetchDeps(options);
  const displayName = "xAI";
  const credential = readCredential(XAI_PROVIDER_ID);

  if (!credential) {
    return finalizeProviderQuota(
      emptyProviderQuota(XAI_PROVIDER_ID, displayName, fetchedAt, false),
    );
  }

  // Consumer credit quota is OAuth-backed (Grok Build / SuperGrok). API keys use a
  // different rate-limit surface and should not present empty consumer windows.
  if (credentialType(credential) === "api_key") {
    return finalizeProviderQuota(
      emptyProviderQuota(XAI_PROVIDER_ID, displayName, fetchedAt, false),
    );
  }

  const resolved = await resolveProviderAccessToken(
    XAI_PROVIDER_ID,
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
    ...XAI_HEADERS,
  });

  try {
    // Billing is required; settings only enriches planType. Fetch credits + plain
    // billing in parallel: credits carries the weekly percent when present, plain
    // carries monthly used/limit. A settings failure never erases a billing snapshot.
    // Settings runs alongside billing so the plan label adds no round trip.
    const planTypePromise = fetchXaiPlanType(fetchImpl, headers);
    const [creditsBilling, plainBilling] = await Promise.all([
      fetchXaiBillingConfig(fetchImpl, XAI_BILLING_CREDITS_URL, headers),
      fetchXaiBillingConfig(fetchImpl, XAI_BILLING_PLAIN_URL, headers),
    ]);

    const creditsConfig = creditsBilling.kind === "ok" ? creditsBilling.config : null;
    const plainConfig = plainBilling.kind === "ok" ? plainBilling.config : null;
    if (!creditsConfig && !plainConfig) {
      return finalizeProviderQuota(
        xaiBillingFailureQuota(fetchedAt, displayName, [creditsBilling, plainBilling]),
      );
    }

    // Adapters may later emit multiple distinct keys; finalize sorts/dedupes them.
    const billing = readXaiBilling(creditsConfig, plainConfig);
    const planType = await planTypePromise;

    return finalizeProviderQuota({
      providerId: XAI_PROVIDER_ID,
      displayName,
      authenticated: true,
      planType,
      windows: billing.windows,
      credits: null,
      prepaidBalanceCents: billing.prepaidBalanceCents,
      fetchedAt,
    });
  } catch (error) {
    return finalizeProviderQuota(
      emptyProviderQuota(
        XAI_PROVIDER_ID,
        displayName,
        fetchedAt,
        true,
        `xAI quota fetch failed: ${safeErrorMessage(error)}`,
      ),
    );
  }
}

export const xaiProviderQuotaAdapter: ProviderQuotaAdapter = {
  providerId: XAI_PROVIDER_ID,
  displayName: "xAI",
  fetch: fetchXaiProviderQuota,
};
