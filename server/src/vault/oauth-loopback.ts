import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import {
  createServer as createHttpServer,
  type IncomingMessage,
  type Server as HttpServer,
  type ServerResponse,
} from "node:http";
import { createConnection, createServer as createNetServer, type Socket } from "node:net";
import type { OAuthCredential, ProviderAuthInteraction } from "@earendil-works/pi-ai";
import { VaultError } from "./errors.js";

/**
 * Anthropic OAuth constants matching pinned `@earendil-works/pi-ai` 1.10.0
 * (`dist/auth/oauth/anthropic.js`). The broker wraps Anthropic OAuth directly so that:
 * 1. `state` is an independent random CSRF token rather than reusing PKCE `code_verifier`
 *    (keeping `code_verifier` strictly inside the broker in both browser and copy-code modes).
 * 2. Browser callbacks bind BOTH `127.0.0.1` and `::1` on the same port and fail closed if
 *    either address family cannot bind, blocking same-Mac `[::1]` loopback hijacking.
 */
const ANTHROPIC_CLIENT_ID = Buffer.from(
  "OWQxYzI1MGEtZTYxYi00NGQ5LTg4ZWQtNTk0NGQxOTYyZjVl",
  "base64",
).toString("utf8");
const ANTHROPIC_AUTHORIZE_URL = "https://claude.ai/oauth/authorize";
const ANTHROPIC_TOKEN_URL = "https://platform.claude.com/v1/oauth/token";
const ANTHROPIC_CALLBACK_PORT = 53692;
const ANTHROPIC_CALLBACK_PATH = "/callback";
const ANTHROPIC_COPY_CODE_REDIRECT_URI = "https://platform.claude.com/oauth/code/callback";
const ANTHROPIC_BROWSER_LOGIN_METHOD = "browser";
const ANTHROPIC_COPY_CODE_LOGIN_METHOD = "copy_code";
const ANTHROPIC_SCOPES =
  "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload";

const EPHEMERAL_BIND_ATTEMPTS = 8;
const TOKEN_EXCHANGE_TIMEOUT_MS = 30_000;

export interface DualStackCallbackServer {
  readonly port: number;
  readonly redirectUri: string;
  readonly wait: () => Promise<string | undefined>;
  readonly cancel: () => void;
  readonly close: () => Promise<void>;
}

export interface LoopbackIpv6Guard {
  readonly port: number;
  readonly close: () => Promise<void>;
}

function timingSafeStringEqual(left: string, right: string): boolean {
  const a = Buffer.from(left, "utf8");
  const b = Buffer.from(right, "utf8");
  if (a.length !== b.length) return false;
  return timingSafeEqual(a, b);
}

function generatePkce(): { verifier: string; challenge: string } {
  const verifier = randomBytes(32).toString("base64url");
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  return { verifier, challenge };
}

function generateRandomState(): string {
  return randomBytes(32).toString("base64url");
}

function sendCallbackHtml(response: ServerResponse, status: number, body: string): void {
  response.writeHead(status, {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
  });
  response.end(`<!doctype html><html><body><p>${body}</p></body></html>`);
}

function closeHttpServer(server: HttpServer): Promise<void> {
  return new Promise((resolve) => {
    try {
      server.close(() => resolve());
      server.closeAllConnections();
    } catch {
      resolve();
    }
  });
}

function listenHttp(
  server: HttpServer,
  options: { host: string; port: number; ipv6Only?: boolean },
): Promise<number> {
  return new Promise((resolve, reject) => {
    const onError = (error: Error): void => {
      reject(error);
    };
    server.once("error", onError);
    server.listen(options, () => {
      server.off("error", onError);
      const address = server.address();
      if (!address || typeof address === "string") {
        void closeHttpServer(server);
        reject(new Error("OAuth callback server did not bind to TCP"));
        return;
      }
      resolve(address.port);
    });
  });
}

async function bindDualStackHttpPair(
  handler: (request: IncomingMessage, response: ServerResponse) => void,
  port: number,
): Promise<{ port: number; server4: HttpServer; server6: HttpServer }> {
  const server4 = createHttpServer(handler);
  let boundPort: number;
  try {
    boundPort = await listenHttp(server4, { host: "127.0.0.1", port });
  } catch (error) {
    await closeHttpServer(server4);
    throw error;
  }

  const server6 = createHttpServer(handler);
  try {
    await listenHttp(server6, { host: "::1", port: boundPort, ipv6Only: true });
  } catch (error) {
    await Promise.all([closeHttpServer(server4), closeHttpServer(server6)]);
    throw error;
  }

  return { port: boundPort, server4, server6 };
}

/**
 * Bind an OAuth callback HTTP server on BOTH `127.0.0.1` and `::1` (`ipv6Only: true`) on the same
 * port. Tries `preferredPort` first (when non-zero), then falls back to an ephemeral port bound on
 * both families simultaneously, and fails closed if dual-stack binding cannot be established.
 */
