/**
 * HTTP + WebSocket server.
 *
 * Bridges phone clients to locally running pi sessions.
 * Handles: auth, session CRUD, WebSocket streaming, and extension UI request relay.
 */

import { createServer, STATUS_CODES, type IncomingMessage, type ServerResponse } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { type Socket } from "node:net";
import { type Duplex } from "node:stream";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { dirname, join } from "node:path";
import { networkInterfaces, type NetworkInterfaceInfo } from "node:os";
import { fileURLToPath } from "node:url";

import { resolveExecutableOnPath } from "./host-env.js";
import { createPrivateKey, randomUUID, timingSafeEqual } from "node:crypto";
import { WebSocketServer, WebSocket } from "ws";
import type { Storage } from "./storage.js";
import { WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED } from "./storage/device-auth.js";
import { SessionManager } from "./sessions.js";
import type { SessionBroadcastEvent } from "./session-broadcast.js";
import { AppEventStreamMux } from "./app-event-stream.js";
import { LayoutFiles } from "./layout-files.js";
import { BoundSessionStreamMux, DictationStreamMux } from "./stream.js";
import { SocketAccessDeadlines, type RenewStreamAccess } from "./stream-auth-renewal.js";
import { RouteHandler } from "./routes/index.js";
import { SdkBackend } from "./sdk-backend.js";
import { normalizeRegisteredPathPattern } from "./routes/registry.js";
import {
  httpRequestCountEvent,
  httpRequestEvent,
  observeHttpResponse,
} from "./http-request-metrics.js";
import { defaultModelRefFromGlobalSettings, ModelCatalog } from "./model-catalog.js";
import { ExtensionProviderCatalog } from "./extension-model-discovery.js";
import type { ProgramStatusSync } from "./program-status.js";
import { appAlertsForPending } from "./session-attention.js";
import { SessionPushNotifier } from "./session-push-notifier.js";
import { LiveActivityNotifier, liveActivityCounts } from "./live-activity-notifier.js";
import { FileLiveActivityStateStore, liveActivityStatePath } from "./live-activity-state-store.js";
import { clearServerStopRequest, consumeServerStopRequest } from "./server-stop-marker.js";
import { AgentScheduleRunner } from "./agent-schedule-runner.js";
import { intervalFromEnv, ServerResourceSampler } from "./server-resource-sampler.js";
import { HostResourceProbe } from "./host-resource-probe.js";
import { SearchIndex } from "./search-index.js";
import { TelemetryEventWriter } from "./telemetry/event-writer.js";
import { ServerTelemetry } from "./telemetry/server-telemetry.js";
import { WsMessageHandler } from "./ws-message-handler.js";
import { authenticatedVoiceDeviceId, VoiceCallController } from "./continuous-voice-call.js";
import {
  LIVE_VOICE_TURN_SILENCE_MS,
  ReadAloudLiveVoiceTts,
  selectLiveVoiceMediaAdapter,
  TranscriptionVoiceMediaAdapter,
  VoiceCallMediaCoordinator,
  type VoiceMediaAdapter,
} from "./continuous-voice-media.js";
import { isSpeechEnabled } from "./speech-synthesis.js";
import { LiveVoiceSessionLink } from "./live-voice-speech.js";
import { FileVoiceCallStore, voiceCallStorePath } from "./voice-call-store.js";
import { PiTuiMirrorRuntime } from "./pi-tui-mirror-runtime.js";
import { PI_PACKAGE_ENTRY } from "./pi-private.js";
import { SessionRuntimes } from "./runtime-router.js";
import {
  ModelRegistry,
  ModelRuntime,
  getAgentDir,
  SettingsManager,
} from "@earendil-works/pi-coding-agent";
import { SkillRegistry } from "./skills.js";
import {
  admitSessionRoute,
  matchFocusedSessionStreamPath,
  type FocusedSessionStreamPath,
} from "./session-route-scope.js";
import { ServerResourceService, serveDictionaryToPlugins } from "./server-resource-service.js";
import { SessionLifecycleService } from "./session-lifecycle-service.js";
import {
  HeldInputDelivery,
  queueOrphanedSessionsForRestart,
  recordLiveSessionsForRestart,
  resumeSessionsAfterRestart,
} from "./session-restart-resume.js";
import { ServerDrain } from "./server-drain.js";

import { PushSender } from "./push/push-sender.js";

import type {
  Session,
  Workspace,
  ServerMessage,
  ClientMessage,
  ApiError,
  ServerConfig,
} from "./types.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import { registerE2EFauxProvider } from "./e2e-faux-provider.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "./security.js";
import { applySetting, readConfigSetting } from "./settings/config-settings.js";
import {
  BonjourAdvertiser,
  buildBonjourServiceName,
  buildBonjourTxtRecord,
  isBonjourEnabled,
  OPPI_BONJOUR_SERVICE_TYPE,
} from "./bonjour-advertiser.js";
import { DnsSdBonjourPublisher, isDnsSdAvailable } from "./bonjour-dns-sd.js";
import {
  readCertificateFingerprint,
  TailscaleRemoteUnavailableError,
  tlsSchemeForConfig,
  type ResolvedTlsConfig,
} from "./tls.js";
import { prepareTlsForServerOffMainThread } from "./tls-preparation.js";
import { listenerHostLabel, NetworkListeners, type TransportServer } from "./network-listeners.js";
import { tailscaleSelfAddresses } from "./tailscale-whois.js";
import {
  listenOnLocalApiSocket,
  localApiSocketPath,
  type LocalApiSocketBinding,
} from "./local-api-socket.js";
import { isDeviceAccessPrincipal, type RequestPrincipal } from "./request-principal.js";
import { allowsTrustedPrivateHttpBind, trustConfigFromServerConfig } from "./proxy-config.js";
import {
  isAllowedWebSocketOrigin,
  isLocalRequest,
  isLoopbackHostname,
  isSecureNetworkRequest,
  markLocalRequest,
  parseHttpRequestTarget,
  requestClientIp,
} from "./request-trust.js";
import { AuthModule, type AuthGateRequest } from "./auth-module.js";
import { DevicePairing } from "./device-pairing.js";
import {
  getPackageInfo,
  removeRetiredRuntimeStatusFile,
  RETIRED_RUNTIME_STATUS_FILENAME,
} from "./version.js";
import { ServerUpdateService } from "./server-update.js";
import type { ServerRestartMode } from "./types/server-update.js";
import { DictationManager } from "./dictation-manager.js";
import {
  DEFAULT_DICTATION_CONFIG,
  isDictationStreamEnabled,
  resolveAsrProvider,
  type DictationConfig,
} from "./dictation-types.js";
import {
  createSttProvider,
  resolveSttBearerToken,
  type SttGetAuth,
} from "./create-stt-provider.js";
import { GrokVoiceMediaAdapter, grokVoiceFromTts } from "./grok-live-voice.js";
import { OpenRouterLiveTranscription, OpenRouterLiveVoiceTts } from "./openrouter-live-voice.js";
import { VoiceBackendHealth } from "./voice-backend-health.js";
import { RealtimeTranscriptionClient, realtimeTranscriptionUrl } from "./realtime-transcription.js";
import { DictationDictionaryStore, dictionaryHost } from "./storage/dictation-dictionary-store.js";
import { DEFAULT_XAI_STT_MODEL } from "./xai-stt-provider.js";
import { ProviderAuthManager } from "./provider-auth/provider-auth-manager.js";
import { McpService } from "./mcp-service.js";
import { buildAgentMigrationCatalogs } from "./agent-migration-catalogs.js";
import { createBuiltinPluginFactsReader } from "./agent-capabilities.js";
import { agentCapabilityDefaults } from "./agent-capability-defaults-migration.js";
import { resolvedPiDefaultTools } from "./pi-global-config.js";
import { ScreensStreamMux } from "./screens-stream.js";
import { featureOn, serverFeatures } from "./server-features.js";
import {
  DEFAULT_RTMP_PORT,
  LiveStreams,
  matchLiveStreamPath,
} from "./live-streams/live-streams.js";
import { ProviderQuotaService } from "./provider-quota/service.js";
import {
  garbageCollectUploadStore,
  resolveUploadStoreConfig,
  type UploadStoreConfigResolved,
} from "./uploads/local-upload-store.js";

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

const WS_MAX_PAYLOAD_BYTES = 16 * 1024 * 1024;
const WS_CLOSE_GOING_AWAY = 1001;
const WS_SHUTDOWN_GRACE_MS = 500;
/** How soon a socket kept past its token for a Live Voice call closes after the call ends. */
const LIVE_VOICE_EXPIRY_RECHECK_MS = 5_000;
/** Longest an explicit stop waits to end away phones' Live Activity cards, in all. */
const LIVE_ACTIVITY_STOP_END_MS = 3_000;
/** The same for the card of a device being revoked, which only delays the permission release. */
const LIVE_ACTIVITY_REVOKE_END_MS = 3_000;
/** Longest shutdown waits for a post-restart resume start already in flight. */
const RESTART_RESUME_DRAIN_MS = 10_000;
/** Longest shutdown waits for a model catalog refresh and Pi's credential writes to finish. */
const MODEL_WRITES_DRAIN_MS = 10_000;
const MIN_UPLOAD_GC_INTERVAL_MS = 5 * 60 * 1000;
const MAX_UPLOAD_GC_INTERVAL_MS = 60 * 60 * 1000;

type SocketPrincipal = RequestPrincipal;

const log = createLogger({ base: { component: "server" } });

function closeListeningServer(server: TransportServer | undefined): Promise<void> {
  if (!server?.listening) return Promise.resolve();
  server.closeIdleConnections?.();
  return new Promise((resolve, reject) => {
    server.close((error) => (error ? reject(error) : resolve()));
  });
}

