import type {
  VaultApprovalsResponse,
  VaultApproveRequest,
  VaultEnrollCandidateRequest,
  VaultRemoveRouteRequest,
  VaultRequestRouteApprovalRequest,
  VaultSealedPutRequest,
  VaultStatus,
} from "../types/vault.js";
import { VaultError } from "../vault/errors.js";
import { readVaultStatus } from "../vault/status.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";

function statusForVaultError(error: VaultError): number {
  switch (error.code) {
    case "unavailable":
      return 503;
    case "forbidden":
      return 403;
    case "not_found":
      return 404;
    case "timeout":
      return 410;
    case "refused":
      return 409;
    case "bad_request":
      return 400;
    default:
      return 502;
  }
}

/**
 * Owner-only vault routes: `GET /vault/status` plus direct relays to the vault broker for
 * enrollment, pending approvals, sealed puts, approval signatures, and phone route removal.
 */
export function createVaultRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  return async ({ method, path, req, res }) => {
    if (!path.startsWith("/vault/")) return false;

    if (path === "/vault/status" && method === "GET") {
      const status: VaultStatus = ctx.vaultStatus
        ? await ctx.vaultStatus()
        : await readVaultStatus({});
      helpers.json(res, status);
      return true;
    }

    const relay = ctx.vaultRelay;
    if (!relay) {
      helpers.error(res, 409, "Credential vault is not enabled on this server");
      return true;
    }

    try {
      if (path === "/vault/broker-key" && method === "GET") {
        helpers.json(res, await relay.brokerKey());
        return true;
      }

      if (path === "/vault/approvers/candidates" && method === "POST") {
        const body = await helpers.parseBody<Partial<VaultEnrollCandidateRequest>>(req);
        const result = await relay.enrollCandidate({
          publicKeyX963: typeof body.publicKeyX963 === "string" ? body.publicKeyX963 : "",
          label: typeof body.label === "string" ? body.label : "",
        });
        helpers.json(res, result, 201);
        return true;
      }

      if (path === "/vault/approvals" && method === "GET") {
        const body: VaultApprovalsResponse = { approvals: await relay.approvals() };
        helpers.json(res, body);
        return true;
      }

      if (path === "/vault/approvals/route" && method === "POST") {
        const body = await helpers.parseBody<Partial<VaultRequestRouteApprovalRequest>>(req);
        const result = await relay.requestRouteApproval({
          waitingKey: typeof body.waitingKey === "string" ? body.waitingKey : "",
        });
        helpers.json(res, result, 201);
        return true;
      }

      if (path === "/vault/sealed-put" && method === "POST") {
        const body = await helpers.parseBody<Partial<VaultSealedPutRequest>>(req);
        const result = await relay.sealedPut({
          providerId: typeof body.providerId === "string" ? body.providerId : "",
          enc: typeof body.enc === "string" ? body.enc : "",
          ct: typeof body.ct === "string" ? body.ct : "",
        });
        helpers.json(res, result, 201);
        return true;
      }

      if (path === "/vault/approvals/approve" && method === "POST") {
        const body = await helpers.parseBody<Partial<VaultApproveRequest>>(req);
        const result = await relay.approve({
          id: typeof body.id === "string" ? body.id : "",
          approverId: typeof body.approverId === "string" ? body.approverId : "",
          signature: typeof body.signature === "string" ? body.signature : "",
        });
        helpers.json(res, result);
        return true;
      }

      if (path === "/vault/routes/remove" && method === "POST") {
        const body = await helpers.parseBody<Partial<VaultRemoveRouteRequest>>(req);
        const result = await relay.removeRoute({
          ...(typeof body.providerId === "string" ? { providerId: body.providerId } : {}),
          ...(typeof body.origin === "string" ? { origin: body.origin } : {}),
          ...(typeof body.pathPrefix === "string" ? { pathPrefix: body.pathPrefix } : {}),
        });
        helpers.json(res, result);
        return true;
      }

      return false;
    } catch (error) {
      if (error instanceof VaultError) {
        helpers.error(res, statusForVaultError(error), error.message);
        return true;
      }
      throw error;
    }
  };
}
