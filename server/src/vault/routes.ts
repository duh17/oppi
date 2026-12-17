import { mkdirSync, readFileSync, renameSync, chmodSync, writeFileSync } from "node:fs";
import { dirname } from "node:path";
import { builtinProviders } from "@earendil-works/pi-ai/providers/all";
import type { Provider } from "@earendil-works/pi-ai";
import { vaultAdminCommand } from "./admin-command.js";
import { VaultError } from "./errors.js";
import { vaultRoutesFileTrusted, type VaultPaths } from "./paths.js";
import type { VaultCredentialHeader, VaultRoute } from "./types.js";

export const ALLOWED_HTTP_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"] as const;

/** Every header that may carry a vault credential; the bearer ones as `Bearer <secret>`. */
const CREDENTIAL_HEADERS: readonly VaultCredentialHeader[] = [
  "authorization",
  "x-api-key",
  "x-goog-api-key",
  "api-key",
  "cf-aig-authorization",
];
const BEARER_CREDENTIAL_HEADERS: ReadonlySet<string> = new Set([
  "authorization",
  "cf-aig-authorization",
]);

/**
 * The credential a header carries when its whole value has the shape that header takes
 * (`Bearer <token>` or the bare token); undefined for any other header or shape.
 */
export function credentialHeaderValue(name: string, value: string): string | undefined {
  const lower = name.toLowerCase();
  if (!(CREDENTIAL_HEADERS as readonly string[]).includes(lower)) return undefined;
  if (!BEARER_CREDENTIAL_HEADERS.has(lower)) return value;
  return value.startsWith("Bearer ") ? value.slice("Bearer ".length) : undefined;
}

function isCredentialHeader(value: string): value is VaultCredentialHeader {
  return (CREDENTIAL_HEADERS as readonly string[]).includes(value);
}

function validateCredentialHeaders(value: readonly string[]): VaultCredentialHeader[] {
  const headers = [...new Set(value.map((header) => header.trim().toLowerCase()))];
  if (headers.length === 0) {
    throw new VaultError("bad_request", "Route needs the header that carries its credential");
  }
  for (const header of headers) {
    if (!isCredentialHeader(header)) {
      throw new VaultError(
        "bad_request",
        `Route credential header must be one of: ${CREDENTIAL_HEADERS.join(", ")}`,
      );
    }
  }
  return headers as VaultCredentialHeader[];
}

interface ApiPathRule {
  paths: string[];
  methods: string[];
  prefix?: boolean;
  /** The headers pi-ai's request code for this API sends the credential in. */
  headers: VaultCredentialHeader[];
}

const RULES_BY_API: Record<string, ApiPathRule> = {
  // API keys go in x-api-key; OAuth tokens (sk-ant-oat) in Authorization.
  "anthropic-messages": {
    paths: ["/v1/messages"],
    methods: ["POST"],
    headers: ["x-api-key", "authorization"],
  },
  "openai-completions": {
    paths: ["/chat/completions"],
    methods: ["POST"],
    headers: ["authorization"],
  },
  "openai-responses": { paths: ["/responses"], methods: ["POST"], headers: ["authorization"] },
  "openai-codex-responses": {
    paths: ["/codex/responses"],
    methods: ["GET", "POST"],
    headers: ["authorization"],
  },
  "azure-openai-responses": { paths: ["/responses"], methods: ["POST"], headers: ["api-key"] },
  "google-generative-ai": {
    paths: ["/models/"],
    methods: ["POST"],
    prefix: true,
    headers: ["x-goog-api-key"],
  },
  "mistral-conversations": {
    paths: ["/v1/chat/completions", "/v1/conversations"],
    methods: ["POST"],
    headers: ["authorization"],
  },
  "pi-messages": { paths: ["/v1/messages"], methods: ["POST"], headers: ["authorization"] },
  "pi-image": { paths: ["/v1/images/generations"], methods: ["POST"], headers: ["authorization"] },
  "pi-decision": { paths: ["/v1/decisions"], methods: ["POST"], headers: ["authorization"] },
  "openai-decisions": {
    paths: ["/responses", "/chat/completions"],
    methods: ["POST"],
    headers: ["authorization"],
  },
  "openrouter-chat-images": {
    paths: ["/chat/completions"],
    methods: ["POST"],
    headers: ["authorization"],
  },
  "openrouter-images": {
    paths: ["/chat/completions", "/images/generations"],
    methods: ["POST"],
    headers: ["authorization"],
  },
};

