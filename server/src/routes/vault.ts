import type { VaultStatus } from "../types/vault.js";
import { readVaultStatus } from "../vault/status.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

/** GET /vault/status: mode, per-provider coverage, approved and waiting routes (no secrets). */
export function createVaultRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, res }) => {
    if (path !== "/vault/status") return false;
    if (method !== "GET") return false;
    const status: VaultStatus = ctx.vaultStatus
      ? await ctx.vaultStatus()
      : await readVaultStatus({});
    helpers.json(res, status);
    return true;
  };
}
