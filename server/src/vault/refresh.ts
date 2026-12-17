import type { Credential, OAuthCredential } from "@earendil-works/pi-ai";
import { VaultError } from "./errors.js";

/** Refresh an OAuth credential with the broker's pinned pi-ai built-in provider definition. */
export async function defaultOAuthRefresh(
  providerId: string,
  credential: Credential,
  options?: {
    refreshFn?: (credential: OAuthCredential, signal: AbortSignal) => Promise<OAuthCredential>;
  },
): Promise<Credential> {
  if (credential.type !== "oauth") {
    throw new VaultError("bad_request", "Only OAuth credentials can be refreshed");
  }
  let refresh = options?.refreshFn;
  if (!refresh) {
    const catalog = await import("@earendil-works/pi-ai/providers/all");
    const provider = catalog.builtinProviders().find((entry) => entry.id === providerId);
    refresh = provider?.auth.oauth?.refresh;
  }
  if (!refresh) {
    throw new VaultError(
      "sign_in_again",
      "Sign in again: this provider cannot refresh its sign-in",
    );
  }
  try {
    const refreshed = await refresh(credential, AbortSignal.timeout(15_000));
    if (refreshed.type !== "oauth") {
      throw new Error("Refresh did not return an OAuth credential");
    }
    return refreshed;
  } catch (error) {
    if (error instanceof VaultError) throw error;
    // Never forward upstream error.message / response bodies over the control socket or HTTP 401.
    throw new VaultError("sign_in_again", "Sign in again: OAuth refresh failed");
  }
}
