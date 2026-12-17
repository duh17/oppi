import { promises as dns } from "node:dns";
import type { Socket } from "node:net";
import type {
  AuthEvent,
  AuthPrompt,
  AuthType,
  Credential,
  LoginOptions,
  Provider,
  ProviderAuthInteraction,
} from "@earendil-works/pi-ai";
import { createLogger } from "../logger.js";
import { isLoopbackHostname } from "../request-trust.js";
import { VaultError } from "./errors.js";
import {
  loginAnthropicInVault,
  startDualStackCallbackServer,
  waitForDualStackCallbackOrManual,
  type DualStackCallbackServer,
} from "./oauth-loopback.js";
import { secretFieldValues } from "./placeholders.js";
import { isPrivateAddress } from "./proxy.js";
import { validateRouteOrigin } from "./routes.js";
import type {
  VaultControlErrorCode,
  VaultSignInClientFrame,
  VaultSignInPrompt,
  VaultSignInRequest,
  VaultSignInResult,
  VaultSignInServerFrame,
} from "./types.js";

const log = createLogger({ base: { component: "vault_broker" } });

const DEFAULT_SIGN_IN_TIMEOUT_MS = 10 * 60 * 1000;
const MAX_SIGN_IN_TIMEOUT_MS = 15 * 60 * 1000;
const MAX_SIGN_IN_LINE_BYTES = 64 * 1024;
const MAX_ACTIVE_SIGN_INS = 8;
const MAX_PENDING_PROMPTS = 4;
const MAX_ERROR_MESSAGE_LENGTH = 300;
const MAX_METADATA_STRING_LENGTH = 128;
const OPENAI_CODEX_CALLBACK_PORT = 1455;
const LOGIN_CLEANUP_GRACE_MS = 2_000;

export type BrokerTestProviderLogin = (
  providerId: string,
  method: AuthType,
  interaction: ProviderAuthInteraction,
  options?: LoginOptions,
) => Promise<Credential>;

export interface ActiveBrokerSignIn {
  readonly cancel: (reason: string) => void;
  readonly done: Promise<void>;
}

interface PendingPrompt {
  readonly resolve: (value: string) => void;
  readonly reject: (error: Error) => void;
  readonly cleanup: () => void;
}

export type BrokerTestDnsLookup = (hostname: string) => Promise<readonly string[]>;

export interface RunBrokerSignInInput {
  socket: Socket;
  initialRemainder: string;
  request: VaultSignInRequest;
  callerUid: number;
  providersById: ReadonlyMap<string, Provider>;
  /** Single broker write gate: commits immediately when ungated or queues a pending approval. */
  commitCredential: (
    providerId: string,
    credential: Credential,
  ) => Promise<{ pendingApproval?: string }>;
  activeSignIns: Map<string, ActiveBrokerSignIn>;
  testProviderLogin?: BrokerTestProviderLogin;
  testDnsLookup?: BrokerTestDnsLookup;
  testCodexCallbackPort?: number;
  testAnthropicPreferredPort?: number;
}

function isSafeAuthorizationUrl(value: string): boolean {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return false;
  }
  if (url.protocol === "https:") return true;
  return url.protocol === "http:" && isLoopbackHostname(url.hostname);
}

function writeFrame(socket: Socket, frame: VaultSignInServerFrame): void {
  if (socket.destroyed || !socket.writable) return;
  try {
    socket.write(`${JSON.stringify(frame)}\n`);
  } catch {
    /* socket closed concurrently */
  }
}

function endWithFrame(socket: Socket, frame: VaultSignInServerFrame): void {
  if (socket.destroyed) return;
  try {
    socket.end(`${JSON.stringify(frame)}\n`);
  } catch {
    socket.destroy();
  }
}

