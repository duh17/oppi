// The `/provider-auth/*` routes over a `ProviderAuthManager`, without Node's HTTP types: the server's
// route table and the on-device host both answer through this. A `ProviderAuthError` (an
// `HttpStatusError`) thrown here is the caller's to answer with its status and message.
import type { ProviderAuthManager } from "./provider-auth-manager.js";
import type { ProviderAuthLaunchMode } from "./types.js";

export interface ProviderAuthRouteAnswer {
  status: number;
  body: unknown;
}

const LAUNCH_MODES = new Set<ProviderAuthLaunchMode>(["server_browser", "phone_browser", "none"]);

function parseFlowId(path: string): string | null {
  const match = path.match(/^\/provider-auth\/flows\/([^/]+)$/);
  return match ? decodeURIComponent(match[1]) : null;
}

/** The flow id of `/provider-auth/flows/<id>/<suffix>`, or null for any other path. */
export function parseFlowSubresource(path: string, suffix: string): string | null {
  const pattern = new RegExp(`^/provider-auth/flows/([^/]+)/${suffix}$`);
  const match = path.match(pattern);
  return match ? decodeURIComponent(match[1]) : null;
}

function stringField(body: Record<string, unknown>, key: string): string {
  const value = body[key];
  return typeof value === "string" ? value : "";
}

/**
 * Answers one `/provider-auth/*` request, or returns undefined for a route it does not serve.
 * `GET /provider-auth/status?endpoints=1` also probes configured providers' own endpoints.
 */
export async function handleProviderAuthRoute(
  manager: ProviderAuthManager,
  method: string,
  path: string,
  readBody: () => Promise<Record<string, unknown>>,
  query?: URLSearchParams,
): Promise<ProviderAuthRouteAnswer | undefined> {
  if (path === "/provider-auth/status" && method === "GET") {
    const endpoints = query?.get("endpoints") === "1";
    return { status: 200, body: { providers: await manager.getStatus({ endpoints }) } };
  }

  if (path === "/provider-auth/flows" && method === "POST") {
    const body = await readBody();
    const launchMode = (body.launchMode ?? "server_browser") as ProviderAuthLaunchMode;
    if (!LAUNCH_MODES.has(launchMode)) {
      return { status: 400, body: { error: "Invalid launchMode" } };
    }
    const flow = manager.startFlow(stringField(body, "providerId"), launchMode);
    return { status: 201, body: { flow } };
  }

  const flowId = parseFlowId(path);
  if (flowId && method === "GET") {
    return { status: 200, body: { flow: manager.getFlow(flowId) } };
  }

  const promptFlowId = parseFlowSubresource(path, "prompt-response");
  if (promptFlowId && method === "POST") {
    const body = await readBody();
    const flow = manager.submitPromptResponse(promptFlowId, stringField(body, "value"));
    return { status: 200, body: { flow } };
  }

  const manualFlowId = parseFlowSubresource(path, "manual-code");
  if (manualFlowId && method === "POST") {
    const body = await readBody();
    const flow = manager.submitManualCode(manualFlowId, stringField(body, "input"));
    return { status: 200, body: { flow } };
  }

  const cancelFlowId = parseFlowSubresource(path, "cancel");
  if (cancelFlowId && method === "POST") {
    const body = await readBody();
    const reason = typeof body.reason === "string" ? body.reason : undefined;
    return { status: 200, body: { flow: manager.cancelFlow(cancelFlowId, reason) } };
  }

  if (path === "/provider-auth/api-key" && method === "PUT") {
    const body = await readBody();
    await manager.setApiKey(stringField(body, "providerId"), stringField(body, "key"));
    return { status: 200, body: { ok: true } };
  }

  const deleteMatch = path.match(/^\/provider-auth\/([^/]+)$/);
  if (deleteMatch && method === "DELETE") {
    await manager.removeCredential(decodeURIComponent(deleteMatch[1]));
    return { status: 200, body: { ok: true } };
  }

  return undefined;
}