export async function startDualStackCallbackServer(options: {
  providerName: string;
  preferredPort: number;
  path: string;
  state: string;
  signal: AbortSignal;
}): Promise<DualStackCallbackServer> {
  if (options.signal.aborted) {
    throw new Error("Login cancelled");
  }

  let resolveWait!: (value: string | undefined) => void;
  let rejectWait!: (error: Error) => void;
  const waitPromise = new Promise<string | undefined>((resolve, reject) => {
    resolveWait = resolve;
    rejectWait = reject;
  });
  void waitPromise.catch(() => undefined);

  let claimed = false;
  let settled = false;

  const onAbort = (): void => {
    finish({ error: new Error("Login cancelled") });
  };

  const finish = (result: { value: string | undefined } | { error: Error }): void => {
    if (settled) return;
    settled = true;
    options.signal.removeEventListener("abort", onAbort);
    if ("error" in result) rejectWait(result.error);
    else resolveWait(result.value);
  };

  const handler = (request: IncomingMessage, response: ServerResponse): void => {
    const url = new URL(request.url ?? "/", "http://localhost");
    if (request.method !== "GET" || url.pathname !== options.path) {
      sendCallbackHtml(response, 404, "Callback route not found.");
      return;
    }
    const receivedState = url.searchParams.get("state");
    if (receivedState === null || !timingSafeStringEqual(receivedState, options.state)) {
      sendCallbackHtml(response, 400, "State mismatch.");
      return;
    }
    if (claimed || settled) {
      sendCallbackHtml(response, 409, "This sign-in has already been handled.");
      return;
    }
    const oauthError = url.searchParams.get("error");
    if (oauthError) {
      sendCallbackHtml(response, 400, "Authorization failed. You may close this page.");
      finish({ error: new Error(`${options.providerName} authorization failed`) });
      return;
    }
    const code = url.searchParams.get("code");
    if (!code) {
      sendCallbackHtml(response, 400, "Missing authorization code.");
      return;
    }
    claimed = true;
    sendCallbackHtml(
      response,
      200,
      `Signed in to ${options.providerName}. You may now close this page.`,
    );
    finish({ value: code });
  };

  let bound: { port: number; server4: HttpServer; server6: HttpServer } | undefined;
  if (options.preferredPort > 0) {
    try {
      bound = await bindDualStackHttpPair(handler, options.preferredPort);
    } catch {
      bound = undefined;
    }
  }
  for (let attempt = 0; !bound && attempt < EPHEMERAL_BIND_ATTEMPTS; attempt += 1) {
    try {
      bound = await bindDualStackHttpPair(handler, 0);
    } catch {
      bound = undefined;
    }
  }
  if (!bound) {
    throw new VaultError("failed", "Could not bind loopback OAuth callback server");
  }

  const { port, server4, server6 } = bound;
  server4.on("error", (error) => finish({ error }));
  server6.on("error", (error) => finish({ error }));
  options.signal.addEventListener("abort", onAbort, { once: true });

  return {
    port,
    redirectUri: `http://localhost:${port}${options.path}`,
    wait: () => waitPromise,
    cancel: () => {
      if (!claimed) finish({ value: undefined });
    },
    close: async () => {
      finish({ error: new Error("OAuth callback server closed") });
      await Promise.all([closeHttpServer(server4), closeHttpServer(server6)]);
    },
  };
}

function assertIpv4LoopbackPortFree(port: number): Promise<void> {
  return new Promise((resolve, reject) => {
    const probe = createNetServer();
    probe.once("error", (error) => {
      probe.close();
      reject(error);
    });
    probe.listen({ host: "127.0.0.1", port }, () => {
      probe.close((closeErr) => {
        if (closeErr) reject(closeErr);
        else resolve();
      });
    });
  });
}

/**
 * Guard a fixed `http://localhost:<port>` OAuth callback used by a pi-ai IPv4-only flow (such as
 * `openai-codex` on port 1455). Verifies `127.0.0.1:<port>` is unoccupied and holds `[::1]:<port>`
 * (`ipv6Only: true`) for the lifetime of the sign-in, piping any IPv6 loopback browser redirect to
 * `127.0.0.1:<port>` inside the broker and failing closed if either family is already bound.
 */