const SENSITIVE_KV_PATTERN =
  /(["']?)(access_token|refresh_token|id_token|client_secret|api_key|apikey|token|code|authorization_code|code_verifier|device_code|secret|password)\1\s*([=:])\s*("[^"]*"|'[^']*'|[^\s&;,}]+)/gi;
const BEARER_PATTERN = /Bearer\s+[A-Za-z0-9._~+/-]+=*/gi;
const JWT_PATTERN = /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/g;
const KNOWN_TOKEN_PREFIX_PATTERN =
  /\b(?:sk-ant-[A-Za-z0-9_-]+|sk-[A-Za-z0-9_-]{12,}|gh[pou]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+|xai-[A-Za-z0-9_-]+|AIza[A-Za-z0-9_-]{20,})\b/g;

function scrubErrorText(raw: string, secrets: readonly string[] = []): string {
  const firstLine = raw.split(/\r?\n/, 1)[0] ?? "";
  let text = firstLine.trim();
  // Strip verbose upstream suffixes and any inline JSON payload before returning.
  text = text.replace(/;\s*(?:body|details|stack)=.*$/i, "").trim();
  const braceIndex = text.indexOf("{");
  if (braceIndex >= 0) {
    text = text
      .slice(0, braceIndex)
      .replace(/[:;\s-]+$/, "")
      .trim();
  }
  for (const secret of secrets) {
    if (!secret) continue;
    text = text.replaceAll(secret, "<redacted>");
    const escaped = JSON.stringify(secret).slice(1, -1);
    if (escaped && escaped !== secret) text = text.replaceAll(escaped, "<redacted>");
  }
  text = text
    .replace(SENSITIVE_KV_PATTERN, "$1$2$1$3<redacted>")
    .replace(BEARER_PATTERN, "Bearer <redacted>")
    .replace(JWT_PATTERN, "<redacted>")
    .replace(KNOWN_TOKEN_PREFIX_PATTERN, "<redacted>");
  if (text.length > MAX_ERROR_MESSAGE_LENGTH) {
    text = `${text.slice(0, MAX_ERROR_MESSAGE_LENGTH - 3)}...`;
  }
  return text;
}

function classifySignInError(error: unknown): string {
  const raw = error instanceof Error ? error.message : String(error);
  const firstLine = (raw.split(/\r?\n/, 1)[0] ?? "").trim();
  const errCode =
    error instanceof Error &&
    "code" in error &&
    typeof (error as { code?: unknown }).code === "string"
      ? (error as { code: string }).code
      : undefined;

  if (
    /\blogin cancelled\b|\bauthentication prompt cancelled\b|\boperation was aborted\b/i.test(
      firstLine,
    ) ||
    (error instanceof Error && error.name === "AbortError")
  ) {
    return "Login cancelled";
  }
  if (errCode === "ETIMEDOUT" || /\btimed?\s*out\b/i.test(firstLine)) {
    return "Sign-in timed out";
  }
  if (/\bstate mismatch\b/i.test(firstLine)) {
    return "OAuth state mismatch";
  }
  if (/\bmissing oauth state\b/i.test(firstLine)) {
    return "Missing OAuth state";
  }
  if (/\bmissing authorization code\b/i.test(firstLine)) {
    return "Missing authorization code";
  }
  if (/\bdid not contain an issued client id\b/i.test(firstLine)) {
    return "OAuth callback did not contain an issued client ID";
  }
  if (/\bpaste the full callback url\b|\bpasted callback url must start with\b/i.test(firstLine)) {
    return "Paste the full callback URL from the browser";
  }
  if (
    errCode === "EADDRINUSE" ||
    /\bEADDRINUSE\b|\bport\s+\d+\s+is\s+(?:already\s+)?in\s+use\b|\bfailed to start server\b/i.test(
      firstLine,
    )
  ) {
    const portMatch = /\bport\s+(\d{1,5})\b/i.exec(firstLine);
    const port = portMatch?.[1];
    return port
      ? `OAuth callback port ${port} is already in use`
      : "OAuth callback port is already in use";
  }
  if (
    /\baccess_denied\b|\bauthorization_denied\b|\blogin was denied\b|\bauthorization was denied\b/i.test(
      firstLine,
    )
  ) {
    return "Sign-in was denied";
  }
  if (
    /\bexpired_token\b|\bdevice authorization expired\b|\bdevice code expired\b/i.test(firstLine)
  ) {
    return "Sign-in code expired; please restart sign-in";
  }
  if (/\bdevice code login is not enabled\b/i.test(firstLine)) {
    return "Device code login is not enabled for this provider";
  }
  if (/\bunknown\b[^:\n]*\b(?:login|sign-in) method\b/i.test(firstLine)) {
    return "Unknown sign-in method";
  }
  if (/\binvalid github enterprise\b/i.test(firstLine)) {
    return "Invalid GitHub Enterprise URL/domain";
  }
  if (/\brequires a device id\b/i.test(firstLine)) {
    return "Sign-in requires an installation device ID";
  }
  if (/\buntrusted verification/i.test(firstLine)) {
    return "Provider returned an unsafe sign-in URL";
  }
  if (/\bfailed to extract accountid\b/i.test(firstLine)) {
    return "Provider returned an invalid sign-in token";
  }
  if (
    /\bresponse missing fields\b|\binvalid [^:\n]*response\b|\breturned invalid json\b|\bresponse carries no\b|\bdid not contain an id token\b|\bhas invalid (?:access_token|refresh_token|scope|expires_in)\b|\btoken response must be an object\b|\bmissing required fields\b/i.test(
      firstLine,
    )
  ) {
    return "Provider returned an invalid sign-in response";
  }
  if (/\bgrant did not include\b/i.test(firstLine)) {
    return "Provider did not grant the required sign-in permissions";
  }
  if (
    errCode === "ECONNREFUSED" ||
    errCode === "ENOTFOUND" ||
    errCode === "ECONNRESET" ||
    errCode === "EAI_AGAIN" ||
    /\bfetch failed\b/i.test(firstLine)
  ) {
    return "Could not reach provider sign-in server";
  }
  const statusMatch = /(?:\bHTTP\s+|\bstatus[=\s]+|\(|^)([45]\d{2})(?:\b|\))/i.exec(firstLine);
  if (statusMatch?.[1]) {
    const status = Number(statusMatch[1]);
    if (status >= 400 && status <= 599) {
      return `Sign-in failed (HTTP ${status})`;
    }
  }
  return "Sign-in failed";
}

/**
 * Convert any sign-in failure into a safe broker-authored message before sending it across the
 * control socket. Never forwards arbitrary upstream error text or response bodies; broker-authored
 * `VaultError` messages are still scrubbed as defense in depth.
 */
export function sanitizeSignInError(error: unknown, secrets: readonly string[] = []): string {
  if (error instanceof VaultError) {
    return scrubErrorText(error.message, secrets) || "Sign-in failed";
  }
  return classifySignInError(error);
}

function scrubEventMessage(message: string): string {
  return message
    .replace(SENSITIVE_KV_PATTERN, "$1$2$1$3<redacted>")
    .replace(BEARER_PATTERN, "Bearer <redacted>")
    .replace(JWT_PATTERN, "<redacted>")
    .replace(KNOWN_TOKEN_PREFIX_PATTERN, "<redacted>");
}

function serializeAuthEvent(event: AuthEvent): AuthEvent {
  switch (event.type) {
    case "auth_url": {
      if (typeof event.url !== "string" || !isSafeAuthorizationUrl(event.url)) {
        throw new VaultError("failed", "Provider returned an unsafe sign-in URL");
      }
      return {
        type: "auth_url",
        url: event.url,
        ...(typeof event.instructions === "string" && event.instructions.length > 0
          ? { instructions: event.instructions }
          : {}),
      };
    }
    case "device_code": {
      if (
        typeof event.verificationUri !== "string" ||
        !isSafeAuthorizationUrl(event.verificationUri)
      ) {
        throw new VaultError("failed", "Provider returned an unsafe sign-in URL");
      }
      return {
        type: "device_code",
        userCode: String(event.userCode),
        verificationUri: event.verificationUri,
        ...(typeof event.openBrowserOnConfirm === "boolean"
          ? { openBrowserOnConfirm: event.openBrowserOnConfirm }
          : {}),
        ...(typeof event.copyCodeOnConfirm === "boolean"
          ? { copyCodeOnConfirm: event.copyCodeOnConfirm }
          : {}),
        ...(typeof event.intervalSeconds === "number" && Number.isFinite(event.intervalSeconds)
          ? { intervalSeconds: event.intervalSeconds }
          : {}),
        ...(typeof event.expiresInSeconds === "number" && Number.isFinite(event.expiresInSeconds)
          ? { expiresInSeconds: event.expiresInSeconds }
          : {}),
      };
    }
    case "progress":
      return {
        type: "progress",
        message: scrubEventMessage(String(event.message)),
      };
    case "info": {
      const safeLinks = Array.isArray(event.links)
        ? event.links
            .filter((link) => typeof link.url === "string" && isSafeAuthorizationUrl(link.url))
            .map((link) => ({
              url: link.url,
              ...(typeof link.label === "string" && link.label.length > 0
                ? { label: link.label }
                : {}),
            }))
        : undefined;
      return {
        type: "info",
        message: scrubEventMessage(String(event.message)),
        ...(safeLinks && safeLinks.length > 0 ? { links: safeLinks } : {}),
      };
    }
  }
}

function serializeAuthPrompt(prompt: AuthPrompt): VaultSignInPrompt {
  switch (prompt.type) {
    case "text":
      return {
        type: "text",
        message: String(prompt.message),
        ...(typeof prompt.placeholder === "string" && prompt.placeholder.length > 0
          ? { placeholder: prompt.placeholder }
          : {}),
      };
    case "secret":
      return {
        type: "secret",
        message: String(prompt.message),
        ...(typeof prompt.placeholder === "string" && prompt.placeholder.length > 0
          ? { placeholder: prompt.placeholder }
          : {}),
      };
    case "manual_code":
      return {
        type: "manual_code",
        message: String(prompt.message),
        ...(typeof prompt.placeholder === "string" && prompt.placeholder.length > 0
          ? { placeholder: prompt.placeholder }
          : {}),
      };
    case "select":
      return {
        type: "select",
        message: String(prompt.message),
        options: prompt.options.map((option) => ({
          id: String(option.id),
          label: String(option.label),
          ...(typeof option.description === "string" && option.description.length > 0
            ? { description: option.description }
            : {}),
        })),
      };
  }
}

async function waitForLoginCleanup(loginPromise: Promise<unknown>, graceMs: number): Promise<void> {
  let timer: NodeJS.Timeout | undefined;
  try {
    await Promise.race([
      loginPromise.then(
        () => undefined,
        () => undefined,
      ),
      new Promise<void>((resolve) => {
        timer = setTimeout(resolve, graceMs);
        timer.unref();
      }),
    ]);
  } finally {
    if (timer) clearTimeout(timer);
  }
  // Yield one macrotask turn so synchronous `server.close()` calls in provider `finally`
  // blocks finish releasing their listening socket before any replacement flow binds.
  await new Promise<void>((resolve) => {
    const tick = setTimeout(resolve, 0);
    tick.unref();
  });
}

function raceWithSignal<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    return Promise.reject(
      signal.reason instanceof Error ? signal.reason : new Error("Login cancelled"),
    );
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = (): void => {
      reject(signal.reason instanceof Error ? signal.reason : new Error("Login cancelled"));
    };
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener("abort", onAbort);
        resolve(value);
      },
      (error: unknown) => {
        signal.removeEventListener("abort", onAbort);
        reject(error);
      },
    );
  });
}

