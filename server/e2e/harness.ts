/**
 * E2E test harness — manages Docker server lifecycle and provides
 * API/WebSocket helpers for pairing and split-stream session tests.
 *
 * Two modes:
 * - Docker mode (default): spins up oppi-e2e container
 * - Native mode (E2E_NATIVE=1): starts server as child process (faster iteration)
 *
 * Model-backed suites run the model lane (see model-lane.ts): DeepSeek V4.1
 * Flash through the developer's Pi OpenCode Go credential unless E2E_MODEL
 * names another model.
 */

import { execSync, spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createPrivateKey, generateKeyPairSync, randomUUID, sign as cryptoSign } from "node:crypto";
import {
  existsSync,
  mkdtempSync,
  mkdirSync,
  writeFileSync,
  chmodSync,
  renameSync,
  rmSync,
  openSync,
  closeSync,
} from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { basename, join, dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import WebSocket from "ws";

import {
  E2E_MODEL,
  resolveE2EModelLane,
  writeE2EModelLane,
  writeE2EModelLaneFiles,
} from "./model-lane.ts";

export { E2E_MODEL } from "./model-lane.ts";

const __dirname = dirname(fileURLToPath(import.meta.url));
const HARNESS_SERVER_DIR = join(__dirname, "..");
const TARGET_SERVER_DIR = resolve(process.env.E2E_SERVER_DIR || HARNESS_SERVER_DIR);
const TARGET_SERVER_ENTRY = join(TARGET_SERVER_DIR, "dist", "src", "cli.js");

// ── Configuration ──

/**
 * The server port: `E2E_PORT` when set, else the free ephemeral port `startServer` picks and
 * stores there, so test workers and child scripts inherit it. A fixed default let two runs
 * started together share one port, and one run's requests reached the other's server.
 */
function e2ePort(): number {
  const port = Number(process.env.E2E_PORT);
  if (!Number.isInteger(port) || port <= 0) {
    throw new Error("[e2e] E2E_PORT is not set: startServer() chooses it");
  }
  return port;
}

async function chooseE2EPort(): Promise<void> {
  if (process.env.E2E_PORT) return;
  const probe = createServer();
  await new Promise<void>((ok, fail) => probe.once("error", fail).listen(0, "127.0.0.1", ok));
  const address = probe.address();
  await new Promise<void>((ok) => probe.close(() => ok()));
  if (!address || typeof address === "string") throw new Error("[e2e] Could not pick a free port");
  process.env.E2E_PORT = String(address.port);
}

export const ADMIN_TOKEN = "e2e-admin-token";

/** Model-backed E2E workspaces need a main checkout path visible to the server. */
export function e2eWorkspaceHostMount(): string {
  if (process.env.E2E_NATIVE !== "1") return "/root/workspace";
  const dataDir = process.env.E2E_NATIVE_DATA_DIR;
  if (!dataDir) throw new Error("[e2e] Native workspace mount requires E2E_NATIVE_DATA_DIR");
  return join(dataDir, "workspace");
}

const BOOT_TIMEOUT_MS = 300_000;
const HEALTH_POLL_MS = 500;
const WEBSOCKET_TIMEOUT_MS = 120_000;
const STREAM_CLOSE_TIMEOUT_MS = 30_000;
const DEFAULT_APP_INVITE_FILE = "/tmp/oppi-e2e-invite.txt";
const DEFAULT_APP_DEVICE_TOKEN_FILE = "/tmp/oppi-e2e-device-token.txt";

export type E2ETransportScheme = "http" | "https";
export type NativeE2ETlsMode = "disabled" | "self-signed";
export type NativeStartupStep = "build" | "assertEntrypoint";

export interface NativeE2ETlsPosture {
  tlsMode: NativeE2ETlsMode;
  transportScheme: E2ETransportScheme;
}

/** Canonical Apple E2E bootstrap. /pair and /auth/* require TLS, so default is self-signed HTTPS. */
export function applyAppleE2EBootstrapEnv(env: NodeJS.ProcessEnv = process.env): void {
  env.E2E_NATIVE ??= "1";
  env.E2E_TLS_MODE ??= "self-signed";
  env.OPPI_E2E_UI_HARNESS ??= "1";
}

export function nativeE2ETlsPosture(env: NodeJS.ProcessEnv = process.env): NativeE2ETlsPosture {
  const tlsMode: NativeE2ETlsMode = env.E2E_TLS_MODE === "disabled" ? "disabled" : "self-signed";
  return {
    tlsMode,
    transportScheme: tlsMode === "disabled" ? "http" : "https",
  };
}

let transportScheme: E2ETransportScheme =
  process.env.E2E_TRANSPORT_SCHEME === "https" ? "https" : "http";

export function nativeStartupStepsForTarget(
  targetServerDir: string = TARGET_SERVER_DIR,
  harnessServerDir: string = HARNESS_SERVER_DIR,
): NativeStartupStep[] {
  return resolve(targetServerDir) === resolve(harnessServerDir)
    ? ["build", "assertEntrypoint"]
    : ["assertEntrypoint"];
}

function activeTransportScheme(): E2ETransportScheme {
  const envScheme = process.env.E2E_TRANSPORT_SCHEME;
  if (envScheme === "http" || envScheme === "https") {
    transportScheme = envScheme;
  }

  if (transportScheme === "https") {
    process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
  }

  return transportScheme;
}

export function baseURL(): string {
  const scheme = activeTransportScheme();
  return `${scheme}://127.0.0.1:${e2ePort()}`;
}

function wsBaseURL(): string {
  const scheme = activeTransportScheme();
  const wsScheme = scheme === "https" ? "wss" : "ws";
  return `${wsScheme}://127.0.0.1:${e2ePort()}`;
}

export function sessionStreamURL(workspaceId: string, sessionId: string): string {
  return `${wsBaseURL()}/workspaces/${encodeURIComponent(workspaceId)}/sessions/${encodeURIComponent(sessionId)}/stream`;
}

export function isSecureTransport(): boolean {
  return activeTransportScheme() === "https";
}

function applySelfSignedTlsBypass(): void {
  if (activeTransportScheme() === "https") {
    process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
  }
}

// ── Model lane check ──

/** True when the developer's Pi agent dir can serve the lane model. */
export async function ensureE2EModelReady(): Promise<boolean> {
  try {
    await resolveE2EModelLane();
    console.log(`[e2e] Model lane ready: ${E2E_MODEL}`);
    return true;
  } catch (err) {
    console.warn(err instanceof Error ? err.message : String(err));
    return false;
  }
}

// ── Server lifecycle ──

let serverProcess: ChildProcess | null = null;
let nativeDataDir: string | null = null;

function cleanStaleE2EListeners(): void {
  try {
    execSync("node scripts/e2e-clean.mjs", { cwd: HARNESS_SERVER_DIR, stdio: "inherit" });
  } catch {
    console.warn("[e2e] Stale E2E listener cleanup failed; continuing with normal startup");
  }
}

export async function startServer(): Promise<void> {
  cleanStaleE2EListeners();
  await chooseE2EPort();
  console.log(`[e2e] Server port: ${e2ePort()}`);
  if (process.env.E2E_NATIVE === "1") {
    await startNativeServer();
  } else {
    await startDockerServer();
  }
}

export async function stopServer(): Promise<void> {
  if (process.env.E2E_NATIVE === "1") {
    await stopNativeServer();
  } else {
    await stopDockerServer();
  }
}

/** Restart the e2e server without deleting its data directory/volume. */
export async function restartServerPreservingData(): Promise<void> {
  if (process.env.E2E_NATIVE === "1") {
    await restartNativeServerPreservingData();
  } else {
    await restartDockerServerPreservingData();
  }
}

/** Host dir holding the container's Pi auth.json and settings.json mounts. */
let dockerPiAgentDir: string | null = null;

async function canReachHealthOver(scheme: E2ETransportScheme): Promise<boolean> {
  if (scheme === "https") {
    process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
  }

  try {
    const res = await fetch(`${scheme}://127.0.0.1:${e2ePort()}/health`);
    return res.ok;
  } catch {
    return false;
  }
}

async function resolveDockerTransportScheme(): Promise<E2ETransportScheme> {
  const preferredOrder: E2ETransportScheme[] = (() => {
    try {
      const tlsJson = execSync("docker exec oppi-e2e node dist/src/cli.js config get tls", {
        encoding: "utf-8",
        stdio: "pipe",
      }).trim();

      const tls = JSON.parse(tlsJson) as { mode?: string };
      return tls.mode === "disabled" ? ["http", "https"] : ["https", "http"];
    } catch {
      // Fresh `serve` bootstraps self-signed by default.
      return ["https", "http"];
    }
  })();

  const started = Date.now();
  while (Date.now() - started < BOOT_TIMEOUT_MS) {
    for (const scheme of preferredOrder) {
      if (await canReachHealthOver(scheme)) {
        return scheme;
      }
    }
    await sleep(HEALTH_POLL_MS);
  }

  throw new Error("[e2e] Could not detect server transport (health check failed on http+https)");
}

export function dockerStartupCleanupCommand(composeFile: string): string {
  return `docker compose -f ${composeFile} down -v --timeout 60`;
}

async function startDockerServer(): Promise<void> {
  console.log("[e2e] Building and starting Docker server...");

  const lane = await resolveE2EModelLane();
  if (lane.providerConfig) {
    throw new Error(
      `[e2e] ${E2E_MODEL} comes from the source models.json, which the Docker lane does not mount: use native mode (E2E_NATIVE=1)`,
    );
  }

  const composeFile = join(__dirname, "docker-compose.e2e.yml");
  try {
    execSync(dockerStartupCleanupCommand(composeFile), {
      cwd: HARNESS_SERVER_DIR,
      stdio: "inherit",
    });
  } catch {
    console.warn("[e2e] Docker compose cleanup failed before startup; continuing");
  }

  dockerPiAgentDir = mkdtempSync(join(tmpdir(), "oppi-e2e-pi-agent-"));
  // An API key needs no host path inside the container: the compose file mounts
  // these two generated files read-only as the seed for the writable agent volume.
  writeE2EModelLaneFiles(dockerPiAgentDir, lane);

  execSync(`docker compose -f ${composeFile} up -d --build --wait --wait-timeout 300`, {
    cwd: HARNESS_SERVER_DIR,
    stdio: "inherit",
    env: {
      ...process.env,
      E2E_PI_AUTH_JSON: join(dockerPiAgentDir, "auth.json"),
      E2E_PI_SETTINGS_JSON: join(dockerPiAgentDir, "settings.json"),
    },
  });

  transportScheme = await resolveDockerTransportScheme();
  process.env.E2E_TRANSPORT_SCHEME = transportScheme;
  applySelfSignedTlsBypass();
  await waitForHealth();

  console.log(`[e2e] Docker server healthy, e2eModel=${E2E_MODEL}`);
}

async function restartDockerServerPreservingData(): Promise<void> {
  execSync("docker restart oppi-e2e", { stdio: "inherit" });
  transportScheme = await resolveDockerTransportScheme();
  process.env.E2E_TRANSPORT_SCHEME = transportScheme;
  applySelfSignedTlsBypass();
  await waitForHealth();
}

async function stopDockerServer(): Promise<void> {
  const composeFile = join(__dirname, "docker-compose.e2e.yml");
  try {
    execSync(dockerStartupCleanupCommand(composeFile), {
      cwd: HARNESS_SERVER_DIR,
      stdio: "inherit",
    });
  } catch {
    console.warn("[e2e] Docker compose down failed (may already be stopped)");
  }

  if (dockerPiAgentDir) {
    rmSync(dockerPiAgentDir, { recursive: true, force: true });
    dockerPiAgentDir = null;
  }
}

async function startNativeServer(): Promise<void> {
  console.log(`[e2e] Starting native server from ${TARGET_SERVER_DIR} ...`);

  const startupSteps = nativeStartupStepsForTarget();

  // Build the repo checkout when the harness targets source. Installed package
  // tarballs already contain dist/ and do not ship source/build tooling.
  if (startupSteps.includes("build")) {
    execSync("npm run build", { cwd: HARNESS_SERVER_DIR, stdio: "inherit" });
  }

  if (startupSteps.includes("assertEntrypoint") && !existsSync(TARGET_SERVER_ENTRY)) {
    throw new Error(`[e2e] Missing server entrypoint: ${TARGET_SERVER_ENTRY}`);
  }

  nativeDataDir = mkdtempSync(join(tmpdir(), "oppi-e2e-native-"));
  process.env.E2E_NATIVE_DATA_DIR = nativeDataDir;
  mkdirSync(e2eWorkspaceHostMount(), { recursive: true });

  // Pre-configure. ConfigStore merges this minimal file with defaults at startup.
  const { tlsMode: nativeTlsMode, transportScheme: nativeTransportScheme } = nativeE2ETlsPosture();
  writeFileSync(
    join(nativeDataDir, "config.json"),
    JSON.stringify(
      { host: "127.0.0.1", port: e2ePort(), token: ADMIN_TOKEN, tls: { mode: nativeTlsMode } },
      null,
      2,
    ),
    { mode: 0o600 },
  );
  keepOffHostRex(nativeDataDir);

  transportScheme = nativeTransportScheme;
  process.env.E2E_TRANSPORT_SCHEME = transportScheme;
  applySelfSignedTlsBypass();

  // A self-contained Pi agent dir: the lane provider only, never the developer's
  // models, settings, or other provider credentials.
  await writeE2EModelLane(join(nativeDataDir, "pi-agent"));

  await launchNativeServerProcess();
  console.log("[e2e] Native server healthy");
}

/**
 * The server replaces PATH with `runtimePathEntries`, and a `rex` found on none of them falls back
 * to /Applications/Rex.app: a stub first on that PATH keeps a test server (and its sessions) off
 * this Mac's own Rex. A test that needs Rex overwrites it with a fake.
 */
function keepOffHostRex(dataDir: string): void {
  const bin = join(dataDir, "bin");
  mkdirSync(bin, { recursive: true });
  writeFileSync(
    join(bin, "rex"),
    '#!/bin/sh\necho "rex: test servers do not reach the host\'s Rex" >&2\nexit 1\n',
    { mode: 0o755 },
  );
  const storage = pathToFileURL(join(TARGET_SERVER_DIR, "dist/src/storage.js")).href;
  const result = spawnSync(
    "node",
    [
      "--input-type=module",
      "-e",
      [
        `import { Storage } from ${JSON.stringify(storage)};`,
        "new Storage(process.env.OPPI_DATA_DIR).mutateConfig((config) => ({",
        `  runtimePathEntries: [${JSON.stringify(bin)}, ...(config.runtimePathEntries ?? [])],`,
        "}));",
      ].join("\n"),
    ],
    { env: { ...process.env, OPPI_DATA_DIR: dataDir }, encoding: "utf8" },
  );
  if (result.status !== 0) throw new Error(`[e2e] Could not stub rex: ${result.stderr}`);
}

async function launchNativeServerProcess(): Promise<void> {
  const dataDir = nativeDataDir ?? process.env.E2E_NATIVE_DATA_DIR;
  if (!dataDir) {
    throw new Error("[e2e] Native data dir not initialized");
  }
  nativeDataDir = dataDir;

  const logPath = join(dataDir, "server.log");
  const logFd = openSync(logPath, "w");

  serverProcess = spawn("node", [TARGET_SERVER_ENTRY, "serve"], {
    cwd: TARGET_SERVER_DIR,
    env: {
      ...process.env,
      OPPI_DATA_DIR: dataDir,
      PI_CODING_AGENT_DIR: join(dataDir, "pi-agent"),
      PI_AGENT_SYNC_MODE: "skip",
      OPPI_E2E_UI_HARNESS: process.env.OPPI_E2E_UI_HARNESS,
    },
    stdio: ["ignore", logFd, logFd],
  });

  closeSync(logFd);
  if (serverProcess.pid) {
    process.env.E2E_NATIVE_SERVER_PID = String(serverProcess.pid);
  }

  await waitForHealth();
}

async function terminateNativeServerProcess(): Promise<void> {
  if (serverProcess && !serverProcess.killed) {
    serverProcess.kill("SIGTERM");
    await new Promise<void>((resolve) => {
      const timer = setTimeout(() => {
        serverProcess?.kill("SIGKILL");
        resolve();
      }, 30_000);
      serverProcess!.once("exit", () => {
        clearTimeout(timer);
        resolve();
      });
    });
  } else if (process.env.E2E_NATIVE_SERVER_PID) {
    const pid = Number(process.env.E2E_NATIVE_SERVER_PID);
    try {
      process.kill(pid, "SIGTERM");
    } catch {
      // Process may already be gone.
    }
    try {
      await waitForCondition(
        () => !isProcessRunning(pid),
        `native server process ${pid} to exit`,
        30_000,
        100,
      );
    } catch {
      try {
        process.kill(pid, "SIGKILL");
      } catch {
        // Process exited between the condition check and escalation.
      }
      await waitForCondition(
        () => !isProcessRunning(pid),
        `native server process ${pid} to exit after SIGKILL`,
        10_000,
        100,
      );
    }
  }
  serverProcess = null;
  delete process.env.E2E_NATIVE_SERVER_PID;
  cleanStaleE2EListeners();
}

async function restartNativeServerPreservingData(): Promise<void> {
  await terminateNativeServerProcess();
  await launchNativeServerProcess();
}

async function stopNativeServer(): Promise<void> {
  await terminateNativeServerProcess();

  if (nativeDataDir) {
    if (process.env.E2E_KEEP_NATIVE_DATA_DIR === "1") {
      // Keep logs and state, not the provider API key.
      rmSync(join(nativeDataDir, "pi-agent", "auth.json"), { force: true });
      console.warn(`[e2e] Preserving native data dir for debugging: ${nativeDataDir}`);
    } else {
      rmSync(nativeDataDir, { recursive: true, force: true });
    }
    nativeDataDir = null;
    delete process.env.E2E_NATIVE_DATA_DIR;
  }
}

/**
 * Another process can answer on the port: a server that took it first, while this run's server
 * fails to bind, or one bound to 0.0.0.0 beside this run's 127.0.0.1 (macOS lets both listen).
 * A native run accepts health only from its own server, the sole listener on the port, and
 * stops as soon as that server has exited.
 */
function assertNativeServerAlive(): void {
  if (!serverProcess || (serverProcess.exitCode === null && serverProcess.signalCode === null)) {
    return;
  }
  throw new Error(
    `[e2e] The native server (PID ${serverProcess.pid}) exited (${serverProcess.exitCode ?? serverProcess.signalCode}) before it became healthy; log: ${join(nativeDataDir ?? "", "server.log")}`,
  );
}

function assertNativeServerOwnsPort(): void {
  if (!serverProcess?.pid) return;
  const lsof = spawnSync("lsof", ["-nP", `-tiTCP:${e2ePort()}`, "-sTCP:LISTEN"], {
    encoding: "utf-8",
  });
  const listeners = [...new Set(lsof.stdout.split(/\s+/).filter(Boolean).map(Number))];
  if (listeners.length === 1 && listeners[0] === serverProcess.pid) return;
  throw new Error(
    `[e2e] Port ${e2ePort()} answers /health, but this run's server (PID ${serverProcess.pid}) is not its only listener: ${listeners.join(", ") || "none"}`,
  );
}

async function waitForHealth(): Promise<void> {
  const started = Date.now();
  while (Date.now() - started < BOOT_TIMEOUT_MS) {
    assertNativeServerAlive();
    let healthy = false;
    try {
      healthy = (await fetch(`${baseURL()}/health`)).ok;
    } catch {
      // keep retrying
    }
    if (healthy) {
      assertNativeServerOwnsPort();
      return;
    }
    await sleep(HEALTH_POLL_MS);
  }
  throw new Error(`[e2e] Server did not become healthy within ${BOOT_TIMEOUT_MS}ms`);
}

// ── API helpers ──

export interface APIResponse {
  status: number;
  json: Record<string, unknown> | null;
  text: string;
}

export interface E2ESessionListRow {
  id: string;
  [key: string]: unknown;
}

export interface E2EAppleBootstrapResult {
  deviceToken: string;
  workspaceId: string;
  inviteURL: string;
  baseURL: string;
  transportScheme: E2ETransportScheme;
}

/** Must match server `REFRESH_AUDIENCE` / Apple `DeviceAuthSession.refreshAudience`. */
const E2E_REFRESH_AUDIENCE = "oppi:refresh:v1";

export class E2EPairingError extends Error {
  readonly retryable: boolean;

  constructor(message: string, retryable: boolean) {
    super(message);
    this.name = "E2EPairingError";
    this.retryable = retryable;
  }
}

class E2EAuthSession {
  accessToken: string;
  expiresAt: number;
  readonly deviceId: string;
  private readonly privateKeyPem: string;
  private refreshInFlight: Promise<string> | null = null;
  onAccessTokenChange: ((token: string) => void) | null = null;

  constructor(enrollment: E2EDeviceEnrollment) {
    this.accessToken = enrollment.accessToken;
    this.expiresAt = enrollment.expiresAt;
    this.deviceId = enrollment.deviceId;
    this.privateKeyPem = enrollment.privateKeyPem;
  }

  currentToken(now: number): Promise<string> {
    if (now < this.expiresAt) return Promise.resolve(this.accessToken);
    return this.refresh();
  }

  refresh(): Promise<string> {
    if (!this.refreshInFlight) {
      this.refreshInFlight = this.performRefresh().finally(() => {
        this.refreshInFlight = null;
      });
    }
    return this.refreshInFlight;
  }

  private async performRefresh(): Promise<string> {
    const challengeRes = await rawApi("POST", "/auth/challenge", undefined, {
      deviceId: this.deviceId,
    });
    const nonce = challengeRes.json?.nonce;
    if (challengeRes.status !== 200 || typeof nonce !== "string" || nonce.length === 0) {
      return this.accessToken;
    }
    const refreshRes = await rawApi("POST", "/auth/refresh", undefined, {
      deviceId: this.deviceId,
      nonce,
      signature: signE2ERefresh(this.privateKeyPem, nonce),
    });
    const accessToken = refreshRes.json?.accessToken;
    const expiresAt = refreshRes.json?.expiresAt;
    if (
      refreshRes.status !== 200 ||
      typeof accessToken !== "string" ||
      accessToken.length === 0 ||
      typeof expiresAt !== "number"
    ) {
      return this.accessToken;
    }
    this.accessToken = accessToken;
    this.expiresAt = expiresAt;
    e2eAuthSessions.set(accessToken, this);
    this.onAccessTokenChange?.(accessToken);
    return accessToken;
  }
}

const e2eAuthSessions = new Map<string, E2EAuthSession>();
const e2eAccessTokenFileKeepers = new Set<() => void>();
const E2E_ACCESS_TOKEN_REFRESH_SKEW_MS = 60_000;

function signE2ERefresh(privateKeyPem: string, nonce: string): string {
  return cryptoSign("sha256", Buffer.from(`${E2E_REFRESH_AUDIENCE}.${nonce}`), {
    key: createPrivateKey(privateKeyPem),
    dsaEncoding: "ieee-p1363",
  }).toString("base64url");
}

function lookupE2EAuthSession(token: string): E2EAuthSession | undefined {
  return e2eAuthSessions.get(token);
}

function registerE2EAuthSession(enrollment: E2EDeviceEnrollment): E2EAuthSession {
  const existing = e2eAuthSessions.get(enrollment.accessToken);
  if (existing) return existing;
  const session = new E2EAuthSession(enrollment);
  e2eAuthSessions.set(enrollment.accessToken, session);
  return session;
}

export function isRetryablePairingFailure(error: unknown): boolean {
  return !(error instanceof E2EPairingError) || error.retryable;
}

function isAuthHandshakeFailure(error: unknown): boolean {
  const message = error instanceof Error ? error.message : String(error);
  return /Unexpected server response:\s*401\b/i.test(message);
}

export function resetE2EAuthSessions(): void {
  for (const stop of e2eAccessTokenFileKeepers) stop();
  e2eAccessTokenFileKeepers.clear();
  e2eAuthSessions.clear();
}

export async function currentE2EAccessToken(token: string, now = Date.now()): Promise<string> {
  const session = lookupE2EAuthSession(token);
  if (!session) return token;
  return session.currentToken(now);
}

export async function refreshE2EAccessToken(token: string): Promise<string> {
  const session = lookupE2EAuthSession(token);
  if (!session) {
    throw new Error("No harness auth session for this device token");
  }
  return session.refresh();
}

/** Keep a cross-process script bearer file in sync with the in-process auth session. */
export function bindE2EAccessTokenFile(token: string, file: string): void {
  const session = lookupE2EAuthSession(token);
  if (!session) {
    throw new Error("No harness auth session for this device token");
  }
  const persist = (accessToken: string): void => {
    const temporaryPath = join(
      dirname(file),
      `.${basename(file)}.${process.pid}.${randomUUID()}.tmp`,
    );
    try {
      writeFileSync(temporaryPath, accessToken, { mode: 0o600 });
      chmodSync(temporaryPath, 0o600);
      renameSync(temporaryPath, file);
      chmodSync(file, 0o600);
    } catch (error) {
      rmSync(temporaryPath, { force: true });
      throw error;
    }
  };
  persist(session.accessToken);
  session.onAccessTokenChange = persist;

  let timer: ReturnType<typeof setTimeout> | null = null;
  let stopped = false;
  const arm = (): void => {
    if (stopped) return;
    const delay = Math.max(
      1_000,
      session.expiresAt - Date.now() - E2E_ACCESS_TOKEN_REFRESH_SKEW_MS,
    );
    timer = setTimeout(() => {
      void session.refresh().then(arm, arm);
    }, delay);
    timer.unref?.();
  };
  arm();
  e2eAccessTokenFileKeepers.add(() => {
    stopped = true;
    if (timer) clearTimeout(timer);
  });
}

async function rawApi(
  method: string,
  path: string,
  token?: string,
  body?: unknown,
): Promise<APIResponse> {
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (token) {
    headers.Authorization = `Bearer ${token}`;
  }

  const res = await fetch(`${baseURL()}${path}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
  });

  const text = await res.text();
  let json: Record<string, unknown> | null = null;
  try {
    json = text.length ? (JSON.parse(text) as Record<string, unknown>) : null;
  } catch {
    json = null;
  }

  return { status: res.status, json, text };
}

export async function api(
  method: string,
  path: string,
  token?: string,
  body?: unknown,
): Promise<APIResponse> {
  if (!token) return rawApi(method, path, token, body);
  const session = lookupE2EAuthSession(token);
  const bearer = session ? await session.currentToken(Date.now()) : token;
  const res = await rawApi(method, path, bearer, body);
  if (res.status !== 401 || !session) return res;
  const refreshed = await session.refresh();
  if (refreshed === bearer) return res;
  return rawApi(method, path, refreshed, body);
}

export async function createWorkspace(
  token: string,
  body: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const res = await api("POST", "/workspaces", token, body);
  if (res.status !== 201 || !res.json?.workspace) {
    throw new Error(`Workspace create failed (${res.status}): ${res.text}`);
  }
  return res.json.workspace as Record<string, unknown>;
}

export async function createWorkspaceSession(
  token: string,
  workspaceId: string,
  body: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const res = await api(
    "POST",
    `/workspaces/${encodeURIComponent(workspaceId)}/sessions`,
    token,
    body,
  );
  if (res.status !== 201 || !res.json?.session) {
    throw new Error(`Session create failed (${res.status}): ${res.text}`);
  }
  return res.json.session as Record<string, unknown>;
}

export async function listWorkspaceSessions(
  token: string,
  workspaceId: string,
  status: "active" | "stopped" = "active",
  timeRange?: { sinceMs: number; untilMs: number },
): Promise<E2ESessionListRow[]> {
  const params = new URLSearchParams({ status });
  if (timeRange) {
    params.set("sinceMs", String(timeRange.sinceMs));
    params.set("untilMs", String(timeRange.untilMs));
  }

  const res = await api(
    "GET",
    `/workspaces/${encodeURIComponent(workspaceId)}/sessions?${params.toString()}`,
    token,
  );
  if (res.status !== 200) {
    throw new Error(`Session list failed (${res.status}): ${res.text}`);
  }

  const rows = res.json?.[status];
  if (!Array.isArray(rows)) {
    throw new Error(`Session list response missing ${status} session list: ${res.text}`);
  }
  return rows as E2ESessionListRow[];
}

// ── Pairing helpers ──

/**
 * Generate a pairing invite directly via Storage (bypasses server CLI).
 * Returns the invite deep-link URL and the raw invite payload.
 */
export async function generateTestInvite(opts?: {
  inviteHost?: string;
  pairingTokenTtlMs?: number;
}): Promise<{
  inviteURL: string;
  invitePayload: Record<string, unknown>;
  pairingToken: string;
  fingerprint: string;
}> {
  const inviteHost = opts?.inviteHost ?? "host.docker.internal";
  const pairingTokenTtlMs = opts?.pairingTokenTtlMs ?? 60_000;
  const storageImport =
    process.env.E2E_NATIVE === "1"
      ? pathToFileURL(join(TARGET_SERVER_DIR, "dist/src/storage.js")).href
      : "./dist/src/storage.js";
  const inviteImport =
    process.env.E2E_NATIVE === "1"
      ? pathToFileURL(join(TARGET_SERVER_DIR, "dist/src/invite.js")).href
      : "./dist/src/invite.js";
  const scriptContent = [
    `import { Storage } from ${JSON.stringify(storageImport)};`,
    `import { generateInvite } from ${JSON.stringify(inviteImport)};`,
    "const storage = new Storage(process.env.OPPI_DATA_DIR);",
    "const invite = generateInvite(",
    `  storage, () => ${JSON.stringify(inviteHost)}, () => "e2e-server",`,
    `  { pairingTokenTtlMs: ${pairingTokenTtlMs} }`,
    ");",
    "const payload = {",
    `  v: 3, host: "127.0.0.1", port: ${e2ePort()},`,
    "  scheme: invite.scheme, token: '',",
    "  pairingToken: invite.pairingToken,",
    "  name: invite.name,",
    "  fingerprint: invite.fingerprint,",
    "  tlsCertFingerprint: invite.tlsCertFingerprint,",
    "};",
    "console.log(JSON.stringify({",
    "  inviteURL: invite.inviteURL, invitePayload: payload,",
    "  pairingToken: invite.pairingToken, fingerprint: invite.fingerprint,",
    "}));",
  ].join("\n");

  const tmpScript = join(tmpdir(), `oppi-e2e-invite-${Date.now()}.mjs`);
  writeFileSync(tmpScript, scriptContent);

  try {
    if (process.env.E2E_NATIVE === "1") {
      const dataDir = process.env.E2E_NATIVE_DATA_DIR;
      if (!dataDir) throw new Error("[e2e] Native data dir not available for invite generation");
      const raw = execSync(`OPPI_DATA_DIR=${dataDir} node ${tmpScript}`, {
        cwd: TARGET_SERVER_DIR,
        encoding: "utf-8",
      }).trim();
      return JSON.parse(raw);
    }

    execSync(`docker cp ${tmpScript} oppi-e2e:/opt/oppi-server/gen-invite.mjs`, { stdio: "pipe" });
    const raw = execSync("docker exec -w /opt/oppi-server oppi-e2e node gen-invite.mjs", {
      encoding: "utf-8",
    }).trim();
    return JSON.parse(raw);
  } finally {
    rmSync(tmpScript, { force: true });
  }
}

export function makeE2EDevicePublicKey(): {
  kty: "EC";
  crv: "P-256";
  x: string;
  y: string;
} {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x?: string; y?: string };
  if (!jwk.x || !jwk.y) throw new Error("failed to export P-256 public key");
  return { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y };
}

/** Pairing result plus the P-256 key needed to refresh the short-lived at_. */
export interface E2EDeviceEnrollment {
  accessToken: string;
  deviceId: string;
  expiresAt: number;
  publicKey: { kty: "EC"; crv: "P-256"; x: string; y: string };
  privateKeyPem: string;
}

export async function enrollE2EDevice(
  pairingToken: string,
  deviceName = "e2e-device",
): Promise<E2EDeviceEnrollment> {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x?: string; y?: string };
  if (!jwk.x || !jwk.y) throw new Error("failed to export P-256 public key");
  const devicePublicKey = { kty: "EC" as const, crv: "P-256" as const, x: jwk.x, y: jwk.y };
  let res: APIResponse;
  try {
    res = await api("POST", "/pair", undefined, {
      pairingToken,
      deviceName,
      devicePublicKey,
    });
  } catch (error) {
    // The POST may already have enrolled a device. Do not silently pair again.
    throw new E2EPairingError(
      `Pairing transport failed; the invite may already have been consumed (${error instanceof Error ? error.message : String(error)})`,
      false,
    );
  }
  const accessToken = res.json?.accessToken;
  const deviceId = res.json?.deviceId;
  const expiresAt = res.json?.expiresAt;
  if (res.status === 200) {
    if (
      typeof accessToken !== "string" ||
      accessToken.length === 0 ||
      typeof deviceId !== "string" ||
      typeof expiresAt !== "number"
    ) {
      throw new E2EPairingError(
        "Pairing enrolled a device but the response was missing accessToken, deviceId, or expiresAt",
        false,
      );
    }
    const enrollment: E2EDeviceEnrollment = {
      accessToken,
      deviceId,
      expiresAt,
      publicKey: devicePublicKey,
      privateKeyPem: privateKey.export({ type: "pkcs8", format: "pem" }).toString(),
    };
    registerE2EAuthSession(enrollment);
    return enrollment;
  }
  throw new E2EPairingError(`Pairing failed (${res.status})`, true);
}

export async function pairDevice(pairingToken: string, deviceName = "e2e-device"): Promise<string> {
  return (await enrollE2EDevice(pairingToken, deviceName)).accessToken;
}

export async function pairFreshDevice(deviceName = "e2e-device"): Promise<string> {
  // Each attempt uses a fresh invite. Retry only when /pair did not enroll a
  // device (transport error or non-200). A 200 with a malformed body already
  // created a device — do not pair again.
  let lastError: Error | undefined;
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const invite = await generateTestInvite();
    try {
      return await pairDevice(invite.pairingToken, deviceName);
    } catch (error) {
      lastError = error instanceof Error ? error : new Error(String(error));
      if (!isRetryablePairingFailure(error)) {
        throw lastError;
      }
      console.warn(
        `[e2e] Pairing attempt ${attempt + 1} failed (${lastError.message}), retrying...`,
      );
    }
  }
  throw lastError ?? new Error("Pairing failed");
}

export async function bootstrapAppleE2E(opts?: {
  workspaceName?: string;
  inviteFile?: string;
  deviceTokenFile?: string;
}): Promise<E2EAppleBootstrapResult> {
  // Script device: XCTest lab API bearer. The app pairs separately via the
  // invite file so it owns a P-256 DeviceAuthSession and can refresh.
  const scriptInvite = await generateTestInvite({ pairingTokenTtlMs: 600_000 });
  const deviceToken = await pairDevice(scriptInvite.pairingToken, "e2e-script-bootstrap");
  const workspace = await createWorkspace(deviceToken, {
    name: opts?.workspaceName ?? "e2e-workspace",
  });
  const workspaceId = String(workspace.id ?? "");
  if (!workspaceId) {
    throw new Error("Workspace create response did not include an id");
  }

  const appInvite = await generateTestInvite({
    inviteHost: "127.0.0.1",
    pairingTokenTtlMs: 600_000,
  });
  writeFileSync(opts?.inviteFile ?? DEFAULT_APP_INVITE_FILE, appInvite.inviteURL);
  bindE2EAccessTokenFile(deviceToken, opts?.deviceTokenFile ?? DEFAULT_APP_DEVICE_TOKEN_FILE);

  return {
    deviceToken,
    workspaceId,
    inviteURL: appInvite.inviteURL,
    baseURL: baseURL(),
    transportScheme: activeTransportScheme(),
  };
}

// ── WebSocket helpers ──

export interface StreamConnection {
  ws: WebSocket;
  events: StreamEvent[];
  closed: boolean;
  closeCode: number | null;
  send: (payload: Record<string, unknown>) => void;
}

export interface StreamEvent {
  direction: "in" | "out";
  type: string;
  sessionId?: string;
  workspaceId?: string;
  requestId?: string;
  command?: string;
  id?: string;
  method?: string;
  tool?: string;
  toolCallId?: string;
  output?: string;
  clientTurnId?: string;
  stage?: string;
  duplicate?: boolean;
  success?: boolean;
  error?: string;
  data?: unknown;
  summary?: unknown;
  sessionStatus?: string;
  sessionSeq?: number;
  currentSeq?: number;
  content?: string;
  delta?: string;
  seq: number;
}

async function openStreamWithBearer(url: string, bearer: string): Promise<StreamConnection> {
  const ws = new WebSocket(url, {
    headers: { Authorization: `Bearer ${bearer}` },
    ...(isSecureTransport() ? { rejectUnauthorized: false } : {}),
  });

  let seq = 0;

  const connection: StreamConnection = {
    ws,
    events: [],
    closed: false,
    closeCode: null,
    send(payload) {
      const event = toEvent("out", payload, ++seq);
      connection.events.push(event);
      ws.send(JSON.stringify(payload));
    },
  };

  ws.on("message", (raw) => {
    const msg = JSON.parse(raw.toString());
    const event = toEvent("in", msg, ++seq);
    connection.events.push(event);
  });

  ws.on("close", (code) => {
    connection.closed = true;
    connection.closeCode = code;
  });

  ws.on("error", (err) => {
    const event = toEvent("in", { type: "ws_error", error: err.message }, ++seq);
    connection.events.push(event);
  });

  await new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => {
      ws.terminate();
      reject(new Error(`WS open timeout (${WEBSOCKET_TIMEOUT_MS}ms)`));
    }, WEBSOCKET_TIMEOUT_MS);
    ws.once("open", () => {
      clearTimeout(timer);
      resolve();
    });
    ws.once("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
  });

  await waitForEvent(connection, (e) => e.type === "stream_connected", "stream_connected");

  return connection;
}

async function openStreamAt(url: string, deviceToken: string): Promise<StreamConnection> {
  const session = lookupE2EAuthSession(deviceToken);
  const bearer = session ? await session.currentToken(Date.now()) : deviceToken;
  try {
    return await openStreamWithBearer(url, bearer);
  } catch (error) {
    if (!session || !isAuthHandshakeFailure(error)) throw error;
    const refreshed = await session.refresh();
    if (refreshed === bearer) throw error;
    return openStreamWithBearer(url, refreshed);
  }
}

export async function openSessionStream(
  deviceToken: string,
  workspaceId: string,
  sessionId: string,
): Promise<StreamConnection> {
  const connection = await openStreamAt(sessionStreamURL(workspaceId, sessionId), deviceToken);
  await waitForEvent(
    connection,
    (e) => e.direction === "in" && e.type === "connected" && e.sessionId === sessionId,
    `session connected (${sessionId})`,
  );
  return connection;
}

export async function closeStream(conn: StreamConnection): Promise<void> {
  if (conn.closed) return;
  await new Promise<void>((resolve) => {
    const timer = setTimeout(() => {
      conn.ws.terminate();
      resolve();
    }, STREAM_CLOSE_TIMEOUT_MS);
    conn.ws.once("close", () => {
      clearTimeout(timer);
      resolve();
    });
    conn.ws.close();
  });
}

export async function waitForEvent(
  conn: StreamConnection,
  predicate: (e: StreamEvent) => boolean,
  label: string,
  opts?: { timeoutMs?: number; startIndex?: number },
): Promise<{ event: StreamEvent; index: number }> {
  const timeoutMs = opts?.timeoutMs ?? WEBSOCKET_TIMEOUT_MS;
  let cursor = opts?.startIndex ?? 0;

  return new Promise((resolve, reject) => {
    const cleanup = (): void => {
      clearTimeout(timer);
      conn.ws.off("message", check);
      conn.ws.off("close", onClose);
      conn.ws.off("error", onError);
    };
    const fail = (error: Error): void => {
      cleanup();
      reject(error);
    };
    const check = (): void => {
      while (cursor < conn.events.length) {
        const index = cursor++;
        const event = conn.events[index];
        if (predicate(event)) {
          cleanup();
          resolve({ event, index });
          return;
        }
      }

      if (conn.closed) {
        fail(new Error(`Stream closed while waiting for ${label} (code=${conn.closeCode})`));
      }
    };
    const onClose = (code: number): void => {
      fail(new Error(`Stream closed while waiting for ${label} (code=${code})`));
    };
    const onError = (error: Error): void => {
      fail(new Error(`Stream errored while waiting for ${label}: ${error.message}`));
    };
    const timer = setTimeout(
      () => fail(new Error(`Timeout waiting for ${label} (${timeoutMs}ms)`)),
      timeoutMs,
    );

    conn.ws.on("message", check);
    conn.ws.once("close", onClose);
    conn.ws.once("error", onError);
    check();
  });
}

/**
 * Send a prompt and wait for agent_end.
 */
export async function sendPromptAndWait(
  conn: StreamConnection,
  sessionId: string,
  message: string,
  requestId: string,
  opts?: { timeoutMs?: number },
): Promise<void> {
  const startIndex = conn.events.length;
  const timeoutMs = opts?.timeoutMs ?? 300_000;

  conn.send({
    type: "prompt",
    sessionId,
    message,
    requestId,
  });

  // Wait for prompt ack
  const { event: rpc } = await waitForEvent(
    conn,
    (e) =>
      e.direction === "in" &&
      (e.type === "command_result" || e.type === "rpc_result") &&
      e.requestId === requestId,
    `prompt rpc_result (${requestId})`,
    { startIndex, timeoutMs },
  );

  if (rpc.success !== true) {
    throw new Error(`Prompt failed: ${rpc.error || "unknown"}`);
  }

  // Wait for agent_end
  await waitForEvent(
    conn,
    (e) => e.direction === "in" && e.type === "agent_end" && e.sessionId === sessionId,
    `agent_end (${requestId})`,
    { startIndex, timeoutMs },
  );
}

// ── Helpers ──

function toEvent(direction: "in" | "out", msg: Record<string, unknown>, seq: number): StreamEvent {
  const event: StreamEvent = {
    seq,
    direction,
    type: (msg.type as string) || "unknown",
  };
  if (msg.sessionId) event.sessionId = msg.sessionId as string;
  if (msg.workspaceId) event.workspaceId = msg.workspaceId as string;
  if (msg.requestId) event.requestId = msg.requestId as string;
  if (msg.command) event.command = msg.command as string;
  if (msg.id) event.id = msg.id as string;
  if (msg.method) event.method = msg.method as string;
  if (msg.tool) event.tool = msg.tool as string;
  if (typeof msg.toolCallId === "string") event.toolCallId = msg.toolCallId;
  if (typeof msg.output === "string") event.output = msg.output;
  if (msg.clientTurnId) event.clientTurnId = msg.clientTurnId as string;
  if (msg.stage) event.stage = msg.stage as string;
  if (typeof msg.duplicate === "boolean") event.duplicate = msg.duplicate;
  if (typeof msg.success === "boolean") event.success = msg.success;
  if (msg.error) event.error = msg.error as string;
  if ("data" in msg) event.data = msg.data;
  if ("summary" in msg) event.summary = msg.summary;
  if (msg.session && typeof (msg.session as Record<string, unknown>).status === "string") {
    event.sessionStatus = (msg.session as Record<string, unknown>).status as string;
  }
  if (typeof msg.seq === "number") event.sessionSeq = msg.seq;
  if (typeof msg.currentSeq === "number") event.currentSeq = msg.currentSeq;
  if (typeof msg.content === "string") event.content = msg.content;
  if (typeof msg.delta === "string") event.delta = msg.delta;
  return event;
}

function isProcessRunning(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitForCondition(
  predicate: () => boolean | Promise<boolean>,
  label: string,
  timeoutMs: number,
  pollMs: number,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!(await predicate())) {
    if (Date.now() >= deadline) {
      throw new Error(`Timeout waiting for ${label} (${timeoutMs}ms)`);
    }
    await sleep(pollMs);
  }
}

function sleep(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
