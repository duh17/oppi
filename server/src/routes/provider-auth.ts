import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";
import { handleProviderAuthRoute, parseFlowSubresource } from "../provider-auth/http-routes.js";
import { answerStatusError } from "./http.js";
import { featureOn } from "../server-features.js";

export function createProviderAuthRoutes(
  ctx: RouteContext,
  helpers: RouteHelpers,
): RouteDispatcher {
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
      helpers.json(res, answer.body, answer.status);
      return true;
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return true;
      throw error;
    }
  };
}
