import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";
import { handleProviderAuthRoute, parseFlowSubresource } from "../provider-auth/http-routes.js";
import {
  describeProviders,
  type ProviderDirectorySources,
} from "../provider-auth/provider-directory.js";
import type { ProviderAuthStatusResponse } from "../provider-auth/types.js";
import { answerStatusError } from "./http.js";
import { createLogger } from "../logger.js";
import { safeErrorMessage } from "../log-utils.js";
import { featureOn } from "../server-features.js";

const log = createLogger({ base: { component: "provider_auth_routes" } });

export function createProviderAuthRoutes(
  ctx: RouteContext,
  helpers: RouteHelpers,
): RouteDispatcher {
  // The Providers page's status read (`?endpoints=1`) also says what each connected provider
  // offers and what runs on this machine.
  const directory: ProviderDirectorySources = {
    chatModels: () => ctx.modelCatalog.getConnected(),
    availableOfType: (type) => ctx.modelCatalog.getAvailableOfType(type),
    loadedVoiceConfig: () => ctx.storage.getConfig(),
    voiceConfig: () => ctx.storage.readVoiceConfig(),
    voiceHealth: () => ctx.voiceBackendHealth.entries(),
    localTitle: process.platform === "darwin" ? "On this Mac" : "On this server",
  };

  return async ({ method, path, url, req, res }) => {
    if (!path.startsWith("/provider-auth")) {
      return false;
    }
    // The Provider Sign-In switch off: this server's credentials are set up outside Oppi, so
    // nothing here signs in, saves a key, or signs out. Reads and cancelling a sign-in still answer.
    if (
      method !== "GET" &&
      parseFlowSubresource(path, "cancel") === null &&
      !featureOn(ctx.storage.getConfig(), "providerAuth")
    ) {
      helpers.error(
        res,
        409,
        "Provider sign-in is turned off on this server. Turn it on in Server Settings.",
      );
      return true;
    }

    try {
      if (path === "/provider-auth/status" && method === "GET") {
        await ctx.refreshModelCatalog?.();
      }
      const answer = await handleProviderAuthRoute(
        ctx.providerAuth,
        method,
        path,
        () => helpers.parseBody<Record<string, unknown>>(req),
        url.searchParams,
      );
      if (!answer) return false;
      const body =
        path === "/provider-auth/status" &&
        method === "GET" &&
        url.searchParams.get("endpoints") === "1"
          ? await describeOrBare(answer.body as ProviderAuthStatusResponse, directory)
          : answer.body;
      helpers.json(res, body, answer.status);
      return true;
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return true;
      throw error;
    }
  };
}

/** The tags and local services are extras: when they fail, the page still gets the providers. */
async function describeOrBare(
  status: ProviderAuthStatusResponse,
  directory: ProviderDirectorySources,
): Promise<ProviderAuthStatusResponse> {
  try {
    return await describeProviders(status.providers, directory);
  } catch (error) {
    log.warn("provider_auth.describe_failed", { error: safeErrorMessage(error) });
    return status;
  }
}