function writeUpgradeErrorResponse(
  socket: Duplex,
  statusLine: string,
  headers: Record<string, string> = {},
): void {
  const lines = [statusLine, ...Object.entries(headers).map(([k, v]) => `${k}: ${v}`), "", ""];
  socket.write(lines.join("\r\n"));
  socket.destroy();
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

/**
 * Collapse dynamic path segments (UUIDs, hex IDs) into `:id` placeholders
 * so HTTP request metrics aggregate by route pattern, not by resource.
 */
function normalizePathPattern(path: string): string {
  // Unregistered requests must not record the raw pathname. Status >= 400 still records.
  return normalizeRegisteredPathPattern(path) ?? "unregistered";
}

function normalizeBindHost(host: string): string {
  const trimmed = host.trim().toLowerCase();
  if (trimmed.startsWith("[") && trimmed.endsWith("]")) {
    return trimmed.slice(1, -1);
  }
  return trimmed;
}

function isWildcardBindHost(host: string): boolean {
  return host === "0.0.0.0" || host === "::";
}

function isIPv4Address(host: string): boolean {
  return /^\d{1,3}(\.\d{1,3}){3}$/.test(host);
}

function firstLanIPv4Address(
  interfaces: NodeJS.Dict<NetworkInterfaceInfo[]> = networkInterfaces(),
): string | null {
  for (const entries of Object.values(interfaces)) {
    if (!entries) continue;
    for (const entry of entries) {
      if (entry.family !== "IPv4") continue;
      if (entry.internal) continue;
      if (entry.address.startsWith("169.254.")) continue;
      return entry.address;
    }
  }
  return null;
}

export function resolveBonjourLanHost(
  bindHost: string,
  interfaces: NodeJS.Dict<NetworkInterfaceInfo[]> = networkInterfaces(),
): string | null {
  const normalizedHost = normalizeBindHost(bindHost);
  if (!normalizedHost || isLoopbackHostname(normalizedHost)) {
    return null;
  }

  if (!isWildcardBindHost(normalizedHost) && isIPv4Address(normalizedHost)) {
    return normalizedHost;
  }

  return firstLanIPv4Address(interfaces);
}

/**
 * Startup-only warnings for insecure server bind + transport posture.
 *
 * These warnings are advisory. Startup validation separately blocks unsafe
 * non-loopback HTTP unless the operator explicitly opts into that posture.
 */
function allowInsecureNetworkHttp(config: ServerConfig): boolean {
  return config.tls?.mode === "disabled" && config.tls.allowInsecureNetworkHttp === true;
}

/** An unset host adds the Tailscale addresses, so it is checked like any network bind. */
function bindsLoopbackOnly(config: ServerConfig): boolean {
  return config.host !== undefined && isLoopbackHostname(normalizeBindHost(config.host));
}

export function validateStartupSecurityConfig(config: ServerConfig): string | null {
  const loopbackOnly = bindsLoopbackOnly(config);
  const bindLabel = listenerHostLabel(config);

  if (!loopbackOnly && !config.token) {
    return `Cannot bind to ${bindLabel} without a token configured. Set token in config or use --host 127.0.0.1`;
  }

  if (
    !loopbackOnly &&
    tlsSchemeForConfig(config) === "http" &&
    !allowInsecureNetworkHttp(config) &&
    !allowsTrustedPrivateHttpBind(config)
  ) {
    return `Cannot bind to ${bindLabel} with TLS disabled. Use tls.mode=self-signed|tailscale|manual, bind to 127.0.0.1, set publicUrl plus proxy.trustedPeers, or explicitly set tls.allowInsecureNetworkHttp=true.`;
  }

  return null;
}

export function formatStartupSecurityWarnings(config: ServerConfig): string[] {
  const warnings: string[] = [];
  const loopbackOnly = bindsLoopbackOnly(config);
  const bindLabel = listenerHostLabel(config);

  if (config.host !== undefined && isWildcardBindHost(normalizeBindHost(config.host))) {
    warnings.push(
      `host=${config.host} listens on all interfaces; ensure access is constrained by firewall rules.`,
    );
  }

  if (!loopbackOnly && tlsSchemeForConfig(config) === "http") {
    if (allowsTrustedPrivateHttpBind(config)) {
      warnings.push(
        `TLS is disabled while binding to ${bindLabel}; trusted-proxy HTTP is in effect (publicUrl + proxy.trustedPeers). Traffic between Oppi and the proxy is unencrypted.`,
      );
    } else {
      const suffix = allowInsecureNetworkHttp(config)
        ? " tls.allowInsecureNetworkHttp=true permits this insecure network bind."
        : " Startup will refuse this unless tls.allowInsecureNetworkHttp=true is set.";
      warnings.push(
        `TLS is disabled while binding to ${bindLabel}; traffic is unencrypted.${suffix}`,
      );
    }
  }

  return warnings;
}

function optionalPiCliVersion(detected: string): string | undefined {
  const trimmed = detected.trim();
  if (!trimmed || trimmed === "unknown") return undefined;
  return trimmed;
}

/** Resolve the pi executable path for CLI version detection. Not the Agent field. */
function resolvePiExecutable(): string {
  const envPath = process.env.OPPI_PI_BIN;
  if (envPath && existsSync(envPath)) {
    return envPath;
  }

  for (const candidate of ["/opt/homebrew/bin/pi", "/usr/local/bin/pi"]) {
    if (existsSync(candidate)) {
      return candidate;
    }
  }

  return "pi";
}

export class Server {
  static readonly VERSION = getPackageInfo().version;

  /**
   * Installed Pi TUI/CLI version, read from the package.json that owns the `pi` binary
   * (symlinks resolved) instead of spawning `pi --version`, which cost ~170 ms of startup.
   * "unknown" when the binary is missing or is not an npm install of Pi (for example a
   * single-file build), and the identity route then omits `piCliVersion`.
   * Pi SDK (`piVersion`) is readEmbeddedPiAgentVersion() — never this PATH/Homebrew lookup.
   */
  static readPiCliVersion(piExecutable: string): string {
    try {
      const resolved = piExecutable.includes("/")
        ? piExecutable
        : resolveExecutableOnPath(piExecutable);
      if (!resolved) return "unknown";
      return Server.readPiPackageVersionNear(realpathSync(resolved));
    } catch {
      return "unknown";
    }
  }

  /** Version of the imported `@earendil-works/pi-coding-agent` package.json. */
  static readEmbeddedPiAgentVersion(): string {
    try {
      return Server.readPiPackageVersionNear(PI_PACKAGE_ENTRY);
    } catch {
      return "unknown";
    }
  }

  /** Walk up from a file inside `@earendil-works/pi-coding-agent` to its package.json version. */
  private static readPiPackageVersionNear(file: string): string {
    try {
      let dir = dirname(file);
      for (let i = 0; i < 8; i++) {
        const candidate = join(dir, "package.json");
        if (existsSync(candidate)) {
          const raw = JSON.parse(readFileSync(candidate, "utf-8")) as {
            name?: unknown;
            version?: unknown;
          };
          if (
            raw.name === "@earendil-works/pi-coding-agent" &&
            typeof raw.version === "string" &&
            raw.version.trim().length > 0
          ) {
            return raw.version.trim();
          }
        }
        const parent = dirname(dir);
        if (parent === dir) break;
        dir = parent;
      }
    } catch {
      // Missing or unreadable package.json.
    }
    return "unknown";
  }

  private storage: Storage;
  private sessions: SessionManager;
  private skillRegistry: SkillRegistry;
  private readonly serverResources: ServerResourceService;
  private skillsInitialized = false;
  private reportedMissingWorkspaceSkills = new Set<string>();
  private push: PushSender;
  /** Owner `auth.module`; consulted on every network request before device-token auth. */
  private readonly authModule: AuthModule;
  private pairing!: DevicePairing;
  private networkListeners?: NetworkListeners;
  private readonly localApiServer: ReturnType<typeof createServer>;
  private readonly localApiSocket: string;
  private localApiBinding?: LocalApiSocketBinding;
  private transportScheme: "http" | "https" = "http";
  private transportCertPath?: string;
  private remoteTransportError?: string;
  private wss: WebSocketServer;
  private localWss: WebSocketServer;

  private readonly piExecutable: string;
  private readonly identityFingerprint: string;
  /** Base64url raw Ed25519 identity public key; signs push envelopes. */
  private readonly identityPublicKey: string;
  private bonjourAdvertiser: BonjourAdvertiser | null = null;
  private modelRuntime!: ModelRuntime;
  private modelRegistry!: ModelRegistry;
  private models!: ModelCatalog;
  private extensionProviderCatalog!: ExtensionProviderCatalog;
  /** Usage snapshots for GET /server/provider-quotas; dropped when credentials or providers change. */
  private readonly providerQuotas = new ProviderQuotaService({
    catalog: () => this.extensionProviderCatalog,
    modelRuntime: () => this.modelRuntime,
    openaiUseCodexPlan: () => this.storage.getConfig().providerQuotas?.openaiUseCodexPlan === true,
  });
  private providerAuth!: ProviderAuthManager;
  private mcp!: McpService;

  // Track all WebSocket connections for lifecycle/resource accounting.
  private connections: Set<WebSocket> = new Set();
  private socketPrincipals: Map<WebSocket, SocketPrincipal> = new Map();
  /** Paired device behind each open app-event or focused session stream: its push presence. */
  private presenceSocketDevices: Map<WebSocket, string> = new Map();
  /** When each present device last sent a frame (message or pong) on any presence socket. */
  private presenceHeardAt: Map<string, number> = new Map();
  private readonly socketAccess: SocketAccessDeadlines;

  // Server resource utilization sampler (CPU, memory, sessions)
  private resourceSampler: ServerResourceSampler;
  /**
   * Whether this process samples. Read from config once at construction and
   * changed only by the Server Metrics switch: a later config reload (a CLI
   * edit picked up by any config write) must not report a state the sampler
   * is not in. A CLI change applies at restart.
   */
  private serverMetricsEnabled: boolean;

  // Server telemetry events (latencies, counts, errors, resource samples)
  private telemetryWriter: TelemetryEventWriter;
  private opsMetrics: ServerTelemetry;

  // End-to-end-encrypted session alerts through the push relay.
  private sessionPushNotifier: SessionPushNotifier;
  // Counts-only Live Activity for away phones, through the push relay.
  private liveActivityNotifier: LiveActivityNotifier;

  // Full-text search index (SQLite FTS5)
  private searchIndex: SearchIndex | null = null;
  /** Background post-restart resume; stop() cancels it and waits. */
  private restartResume: { cancelled: boolean; done: Promise<void> } | null = null;
  private appEventStreamMux!: AppEventStreamMux;
  private boundSessionStreamMux!: BoundSessionStreamMux;
  private dictationStreamMux!: DictationStreamMux;
  private screensStreamMux!: ScreensStreamMux;
  private readonly liveStreams: LiveStreams;
  private mirrorRuntime!: PiTuiMirrorRuntime;
  private sessionRuntimes!: SessionRuntimes;
  // REST route handler (dispatch + all HTTP handlers)
  private routes!: RouteHandler;
  private readonly serverUpdate: ServerUpdateService;
  // WebSocket message command dispatcher for full-session commands
  private wsMessageHandler!: WsMessageHandler;
  private voiceCallController!: VoiceCallController;
  private voiceMediaCoordinator!: VoiceCallMediaCoordinator;
  /** Whether each voice feature's backend can serve; behind /server/info voice capabilities. */
  private voiceBackendHealth!: VoiceBackendHealth;
  // Dictation pipeline source for ASR streams; set at boot only when dictation is enabled.
  private dictationConfig: DictationConfig | undefined;
  private uploadGcTimer: ReturnType<typeof setInterval> | null = null;
  /** The upload GC pass in flight; stop() waits for it so nothing writes after stop(). */
  private uploadGcInFlight: Promise<void> | undefined;
  private scheduleRunner!: AgentScheduleRunner;
  /** Drain-then-restart (server-drain.ts) and delivery of the input it held. */
  private readonly drain: ServerDrain;
  private readonly heldDelivery: HeldInputDelivery;

  constructor(
    storage: Storage,
    options?: {
      /** Restart this process after a drain (`POST /server/restart`). */
      onDrainedRestart?: (mode: ServerRestartMode) => void;
      onRestartAfterUpdate?: (mode: ServerRestartMode, targetVersion: string) => void;
      restartNeededVersion?: string;
      /** Package directory the update service inspects; defaults to the running package. */
      updatePackageDir?: string;
    },
  ) {
    this.storage = storage;
    this.serverUpdate = new ServerUpdateService({
      onRestart: options?.onRestartAfterUpdate,
      restartNeededVersion: options?.restartNeededVersion,
      packageDir: options?.updatePackageDir,
    });
    this.piExecutable = resolvePiExecutable();

    const dataDir = storage.getDataDir();
    const config = storage.getConfig();
    const identity = ensureIdentityMaterial(identityConfigForDataDir(dataDir));
    this.identityFingerprint = identity.fingerprint;
    this.identityPublicKey = identity.publicKeyRaw;
    // Server telemetry events (catalog-typed latencies, counts, resource samples).
    this.telemetryWriter = new TelemetryEventWriter(join(dataDir, "diagnostics", "telemetry"));
    this.opsMetrics = new ServerTelemetry(this.telemetryWriter);

    // Scan both host skills (~/.pi/agent/skills/) and bundled skills (server/skills/).
    const serverRoot = join(dirname(fileURLToPath(import.meta.url)), "..");
    const bundledSkillsDir = join(serverRoot, "skills");
    this.skillRegistry = new SkillRegistry(existsSync(bundledSkillsDir) ? [bundledSkillsDir] : []);

    this.push = new PushSender(this.storage, {
      signingKey: createPrivateKey(identity.privateKeyPem),
      metrics: this.opsMetrics,
    });
    // Refuses network requests until start() loads a configured module.
    this.authModule = new AuthModule(config.auth?.module);
    this.sessionPushNotifier = new SessionPushNotifier(this.push, this.storage, {
      isDevicePresent: (deviceId) => this.isDevicePresent(deviceId),
      liveSessions: () => this.liveSessions(),
      appAlertsFor: (sessionId) =>
        appAlertsForPending(this.sessionRuntimes.getPendingUIRequestMessages(sessionId)),
    });
    this.liveActivityNotifier = new LiveActivityNotifier(this.push, {
      isDevicePresent: (deviceId) => this.isDevicePresent(deviceId),
      counts: () => liveActivityCounts(this.liveSessions()),
      state: new FileLiveActivityStateStore(liveActivityStatePath(dataDir)),
    });
    this.sessions = new SessionManager(storage, this.opsMetrics);
    this.drain = new ServerDrain({
      busySessions: () => this.sessions.restartHold.drainSessions(),
      heldInputCount: () => this.storage.listHeldInputs().length,
      announce: (text) => this.sessions.restartHold.announce(text),
      restart: options?.onDrainedRestart,
      onCancelled: () => this.heldDelivery.start(this.restartLifecycle()),
    });
    this.sessions.restartHold.drain = this.drain;
    this.heldDelivery = new HeldInputDelivery({
      storage,
      isActive: (sessionId) => this.sessions.isActive(sessionId),
      deliver: (sessionId) => this.sessions.restartHold.deliver(sessionId),
      paused: () => this.drain.isDraining,
    });
    this.serverResources = new ServerResourceService({
      dataDir,
      agentDir: getAgentDir(),
      plugins: this.sessions,
    });
    serveDictionaryToPlugins(dictionaryHost(dataDir, () => this.storage.getConfig().asr));
    this.sessions.contextWindowResolver = (modelId: string) =>
      this.models.getContextWindow(modelId);
    this.sessions.skillPathResolver = (names: string[]) => this.resolveSkillPaths(names);
    // Oppi's own plugins and their tools, read once and kept for a minute: a read-only Agent may
    // not use one it did not name, and both engines compile from this same answer.
    this.sessions.builtinPluginFacts = this.builtinPluginFacts;
    this.sessions.notifyPort = this.sessionPushNotifier;

    this.mirrorRuntime = new PiTuiMirrorRuntime(this.storage, {
      mobileRenderers: this.sessions.mobileRenderer,
      isOppiSessionActive: (sessionId) => this.sessions.getActiveSession(sessionId) !== undefined,
      stopOppiSession: (sessionId) => this.sessions.stopSession(sessionId),
    });
    this.sessionRuntimes = new SessionRuntimes(this.storage, this.sessions, this.mirrorRuntime);

    this.voiceCallController = new VoiceCallController({
      nextCallId: () => randomUUID(),
      persistence: new FileVoiceCallStore(voiceCallStorePath(dataDir)),
      dispatchDelegation: (sessionId, delegation) => liveVoice.dispatch(sessionId, delegation),
    });
    // What a caller says arrives in the call's session as their message (steering a busy run);
    // its agent answers with the `speak` tool.
    const liveVoice = new LiveVoiceSessionLink((sessionId, delegation) =>
      this.sessionRuntimes.sendPrompt(sessionId, delegation.request, {
        streamingBehavior: "steer",
        timestamp: delegation.createdAt,
      }),
    );
    this.sessions.liveVoiceSpeech = liveVoice.speech;

    // Dictation pipeline. Dictation streams create one DictationManager per WebSocket.
    // Enable for xAI or a configured HTTP/Yuwp endpoint.
    // Do not inherit DEFAULT_DICTATION_CONFIG.sttEndpoint (that would enable Yuwp
    // when the operator left asr unset).
    const asr = config.asr;
    if (isDictationStreamEnabled(asr)) {
      const provider = resolveAsrProvider(asr);
      this.dictationConfig = {
        backend: "http",
        provider,
        sttEndpoint: asr?.sttEndpoint,
        sttModel:
          asr?.sttModel?.trim() ||
          (provider === "xai" ? DEFAULT_XAI_STT_MODEL : DEFAULT_DICTATION_CONFIG.sttModel),
      };
    }
    // Same sources each feature uses: dictation and read aloud the loaded config, Live Voice
    // the settings on disk that each call reads.
    this.voiceBackendHealth = new VoiceBackendHealth({
      loadedConfig: () => this.storage.getConfig(),
      voiceConfig: () => this.storage.readVoiceConfig(),
      getAuth: async (providerId) => this.modelRuntime?.getAuth(providerId),
    });
    this.voiceMediaCoordinator = new VoiceCallMediaCoordinator({
      createAdapter: ({ callId, sessionId }) => this.createLiveVoiceMediaAdapter(callId, sessionId),
      calls: this.voiceCallController,
      nextUtteranceId: () => randomUUID(),
      nextDelegationId: () => randomUUID(),
      onSessionMediaChanged: (sessionId, attached) =>
        liveVoice.sessionMediaChanged(sessionId, attached),
    });
    liveVoice.connect(this.voiceCallController, this.voiceMediaCoordinator);
    this.wsMessageHandler = new WsMessageHandler({
      sessions: this.sessionRuntimes,
      // Composable surfaces: the live Session's own loop, reached by a client's tap and by the
      // shape it says it draws.
      surfaces: {
        canAct: (sessionId) => this.sessions.canActOnSurface(sessionId),
        act: (sessionId, message, clientId) =>
          this.sessions.actOnSurface(sessionId, message, clientId),
        declare: (sessionId, clientId, capabilities) =>
          this.sessions.declareSurfaceCapabilities(sessionId, clientId, capabilities),
      },
      ensureSessionContextWindow: (targetSession) =>
        this.models.ensureSessionContextWindow(targetSession),
      getModelCatalog: () => this.models.getAll(),
      emitSessionSummary: (targetSession) =>
        this.appEventStreamMux.emitSessionSummary(targetSession),
      withdrawHeldInputs: (sessionId) => this.storage.clearHeldInputs(sessionId),
      voiceCalls: this.voiceCallController,
      voiceMedia: this.voiceMediaCoordinator,
    });

    this.socketAccess = new SocketAccessDeadlines({
      principals: this.socketPrincipals,
      validateAccessToken: (token) => this.storage.validateAccessToken(token),
      gate: (request) => this.authModule.gate(request),
      expire: (ws) => this.closeSocketForAccessExpiry(ws),
      extended: (ws, expiresAt) => this.dictationStreamMux.extendAccess(ws, expiresAt),
      metrics: this.opsMetrics,
    });
    const renewAccess: RenewStreamAccess = (ws, token, stream) =>
      this.socketAccess.renew(ws, token, stream);
    const streamContext = {
      storage: this.storage,
      sessions: this.sessions,
      sessionRuntimes: this.sessionRuntimes,
      metrics: this.opsMetrics,
      ensureSessionContextWindow: (session: Session) =>
        this.models.ensureSessionContextWindow(session),
      resolveWorkspaceForSession: (session: Session) => this.resolveWorkspaceForSession(session),
      handleClientMessage: (
        session: Session,
        msg: ClientMessage,
        send: (msg: ServerMessage) => void,
        meta?: { connId?: string; authenticatedDeviceId?: string },
      ) => this.wsMessageHandler.handleClientMessage(session, msg, send, meta),
      handleConnectionClosed: (connectionId: string) => {
        this.voiceCallController.disconnectConnection(connectionId);
        void this.voiceMediaCoordinator.detach(connectionId);
      },
      handleVoiceAudio: (connectionId: string, pcm: Buffer) =>
        this.voiceMediaCoordinator.feedAudio(connectionId, pcm),
      isConnectionAuthExpired: (connectionId: string) =>
        this.voiceCallController.isAuthExpired(connectionId),
      isLiveVoiceCallConnection: (connectionId: string) =>
        this.voiceCallController.isCallConnection(connectionId),
      renewAccess: renewAccess,
      trackConnection: (ws: WebSocket) => this.trackConnection(ws),
      untrackConnection: (ws: WebSocket) => this.untrackConnection(ws),
      serverDictationAvailable: this.dictationConfig !== undefined,
      createDictationManager: () => this.createDictationManager(),
    };

    // Create global app, split session, and audio stream muxes.
    this.appEventStreamMux = new AppEventStreamMux({
      storage: this.storage,
      sessionRuntimes: this.sessionRuntimes,
      ensureSessionContextWindow: (session: Session) =>
        this.models.ensureSessionContextWindow(session),
      trackConnection: (ws: WebSocket) => this.trackConnection(ws),
      untrackConnection: (ws: WebSocket) => this.untrackConnection(ws),
      metrics: this.opsMetrics,
      renewAccess,
    });
    this.pairing = new DevicePairing({
      storage: this.storage,
      push: this.push,
      events: this.appEventStreamMux,
      authModule: this.authModule,
    });
    this.sessions.layoutFiles = new LayoutFiles(this.storage, this.appEventStreamMux);
    this.screensStreamMux = new ScreensStreamMux({
      screens: () => this.sessions.pluginScreens(),
      features: () => serverFeatures(this.storage.getConfig()),
      workspaceExists: (id) => this.storage.getWorkspace(id) !== undefined,
      renew: renewAccess,
      metrics: this.opsMetrics,
    });
    this.boundSessionStreamMux = new BoundSessionStreamMux(streamContext);
    this.dictationStreamMux = new DictationStreamMux(streamContext);
    this.liveStreams = new LiveStreams({
      dataDir,
      enabled: () => featureOn(this.storage.getConfig(), "liveStreams"),
      rtmpPort: () => this.storage.getConfig().liveStreams?.rtmpPort ?? DEFAULT_RTMP_PORT,
      // A pinned stream's row says whether it is live: apps read the list again.
      changed: () => this.appEventStreamMux.emitLiveStreamsChanged(),
      metrics: this.opsMetrics,
    });
    this.sessions.liveStreams = this.liveStreams;

    // Server resource utilization sampler
    this.serverMetricsEnabled = storage.getConfig().serverMetrics?.enabled === true;
    this.resourceSampler = new ServerResourceSampler({
      telemetry: this.opsMetrics,
      getSessionCounts: () => {
        const ids = this.sessionRuntimes.getActiveSessionIds();
        let busy = 0;
        let ready = 0;
        let starting = 0;
        for (const id of ids) {
          const s = this.sessionRuntimes.getActiveSession(id);
          if (!s) continue;
          if (s.status === "busy") busy++;
          else if (s.status === "ready") ready++;
          else if (s.status === "starting") starting++;
        }
        return { busy, ready, starting, total: ids.size };
      },
      getWebSocketCount: () => this.connections.size,
      getEventRingSnapshots: () => {
        const snapshots: Array<{ ring: string; length: number; capacity: number }> = [];
        // Per-session event rings
        for (const id of this.sessionRuntimes.getActiveSessionIds()) {
          const ring = this.sessionRuntimes.getEventRing(id);
          if (ring) {
            snapshots.push({ ring: "session", length: ring.length, capacity: ring.capacity });
          }
        }
        return snapshots;
      },
      hostProbe: new HostResourceProbe({ diskPath: dataDir }),
    });

    const handleSessionEvent = (payload: SessionBroadcastEvent): void => {
      this.appEventStreamMux.handleSessionBroadcastEvent(payload);
    };
    this.sessions.on("session_event", handleSessionEvent);
    const handleProgramStatusChange = (session: Session, change: ProgramStatusSync): void => {
      this.sessionPushNotifier.handleProgramStatusChange(session, change);
      this.liveActivityNotifier.countsChanged();
    };
    this.sessions.on("program_status_change", handleProgramStatusChange);
    this.mirrorRuntime.on("program_status_change", handleProgramStatusChange);
    // A durable child gets its Session when its parent spawns it, not through an API route.
    this.sessions.on("session_created", (session: Session) =>
      this.appEventStreamMux.emitSessionCreated(this.models.ensureSessionContextWindow(session)),
    );
    this.mirrorRuntime.on("session_event", handleSessionEvent);
    // A terminal Pi that mirrors from an unregistered folder creates its workspace.
    this.mirrorRuntime.on("workspaces_changed", () =>
      this.appEventStreamMux.emitWorkspacesChanged(),
    );

    // Initialize search index (SQLite FTS5)
    try {
      this.searchIndex = new SearchIndex(config.dataDir, (id) => this.storage.getSession(id));
      this.searchIndex.durableSource = this.sessions.durableAccess.durableSearchSource();
      this.sessions.searchIndex = this.searchIndex;
      this.mirrorRuntime.searchIndex = this.searchIndex;
    } catch (err) {
      log.error("server.search_index_init.failed", {
        error: safeErrorMessage(err),
      });
    }

    this.scheduleRunner = new AgentScheduleRunner({
      storage: this.storage,
      sessions: this.sessions,
      ensureSessionContextWindow: (session) => this.models.ensureSessionContextWindow(session),
      appEvents: this.appEventStreamMux,
      metrics: this.opsMetrics,
      dispatchPaused: () => this.drain.isDraining,
      schedulesOn: () => featureOn(this.storage.getConfig(), "schedules"),
    });

    this.localApiSocket = localApiSocketPath(dataDir);
    this.localApiServer = createServer((req, res) => {
      markLocalRequest(req);
      void this.handleHttp(req, res, "http");
    });

    this.wss = new WebSocketServer({
      noServer: true,
      maxPayload: WS_MAX_PAYLOAD_BYTES,
      perMessageDeflate: {
        zlibDeflateOptions: { level: 1 }, // fast compression (speed > ratio)
        threshold: 1024, // only compress messages >= 1KB
      },
    });
    this.localWss = new WebSocketServer({ noServer: true, maxPayload: WS_MAX_PAYLOAD_BYTES });

    this.transportScheme = tlsSchemeForConfig(config);
  }

  /** One factory for every network listener: they share the handlers and the certificate. */
  private createTransport(tls: ResolvedTlsConfig): {
    createServer: () => TransportServer;
    scheme: "http" | "https";
    certPath?: string;
  } {
    if (!tls.enabled) {
      return {
        createServer: () => createServer((req, res) => void this.handleHttp(req, res, "http")),
        scheme: "http",
      };
    }

    if (!tls.certPath || !tls.keyPath) {
      throw new Error(`TLS mode "${tls.mode}" requires certPath and keyPath`);
    }

    const cert = readFileSync(tls.certPath, "utf-8");
    const key = readFileSync(tls.keyPath, "utf-8");

    // Note: `ca` is intentionally NOT passed to createHttpsServer.
    // We don't use mutual TLS (client certificates) — auth is bearer tokens.
    // Passing `ca` here causes Bun's node:https compat layer to demand client
    // certs (oven-sh/bun#16254), breaking HTTPS for all clients.
    return {
      createServer: () =>
        createHttpsServer({ cert, key }, (req, res) => void this.handleHttp(req, res, "https")),
      scheme: "https",
      certPath: tls.certPath,
    };
  }

  // ─── Start / Stop ───

  private async refreshModelCatalog(options?: { force?: boolean }): Promise<void> {
    // The common GET /models path fingerprints and skips. A source change awaits
    // one reload so the picker does not return a stale extension catalog.
    // models.refresh() stays stale-while-revalidate after that.
    await this.extensionProviderCatalog.sync({ force: options?.force === true });
    await this.models.refresh();
  }

  private async initializeModelServices(): Promise<void> {
    const agentDir = getAgentDir();
    this.modelRuntime = await ModelRuntime.create({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });
    await registerE2EFauxProvider(this.modelRuntime);
    this.modelRegistry = new ModelRegistry(this.modelRuntime);
    this.models = new ModelCatalog(
      this.modelRegistry,
      this.storage,
      () => SettingsManager.create(process.cwd(), agentDir).getEnabledModels(),
      () => defaultModelRefFromGlobalSettings(SettingsManager.create(process.cwd(), agentDir)),
    );

    // Discover custom provider extensions (e.g. kiro/antigravity) and register
    // their providers on the server-wide model runtime so their models reach the
    // /models picker. Later GET /models calls resync when global sources change;
    // extension enable/disable force-resyncs. Failures are logged, never fatal.
    this.extensionProviderCatalog = new ExtensionProviderCatalog(this.modelRuntime, {
      cwd: process.cwd(),
      agentDir,
      onProvidersChanged: () => this.providerQuotas.invalidate(),
    });
    try {
      await this.extensionProviderCatalog.sync();
    } catch (error) {
      log.warn("models.extension_discovery_failed", {
        error: error instanceof Error ? error.message : String(error),
      });
    }
    // Same object the catalog just registered. Later enable/disable resyncs stay visible
    // to durable streams; a second ModelRuntime would keep Pi's built-in Anthropic provider.
    await this.sessions.bindDurableModels(this.modelRuntime);
    this.mcp = new McpService({ agentDir, listWorkspaces: () => this.storage.listWorkspaces() });
    // Saved Agents written before capabilities were introduced are rewritten once, from what is
    // stored now: the extension catalog, the plugins' tools, and each scope's MCP servers. It
    // needs those three, which is why it runs here and not when the store opened.
    if (this.storage.getAgentDefinitionStore().hasV1Definitions()) {
      try {
        const { extensions } = await this.serverResources.listExtensions({ plugins: true });
        const { migrated, notes, backupPath } = this.storage.migrateAgentDefinitions(
          await buildAgentMigrationCatalogs({
            extensions,
            workspaces: this.storage.listWorkspaces(),
            agentDir,
            dataDir: this.storage.getDataDir(),
          }),
        );
        // Every row's notes say what was dropped and why: the owner reads the golden file, and
        // this is the same reasoning, per Agent, in the server's own log.
        for (const entry of notes) {
          log.info("agents.migrated_row", { agentId: entry.id, notes: entry.notes });
        }
        log.info("agents.migrated_to_capabilities", { migrated, backupPath });
      } catch (error) {
        log.warn("agents.migration_failed", {
          error: error instanceof Error ? error.message : String(error),
        });
      }
    }
    // Agents that still state a coding tier are rewritten once into the Pi tools each can use now:
    // the live Pi Tools selection, read once, without the write and discovery tools for an Agent
    // that cannot edit files. Every row that changed is logged at warn: it is a stored change the
    // owner may want to see, and the backup is what undoes it.
    if (this.storage.getAgentDefinitionStore().hasCodingTierDefinitions()) {
      try {
        const { migrated, notes, backupPath } = this.storage.migrateAgentToolSelections(
          resolvedPiDefaultTools(agentDir),
        );
        for (const entry of notes) {
          log.warn("agents.migrated_tools_row", { agentId: entry.id, notes: entry.notes });
        }
        log.info("agents.migrated_to_pi_tools", { migrated, backupPath });
      } catch (error) {
        log.warn("agents.tools_migration_failed", {
          error: error instanceof Error ? error.message : String(error),
        });
      }
    }
    // A bare Agent became plain Pi: what omission gave each stored Agent (its switches on, every
    // plugin that is on, every MCP server) is written in once, from what is installed now, so no
    // saved Agent changes. A failure is retried at the next start, and so
    // is a start whose plugins could not be listed (what an Agent had would be missing) or whose
    // older Agent rewrites are still pending (their rows would be skipped, then read as minimal).
    const store = this.storage.getAgentDefinitionStore();
    if (
      this.storage.agentCapabilityDefaultsPending &&
      !store.hasV1Definitions() &&
      !store.hasCodingTierDefinitions()
    ) {
      try {
        const { extensions, pluginsUnavailable } = await this.serverResources.listExtensions({
          plugins: true,
        });
        if (pluginsUnavailable !== undefined)
          throw new Error(`plugins could not be listed: ${pluginsUnavailable}`);
        const catalogs = await buildAgentMigrationCatalogs({
          extensions,
          workspaces: this.storage.listWorkspaces(),
          agentDir,
          dataDir: this.storage.getDataDir(),
        });
        const { migrated, notes, backupPath } = this.storage.migrateAgentCapabilityDefaults(
          agentCapabilityDefaults(extensions, [
            ...catalogs.userMcpServers,
            ...[...catalogs.workspaceMcpServers.values()].flat(),
          ]),
        );
        for (const entry of notes) {
          log.warn("agents.migrated_defaults_row", { agentId: entry.id, notes: entry.notes });
        }
        log.info("agents.migrated_to_minimal_defaults", { migrated, backupPath });
      } catch (error) {
        log.warn("agents.minimal_defaults_migration_failed", {
          error: error instanceof Error ? error.message : String(error),
        });
      }
    }
    this.providerAuth = new ProviderAuthManager({
      modelRuntime: this.modelRuntime,
      // Same global-settings id the Pi CLI uses, so both share one ChatGPT agent host.
      getDeviceId: () => SettingsManager.create(process.cwd(), agentDir).getOrCreateDeviceId(),
      getKnownApiKeyProviderIds: () => {
        const knownApiKeyProviders = new Set<string>([
          "anthropic",
          "openai",
          "google",
          "deepseek",
          "mistral",
          "groq",
          "xai",
          "openrouter",
          "zai",
        ]);
        const oauthOnlyProviders = new Set<string>([
          "openai-codex",
          "github-copilot",
          "google-gemini-cli",
          "google-antigravity",
        ]);

        for (const model of this.modelRegistry.getAll()) {
          if (!oauthOnlyProviders.has(model.provider)) {
            knownApiKeyProviders.add(model.provider);
          }
        }

        return [...knownApiKeyProviders];
      },
      onCredentialsChanged: () => {
        this.providerQuotas.invalidate();
        return this.models.refresh();
      },
    });

    // Durable extensions (auto-name) name their own Session through this. Pi's session_info entry
    // is the source of truth for a classic session; Oppi's Session.name is its projection.
    this.sessions.sessionNaming = {
      name: (sessionId) => this.storage.getSession(sessionId)?.name,
      setName: async (sessionId, name) => {
        await this.sessions.runCommand(sessionId, { type: "set_session_name", name });
        const active = this.sessions.getActiveSession(sessionId);
        if (active) {
          active.name = name;
          this.storage.saveSession(active);
        }
        this.appEventStreamMux.emitSessionSummaryById(sessionId);
      },
    };

    // Model/auth routes depend on the asynchronous Pi ModelRuntime.
    this.routes = new RouteHandler({
      storage: this.storage,
      sessions: this.sessions,
      sessionRuntimes: this.sessionRuntimes,
      skillRegistry: this.skillRegistry,
      serverResources: this.serverResources,
      providerAuth: this.providerAuth,
      mcp: this.mcp,
      ensureSessionContextWindow: (session) => this.models.ensureSessionContextWindow(session),
      resolveWorkspaceForSession: (session) => this.resolveWorkspaceForSession(session),
      refreshModelCatalog: (options) => this.refreshModelCatalog(options),
      getModelCatalog: () => this.models.getAll(),
      getProviderQuotasStatus: () => this.providerQuotas.status(),
      getProviderAuth: async (providerId) => this.modelRuntime?.getAuth(providerId),
      voiceBackendHealth: this.voiceBackendHealth,
      searchIndex: this.searchIndex ?? undefined,
      appEvents: this.appEventStreamMux,
      featuresChanged: () => {
        this.appEventStreamMux.emitFeaturesChanged();
        this.screensStreamMux.featuresChanged();
        void this.liveStreams.sync();
        // A tick now sees the Schedules switch flip at the moment it flipped.
        void this.scheduleRunner.runOnce();
      },
      serverStartedAt: Date.now(),
      serverVersion: Server.VERSION,
      networkListener: () => ({ port: this.port, listening: this.remoteAvailable }),
      piVersion: Server.readEmbeddedPiAgentVersion(),
      piCliVersion: optionalPiCliVersion(Server.readPiCliVersion(this.piExecutable)),
      serverUpdate: this.serverUpdate,
      serverRestart: this.drain,
      liveStreams: this.liveStreams,
      onDeviceRevoked: (deviceId) => this.closeConnectionsForDevice(deviceId),
      endLiveActivityCard: (deviceId) =>
        this.liveActivityNotifier.endCardOf(deviceId, LIVE_ACTIVITY_REVOKE_END_MS),
      dropSessionStreams: (sessionId) => this.boundSessionStreamMux.dropSessionStreams(sessionId),
      push: {
        sender: this.push,
        serverPublicKey: this.identityPublicKey,
        serverFingerprint: this.identityFingerprint,
      },
      pairing: this.pairing,
      onOwnerTokenRotated: () => this.closeAllDeviceConnections(),
      endSessionVoiceCalls: async (sessionId) => {
        for (const connectionId of this.voiceCallController.removeSessionCalls(sessionId)) {
          await this.voiceMediaCoordinator.detach(connectionId);
        }
      },
      stopWorkspaceVm: (workspaceId) => SdkBackend.stopWorkspaceVm(workspaceId),
      metrics: this.opsMetrics,
      serverMetrics: {
        telemetryDir: join(this.storage.getDataDir(), "diagnostics", "telemetry"),
        intervalMs: intervalFromEnv(),
        isEnabled: () => this.serverMetricsEnabled,
        settings: () => readConfigSetting(this.storage.getConfig(), "serverMetrics"),
        apply: (patch, baseRevision) => {
          const result = applySetting(this.storage, "serverMetrics", patch, baseRevision);
          if (!result.ok) return result;
          this.serverMetricsEnabled = result.current.enabled;
          if (result.current.enabled) {
            this.resourceSampler.start();
          } else {
            this.resourceSampler.stop();
            this.telemetryWriter.prune("server");
          }
          return result;
        },
        latestSample: () => this.resourceSampler.latestSample,
      },
    });
  }

  async start(): Promise<void> {
    // A request left by a stop that never reached a running server must not end this run's cards.
    clearServerStopRequest(this.storage.getDataDir());
    const config = this.storage.getConfig();
    const invalidTls = this.storage.describeInvalidTlsConfig();
    // An invalid on-disk TLS block cannot opt into plaintext, even via a proxy.
    if (invalidTls && !bindsLoopbackOnly(config)) {
      throw new Error(invalidTls);
    }
    const startupSecurityError = validateStartupSecurityConfig(config);
    if (startupSecurityError) {
      throw new Error(startupSecurityError);
    }
    for (const warning of formatStartupSecurityWarnings(config)) {
      log.warn("startup.security.warning", { warning });
    }

    await this.sessions.expectDurableModelRuntime();
    await this.initializeModelServices();

    // Prime model catalog so first picker open is fast.
    await this.models.refresh();

    // The old npm/Pi self-updater left this cache behind after Sparkle took over.
    // Delete it so a stale version cannot be mistaken for live status.
    if (removeRetiredRuntimeStatusFile(this.storage.getDataDir())) {
      log.info("startup.removed_retired_runtime_status", {
        file: RETIRED_RUNTIME_STATUS_FILENAME,
      });
    }

    this.serverUpdate.start();

    const finishStartup = async (): Promise<void> => {
      if (this.remoteAvailable) {
        try {
          this.startBonjourAdvertisement();
        } catch (err: unknown) {
          log.warn("bonjour.advertisement_disabled", { error: safeErrorMessage(err) });
        }
      }

      // Expire event files (and pre-v2 files) left by an earlier run, sampling or not.
      this.telemetryWriter.prune("server");
      this.telemetryWriter.prune("app");
      if (this.serverMetricsEnabled) {
        this.resourceSampler.start();
      }
      this.opsMetrics.start();
      this.startUploadGcLoop();
      this.scheduleRunner.start();
      this.liveActivityNotifier.start();
      void this.liveStreams.sync();
      this.resumeSessionsAfterRestartInBackground();
      // One-shot probes so the first /server/info rarely reads `checking`; no timer.
      void this.voiceBackendHealth.refresh();

      // Background: warm the search index without monopolizing the event loop.
      if (this.searchIndex) {
        const idx = this.searchIndex;
        setImmediate(() => {
          try {
            const sessions = this.storage.listSessions();
            void idx.startBackgroundSync(sessions).catch((err: unknown) => {
              log.error("server.search_index_sync.failed", {
                error: safeErrorMessage(err),
              });
            });
          } catch (err: unknown) {
            log.error("server.search_index_sync.failed", {
              error: safeErrorMessage(err),
            });
          }
        });
      }
    };

    this.localApiBinding = await listenOnLocalApiSocket(this.localApiServer, this.localApiSocket);
    log.info("server.local_api_listening", { socketPath: this.localApiSocket });
    // Only the process holding the local API lock owns this data directory.
    // Healing earlier let a second server that then failed the lock mark the
    // live server's sessions stopped. This runs before any request is served.
    queueOrphanedSessionsForRestart(this.storage);
    await this.sessions.resumeDurableSessions();
    // Heal stale persisted contextWindow fallbacks: it saves sessions, so it waits for ownership.
    this.models.healPersistedSessionContextWindows();
    this.localApiServer.on("upgrade", (req, socket, head) => {
      this.handleLocalUpgrade(req, socket, head);
    });
    // Before the network listener exists, so no network request is served without it.
    await this.authModule.load();

    try {
      try {
        const tls = await prepareTlsForServerOffMainThread(
          { tls: config.tls },
          this.storage.getDataDir(),
          { additionalHosts: config.host ? [config.host] : [] },
        );
        const transport = this.createTransport(tls);
        this.transportScheme = transport.scheme;
        this.transportCertPath = transport.certPath;
        this.networkListeners = new NetworkListeners({
          scheme: transport.scheme,
          createServer: transport.createServer,
          onUpgrade: (req, socket, head) => this.handleUpgrade(req, socket, head),
          tailscaleAddresses: tailscaleSelfAddresses,
        });
      } catch (error: unknown) {
        if (!(error instanceof TailscaleRemoteUnavailableError)) throw error;
        this.remoteTransportError = safeErrorMessage(error);
      }

      if (this.networkListeners) {
        await this.networkListeners.listen(config.host, config.port);
      } else {
        log.warn("server.remote_listener_unavailable", {
          mode: config.tls?.mode ?? "disabled",
          error: this.remoteTransportError ?? "remote transport unavailable",
        });
      }

      await finishStartup();
    } catch (error: unknown) {
      await this.networkListeners?.close().catch(() => {});
      await closeListeningServer(this.localApiServer).catch(() => {});
      this.releaseLocalApiBinding();
      throw error;
    }
  }

  /** Actual listening port (may differ from config when config.port is 0). */
  get port(): number {
    return this.networkListeners?.port ?? this.storage.getConfig().port;
  }

  get scheme(): "http" | "https" {
    return this.transportScheme;
  }

  get socketPath(): string {
    return this.localApiSocket;
  }

  /** Whether any network listener is up (loopback counts; the Unix socket does not). */
  get remoteAvailable(): boolean {
    return this.networkListeners?.listening === true;
  }

  /** Addresses with a network listener, for the startup banner. */
  get listenerAddresses(): string[] {
    return this.networkListeners?.addresses ?? [];
  }

  async stop(): Promise<void> {
    this.drain.dispose();
    this.stopUploadGcLoop();
    this.voiceCallController.dispose();
    this.pairing.dispose();
    // A phone's card would show stale counts for hours once this server is gone. Only a stop
    // the person asked for (`oppi server stop`/`uninstall`, Ctrl-C) ends it. Any other SIGTERM,
    // the in-app update and a crash restart look alike, and a restarted server reads the saved
    // card and updates it, so a restart keeps the card.
    if (consumeServerStopRequest(this.storage.getDataDir())) {
      await this.liveActivityNotifier.endLiveCards(LIVE_ACTIVITY_STOP_END_MS);
    }
    this.liveActivityNotifier.stop();
    this.sessionPushNotifier.stop();
    await this.scheduleRunner.stop();
    await this.serverUpdate.stop();
    // Before the telemetry flush: stopping ends each live publish, which records its event.
    await this.liveStreams.stop();
    this.opsMetrics.stop();
    this.resourceSampler.stop();
    this.stopBonjourAdvertisement();
    this.skillRegistry.stopWatching();

    let shutdownError: unknown;
    try {
      // Let a start already in flight register so stopAll() sees it, and start
      // no more. Bounded: a stalled start or hook must not block shutdown.
      if (this.restartResume) {
        this.restartResume.cancelled = true;
        let timer: NodeJS.Timeout | undefined;
        const settled = await Promise.race([
          this.restartResume.done.then(() => true),
          new Promise<false>((resolve) => {
            timer = setTimeout(() => resolve(false), RESTART_RESUME_DRAIN_MS);
          }),
        ]);
        clearTimeout(timer);
        if (!settled) log.warn("session_restart.drain_timeout", { ms: RESTART_RESUME_DRAIN_MS });
      }
      await this.heldDelivery.stop();
      try {
        recordLiveSessionsForRestart(
          this.storage,
          this.liveSessions(),
          this.sessions.restartHold.sessionIdsLosingWork(),
        );
      } catch (error: unknown) {
        // Losing the resume record must not keep sessions running past shutdown.
        log.error("session_restart.record_failed", { error: safeErrorMessage(error) });
      }
      await this.sessions.close();
      await SdkBackend.stopAllWorkspaceVms();
      this.searchIndex?.close();
      await this.closeWebSocketServer();
    } catch (error: unknown) {
      shutdownError = error;
    } finally {
      // A throw above skips closeWebSocketServer; these timers must not keep a
      // stopped Server alive after an update restore replaces it. The cleanup and the
      // GC wait come before mcp.dispose(), whose rejection would skip them.
      this.socketAccess.clear();
      await this.uploadGcInFlight;
      await this.extensionProviderCatalog?.dispose();
      await this.settleModelWrites();
      await this.mcp?.dispose();
    }

    const closeResults = await Promise.allSettled([
      this.networkListeners?.close(),
      closeListeningServer(this.localApiServer),
    ]);
    this.releaseLocalApiBinding();

    if (shutdownError) throw shutdownError;
    const closeFailure = closeResults.find(
      (result): result is PromiseRejectedResult => result.status === "rejected",
    );
    if (closeFailure) throw closeFailure.reason;
  }

  /**
   * Start leaves a catalog refresh running, and Pi's refresh reads `auth.json` under a lock that
   * creates it and writes `models-store.json`. Wait for it, and for credential writes such as a
   * rotated OAuth token, so nothing lands in the agent directory after stop. Bounded: a refresh
   * stuck on the network must not hold shutdown.
   */
  private async settleModelWrites(): Promise<void> {
    let timer: NodeJS.Timeout | undefined;
    const settled = await Promise.race([
      Promise.all([this.models?.settled(), this.modelRuntime?.settleCredentialWrites()]).then(
        () => true,
        () => true,
      ),
      new Promise<false>((resolve) => {
        timer = setTimeout(() => resolve(false), MODEL_WRITES_DRAIN_MS);
      }),
    ]);
    clearTimeout(timer);
    if (!settled) log.warn("models.shutdown_drain_timeout", { ms: MODEL_WRITES_DRAIN_MS });
  }

  private releaseLocalApiBinding(): void {
    this.localApiBinding?.release();
    this.localApiBinding = undefined;
  }

  private uploadGcIntervalMs(config: UploadStoreConfigResolved): number {
    const ttlFloor = Math.min(config.unusedTtlMs, config.retainedTtlMs);
    return Math.max(
      MIN_UPLOAD_GC_INTERVAL_MS,
      Math.min(MAX_UPLOAD_GC_INTERVAL_MS, Math.max(1, Math.floor(ttlFloor / 2))),
    );
  }

  private startUploadGcLoop(): void {
    const config = resolveUploadStoreConfig(this.storage.getConfig());
    const pass = async (): Promise<void> => {
      try {
        const result = await garbageCollectUploadStore(
          resolveUploadStoreConfig(this.storage.getConfig()),
        );
        if (result.removedRecords || result.removedTmpFiles || result.removedBlobs) {
          log.info("upload_store.gc.completed", {
            removedRecords: result.removedRecords,
            removedTmpFiles: result.removedTmpFiles,
            removedBlobs: result.removedBlobs,
          });
        }
      } catch (err: unknown) {
        log.warn("upload_store.gc.failed", {
          error: safeErrorMessage(err),
        });
      }
    };
    // One pass at a time, tracked: a pass creates the store's directories, so one that
    // outlived stop() would write into a data directory the owner is already removing.
    const run = (): void => {
      if (this.uploadGcInFlight) return;
      const inFlight = pass().finally(() => {
        if (this.uploadGcInFlight === inFlight) this.uploadGcInFlight = undefined;
      });
      this.uploadGcInFlight = inFlight;
    };

    run();
    this.uploadGcTimer = setInterval(run, this.uploadGcIntervalMs(config));
    this.uploadGcTimer.unref?.();
  }

  private stopUploadGcLoop(): void {
    if (!this.uploadGcTimer) {
      return;
    }
    clearInterval(this.uploadGcTimer);
    this.uploadGcTimer = null;
  }

  private startBonjourAdvertisement(): void {
    if (!isBonjourEnabled()) {
      return;
    }

    if (!isDnsSdAvailable()) {
      log.warn("bonjour.skipped", {
        reason: "dns_sd_unavailable",
      });
      return;
    }

    const config = this.storage.getConfig();
    // Bonjour advertises a local-network address, which only an explicit host serves.
    if (config.host === undefined) {
      log.info("bonjour.skipped", { reason: "no_lan_listener" });
      return;
    }
    const normalizedBindHost = normalizeBindHost(config.host);
    if (isLoopbackHostname(normalizedBindHost)) {
      log.warn("bonjour.skipped", {
        reason: "loopback_bind_host",
        host: config.host,
      });
      return;
    }

    const lanHost = resolveBonjourLanHost(config.host);
    if (!lanHost) {
      log.warn("bonjour.skipped", {
        reason: "no_lan_ipv4",
      });
      return;
    }

    const serviceName = buildBonjourServiceName(this.identityFingerprint);

    const tlsCertFingerprint = this.transportCertPath
      ? readCertificateFingerprint(this.transportCertPath)
      : undefined;

    const txt = buildBonjourTxtRecord({
      serverFingerprint: this.identityFingerprint,
      tlsCertFingerprint,
      lanHost,
      port: this.port,
    });

    if (!this.bonjourAdvertiser) {
      this.bonjourAdvertiser = new BonjourAdvertiser(new DnsSdBonjourPublisher());
    }

    this.bonjourAdvertiser.start({
      serviceType: OPPI_BONJOUR_SERVICE_TYPE,
      serviceName,
      port: this.port,
      txt,
    });

    log.info("bonjour.advertising", {
      serviceName,
      host: lanHost,
      port: this.port,
    });
  }

  private stopBonjourAdvertisement(): void {
    this.bonjourAdvertiser?.stop();
    this.bonjourAdvertiser = null;
  }

  // ─── Restart Resume ───

  private liveSessions(): Session[] {
    const sessions: Session[] = [];
    for (const id of this.sessionRuntimes.getActiveSessionIds()) {
      const session = this.sessionRuntimes.getActiveSession(id);
      if (session) sessions.push(session);
    }
    return sessions;
  }

  private restartLifecycle(): SessionLifecycleService {
    return new SessionLifecycleService({
      storage: this.storage,
      sessions: this.sessions,
      sessionRuntimes: this.sessionRuntimes,
      ensureSessionContextWindow: (session) => this.models.ensureSessionContextWindow(session),
      deleteSearchIndexSession: (sessionId) => this.searchIndex?.deleteSession(sessionId),
    });
  }

  private resumeSessionsAfterRestartInBackground(): void {
    const lifecycle = this.restartLifecycle();
    const state = { cancelled: false, done: Promise.resolve() };
    state.done = resumeSessionsAfterRestart({
      storage: this.storage,
      lifecycle,
      sendPrompt: (sessionId, text) => this.sessions.sendPrompt(sessionId, text),
      sendFollowUp: (sessionId, text) => this.sessions.sendFollowUp(sessionId, text),
      reportsLostWork: (sessionId) => this.sessions.restartHold.reportsLostWork(sessionId),
      cancelled: () => state.cancelled,
    }).then(
      () => {
        if (!state.cancelled) this.heldDelivery.start(lifecycle);
      },
      (err: unknown) => {
        log.error("session_restart.resume_crashed", { error: safeErrorMessage(err) });
      },
    );
    this.restartResume = state;
  }

  // ─── Dictation ───

  private createDictationManager(): DictationManager | undefined {
    if (!this.dictationConfig || !isDictationStreamEnabled(this.dictationConfig)) {
      return undefined;
    }
    return new DictationManager(
      createSttProvider(this.dictationConfig, {
        getAuth: async (providerId) => this.modelRuntime?.getAuth(providerId),
      }),
      this.opsMetrics,
    );
  }

  /** Built per call from the voice settings on disk, so a call picks up changes without a restart. */
  private createLiveVoiceMediaAdapter(callId: string, sessionId: string): VoiceMediaAdapter {
    const { asr, tts } = this.storage.readVoiceConfig();
    const endpoint = asr?.sttEndpoint?.trim() || undefined;
    const getAuth: SttGetAuth = async (providerId) => this.modelRuntime?.getAuth(providerId);
    return selectLiveVoiceMediaAdapter({
      callId,
      liveVoiceBackend: asr?.liveVoiceBackend,
      // Listens on Yuwp's realtime transcription socket; its VAD ends the turns.
      createTranscription: endpoint
        ? () =>
            new RealtimeTranscriptionClient({
              url: realtimeTranscriptionUrl(endpoint),
              silenceDurationMs: LIVE_VOICE_TURN_SILENCE_MS,
              vocabulary: this.liveVoiceVocabulary(callId, sessionId),
            })
        : undefined,
      // Local calls speak like read aloud: same engine, same voice.
      tts:
        tts && isSpeechEnabled(tts)
          ? new ReadAloudLiveVoiceTts(tts, { getAuth, observer: this.voiceBackendHealth })
          : undefined,
      // Same xAI credential path as Grok dictation and read aloud: sign-in first, then API key.
      createGrokVoice: () =>
        new GrokVoiceMediaAdapter({
          voice: grokVoiceFromTts(tts),
          resolveApiKey: () => resolveSttBearerToken("xai", { getAuth }),
        }),
      // The OpenRouter credential models use; this server detects the pauses that end turns.
      createOpenRouterVoice: () => {
        const resolveApiKey = (): Promise<string | undefined> =>
          resolveSttBearerToken("openrouter", { getAuth });
        return new TranscriptionVoiceMediaAdapter(
          new OpenRouterLiveTranscription({
            resolveApiKey,
            silenceDurationMs: LIVE_VOICE_TURN_SILENCE_MS,
          }),
          { tts: new OpenRouterLiveVoiceTts({ resolveApiKey }), callId },
        );
      },
    });
  }

  /**
   * The Dictation Dictionary phrases for a call's session (its workspace's, then global), read
   * per call like the voice settings. A damaged dictionary costs the hints, never the call.
   */
  private liveVoiceVocabulary(callId: string, sessionId: string): string[] {
    try {
      const workspaceId = this.storage.getSession(sessionId)?.workspaceId;
      return new DictationDictionaryStore(this.storage.getDataDir()).selected(workspaceId);
    } catch (err) {
      log.warn("voice_media.vocabulary_unavailable", { callId, error: safeErrorMessage(err) });
      return [];
    }
  }

  private trackConnection(ws: WebSocket): void {
    this.connections.add(ws);
  }

  private untrackConnection(ws: WebSocket): void {
    this.connections.delete(ws);
  }

  private closeActiveConnections(code: number, reason: string): void {
    for (const ws of this.connections) {
      if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CLOSING) {
        ws.close(code, reason);
      }
    }
  }

  /**
   * A device holding an app-event or focused session stream sees state changes itself, so
   * Needs you pushes and the Live Activity skip it. Owner (local socket) streams belong to no device and never
   * silence anyone's pushes.
   */
  private notePresenceSocket(ws: WebSocket): void {
    const principal = this.socketPrincipals.get(ws);
    if (principal?.kind !== "device") return;
    const wasPresent = this.isDevicePresent(principal.deviceId);
    const deviceId = principal.deviceId;
    if (!this.presenceSocketDevices.has(ws)) {
      const heard = (): void => {
        this.presenceHeardAt.set(deviceId, Date.now());
      };
      heard();
      ws.on("ping", heard);
      ws.on("pong", heard);
      ws.on("message", heard);
    }
    this.presenceSocketDevices.set(ws, principal.deviceId);
    if (!wasPresent) this.liveActivityNotifier.presenceChanged(principal.deviceId);
  }

  /**
   * `closeCode` is the WebSocket close code. 1006 (no close frame: the ping timeout
   * terminates the socket, or the network broke) is a drop; 1000, 1001 and 1005 (no status) are
   * the app closing the stream. While it runs in the background the app posts its own alert for
   * the dialogs it shows as an ask but not for an `editor`, so the notifier decides per pending
   * dialog method what each kind of leave pushes.
   */
  private forgetPresenceSocket(ws: WebSocket, closeCode: number): void {
    const deviceId = this.presenceSocketDevices.get(ws);
    if (!this.presenceSocketDevices.delete(ws) || deviceId === undefined) return;
    if (this.isDevicePresent(deviceId)) return;
    const heardAt = this.presenceHeardAt.get(deviceId) ?? Date.now();
    this.presenceHeardAt.delete(deviceId);
    this.liveActivityNotifier.presenceChanged(deviceId);
    this.sessionPushNotifier.deviceLeft(deviceId, { heardAt, dropped: closeCode === 1006 });
  }

  private isDevicePresent(deviceId: string): boolean {
    for (const presentDeviceId of this.presenceSocketDevices.values()) {
      if (presentDeviceId === deviceId) return true;
    }
    return false;
  }

  private closeConnectionsForDevice(deviceId: string): void {
    for (const [ws, principal] of this.socketPrincipals) {
      if (principal.kind === "device" && principal.deviceId === deviceId) {
        ws.close(1008, "Device revoked");
      }
    }
  }

  private closeAllDeviceConnections(): void {
    for (const [ws, principal] of this.socketPrincipals) {
      if (principal.kind === "device") ws.close(1008, "Owner credentials rotated");
    }
  }

  /** Past the socket's access deadline: close it, or return when to look again (a hold). */
  private closeSocketForAccessExpiry(ws: WebSocket): number | undefined {
    if (ws.readyState !== WebSocket.OPEN && ws.readyState !== WebSocket.CONNECTING) {
      return undefined;
    }
    if (this.dictationStreamMux.isRecording(ws)) {
      this.dictationStreamMux.markAuthExpired(ws);
      return undefined;
    }
    // Like a recording dictation socket, a socket that is the live controller of
    // a Live Voice call closes when the call ends instead (a reconnect would
    // restart the call's voice backend). It cannot start or attach another call.
    // Revoking the device or rotating owner credentials still closes it at once.
    const connectionId = this.boundSessionStreamMux.connectionIdFor(ws);
    if (connectionId && this.voiceCallController.holdPastAuthExpiry(connectionId)) {
      return LIVE_VOICE_EXPIRY_RECHECK_MS;
    }
    ws.close(WS_CLOSE_AUTH_EXPIRED, WS_CLOSE_REASON_AUTH_EXPIRED);
    return undefined;
  }

  private closeWebSocketServer(): Promise<void> {
    this.closeActiveConnections(WS_CLOSE_GOING_AWAY, "Server shutting down");
    this.socketAccess.clear();
    const closeLocal = new Promise<void>((resolve) => {
      const timer = setTimeout(() => {
        for (const ws of this.localWss.clients) ws.terminate();
      }, WS_SHUTDOWN_GRACE_MS);
      this.localWss.close(() => {
        clearTimeout(timer);
        resolve();
      });
    });
    const closeNetwork = new Promise<void>((resolve, reject) => {
      const forceCloseTimer = setTimeout(() => {
        for (const ws of this.wss.clients) ws.terminate();
      }, WS_SHUTDOWN_GRACE_MS);
      this.wss.close((error) => {
        clearTimeout(forceCloseTimer);
        if (error) reject(error);
        else resolve();
      });
    });
    return Promise.all([closeLocal, closeNetwork]).then(() => undefined);
  }

  private async ensureSkillsInitialized(): Promise<void> {
    if (this.skillsInitialized) return;

    await this.skillRegistry.resolvePackageSkills();
    this.skillRegistry.scan();
    this.skillRegistry.watch();
    this.skillsInitialized = true;
  }

  /**
   * Oppi's own plugins and their tools, for every Agent's exclusions of the ones it does not name:
   * read from the catalog once per minute. A failed read with nothing cached answers `null`, and the
   * compiler refuses a read-only Agent's launch rather than hand it tools the Agent never named.
   */
  private readonly builtinPluginFacts = createBuiltinPluginFactsReader(
    async () => {
      const { extensions } = await this.serverResources.listExtensions({ plugins: true });
      return extensions
        .filter((row) => row.source === "built-in" && (row.plugin?.tools.length ?? 0) > 0)
        .map((row) => ({
          name: row.name,
          ...(row.plugin?.extension ? { extension: row.plugin.extension } : {}),
          tools: [...(row.plugin?.tools ?? [])],
        }));
    },
    {
      onError: (error: unknown) => {
        log.warn("agents.builtin_plugin_facts_failed", {
          error: error instanceof Error ? error.message : String(error),
        });
      },
    },
  );

  private async resolveSkillPaths(skillNames: string[]): Promise<string[]> {
    await this.ensureSkillsInitialized();
    const paths: string[] = [];
    const newlyMissingSkills: string[] = [];
    for (const name of skillNames) {
      const skillPath = this.skillRegistry.getPath(name);
      if (skillPath) {
        paths.push(skillPath);
        continue;
      }
      if (!this.reportedMissingWorkspaceSkills.has(name)) {
        this.reportedMissingWorkspaceSkills.add(name);
        newlyMissingSkills.push(name);
      }
    }
    if (newlyMissingSkills.length > 0) {
      log.warn("skills.workspace_skills_not_found", {
        count: newlyMissingSkills.length,
        skills: newlyMissingSkills,
      });
    }
    return paths;
  }

  // ─── Auth ───

  private isOwnerBearer(req: IncomingMessage): boolean {
    const auth = req.headers.authorization;
    if (typeof auth !== "string" || !auth.startsWith("Bearer ")) return false;
    const candidate = auth.slice(7);
    if (!candidate) return false;
    const owner = this.storage.getToken();
    return !!(owner && secureTokenEquals(owner, candidate));
  }

  private authenticate(
    req: IncomingMessage,
  ): { ok: true; principal: SocketPrincipal } | { ok: false; reason: string; deviceId?: string } {
    const auth = req.headers.authorization;
    if (!auth) return { ok: false, reason: "missing" };
    if (!auth.startsWith("Bearer ")) return { ok: false, reason: "malformed" };
    const candidate = auth.slice(7);
    if (!candidate) return { ok: false, reason: "malformed" };
    const owner = this.storage.getToken();
    if (owner && secureTokenEquals(owner, candidate)) {
      return isLocalRequest(req)
        ? { ok: true, principal: { kind: "owner" } }
        : { ok: false, reason: "owner_on_network" };
    }

    if (!isSecureNetworkRequest(req, trustConfigFromServerConfig(this.storage.getConfig()))) {
      return { ok: false, reason: "insecure" };
    }

    const access = this.storage.validateAccessToken(candidate);
    if (access.ok) {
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

  // ─── HTTP Router ───

  private async handleHttp(
    req: IncomingMessage,
    res: ServerResponse,
    _scheme: "http" | "https",
  ): Promise<void> {
    const startTime = Date.now();
    const url = parseHttpRequestTarget(req.url);
    if (!url) {
      this.error(res, 400, "Bad request");
      return;
    }
    const path = url.pathname;
    const method = req.method || "GET";

    res.setHeader("X-Oppi-Protocol", "2");

    // Record HTTP duration and body bytes when the response finishes. One
    // gating decision covers both. Routine health, stats, capability, session
    // poll, and telemetry upload routes are threshold-gated so they do not
    // dominate diagnostics volume while still surfacing slow/error cases.
    const response = observeHttpResponse(req, res, startTime);
    res.on("finish", () => {
      const durationMs = Date.now() - startTime;
      const pathPattern = normalizePathPattern(path);
      const event = httpRequestEvent({
        method,
        pathPattern,
        statusCode: res.statusCode,
        durationMs,
        responseBytes: response.bytes(),
        firstByteMs: response.firstByteMs(),
        streamed: response.streamed(),
      });
      if (event) this.opsMetrics.record("server.http_request", event.fields, event.tags);
      // Every request counts, so a route's request and error totals are real traffic.
      const count = httpRequestCountEvent({ method, pathPattern, statusCode: res.statusCode });
      this.opsMetrics.record("server.http_requests", count.fields, count.tags);
    });

    // The owner module's gate sees every network request, health and pairing included,
    // before any credential is read. The owner Unix socket skips it.
    if (!isLocalRequest(req)) {
      const gate = await this.authModule.gate({
        transport: "http",
        method,
        path,
        headers: req.headers,
        clientIp: this.clientIp(req),
      });
      if (!gate.allow) {
        this.error(res, gate.status, gate.error);
        return;
      }
    }

    if (path === "/health") {
      this.json(res, { ok: true, protocol: 2 });
      return;
    }

    // Pairing and device-auth bootstrap are supported only on the remote TLS
    // listener. Plain HTTP cannot enroll, challenge, or refresh
    // HTTPS/WSS device credentials.
    const isTailscalePairInvite = path === "/pair/tailscale" && method === "POST";
    if (isTailscalePairInvite && (isLocalRequest(req) || this.isOwnerBearer(req))) {
      this.error(res, 404, "Not found");
      return;
    }
    const isDeviceAuthBootstrap =
      (path === "/pair" && method === "POST") ||
      (path === "/pair/approval-status" && method === "POST") ||
      isTailscalePairInvite ||
      (path === "/auth/challenge" && method === "POST") ||
      (path === "/auth/refresh" && method === "POST");
    if (
      isDeviceAuthBootstrap &&
      !isSecureNetworkRequest(req, trustConfigFromServerConfig(this.storage.getConfig()))
    ) {
      this.error(res, 403, "HTTPS required");
      return;
    }
    if (isDeviceAuthBootstrap) {
      try {
        await this.routes.dispatch(method, path, url, req, res);
      } catch (err: unknown) {
        log.error("http.request.failed", {
          method,
          path,
          error: safeErrorMessage(err),
        });
        // The caller is not authenticated yet, and error text can name host paths and
        // config details. It stays in the log.
        this.error(res, 500, "Internal error");
      }
      return;
    }

    const authResult = this.authenticate(req);
    if (!authResult.ok) {
      log[unauthorizedAuthLogLevel({ transport: "http", path, reason: authResult.reason })](
        "auth.unauthorized",
        {
          transport: "http",
          method,
          path,
          authPresent: hasAuthHeader(req.headers.authorization),
          reason: authResult.reason,
          ...(authResult.deviceId ? { device: authResult.deviceId } : {}),
        },
      );
      this.error(res, 401, "Unauthorized");
      return;
    }

    await this.ensureSkillsInitialized();

    try {
      await this.routes.dispatch(method, path, url, req, res, authResult.principal);
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : "Internal error";
      log.error("http.request.failed", {
        method,
        path,
        error: safeErrorMessage(err),
      });
      this.error(res, 500, message);
    }
  }

  // ─── HTTP Utilities (kept for handleHttp shell) ───

  private json(res: ServerResponse, data: Record<string, unknown>, status = 200): void {
    res.writeHead(status, { "Content-Type": "application/json" });
    res.end(JSON.stringify(data));
  }

  private error(res: ServerResponse, status: number, message: string): void {
    res.writeHead(status, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ error: message } as ApiError));
  }

  private resolveWorkspaceForSession(session: Session): Workspace | undefined {
    return session.workspaceId ? this.storage.getWorkspace(session.workspaceId) : undefined;
  }

  // ─── WebSocket ───

  private handleLocalUpgrade(req: IncomingMessage, socket: Duplex, head: Buffer): void {
    markLocalRequest(req);
    const url = parseHttpRequestTarget(req.url);
    if (!url) {
      writeUpgradeErrorResponse(socket, "HTTP/1.1 400 Bad Request", {
        Connection: "close",
        "Content-Length": "0",
      });
      return;
    }
    if (url.pathname === "/mirror/v1/bridge") {
      this.localWss.handleUpgrade(req, socket, head, (ws) => {
        this.trackConnection(ws);
        ws.on("close", () => this.untrackConnection(ws));
        this.mirrorRuntime.handleBridgeWebSocket(ws);
      });
      return;
    }
    this.authenticateAndUpgrade(req, socket, head, url, this.localWss, "http");
  }

  private handleUpgrade(req: IncomingMessage, socket: Duplex, head: Buffer): void {
    const url = parseHttpRequestTarget(req.url);
    if (!url) {
      writeUpgradeErrorResponse(socket, "HTTP/1.1 400 Bad Request", {
        Connection: "close",
        "Content-Length": "0",
      });
      return;
    }
    // Node drops the HTTP socket's error listener before `upgrade`, and `ws` adds its own only
    // once it takes the socket. A client reset while the gate awaits must not crash the server.
    socket.on("error", () => socket.destroy());
    this.gateNetworkUpgrade(req, socket, head, url).catch((error: unknown) => {
      log.warn("ws.upgrade_failed", { path: url.pathname, error: safeErrorMessage(error) });
      if (!socket.destroyed) socket.destroy();
    });
  }

  private async gateNetworkUpgrade(
    req: IncomingMessage,
    socket: Duplex,
    head: Buffer,
    url: URL,
  ): Promise<void> {
    const gateRequest: AuthGateRequest = {
      transport: "ws",
      method: req.method || "GET",
      path: url.pathname,
      headers: req.headers,
      clientIp: this.clientIp(req),
    };
    const gate = await this.authModule.gate(gateRequest);
    if (socket.destroyed) return;
    if (!gate.allow) {
      writeUpgradeErrorResponse(
        socket,
        `HTTP/1.1 ${gate.status} ${STATUS_CODES[gate.status] ?? "Error"}`,
        { Connection: "close", "Content-Length": "0" },
      );
      return;
    }
    if (url.pathname === "/mirror/v1/bridge") {
      writeUpgradeErrorResponse(socket, "HTTP/1.1 404 Not Found", {
        Connection: "close",
        "Content-Length": "0",
      });
      return;
    }
    this.authenticateAndUpgrade(
      req,
      socket,
      head,
      url,
      this.wss,
      this.transportScheme,
      gateRequest,
    );
  }

  private clientIp(req: IncomingMessage): string | undefined {
    return requestClientIp(req, trustConfigFromServerConfig(this.storage.getConfig()));
  }

  private authenticateAndUpgrade(
    req: IncomingMessage,
    socket: Duplex,
    head: Buffer,
    url: URL,
    wss: WebSocketServer,
    originScheme: "http" | "https",
    /** What `auth.module` admitted a network upgrade with; renewal re-runs it. */
    gateRequest?: AuthGateRequest,
  ): void {
    (socket as Socket).setNoDelay?.(true);

    const authResult = this.authenticate(req);
    if (!authResult.ok) {
      log[
        unauthorizedAuthLogLevel({
          transport: "ws",
          path: url.pathname,
          reason: authResult.reason,
        })
      ]("auth.unauthorized", {
        transport: "ws",
        path: url.pathname,
        authPresent: hasAuthHeader(req.headers.authorization),
        reason: authResult.reason,
        ...(authResult.deviceId ? { device: authResult.deviceId } : {}),
      });
      writeUpgradeErrorResponse(socket, "HTTP/1.1 401 Unauthorized", {
        "WWW-Authenticate": 'Bearer realm="oppi"',
        Connection: "close",
        "Content-Length": "0",
      });
      return;
    }
    const principal = authResult.principal;

    // Owner tokens can use ordinary APIs but cannot acquire voice-controller
    // authority. Paired-device principals already carry a stable device ID for
    // both short-lived access tokens and remaining legacy device tokens.
    const authenticatedDeviceId = authenticatedVoiceDeviceId(principal);
    const sessionStreamMatch = matchFocusedSessionStreamPath(url.pathname);
    const appEventStreamMatch = url.pathname === "/app/events/stream";
    const dictationStreamMatch = url.pathname === "/dictation/stream";
    const screensStreamMatch = url.pathname === "/screens/stream";
    const liveStreamName = matchLiveStreamPath(url.pathname);
    // A live stream is for paired devices only, and exists only while its switch is on: the owner
    // token (which agents on this Mac can reach) gets the same 404 as an unknown stream.
    const liveStreamRefused =
      liveStreamName !== undefined &&
      (!isDeviceAccessPrincipal(principal) || !this.liveStreams.admits(liveStreamName));
    if (
      liveStreamRefused ||
      (!sessionStreamMatch &&
        !appEventStreamMatch &&
        !dictationStreamMatch &&
        !screensStreamMatch &&
        liveStreamName === undefined)
    ) {
      writeUpgradeErrorResponse(socket, "HTTP/1.1 404 Not Found", {
        Connection: "close",
        "Content-Length": "0",
      });
      return;
    }

    if (
      !isAllowedWebSocketOrigin(
        req,
        originScheme,
        trustConfigFromServerConfig(this.storage.getConfig()),
      )
    ) {
      log.warn("ws.upgrade_rejected_origin_mismatch", {
        origin: req.headers.origin,
        host: req.headers.host,
      });
      writeUpgradeErrorResponse(socket, "HTTP/1.1 403 Forbidden", {
        Connection: "close",
        "Content-Length": "0",
      });
      return;
    }

    const upgradeReceivedAt = Date.now();
    wss.handleUpgrade(req, socket, head, (ws) => {
      this.socketPrincipals.set(ws, principal);
      ws.on("close", (code) => {
        this.socketAccess.forget(ws);
        this.socketPrincipals.delete(ws);
        this.forgetPresenceSocket(ws, code);
      });
      this.socketAccess.track(ws, gateRequest);
      if (screensStreamMatch) return this.screensStreamMux.handleWebSocket(ws);
      if (liveStreamName !== undefined) {
        this.trackConnection(ws);
        ws.on("close", () => this.untrackConnection(ws));
        return this.liveStreams.handleWebSocket(ws, liveStreamName, (socket, token, stream) =>
          this.socketAccess.renew(socket, token, stream),
        );
      }
      this.routeAuthenticatedUpgrade(ws, {
        sessionStreamMatch,
        appEventStreamMatch,
        dictationStreamMatch,
        upgradeReceivedAt,
        authenticatedDeviceId,
      });
    });
  }

  private routeAuthenticatedUpgrade(
    ws: WebSocket,
    route: {
      sessionStreamMatch: FocusedSessionStreamPath | null;
      appEventStreamMatch: boolean;
      dictationStreamMatch: boolean;
      upgradeReceivedAt: number;
      authenticatedDeviceId?: string;
    },
  ): void {
    if (route.sessionStreamMatch) {
      const sessionId = route.sessionStreamMatch.sessionId;
      const admitted = admitSessionRoute(this.storage, route.sessionStreamMatch, {
        workspaceMustExist: false,
      });
      if (admitted.kind !== "ok") {
        ws.close(1008, "Session not found");
        return;
      }
      this.notePresenceSocket(ws);
      if (route.sessionStreamMatch.scope === "workspace") {
        void this.boundSessionStreamMux.handleWebSocket(
          route.sessionStreamMatch.workspaceId,
          sessionId,
          ws,
          route.upgradeReceivedAt,
          route.authenticatedDeviceId,
        );
      } else {
        void this.boundSessionStreamMux.handleControlWebSocket(
          sessionId,
          ws,
          route.upgradeReceivedAt,
          route.authenticatedDeviceId,
        );
      }
      return;
    }
    if (route.appEventStreamMatch) {
      this.notePresenceSocket(ws);
      this.appEventStreamMux.handleWebSocket(ws, route.upgradeReceivedAt);
      return;
    }
    if (route.dictationStreamMatch) {
      const principal = this.socketPrincipals.get(ws);
      this.dictationStreamMux.handleServerWebSocket(
        ws,
        route.upgradeReceivedAt,
        principal?.kind === "device" && principal.tokenClass === "at_" && principal.expiresAt
          ? { expiresAt: principal.expiresAt }
          : undefined,
      );
      return;
    }
    ws.close(1008, "Unsupported WebSocket endpoint");
  }
}