export async function acquireLoopbackIpv6Guard(port: number): Promise<LoopbackIpv6Guard> {
  try {
    await assertIpv4LoopbackPortFree(port);
  } catch {
    throw new VaultError("failed", `OAuth callback port ${port} is already in use`);
  }

  const activeSockets = new Set<Socket>();
  const server = createNetServer((clientSocket) => {
    activeSockets.add(clientSocket);
    const upstream = createConnection({ host: "127.0.0.1", port });
    activeSockets.add(upstream);

    const teardown = (): void => {
      clientSocket.destroy();
      upstream.destroy();
    };
    clientSocket.once("close", () => activeSockets.delete(clientSocket));
    upstream.once("close", () => activeSockets.delete(upstream));
    clientSocket.on("error", teardown);
    upstream.on("error", teardown);

    clientSocket.pipe(upstream);
    upstream.pipe(clientSocket);
  });

  try {
    await new Promise<void>((resolve, reject) => {
      const onError = (error: Error): void => reject(error);
      server.once("error", onError);
      server.listen({ host: "::1", port, ipv6Only: true }, () => {
        server.off("error", onError);
        resolve();
      });
    });
  } catch {
    server.close();
    throw new VaultError("failed", `OAuth callback port ${port} is already in use`);
  }

  return {
    port,
    close: async () => {
      const closed = new Promise<void>((resolve) => {
        try {
          server.close(() => resolve());
        } catch {
          resolve();
        }
      });
      if (activeSockets.size > 0) {
        // Give an in-flight callback response a brief turn to flush before dropping idle sockets.
        const grace = new Promise<void>((resolve) => {
          const timer = setTimeout(resolve, 50);
          timer.unref();
        });
        await Promise.race([closed, grace]);
        for (const sock of activeSockets) sock.destroy();
        activeSockets.clear();
      }
      await closed;
    },
  };
}

function parseAnthropicAuthorizationInput(input: string): { code?: string; state?: string } {
  const value = input.trim();
  if (!value) return {};
  try {
    const url = new URL(value);
    return {
      code: url.searchParams.get("code") ?? undefined,
      state: url.searchParams.get("state") ?? undefined,
    };
  } catch {
    // not a URL
  }
  if (value.includes("#")) {
    const [code, state] = value.split("#", 2);
    return { code, state };
  }
  if (value.includes("code=")) {
    const params = new URLSearchParams(value);
    return {
      code: params.get("code") ?? undefined,
      state: params.get("state") ?? undefined,
    };
  }
  return { code: value };
}

async function waitForDualStackCallbackOrManual(
  interaction: ProviderAuthInteraction,
  callback: DualStackCallbackServer,
  prompt: { message: string; placeholder: string },
): Promise<{ type: "callback"; value: string } | { type: "manual"; input: string }> {
  const manualAbort = new AbortController();
  let manualError: Error | undefined;
  const manual = interaction
    .prompt({
      type: "manual_code",
      message: prompt.message,
      placeholder: prompt.placeholder,
      signal: AbortSignal.any([manualAbort.signal, interaction.signal]),
    })
    .then((input) => {
      callback.cancel();
      return input;
    })
    .catch((error: unknown) => {
      manualError = error instanceof Error ? error : new Error(String(error));
      callback.cancel();
      return undefined;
    });

  try {
    const value = await callback.wait();
    if (manualError) throw manualError;
    if (value !== undefined) return { type: "callback", value };
    const input = await manual;
    if (manualError) throw manualError;
    return { type: "manual", input: input ?? "" };
  } finally {
    manualAbort.abort();
  }
}

async function exchangeAnthropicAuthorizationCode(
  code: string,
  state: string,
  verifier: string,
  redirectUri: string,
  signal: AbortSignal,
): Promise<OAuthCredential> {
  const response = await fetch(ANTHROPIC_TOKEN_URL, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Accept: "application/json",
    },
    body: JSON.stringify({
      grant_type: "authorization_code",
      client_id: ANTHROPIC_CLIENT_ID,
      code,
      state,
      redirect_uri: redirectUri,
      code_verifier: verifier,
    }),
    signal: AbortSignal.any([signal, AbortSignal.timeout(TOKEN_EXCHANGE_TIMEOUT_MS)]),
  });
  if (!response.ok) {
    throw new Error(`HTTP request failed (HTTP ${response.status})`);
  }
  let tokenData: unknown;
  try {
    tokenData = await response.json();
  } catch {
    throw new Error("Token exchange returned invalid JSON");
  }
  if (typeof tokenData !== "object" || tokenData === null || Array.isArray(tokenData)) {
    throw new Error("Token exchange response missing fields");
  }
  const record = tokenData as Record<string, unknown>;
  const access = record.access_token;
  const refresh = record.refresh_token;
  const expiresIn = record.expires_in;
  if (
    typeof access !== "string" ||
    access.length === 0 ||
    typeof refresh !== "string" ||
    refresh.length === 0 ||
    typeof expiresIn !== "number" ||
    !Number.isFinite(expiresIn) ||
    expiresIn <= 0
  ) {
    throw new Error("Token exchange response missing fields");
  }
  return {
    type: "oauth",
    refresh,
    access,
    expires: Date.now() + expiresIn * 1000 - 5 * 60 * 1000,
  };
}