function joinUrlPath(basePath: string, suffix: string): string {
  const base = basePath === "/" ? "" : basePath.replace(/\/+$/, "");
  if (suffix.startsWith(base)) return suffix;
  return `${base}${suffix.startsWith("/") ? suffix : `/${suffix}`}`;
}

function routeFromUrl(
  providerId: string,
  url: string,
  pathPrefix: string,
  methods: string[],
  reason: string,
  credentialHeaders: VaultCredentialHeader[],
): VaultRoute | undefined {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return undefined;
  }
  if (parsed.protocol !== "https:") return undefined;
  return {
    providerId,
    origin: parsed.origin.toLowerCase(),
    pathPrefix,
    methods,
    reason,
    channel: "built-in",
    credentialHeaders,
  };
}

/** Built-in routes from the broker's pinned pi-ai provider catalog and quota endpoints. */
export function buildBuiltinRoutes(
  providers: readonly Provider[] = builtinProviders(),
): VaultRoute[] {
  const routes = new Map<string, VaultRoute>();
  const add = (route: VaultRoute | undefined): void => {
    if (!route) return;
    const key = [
      route.providerId,
      route.origin,
      route.pathPrefix,
      [...route.methods].sort().join(","),
    ].join("|");
    const existing = routes.get(key);
    if (!existing) {
      routes.set(key, route);
      return;
    }
    // Two APIs can share a path; the route takes the credential headers of both.
    existing.credentialHeaders = [
      ...new Set([...existing.credentialHeaders, ...route.credentialHeaders]),
    ];
  };
  for (const provider of providers) {
    const models = provider.getAllModels ? provider.getAllModels() : provider.getModels();
    for (const model of models) {
      const rule = RULES_BY_API[model.api];
      if (!rule || !model.baseUrl) continue;
      // Skip templated baseUrls (e.g. Cloudflare {CLOUDFLARE_ACCOUNT_ID}) — those need an explicit
      // owner-approved route for the resolved account/gateway URL.
      if (/[{}]/.test(model.baseUrl) || /%7[bd]/i.test(model.baseUrl)) continue;
      let basePath: string;
      try {
        basePath = new URL(model.baseUrl).pathname;
      } catch {
        continue;
      }
      if (/[{}]/.test(basePath) || /%7[bd]/i.test(basePath)) continue;
      for (const suffix of rule.paths) {
        const path = joinUrlPath(basePath, suffix);
        add(
          routeFromUrl(
            provider.id,
            model.baseUrl,
            rule.prefix ? `${path.replace(/\/+$/, "")}/` : path,
            rule.methods,
            `${provider.name} ${model.api} request`,
            rule.headers,
          ),
        );
      }
    }
  }
  // Named quota, voice, STT, TTS and catalog endpoints pi-ai or the server itself calls.
  const extra: Array<[string, string, string, string[], string]> = [
    [
      "openai-codex",
      "https://chatgpt.com",
      "/backend-api/wham/usage",
      ["GET"],
      "Codex usage quota",
    ],
    ["xai", "https://cli-chat-proxy.grok.com", "/v1/billing", ["GET"], "xAI billing quota"],
    ["xai", "https://cli-chat-proxy.grok.com", "/v1/settings", ["GET"], "xAI settings quota"],
    ["opencode-go", "https://opencode.ai", "/zen/go/v1/usage", ["GET"], "OpenCode Go usage quota"],
    ["openrouter", "https://openrouter.ai", "/api/v1/key", ["GET"], "OpenRouter key quota"],
    ["openrouter", "https://openrouter.ai", "/api/v1/credits", ["GET"], "OpenRouter key quota"],
    [
      "openrouter",
      "https://openrouter.ai",
      "/api/v1/models/user",
      ["GET"],
      "OpenRouter account model catalog",
    ],
    ["xai", "https://api.x.ai", "/v1/realtime", ["GET"], "xAI Live Voice WebSocket"],
    ["xai", "https://api.x.ai", "/v1/stt", ["GET", "POST"], "xAI speech-to-text"],
    ["xai", "https://api.x.ai", "/v1/tts", ["POST"], "xAI text-to-speech"],
    ["openai", "https://api.openai.com", "/v1/audio/speech", ["POST"], "OpenAI text-to-speech"],
    [
      "openai",
      "https://api.openai.com",
      "/v1/audio/transcriptions",
      ["POST"],
      "OpenAI speech-to-text",
    ],
    [
      "openrouter",
      "https://openrouter.ai",
      "/api/v1/audio/speech",
      ["POST"],
      "OpenRouter read aloud",
    ],
    [
      "openrouter",
      "https://openrouter.ai",
      "/api/v1/audio/transcriptions",
      ["POST"],
      "OpenRouter speech-to-text",
    ],
  ];
  for (const [providerId, origin, pathPrefix, methods, reason] of extra) {
    add({
      providerId,
      origin,
      pathPrefix,
      methods,
      reason,
      channel: "built-in",
      credentialHeaders: ["authorization"],
    });
  }
  return [...routes.values()];
}