function isLocalOnlyHostname(host: string): boolean {
  return (
    isLoopbackHostname(host) ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal")
  );
}

async function resolveAddresses(
  hostname: string,
  testDnsLookup?: BrokerTestDnsLookup,
): Promise<readonly string[]> {
  if (testDnsLookup) return testDnsLookup(hostname);
  const records = await dns.lookup(hostname, { all: true });
  return records.map((entry) => entry.address);
}

/**
 * Validate a GitHub Enterprise domain before letting pi-ai's Copilot device flow make outbound
 * HTTPS requests to it. Blocks IP literals, non-https/non-443 URLs, loopback/local names, and
 * hostnames resolving to private/loopback IP ranges (SSRF).
 *
 * Note: Slice 3 phone approval will additionally gate signIn and non-github.com Copilot domains.
 */
async function validateCopilotEnterpriseDomain(
  rawInput: string,
  testDnsLookup?: BrokerTestDnsLookup,
): Promise<string> {
  const trimmed = rawInput.trim();
  if (!trimmed) return "";

  let parsed: URL;
  try {
    parsed = trimmed.includes("://") ? new URL(trimmed) : new URL(`https://${trimmed}`);
  } catch {
    throw new VaultError("bad_request", "Invalid GitHub Enterprise URL/domain");
  }
  if (parsed.protocol !== "https:" || parsed.username || parsed.password) {
    throw new VaultError("bad_request", "Invalid GitHub Enterprise URL/domain");
  }
  if (parsed.port && parsed.port !== "443") {
    throw new VaultError("bad_request", "Invalid GitHub Enterprise URL/domain");
  }
  let normalizedOrigin: string;
  try {
    normalizedOrigin = validateRouteOrigin(`https://${parsed.hostname}`);
  } catch {
    throw new VaultError("refused", "Invalid or private GitHub Enterprise domain");
  }
  const host = new URL(normalizedOrigin).hostname.toLowerCase();
  if (isLocalOnlyHostname(host)) {
    throw new VaultError(
      "refused",
      "GitHub Enterprise domain cannot target a local or private address",
    );
  }

  let primaryAddresses: readonly string[];
  try {
    primaryAddresses = await resolveAddresses(host, testDnsLookup);
  } catch {
    throw new VaultError("failed", "Could not resolve GitHub Enterprise domain");
  }
  if (
    primaryAddresses.length === 0 ||
    primaryAddresses.some((address) => isPrivateAddress(address))
  ) {
    throw new VaultError(
      "refused",
      "GitHub Enterprise domain cannot resolve to a private or loopback address",
    );
  }

  try {
    const apiAddresses = await resolveAddresses(`api.${host}`, testDnsLookup);
    if (apiAddresses.some((address) => isPrivateAddress(address))) {
      throw new VaultError(
        "refused",
        "GitHub Enterprise domain cannot resolve to a private or loopback address",
      );
    }
  } catch (error) {
    if (error instanceof VaultError) throw error;
    // api.<host> may not exist separately for all deployments; primary host is already verified.
  }

  return host;
}

