/**
 * What an HTTP request passes before route dispatch, on the network listener and the owner Unix
 * socket alike: the protocol header, request metrics, the `auth.module` gate, `/health`, the
 * device-auth bootstrap rules, and credentials. `server.ts` dispatches what this admits.
 */

import { timingSafeEqual } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { AuthModule } from "./auth-module.js";
import {
  httpRequestCountEvent,
  httpRequestEvent,
  observeHttpResponse,
} from "./http-request-metrics.js";
import { createLogger } from "./logger.js";
import { trustConfigFromServerConfig } from "./proxy-config.js";
import type { RequestPrincipal } from "./request-principal.js";
import {
  isAllowedRequestOrigin,
  isLocalRequest,
  isSecureNetworkRequest,
  parseHttpRequestTarget,
  requestClientIp,
} from "./request-trust.js";
import type { Storage } from "./storage.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import type { ApiError } from "./types.js";

// Same component as the rest of the server shell: these events predate the split.
const log = createLogger({ base: { component: "server" } });

/**
 * The Oppi HTTP protocol this server speaks. One value answers both ways it is advertised:
 * every response carries it in `X-Oppi-Protocol`, and `/health` repeats it as `protocol`.
 * A client accepts this version or a newer one; raising it is a deliberate wire change, so
 * the app's checks move in the same release.
 */
export const OPPI_PROTOCOL_VERSION = 2;

export type AuthenticationResult =
  { ok: true; principal: RequestPrincipal } | { ok: false; reason: string; deviceId?: string };

/**
 * A request the gate lets through to the routes. `bootstrap` is pairing and device-auth
 * bootstrap: it carries no credentials yet.
 */
export type HttpAdmission = { method: string; path: string; url: URL } & (
  { kind: "bootstrap" } | { kind: "authenticated"; principal: RequestPrincipal }
);

export interface HttpRequestGateDeps {
  storage: Pick<Storage, "getConfig" | "getToken" | "validateAccessToken">;
  authModule: Pick<AuthModule, "gate">;
  metrics: ServerTelemetry;
  /**
   * The route template a path's metrics aggregate under (`:id` for dynamic segments). It never
   * returns the raw pathname of an unregistered request.
   */
  pathPattern: (path: string) => string;
}

function hasAuthHeader(header: string | string[] | undefined): boolean {
  if (typeof header === "string") {
    return header.trim().length > 0;
  }
  if (Array.isArray(header)) {
    return header.some((value) => value.trim().length > 0);
  }
  return false;
}

function secureTokenEquals(expected: string, actual: string): boolean {
  const expectedBytes = Buffer.from(expected, "utf-8");
  const actualBytes = Buffer.from(actual, "utf-8");
  if (expectedBytes.length !== actualBytes.length) {
    return false;
  }
  return timingSafeEqual(expectedBytes, actualBytes);
}

const EXPECTED_UNKNOWN_TOKEN_WS_PATHS = new Set(["/app/events/stream", "/dictation/stream"]);

/**
 * First-pass 401 log level. We do not track first vs repeat unknown_token.
 * The Apple client retries WS /app/events/stream and /dictation/stream after
 * refresh, so unknown_token on those two paths is the expected handshake and
 * logs at info. HTTP /telemetry/* uploads also retry after rotation, so those
 * unknown_token posts are the same expected handshake. Revoked, evicted,
 * missing/malformed, owner_on_network, expired, and unknown_token on any other
 * transport or path stay warn.
 */
export function unauthorizedAuthLogLevel(opts: {
  transport: "http" | "ws";
  path: string;
  reason: string;
}): "info" | "warn" {
  if (opts.reason !== "unknown_token") {
    return "warn";
  }
  if (opts.transport === "ws" && EXPECTED_UNKNOWN_TOKEN_WS_PATHS.has(opts.path)) {
    return "info";
  }
  if (opts.transport === "http" && opts.path.startsWith("/telemetry/")) {
    return "info";
  }
  return "warn";
}