async function loginAnthropicBrowser(
  interaction: ProviderAuthInteraction,
  preferredPort: number,
): Promise<OAuthCredential> {
  const { verifier, challenge } = generatePkce();
  const state = generateRandomState();
  const callback = await startDualStackCallbackServer({
    providerName: "Anthropic",
    preferredPort,
    path: ANTHROPIC_CALLBACK_PATH,
    state,
    signal: interaction.signal,
  });

  try {
    const authParams = new URLSearchParams({
      code: "true",
      client_id: ANTHROPIC_CLIENT_ID,
      response_type: "code",
      redirect_uri: callback.redirectUri,
      scope: ANTHROPIC_SCOPES,
      code_challenge: challenge,
      code_challenge_method: "S256",
      state,
    });
    interaction.notify({
      type: "auth_url",
      url: `${ANTHROPIC_AUTHORIZE_URL}?${authParams.toString()}`,
      instructions:
        "Complete login in your browser. If the browser is on another machine, paste the final redirect URL here.",
    });

    const result = await waitForDualStackCallbackOrManual(interaction, callback, {
      message:
        "Complete login in your browser, or paste the authorization code / redirect URL here:",
      placeholder: callback.redirectUri,
    });

    let code: string | undefined;
    let exchangeState = state;
    if (result.type === "callback") {
      code = result.value;
    } else {
      const parsed = parseAnthropicAuthorizationInput(result.input);
      if (parsed.state && !timingSafeStringEqual(parsed.state, state)) {
        throw new Error("OAuth state mismatch");
      }
      code = parsed.code;
      exchangeState = parsed.state ?? state;
    }
    if (!code) {
      throw new Error("Missing authorization code");
    }

    interaction.notify({
      type: "progress",
      message: "Exchanging authorization code for tokens...",
    });
    return await exchangeAnthropicAuthorizationCode(
      code,
      exchangeState,
      verifier,
      callback.redirectUri,
      interaction.signal,
    );
  } finally {
    await callback.close();
  }
}

async function loginAnthropicCopyCode(
  interaction: ProviderAuthInteraction,
): Promise<OAuthCredential> {
  const { verifier, challenge } = generatePkce();
  const state = generateRandomState();
  const authParams = new URLSearchParams({
    code: "true",
    client_id: ANTHROPIC_CLIENT_ID,
    response_type: "code",
    redirect_uri: ANTHROPIC_COPY_CODE_REDIRECT_URI,
    scope: ANTHROPIC_SCOPES,
    code_challenge: challenge,
    code_challenge_method: "S256",
    state,
  });
  interaction.notify({
    type: "auth_url",
    url: `${ANTHROPIC_AUTHORIZE_URL}?${authParams.toString()}`,
    instructions:
      "Complete login in your browser, then copy the code Anthropic shows and paste it here.",
  });
  const input = await interaction.prompt({
    type: "manual_code",
    message: "Paste the code Anthropic shows after you sign in:",
    placeholder: "code#state",
    signal: interaction.signal,
  });
  const parsed = parseAnthropicAuthorizationInput(input);
  if (parsed.state && !timingSafeStringEqual(parsed.state, state)) {
    throw new Error("OAuth state mismatch");
  }
  if (!parsed.code) {
    throw new Error("Missing authorization code");
  }
  interaction.notify({
    type: "progress",
    message: "Exchanging authorization code for tokens...",
  });
  return exchangeAnthropicAuthorizationCode(
    parsed.code,
    parsed.state ?? state,
    verifier,
    ANTHROPIC_COPY_CODE_REDIRECT_URI,
    interaction.signal,
  );
}

/**
 * Broker-safe Anthropic OAuth sign-in flow: independent random `state` (distinct from PKCE
 * `code_verifier`) and dual-stack `127.0.0.1` + `::1` callback binding.
 */
export async function loginAnthropicInVault(
  interaction: ProviderAuthInteraction,
  options?: { preferredPort?: number },
): Promise<OAuthCredential> {
  const method = await interaction.prompt({
    type: "select",
    message: "Select Anthropic login method:",
    options: [
      { id: ANTHROPIC_BROWSER_LOGIN_METHOD, label: "Browser login (default)" },
      { id: ANTHROPIC_COPY_CODE_LOGIN_METHOD, label: "Copy code login (headless)" },
    ],
  });
  if (method === ANTHROPIC_COPY_CODE_LOGIN_METHOD) {
    return loginAnthropicCopyCode(interaction);
  }
  if (method !== ANTHROPIC_BROWSER_LOGIN_METHOD) {
    throw new Error(`Unknown Anthropic login method: ${method}`);
  }
  return loginAnthropicBrowser(interaction, options?.preferredPort ?? ANTHROPIC_CALLBACK_PORT);
}