const HOSTNAME =
  /^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$/;
const FORBIDDEN_AUTH_SEGMENT =
  /^(?:oauth2?|token|tokens|login|signin|sign-in|authorize|authorization|device|devicecode)$/i;

export function validateRouteOrigin(value: string): string {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new VaultError("bad_request", "Route origin must be a valid https origin");
  }
  if (url.protocol !== "https:") throw new VaultError("bad_request", "Route origin must be https");
  if (url.username || url.password)
    throw new VaultError("bad_request", "Route origin cannot hold credentials");
  if (url.search || url.hash)
    throw new VaultError("bad_request", "Route origin cannot have a query or fragment");
  if (url.pathname !== "/" && url.pathname !== "") {
    throw new VaultError("bad_request", "Route origin must be a host only, without a path");
  }
  const host = url.hostname.toLowerCase();
  if (host.includes("*") || host.startsWith(".")) {
    throw new VaultError("bad_request", "Route origin cannot be a wildcard");
  }
  if (host.startsWith("[") || /^\d{1,3}(?:\.\d{1,3}){3}$/.test(host) || host.includes(":")) {
    throw new VaultError("bad_request", "Route origin must be a host name, not an IP address");
  }
  if (!HOSTNAME.test(host))
    throw new VaultError("bad_request", "Route origin host name is invalid");
  if (url.port && url.port !== "443")
    throw new VaultError("bad_request", "Route origin must use port 443");
  return `https://${host}`;
}

/**
 * Printable ASCII without space. Request heads are read as latin1, so anything else, the C1
 * controls U+0080 to U+009F included, would reach a terminal raw inside an approval command.
 */
const PRINTABLE_ASCII = /^[\x21-\x7e]*$/;

export function isPrintableAscii(value: string): boolean {
  return PRINTABLE_ASCII.test(value);
}