/** Log a request refused for its credentials; WebSocket upgrades carry no `method`. */
export function logUnauthorized(
  req: IncomingMessage,
  request: { transport: "http" | "ws"; method?: string; path: string },
  failure: { reason: string; deviceId?: string },
): void {
  const { transport, method, path } = request;
  log[unauthorizedAuthLogLevel({ transport, path, reason: failure.reason })]("auth.unauthorized", {
    transport,
    ...(method !== undefined ? { method } : {}),
    path,
    authPresent: hasAuthHeader(req.headers.authorization),
    reason: failure.reason,
    ...(failure.deviceId ? { device: failure.deviceId } : {}),
  });
}

export function writeJsonError(res: ServerResponse, status: number, message: string): void {
  res.writeHead(status, { "Content-Type": "application/json" });
  res.end(JSON.stringify({ error: message } as ApiError));
}

export class HttpRequestGate {
  constructor(private readonly deps: HttpRequestGateDeps) {}

  clientIp(req: IncomingMessage): string | undefined {
    return requestClientIp(req, trustConfigFromServerConfig(this.deps.storage.getConfig()));
  }

  authenticate(req: IncomingMessage): AuthenticationResult {
    const auth = req.headers.authorization;
    if (!auth) return { ok: false, reason: "missing" };
    if (!auth.startsWith("Bearer ")) return { ok: false, reason: "malformed" };
    const candidate = auth.slice(7);
    if (!candidate) return { ok: false, reason: "malformed" };
    const owner = this.deps.storage.getToken();
    const isLocal = isLocalRequest(req);
    if (owner && secureTokenEquals(owner, candidate)) {
      return isLocal
        ? { ok: true, principal: { kind: "owner" } }
        : { ok: false, reason: "owner_on_network" };
    }

    if (
      !isLocal &&
      !isSecureNetworkRequest(req, trustConfigFromServerConfig(this.deps.storage.getConfig()))
    ) {
      return { ok: false, reason: "insecure" };
    }

    const access = this.deps.storage.validateAccessToken(candidate);
    if (access.ok) {
      if (access.pairingMethod === "local" && !isLocal) {
        return { ok: false, reason: "local_device_on_network", deviceId: access.deviceId };
      }
      return {
        ok: true,
        principal: {
          kind: "device",
          deviceId: access.deviceId,
          tokenClass: "at_",
          expiresAt: access.expiresAt,
        },
      };
    }
    return {
      ok: false,
      reason: access.code,
      ...("deviceId" in access && access.deviceId ? { deviceId: access.deviceId } : {}),
    };
  }

  /**
   * Answer the request here, or return what the routes should dispatch. `scheme` is the scheme
   * of the listener that accepted the request; a browser `Origin` must match it when no
   * `publicUrl` is set.
   */
  async admit(
    req: IncomingMessage,
    res: ServerResponse,
    scheme: "http" | "https",
  ): Promise<HttpAdmission | undefined> {
    const startTime = Date.now();
    const url = parseHttpRequestTarget(req.url);
    if (!url) {
      writeJsonError(res, 400, "Bad request");
      return undefined;
    }
    const path = url.pathname;
    const method = req.method || "GET";

    res.setHeader("X-Oppi-Protocol", String(OPPI_PROTOCOL_VERSION));

    // Record HTTP duration and body bytes when the response finishes. One
    // gating decision covers both. Routine health, stats, capability, session
    // poll, and telemetry upload routes are threshold-gated so they do not
    // dominate diagnostics volume while still surfacing slow/error cases.
    const response = observeHttpResponse(req, res, startTime);
    res.on("finish", () => {
      const durationMs = Date.now() - startTime;
      const pathPattern = this.deps.pathPattern(path);
      const event = httpRequestEvent({
        method,
        pathPattern,
        statusCode: res.statusCode,
        durationMs,
        responseBytes: response.bytes(),
        firstByteMs: response.firstByteMs(),
        streamed: response.streamed(),
      });
      if (event) this.deps.metrics.record("server.http_request", event.fields, event.tags);
      // Every request counts, so a route's request and error totals are real traffic.
      const count = httpRequestCountEvent({ method, pathPattern, statusCode: res.statusCode });
      this.deps.metrics.record("server.http_requests", count.fields, count.tags);
    });

    // The owner module's gate sees every network request, health and pairing included,
    // before any credential is read. The owner Unix socket skips it.
    if (!isLocalRequest(req)) {
      const gate = await this.deps.authModule.gate({
        transport: "http",
        method,
        path,
        headers: req.headers,
        clientIp: this.clientIp(req),
      });
      if (!gate.allow) {
        writeJsonError(res, gate.status, gate.error);
        return undefined;
      }
    }

    if (path === "/health" && (method === "GET" || method === "HEAD")) {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        method === "HEAD"
          ? undefined
          : JSON.stringify({ ok: true, protocol: OPPI_PROTOCOL_VERSION }),
      );
      return undefined;
    }