function validateSignInRequest(
  request: VaultSignInRequest,
  providersById: ReadonlyMap<string, Provider>,
): {
  providerId: string;
  method: "oauth";
  loginFn: (interaction: ProviderAuthInteraction, options?: LoginOptions) => Promise<Credential>;
  deviceId?: string;
  agentName?: string;
  timeoutMs: number;
} {
  if (typeof request.providerId !== "string" || request.providerId.trim().length === 0) {
    throw new VaultError("bad_request", "signIn needs providerId");
  }
  const providerId = request.providerId.trim();
  if (request.method !== "oauth") {
    throw new VaultError("bad_request", "signIn supports oauth only; use put for API keys");
  }
  if (
    request.deviceId !== undefined &&
    (typeof request.deviceId !== "string" || request.deviceId.length > MAX_METADATA_STRING_LENGTH)
  ) {
    throw new VaultError("bad_request", "signIn deviceId must be a short string");
  }
  if (
    request.agentName !== undefined &&
    (typeof request.agentName !== "string" || request.agentName.length > MAX_METADATA_STRING_LENGTH)
  ) {
    throw new VaultError("bad_request", "signIn agentName must be a short string");
  }
  const provider = providersById.get(providerId);
  if (!provider) {
    throw new VaultError("refused", "The vault signs in built-in providers only");
  }
  const loginFn = provider.auth.oauth?.login;
  if (!loginFn) {
    throw new VaultError(
      "bad_request",
      `${provider.name} does not support ${request.method} login`,
    );
  }
  const rawTimeout = request.timeoutMs;
  const timeoutMs =
    typeof rawTimeout === "number" && Number.isFinite(rawTimeout) && rawTimeout > 0
      ? Math.min(MAX_SIGN_IN_TIMEOUT_MS, Math.max(1, Math.floor(rawTimeout)))
      : DEFAULT_SIGN_IN_TIMEOUT_MS;
  return {
    providerId,
    method: request.method,
    loginFn,
    ...(request.deviceId ? { deviceId: request.deviceId } : {}),
    ...(request.agentName ? { agentName: request.agentName } : {}),
    timeoutMs,
  };
}