export function isSafeRequestPath(value: string): boolean {
  if (!value.startsWith("/") || value.length > 2_048) return false;
  if (value.includes("//")) return false;
  if (!PRINTABLE_ASCII.test(value) || /[?#\\]/.test(value)) return false;
  const segments = value.split("/");
  for (const segment of segments) {
    if (segment.length === 0) continue;
    if (segment === "." || segment === "..") return false;
    if (/%(?![0-9a-fA-F]{2})/.test(segment)) return false;
    let current = segment;
    for (let pass = 0; pass < 2; pass++) {
      let decoded: string;
      try {
        decoded = decodeURIComponent(current);
      } catch {
        return false;
      }
      if (
        decoded === "." ||
        decoded === ".." ||
        // eslint-disable-next-line no-control-regex
        /[/\\\s?#\u0000-\u001f\u007f-\u009f]/.test(decoded)
      ) {
        return false;
      }
      if (decoded === current) break;
      current = decoded;
    }
  }
  return true;
}

export function validateRoutePathPrefix(value: string): string {
  if (!value.startsWith("/")) throw new VaultError("bad_request", "Route path must start with /");
  if (value.length > 2_048) throw new VaultError("bad_request", "Route path is too long");
  if (value.includes("//")) {
    throw new VaultError("bad_request", "Route path cannot contain empty segments");
  }
  if (!PRINTABLE_ASCII.test(value) || /[?#\\]/.test(value)) {
    throw new VaultError(
      "bad_request",
      "Route path must be printable ASCII without spaces, a query or a fragment",
    );
  }
  if (!isSafeRequestPath(value)) {
    throw new VaultError(
      "bad_request",
      "Route path cannot traverse directories or hold control characters",
    );
  }
  const segments = value.split("/");
  for (const segment of segments) {
    const decoded = decodeURIComponentSafe(segment);
    if (FORBIDDEN_AUTH_SEGMENT.test(decoded)) {
      throw new VaultError("bad_request", "Sign-in and token endpoints can never be approved");
    }
  }
  return value;
}

function decodeURIComponentSafe(value: string): string {
  try {
    return decodeURIComponent(value);
  } catch {
    return value;
  }
}

export function validateRouteMethods(value: readonly string[]): string[] {
  if (value.length === 0) throw new VaultError("bad_request", "At least one method is required");
  const methods = new Set<string>();
  for (const method of value) {
    const upper = method.trim().toUpperCase();
    if (!(ALLOWED_HTTP_METHODS as readonly string[]).includes(upper)) {
      throw new VaultError("bad_request", `Unsupported route method: ${method}`);
    }
    methods.add(upper);
  }
  return [...methods];
}

export function validateAdminRoute(
  input: Omit<VaultRoute, "channel" | "approvedAt" | "credentialHeaders"> & {
    credentialHeaders: readonly string[];
  },
): VaultRoute {
  const providerId = input.providerId.trim();
  if (!/^[a-z0-9][a-z0-9._-]{0,79}$/i.test(providerId)) {
    throw new VaultError("bad_request", "Route credential provider id is invalid");
  }
  const reason = input.reason.trim();
  if (!reason) throw new VaultError("bad_request", "Route reason is required");
  if (reason.length > 500) throw new VaultError("bad_request", "Route reason is too long");
  return {
    providerId,
    origin: validateRouteOrigin(input.origin),
    pathPrefix: validateRoutePathPrefix(input.pathPrefix),
    methods: validateRouteMethods(input.methods),
    reason,
    channel: "admin-cli",
    credentialHeaders: validateCredentialHeaders(input.credentialHeaders),
    approvedAt: Date.now(),
    ...(input.allowPrivate ? { allowPrivate: true } : {}),
  };
}

export function readAdminRoutes(paths: VaultPaths): VaultRoute[] {
  if (!vaultRoutesFileTrusted(paths)) return [];
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(paths.routesPath, "utf8"));
  } catch {
    return [];
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return [];
  const rawRoutes = (parsed as { routes?: unknown }).routes;
  if (!Array.isArray(rawRoutes)) return [];
  const routes: VaultRoute[] = [];
  for (const entry of rawRoutes) {
    try {
      const value = entry as Partial<VaultRoute>;
      if (typeof value !== "object" || value === null) continue;
      if (typeof value.providerId !== "string") continue;
      if (typeof value.origin !== "string") continue;
      if (typeof value.pathPrefix !== "string") continue;
      if (
        !Array.isArray(value.methods) ||
        value.methods.some((method) => typeof method !== "string")
      )
        continue;
      if (typeof value.reason !== "string") continue;
      if (value.channel !== "admin-cli") continue;
      if (
        !Array.isArray(value.credentialHeaders) ||
        value.credentialHeaders.some((header) => typeof header !== "string")
      )
        continue;
      const validated = validateAdminRoute({
        providerId: value.providerId,
        origin: value.origin,
        pathPrefix: value.pathPrefix,
        methods: value.methods,
        reason: value.reason,
        credentialHeaders: value.credentialHeaders,
        ...(value.allowPrivate ? { allowPrivate: true } : {}),
      });
      routes.push({
        ...validated,
        approvedAt: typeof value.approvedAt === "number" ? value.approvedAt : Date.now(),
      });
    } catch {
      continue;
    }
  }
  return routes;
}

export function writeAdminRoutes(paths: VaultPaths, routes: readonly VaultRoute[]): void {
  mkdirSync(dirname(paths.routesPath), {
    recursive: true,
    mode: paths.mode === "test" ? 0o700 : 0o755,
  });
  const payload = `${JSON.stringify({ version: 1, routes }, null, 2)}\n`;
  const temp = `${paths.routesPath}.${process.pid}.${Date.now()}.${Math.random().toString(16).slice(2)}.tmp`;
  writeFileSync(temp, payload, { mode: paths.mode === "test" ? 0o600 : 0o644 });
  if (paths.mode === "production") {
    try {
      chmodSync(temp, 0o644);
    } catch {
      /* new files already have the requested mode */
    }
  }
  renameSync(temp, paths.routesPath);
}

export function routeMatches(
  route: VaultRoute,
  request: { providerId: string; origin: string; method: string; path: string },
): boolean {
  if (route.providerId !== request.providerId) return false;
  if (route.origin.toLowerCase() !== request.origin.toLowerCase()) return false;
  if (!route.methods.map((method) => method.toUpperCase()).includes(request.method.toUpperCase()))
    return false;
  const path = request.path.split("?")[0] ?? request.path;
  if (!isSafeRequestPath(path)) return false;
  if (route.pathPrefix.endsWith("/")) return path.startsWith(route.pathPrefix);
  return path === route.pathPrefix;
}

/** A refused request as the proxy saw it; every field but the origin may be caller-chosen text. */
export interface RefusedRequest {
  providerId?: string;
  origin: string;
  method?: string;
  path?: string;
  /** The header that carried the vault placeholder; unknown when CONNECT itself was refused. */
  credentialHeader?: string;
}

/**
 * The refused request reduced to what an approval may name: a valid origin, a known provider,
 * an allowed method and an approvable path. Undefined when the origin, method or path could
 * never be approved, so nothing an agent sends ends up in a command the owner runs as root.
 */
export function approvableRequest(
  request: RefusedRequest,
  knownProviders: ReadonlySet<string>,
): RefusedRequest | undefined {
  let origin: string;
  let path: string | undefined;
  try {
    origin = validateRouteOrigin(request.origin);
    if (request.path !== undefined) path = validateRoutePathPrefix(request.path);
  } catch {
    return undefined;
  }
  const method = request.method?.toUpperCase();
  if (method !== undefined && !(ALLOWED_HTTP_METHODS as readonly string[]).includes(method)) {
    return undefined;
  }
  const providerId =
    request.providerId !== undefined && knownProviders.has(request.providerId)
      ? request.providerId
      : undefined;
  const credentialHeader =
    request.credentialHeader !== undefined && isCredentialHeader(request.credentialHeader)
      ? request.credentialHeader
      : undefined;
  return {
    ...(providerId ? { providerId } : {}),
    origin,
    ...(method ? { method } : {}),
    ...(path ? { path } : {}),
    ...(credentialHeader ? { credentialHeader } : {}),
  };
}

export function approvalCommandFor(input: RefusedRequest): string {
  const provider = input.providerId;
  const method = input.method?.toUpperCase();
  const path = input.path?.split("?")[0];
  const credentialHeader = input.credentialHeader;
  if (!provider || !method || !path || path === "/" || !credentialHeader) {
    const target = provider
      ? `provider ${provider} to ${input.origin}`
      : `the credential provider to ${input.origin}`;
    return `No command suggested without guessing: approve a route for ${target} naming the exact request path, method and credential header the request uses.`;
  }
  return vaultAdminCommand([
    "route",
    "add",
    "--provider",
    provider,
    "--origin",
    input.origin,
    "--path",
    path,
    "--methods",
    method,
    // The approved route takes its credential only in this header.
    "--credential-header",
    credentialHeader,
    "--reason",
    `approved for ${provider}`,
  ]);
}