    // Same-Mac enrollment is socket-only: network listeners refuse it regardless of token.
    if (path === "/auth/local-enroll" && method === "POST" && !isLocalRequest(req)) {
      writeJsonError(res, 403, "Local socket only");
      return undefined;
    }

    // Pairing bootstrap stays on the secure network listener (`/pair*` is refused on the socket).
    // Device-key challenge and refresh are admitted on both the secure network listener and the
    // owner Unix socket so a same-Mac local device refreshes its short-lived `at_` over the socket.
    const isTailscalePairInvite = path === "/pair/tailscale" && method === "POST";
    if (isTailscalePairInvite && (isLocalRequest(req) || this.isOwnerBearer(req))) {
      writeJsonError(res, 404, "Not found");
      return undefined;
    }
    const isPairingBootstrap =
      (path === "/pair" && method === "POST") ||
      (path === "/pair/code" && method === "POST") ||
      (path === "/pair/approval-status" && method === "POST") ||
      isTailscalePairInvite;
    const isDeviceRefreshBootstrap =
      (path === "/auth/challenge" && method === "POST") ||
      (path === "/auth/refresh" && method === "POST");
    if (isPairingBootstrap || isDeviceRefreshBootstrap) {
      const trust = trustConfigFromServerConfig(this.deps.storage.getConfig());
      const allowedTransport = isDeviceRefreshBootstrap
        ? isLocalRequest(req) || isSecureNetworkRequest(req, trust)
        : isSecureNetworkRequest(req, trust);
      if (!allowedTransport) {
        writeJsonError(res, 403, "HTTPS required");
        return undefined;
      }
      // These routes carry no credential, so a browser page on another site could otherwise
      // post to them. Native clients send no Origin.
      if (!isAllowedRequestOrigin(req, scheme, trust)) {
        log.warn("http.bootstrap_rejected_origin_mismatch", {
          method,
          path,
          origin: req.headers.origin,
          host: req.headers.host,
        });
        writeJsonError(res, 403, "Forbidden");
        return undefined;
      }
      return { kind: "bootstrap", method, path, url };
    }

    const authResult = this.authenticate(req);
    if (!authResult.ok) {
      logUnauthorized(req, { transport: "http", method, path }, authResult);
      writeJsonError(res, 401, "Unauthorized");
      return undefined;
    }
    return { kind: "authenticated", method, path, url, principal: authResult.principal };
  }

  private isOwnerBearer(req: IncomingMessage): boolean {
    const auth = req.headers.authorization;
    if (typeof auth !== "string" || !auth.startsWith("Bearer ")) return false;
    const candidate = auth.slice(7);
    if (!candidate) return false;
    const owner = this.deps.storage.getToken();
    return !!(owner && secureTokenEquals(owner, candidate));
  }
}