/**
 * Runs one interactive pi-ai login flow inside the broker over the already peer-verified control
 * socket. Streams events and prompts to the caller, accepts prompt answers back, stores the
 * resulting credential in the broker store, and returns only `{ providerId, type }`.
 */
export async function runBrokerSignIn(input: RunBrokerSignInInput): Promise<void> {
  const { socket, request, callerUid, providersById, commitCredential, activeSignIns } = input;

  let validated: ReturnType<typeof validateSignInRequest>;
  try {
    validated = validateSignInRequest(request, providersById);
  } catch (error) {
    const code: VaultControlErrorCode = error instanceof VaultError ? error.code : "bad_request";
    endWithFrame(socket, { ok: false, code, error: sanitizeSignInError(error) });
    return;
  }

  const { providerId, method, loginFn, deviceId, agentName, timeoutMs } = validated;

  // Refuse concurrent sign-ins on the same provider so an unrelated local socket cannot kill
  // the owner's in-progress flow. Legitimate callers cancel their own socket first.
  if (activeSignIns.has(providerId)) {
    endWithFrame(socket, {
      ok: false,
      code: "refused",
      error: "A sign-in flow is already in progress for this provider",
    });
    return;
  }

  if (activeSignIns.size >= MAX_ACTIVE_SIGN_INS) {
    endWithFrame(socket, {
      ok: false,
      code: "refused",
      error: "Too many sign-in flows in progress",
    });
    return;
  }

  const abortController = new AbortController();
  const pendingPrompts = new Map<string, PendingPrompt>();
  let promptSequence = 0;
  let cancelled = false;
  let cancelReason = "Login cancelled";
  let timedOut = false;
  let protocolError: VaultError | undefined;
  let settled = false;
  let buffer = input.initialRemainder;

  const rejectAllPrompts = (message: string): void => {
    for (const [id, pending] of pendingPrompts) {
      pendingPrompts.delete(id);
      pending.cleanup();
      pending.reject(new Error(message));
    }
  };

  const abortFlow = (reason: string): void => {
    if (abortController.signal.aborted) return;
    rejectAllPrompts(reason);
    abortController.abort(new Error(reason));
  };

  const cancelFlow = (reason: string): void => {
    if (settled) return;
    cancelled = true;
    cancelReason = reason;
    abortFlow(reason);
  };

  let resolveDone!: () => void;
  const done = new Promise<void>((resolve) => {
    resolveDone = resolve;
  });
  const activeHandle: ActiveBrokerSignIn = { cancel: cancelFlow, done };
  activeSignIns.set(providerId, activeHandle);

  const timeoutTimer = setTimeout(() => {
    if (settled) return;
    timedOut = true;
    abortFlow("Sign-in timed out");
  }, timeoutMs);
  timeoutTimer.unref();

  const handleClientLine = (line: string): void => {
    if (settled || !line.trim()) return;
    let parsed: unknown;
    try {
      parsed = JSON.parse(line);
    } catch {
      protocolError = new VaultError("bad_request", "Invalid JSON sign-in frame");
      abortFlow(protocolError.message);
      return;
    }
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      protocolError = new VaultError("bad_request", "Sign-in frame must be an object");
      abortFlow(protocolError.message);
      return;
    }
    const frame = parsed as Partial<VaultSignInClientFrame>;
    if (frame.type === "cancel") {
      const reason =
        typeof frame.reason === "string" && frame.reason.trim().length > 0
          ? frame.reason.trim().slice(0, MAX_ERROR_MESSAGE_LENGTH)
          : "Login cancelled";
      cancelFlow(reason);
      return;
    }
    if (frame.type === "prompt_response") {
      if (typeof frame.id !== "string" || typeof frame.value !== "string") {
        protocolError = new VaultError("bad_request", "prompt_response needs id and value");
        abortFlow(protocolError.message);
        return;
      }
      const pending = pendingPrompts.get(frame.id);
      if (!pending) return;
      pendingPrompts.delete(frame.id);
      pending.cleanup();
      pending.resolve(frame.value);
      return;
    }
    if (frame.type === "prompt_error") {
      if (typeof frame.id !== "string") {
        protocolError = new VaultError("bad_request", "prompt_error needs id");
        abortFlow(protocolError.message);
        return;
      }
      const pending = pendingPrompts.get(frame.id);
      if (!pending) return;
      pendingPrompts.delete(frame.id);
      pending.cleanup();
      const message =
        typeof frame.error === "string" && frame.error.trim().length > 0
          ? frame.error.trim().slice(0, MAX_ERROR_MESSAGE_LENGTH)
          : "Authentication prompt cancelled";
      pending.reject(new Error(message));
      return;
    }
    protocolError = new VaultError("bad_request", "Unknown sign-in frame type");
    abortFlow(protocolError.message);
  };

  const drainBuffer = (): void => {
    if (Buffer.byteLength(buffer) > MAX_SIGN_IN_LINE_BYTES) {
      protocolError = new VaultError("bad_request", "Sign-in frame is too large");
      abortFlow(protocolError.message);
      return;
    }
    while (!settled) {
      const newline = buffer.indexOf("\n");
      if (newline < 0) break;
      const line = buffer.slice(0, newline);
      buffer = buffer.slice(newline + 1);
      handleClientLine(line);
    }
  };

  const onData = (chunk: string): void => {
    if (settled) return;
    buffer += chunk;
    drainBuffer();
  };
  const onDisconnect = (): void => {
    cancelFlow("Login cancelled");
  };

  socket.on("data", onData);
  socket.once("end", onDisconnect);
  socket.once("close", onDisconnect);
  socket.once("error", onDisconnect);
  socket.resume();

  // Process any pipelined frames that arrived with the initial signIn line.
  drainBuffer();

  const interaction: ProviderAuthInteraction = {
    signal: abortController.signal,
    notify: (event) => {
      if (settled || abortController.signal.aborted) return;
      try {
        const serialized = serializeAuthEvent(event);
        writeFrame(socket, { type: "event", event: serialized });
      } catch (error) {
        protocolError =
          error instanceof VaultError
            ? error
            : new VaultError("failed", sanitizeSignInError(error));
        abortFlow(protocolError.message);
      }
    },
    prompt: (prompt) => {
      if (settled || abortController.signal.aborted || prompt.signal?.aborted) {
        return Promise.reject(new Error("Authentication prompt cancelled"));
      }
      if (pendingPrompts.size >= MAX_PENDING_PROMPTS) {
        return Promise.reject(new Error("Too many pending sign-in prompts"));
      }
      const id = `p${++promptSequence}`;
      const serialized = serializeAuthPrompt(prompt);
      return new Promise<string>((resolve, reject) => {
        const onPromptAbort = (): void => {
          const pending = pendingPrompts.get(id);
          if (!pending) return;
          pendingPrompts.delete(id);
          pending.cleanup();
          // Notify the caller to clear this prompt (e.g. loopback callback beat manual_code).
          if (!settled && !abortController.signal.aborted) {
            writeFrame(socket, { type: "prompt_cancel", id });
          }
          reject(new Error("Authentication prompt cancelled"));
        };
        const cleanup = (): void => {
          prompt.signal?.removeEventListener("abort", onPromptAbort);
        };
        pendingPrompts.set(id, { resolve, reject, cleanup });
        prompt.signal?.addEventListener("abort", onPromptAbort, { once: true });
        writeFrame(socket, { type: "prompt", id, prompt: serialized });
      });
    },
  };

  const loginOptions: LoginOptions = {
    ...(deviceId ? { getDeviceId: () => deviceId } : {}),
    ...(agentName ? { agentName } : {}),
  };

  let credentialSecrets: string[] = [];
  let codexCallback: DualStackCallbackServer | undefined;
  let codexState: string | undefined;
  let restoreTestCallbackHost: (() => void) | undefined;
  let loginPromise: Promise<Credential> | undefined;
  let terminalFrame: VaultSignInServerFrame | undefined;
  try {
    if (abortController.signal.aborted) {
      throw new Error(cancelReason);
    }

    const codexPort = input.testCodexCallbackPort ?? OPENAI_CODEX_CALLBACK_PORT;
    const providerInteraction: ProviderAuthInteraction =
      !input.testProviderLogin && providerId === "openai-codex"
        ? {
            ...interaction,
            notify: (event) => {
              if (event.type === "auth_url" && codexCallback) {
                restoreTestCallbackHost?.();
                restoreTestCallbackHost = undefined;
                const state = new URL(event.url).searchParams.get("state");
                if (!state) {
                  throw new VaultError("failed", "OAuth authorization URL missing state");
                }
                codexState = state;
                codexCallback.setExpectedState(state);
              }
              interaction.notify(event);
            },
            prompt: async (prompt) => {
              if (prompt.type === "select") {
                const value = await interaction.prompt(prompt);
                if (value === "browser" && !codexCallback) {
                  // Bind BOTH 127.0.0.1 and ::1 in the broker before pi-ai emits auth_url,
                  // eliminating the fixed-port race window. pi-ai's own port-1455 bind hits
                  // EADDRINUSE and falls back to the manual_code prompt we race with our server.
                  codexCallback = await startDualStackCallbackServer({
                    providerName: "OpenAI",
                    preferredPort: codexPort,
                    path: "/auth/callback",
                    allowEphemeralFallback: false,
                    signal: abortController.signal,
                  });
                  if (codexPort !== OPENAI_CODEX_CALLBACK_PORT) {
                    // Test mode with a non-1455 port: prevent pi-ai's hardcoded port 1455 from
                    // binding real loopback port 1455 by pointing its bind at RFC 5737 TEST-NET-1
                    // until auth_url is emitted. Never runs in production (codexPort === 1455).
                    const previous = process.env.PI_OAUTH_CALLBACK_HOST;
                    process.env.PI_OAUTH_CALLBACK_HOST = "192.0.2.1";
                    restoreTestCallbackHost = () => {
                      if (previous === undefined) delete process.env.PI_OAUTH_CALLBACK_HOST;
                      else process.env.PI_OAUTH_CALLBACK_HOST = previous;
                    };
                  }
                }
                return value;
              }
              if (prompt.type === "manual_code" && codexCallback) {
                const result = await waitForDualStackCallbackOrManual(interaction, codexCallback, {
                  message: prompt.message,
                  placeholder: prompt.placeholder ?? codexCallback.redirectUri,
                  ...(prompt.signal ? { signal: prompt.signal } : {}),
                });
                if (result.type === "callback") {
                  const params = new URLSearchParams({ code: result.value });
                  if (codexState) params.set("state", codexState);
                  return `${codexCallback.redirectUri}?${params.toString()}`;
                }
                return result.input;
              }
              return interaction.prompt(prompt);
            },
          }
        : !input.testProviderLogin && providerId === "github-copilot"
          ? {
              ...interaction,
              prompt: async (prompt) => {
                const value = await interaction.prompt(prompt);
                if (prompt.type === "text") {
                  return validateCopilotEnterpriseDomain(value, input.testDnsLookup);
                }
                return value;
              },
            }
          : interaction;

    loginPromise = input.testProviderLogin
      ? input.testProviderLogin(providerId, method, providerInteraction, loginOptions)
      : providerId === "anthropic"
        ? loginAnthropicInVault(
            providerInteraction,
            input.testAnthropicPreferredPort !== undefined
              ? { preferredPort: input.testAnthropicPreferredPort }
              : undefined,
          )
        : loginFn(providerInteraction, loginOptions);

    // Prevent unhandled rejections if the login rejects after we already raced/aborted out.
    void loginPromise.catch(() => undefined);

    const credential = await raceWithSignal(loginPromise, abortController.signal);
    credentialSecrets = secretFieldValues(credential);

    // Cancel, timeout, protocol failure, or disconnect before commit must leave nothing stored.
    if (
      cancelled ||
      timedOut ||
      protocolError ||
      abortController.signal.aborted ||
      socket.destroyed
    ) {
      throw new Error(timedOut ? "Sign-in timed out" : cancelReason);
    }

    const commit = await commitCredential(providerId, credential);

    const result: VaultSignInResult = {
      providerId,
      type: credential.type,
      ...(commit.pendingApproval ? { pendingApproval: commit.pendingApproval } : {}),
    };
    settled = true;
    log.info("vault.sign_in_finished", {
      providerId,
      method,
      callerUid,
      pendingApproval: commit.pendingApproval !== undefined,
    });
    terminalFrame = { ok: true, result };
  } catch (error) {
    settled = true;
    let code: VaultControlErrorCode;
    let message: string;
    if (timedOut) {
      code = "timeout";
      message = "Sign-in timed out";
    } else if (protocolError) {
      code = protocolError.code;
      message = sanitizeSignInError(protocolError, credentialSecrets);
    } else if (cancelled || abortController.signal.aborted) {
      code = "cancelled";
      message = cancelReason;
    } else if (error instanceof VaultError) {
      code = error.code;
      message = sanitizeSignInError(error, credentialSecrets);
    } else {
      code = "failed";
      message = sanitizeSignInError(error, credentialSecrets);
    }
    log.info("vault.sign_in_ended", {
      providerId,
      method,
      callerUid,
      outcome: code,
    });
    terminalFrame = { ok: false, code, error: message };
  } finally {
    settled = true;
    clearTimeout(timeoutTimer);
    rejectAllPrompts("Sign-in ended");
    socket.off("data", onData);
    socket.off("end", onDisconnect);
    socket.off("close", onDisconnect);
    socket.off("error", onDisconnect);
    // Wait for the provider login's `finally` (including `server.close()`) before releasing the
    // slot or acknowledging cancellation, preventing fixed-port EADDRINUSE races on supersede.
    if (loginPromise) {
      await waitForLoginCleanup(loginPromise, LOGIN_CLEANUP_GRACE_MS);
    }
    restoreTestCallbackHost?.();
    restoreTestCallbackHost = undefined;
    if (codexCallback) {
      await codexCallback.close();
      codexCallback = undefined;
    }
    if (activeSignIns.get(providerId) === activeHandle) {
      activeSignIns.delete(providerId);
    }
    resolveDone();
    if (terminalFrame) {
      endWithFrame(socket, terminalFrame);
    }
  }
}
