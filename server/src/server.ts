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
import { fileURLToPath } from "node:url";

import { resolveExecutableOnPath } from "./host-env.js";
import { createPrivateKey, randomUUID } from "node:crypto";
import { WebSocketServer, type WebSocket } from "ws";
import type { Storage } from "./storage.js";
import { SessionManager } from "./sessions.js";
import type { SessionBroadcastEvent } from "./session-broadcast.js";
import {
  AppEventStreamMux,
  parseAppEventResumeRequest,
  type AppEventResumeRequest,
} from "./app-event-stream.js";
import { BoundSessionStreamMux, DictationStreamMux } from "./stream.js";
import { WsConnectionRegistry } from "./ws-connection-registry.js";
import { HttpRequestGate, logUnauthorized, writeJsonError } from "./http-request-gate.js";
import { RouteHandler } from "./routes/index.js";
import type { ServerMetricsControl } from "./routes/types.js";
import { SdkBackend } from "./sdk-backend.js";
import { normalizeRegisteredPathPattern } from "./routes/registry.js";
import { defaultModelRefFromGlobalSettings, ModelCatalog } from "./model-catalog.js";
import { ExtensionProviderCatalog } from "./extension-model-discovery.js";
import type { ProgramStatusSync } from "./program-status.js";
import { appAlertsForPending } from "./session-attention.js";
import { SessionPushNotifier } from "./session-push-notifier.js";
import { shareAvailability } from "./session-share.js";
import { LiveActivityNotifier } from "./live-activity-notifier.js";
import { FileLiveActivityStateStore, liveActivityStatePath } from "./live-activity-state-store.js";
import { clearServerStopRequest, consumeServerStopRequest } from "./server-stop-marker.js";
import { AgentScheduleRunner } from "./agent-schedule-runner.js";
import { intervalFromEnv, ServerResourceSampler } from "./server-resource-sampler.js";
import {
  announceViewListings,
  serveViewSessions,
  viewListingsMayHaveChanged,
} from "./plugin-views.js";
import { serveServerDocs } from "./plugin-server-docs.js";
import { BUILT_IN_PLUGINS_DIR } from "./durable-plugin-catalog.js";
import { CORE_PLUGIN, discoveredOwnerPluginNames } from "./owner-plugin-discovery.js";
import {
  applyPluginCrashNote,
  createCrashPluginStatusReader,
  notifyPluginAutoDisabled,
  type AutoDisabledPlugin,
} from "./plugin-crashes.js";
import { serveServerMetricsToPlugins } from "./server-metrics-history.js";
import { serveUsageToPlugins } from "./server-stats.js";
import { serveDeviceHostToPlugins } from "./invite.js";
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

import type { Session, Workspace, ServerMessage, ClientMessage } from "./types.js";
import { deviceLogRef, safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import { registerE2EFauxProvider } from "./e2e-faux-provider.js";
import { ensureIdentityMaterial, identityConfigForDataDir } from "./security.js";
import { applySetting, onSettingApplied, readConfigSetting } from "./settings/config-settings.js";
import { BonjourAdvertisement } from "./bonjour-dns-sd.js";
import {
  TailscaleRemoteUnavailableError,
  tlsSchemeForConfig,
  type ResolvedTlsConfig,
} from "./tls.js";
import { prepareTlsForServerOffMainThread } from "./tls-preparation.js";
import {
  bindsLoopbackOnly,
  closeListeningServer,
  formatStartupSecurityWarnings,
  NetworkListeners,
  validateStartupSecurityConfig,
  type TransportServer,
} from "./network-listeners.js";
import { tailscaleSelfAddresses } from "./tailscale-whois.js";
import {
  listenOnLocalApiSocket,
  localApiSocketPath,
  type LocalApiSocketBinding,
} from "./local-api-socket.js";
import { isDeviceAccessPrincipal, type RequestPrincipal } from "./request-principal.js";
import { trustConfigFromServerConfig } from "./proxy-config.js";
import {
  isAllowedRequestOrigin,
  markLocalRequest,
  parseHttpRequestTarget,
} from "./request-trust.js";
import { AuthModule, type AuthGateRequest } from "./auth-module.js";
import { DevicePairing } from "./device-pairing.js";
import { RenderPreviewBroker } from "./render-preview.js";
import { PhoneTools } from "./phone-tools.js";
import {
  getPackageInfo,
  removeRetiredRuntimeStatusFile,
  RETIRED_RUNTIME_STATUS_FILENAME,
} from "./version.js";
import { ServerUpdateService } from "./server-update.js";
import type { ServerRestartMode } from "./types/server-update.js";
import { DictationManager } from "./dictation-manager.js";
import {
  defaultSttModel,
  isDictationStreamEnabled,
  liveVoiceYuwpEndpoint,
  resolveAsrProvider,
  type DictationConfig,
} from "./dictation-types.js";
import {
  createSttProvider,
  resolveSttBearerToken,
  type SttGetAuth,
} from "./create-stt-provider.js";
import {
  createFishRealtimeVoice,
  GrokVoiceMediaAdapter,
  grokVoiceFromTts,
} from "./grok-live-voice.js";
import {
  OPENROUTER_PROVIDER,
  OpenRouterLiveTranscription,
  OpenRouterLiveVoiceTts,
  openRouterLiveVoiceModels,
} from "./openrouter-live-voice.js";
import { VoiceBackendHealth } from "./voice-backend-health.js";
import { HostFacilityReader } from "./host-facilities.js";
import { RealtimeTranscriptionClient, realtimeTranscriptionUrl } from "./realtime-transcription.js";
import { DictationDictionaryStore, dictionaryHost } from "./storage/dictation-dictionary-store.js";
import { DEFAULT_XAI_STT_MODEL } from "./xai-stt-provider.js";
import { openBrowser } from "./provider-auth/browser-launcher.js";
import { endpointProbeOption } from "./provider-auth/endpoint-probe.js";
import {
  knownApiKeyProviderIds,
  ProviderAuthManager,
} from "./provider-auth/provider-auth-manager.js";
import { resolveModelRuntimeOptions, type VaultRuntimeHandle } from "./vault/runtime.js";
import { credentialVaultServerEnabled } from "./vault/feature.js";
import { installVaultGateway } from "./vault/gateway.js";
import { migrateAuthJsonToVault } from "./vault/migration.js";
import { readVaultStatus } from "./vault/status.js";
import { VaultPushNotifier } from "./vault/push-notifier.js";
import {
  ensureVaultModelsFresh as checkVaultModelsFresh,
  VaultBrokerHealthWatcher,
  type VaultModelsFreshnessResult,
} from "./vault/broker-health.js";
import { isCredentialVaultUnavailableMessage, VaultUnavailableError } from "./vault/errors.js";
import type { VaultRouteRelay } from "./routes/types.js";
import type { VaultStatus } from "./types/vault.js";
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
import { serveSessionStreamsToPlugins, SessionStreams } from "./live-streams/session-streams.js";
import { PinsService, pinsHost, servePinsToPlugins } from "./pins-service.js";
import { ProviderQuotaService } from "./provider-quota/service.js";
import { UploadGcLoop } from "./uploads/upload-gc-loop.js";

const WS_MAX_PAYLOAD_BYTES = 16 * 1024 * 1024;
const WS_CLOSE_GOING_AWAY = 1001;
const WS_SHUTDOWN_GRACE_MS = 500;
/** Longest an explicit stop waits to end away phones' Live Activity cards, in all. */
const LIVE_ACTIVITY_STOP_END_MS = 3_000;
/** The same for the card of a device being revoked, which only delays the permission release. */
const LIVE_ACTIVITY_REVOKE_END_MS = 3_000;
/** Longest shutdown waits for a post-restart resume start already in flight. */
const RESTART_RESUME_DRAIN_MS = 10_000;
/** Longest shutdown waits for a model catalog refresh and Pi's credential writes to finish. */
const MODEL_WRITES_DRAIN_MS = 10_000;

const log = createLogger({ base: { component: "server" } });

function writeUpgradeErrorResponse(
  socket: Duplex,
  statusLine: string,
  headers: Record<string, string> = {},
): void {
  const lines = [statusLine, ...Object.entries(headers).map(([k, v]) => `${k}: ${v}`), "", ""];
  socket.write(lines.join("\r\n"));
  socket.destroy();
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
  private readonly crashPluginStatus = createCrashPluginStatusReader({
    getSwitches: () => this.storage.getConfig().experimental?.durableExtensions,
    catalogOwners: () => this.sessions.discoveredOwnerPlugins(),
    discoverOwners: () => discoveredOwnerPluginNames(getAgentDir(), BUILT_IN_PLUGINS_DIR),
  });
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
  private readonly bonjourAdvertisement = new BonjourAdvertisement();
  private modelRuntime!: ModelRuntime;
  private vaultRuntime?: VaultRuntimeHandle;
  private vaultGateway?: { uninstall(): void };
  private vaultPushNotifier?: VaultPushNotifier;
  private vaultHealthWatcher?: VaultBrokerHealthWatcher;
  private vaultStartupHealthy = true;
  /** Experimental vault feature or root-owned marker: off with the flag off and no marker. */
  private credentialVaultEnabled = false;
  private modelRegistry!: ModelRegistry;
  private models!: ModelCatalog;
  private extensionProviderCatalog!: ExtensionProviderCatalog;
  /** Usage snapshots for GET /server/provider-quotas; dropped when credentials or providers change. */
  private readonly providerQuotas = new ProviderQuotaService({
    catalog: () => this.extensionProviderCatalog,
    modelRuntime: () => this.modelRuntime,
    openaiUseCodexPlan: () => this.storage.getConfig().providerQuotas?.openaiUseCodexPlan === true,
    readCredential: () => {
      const vault = this.vaultRuntime;
      return vault ? (providerId) => vault.credentials.read(providerId) : undefined;
    },
  });
  /**
   * How voice features reach a Pi model provider: its credential and base URL. Voice health,
   * dictation and Live Voice share it, so health never calls ready a backend a feature cannot use.
   */
  private readonly voiceProviders: {
    getAuth: SttGetAuth;
    providerBaseUrl: (providerId: string) => string | undefined;
  } = {
    getAuth: async (providerId) => this.modelRuntime?.getAuth(providerId),
    providerBaseUrl: (providerId) => this.modelRuntime?.getProvider(providerId)?.baseUrl,
  };
  private providerAuth!: ProviderAuthManager;
  private mcp!: McpService;

  private readonly sockets: WsConnectionRegistry;
  private readonly httpGate: HttpRequestGate;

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
  /** Which streams each Session publishes: the Live chat view (`plugins/live-streams`). */
  private readonly sessionStreams: SessionStreams;
  /** The pins: `/pins`, and the built-in Pinned page (`plugins/pinned`). */
  private readonly pins: PinsService;
  /** Asks a connected app to draw a document for `oppi render`. */
  private readonly renderPreview: RenderPreviewBroker;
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
  /** QEMU on this host, as last read; behind /server/info `capabilities.host`. */
  private readonly hostFacilities = new HostFacilityReader();
  private readonly uploadGc = new UploadGcLoop(() => this.storage.getConfig());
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
      /** Custom fetch for push relay delivery (used by tests). */
      pushFetch?: typeof fetch;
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
      ...(options?.pushFetch ? { fetch: options.pushFetch } : {}),
    });
    // Refuses network requests until start() loads a configured module.
    this.authModule = new AuthModule(config.auth?.module);
    this.sessionPushNotifier = new SessionPushNotifier(this.push, this.storage, {
      isDevicePresent: (deviceId) => this.sockets.isDevicePresent(deviceId),
      liveSessions: () => this.liveSessions(),
      appAlertsFor: (sessionId) =>
        appAlertsForPending(this.sessionRuntimes.getPendingUIRequestMessages(sessionId)),
    });
    this.liveActivityNotifier = new LiveActivityNotifier(this.push, {
      isDevicePresent: (deviceId) => this.sockets.isDevicePresent(deviceId),
      liveSessions: () => this.liveSessions(),
      needsYouOf: (sessionId) => this.sessionPushNotifier.needsYouOf(sessionId),
      state: new FileLiveActivityStateStore(liveActivityStatePath(dataDir)),
    });
    this.sessions = new SessionManager(storage, this.opsMetrics);
    this.drain = new ServerDrain({
      busySessions: () => this.sessions.restartHold.drainSessions(),
      heldInputCount: () => this.storage.listHeldInputs().length,
      announce: (text) => this.sessions.restartHold.announce(text),
      restart: options?.onDrainedRestart,
      onCancelled: () => this.heldDelivery.start(this.sessionLifecycle()),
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

    // Same sources each feature uses: dictation and read aloud the loaded config, Live Voice
    // the settings on disk that each call reads.
    this.voiceBackendHealth = new VoiceBackendHealth({
      loadedConfig: () => this.storage.getConfig(),
      voiceConfig: () => this.storage.readVoiceConfig(),
      ...this.voiceProviders,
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
      ensureSessionContextWindow: (targetSession) =>
        this.models.ensureSessionContextWindow(targetSession),
      getModelCatalog: () => this.models.getAll(),
      emitSessionSummary: (targetSession) =>
        this.appEventStreamMux.emitSessionSummary(targetSession),
      ownerStop: (session) => this.ownerStop(session),
      voiceCalls: this.voiceCallController,
      voiceMedia: this.voiceMediaCoordinator,
    });

    this.sockets = new WsConnectionRegistry({
      validateAccessToken: (token) => this.storage.validateAccessToken(token),
      gate: (request) => this.authModule.gate(request),
      metrics: this.opsMetrics,
      presenceChanged: (deviceId) => this.liveActivityNotifier.presenceChanged(deviceId),
      deviceLeft: (deviceId, leave) => this.sessionPushNotifier.deviceLeft(deviceId, leave),
      dictation: {
        isRecording: (ws) => this.dictationStreamMux.isRecording(ws),
        markAuthExpired: (ws) => this.dictationStreamMux.markAuthExpired(ws),
        extendAccess: (ws, expiresAt) => this.dictationStreamMux.extendAccess(ws, expiresAt),
      },
      holdsLiveVoiceCall: (ws) => {
        const connectionId = this.boundSessionStreamMux.connectionIdFor(ws);
        return !!connectionId && this.voiceCallController.holdPastAuthExpiry(connectionId);
      },
    });
    this.httpGate = new HttpRequestGate({
      storage: this.storage,
      authModule: this.authModule,
      metrics: this.opsMetrics,
      // Unregistered requests must not record the raw pathname. Status >= 400 still records.
      pathPattern: (path) => normalizeRegisteredPathPattern(path) ?? "unregistered",
    });
    const renewAccess = this.sockets.renewAccess;
    const dictationAvailable = (): boolean => this.dictationConfig() !== undefined;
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
      trackConnection: (ws: WebSocket) => this.sockets.track(ws),
      untrackConnection: (ws: WebSocket) => this.sockets.untrack(ws),
      // Read at each connect: a Speech to Text change applies without a restart.
      get serverDictationAvailable() {
        return dictationAvailable();
      },
      createDictationManager: () => this.createDictationManager(),
    };

    this.renderPreview = new RenderPreviewBroker({
      dataDir,
      devices: () => this.storage.listDevices(),
    });
    this.sessions.phoneTools = new PhoneTools(storage, Server.VERSION);
    // Create global app, split session, and audio stream muxes.
    this.appEventStreamMux = new AppEventStreamMux({
      storage: this.storage,
      sessionRuntimes: this.sessionRuntimes,
      ensureSessionContextWindow: (session: Session) =>
        this.models.ensureSessionContextWindow(session),
      trackConnection: (ws: WebSocket) => this.sockets.track(ws),
      untrackConnection: (ws: WebSocket) => this.sockets.untrack(ws),
      metrics: this.opsMetrics,
      renewAccess,
      renderProviders: this.renderPreview,
      phoneTools: this.sessions.phoneTools,
    });
    this.pairing = new DevicePairing({
      storage: this.storage,
      push: this.push,
      events: this.appEventStreamMux,
      authModule: this.authModule,
    });
    this.screensStreamMux = new ScreensStreamMux({
      views: () => this.sessions.pluginViews(),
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
      // A pinned stream's row says whether it is live: apps read the list again. A chat's Live
      // view follows its Session's publishes.
      changed: () => {
        this.appEventStreamMux.emitLiveStreamsChanged();
        this.sessionStreams.changed();
      },
      metrics: this.opsMetrics,
      describeSession: (sessionId) => {
        const session = this.storage.getSession(sessionId);
        if (!session) return undefined;
        const agentId = session.launch?.agentId;
        const agent = agentId
          ? this.storage.getAgentDefinitionStore().getAgent(agentId)
          : undefined;
        return {
          ...(session.name ? { sessionName: session.name } : {}),
          ...(agent ? { agentName: agent.definition.name } : {}),
        };
      },
      // A session's stream going live tells the owner, once per session and stream.
      publishStarted: (stream, origin) =>
        this.sessionPushNotifier.liveStreamStarted(origin.sessionId, stream),
    });
    this.sessions.liveStreams = this.liveStreams;
    this.sessionStreams = new SessionStreams(() => this.liveStreams.list(false).streams);
    serveSessionStreamsToPlugins(this.sessionStreams);
    this.pins = new PinsService({
      storage: this.storage,
      liveStreams: this.liveStreams,
      changed: (revision) => this.appEventStreamMux.emitPinsChanged(revision),
    });
    servePinsToPlugins(pinsHost(this.pins));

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
      getWebSocketCount: () => this.sockets.count,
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
      this.liveActivityNotifier.sessionsChanged();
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

  /**
   * First healthy start with vault mode on moves literal known-provider credentials from
   * auth.json into the broker under pi's lock. Broker down leaves auth.json untouched and the
   * combined store fails closed; the next start retries.
   */
  private vaultStatus(): Promise<VaultStatus> {
    return readVaultStatus({
      ...(this.vaultRuntime ? { vault: this.vaultRuntime } : {}),
      providerIds: () => this.modelRuntime?.getProviders().map((provider) => provider.id) ?? [],
    });
  }

  private createVaultRelay(): VaultRouteRelay | undefined {
    const runtime = this.vaultRuntime;
    if (!runtime) return undefined;
    const client = (): typeof runtime.client => {
      if (runtime.configError) throw new VaultUnavailableError(runtime.configError);
      return runtime.client;
    };
    return {
      brokerKey: () => client().brokerKey(),
      enrollCandidate: (input) => client().enrollCandidate(input.publicKeyX963, input.label),
      approvals: () => client().approvals(),
      requestRouteApproval: async (input) => {
        const result = await client().requestRouteApproval(input.waitingKey);
        this.vaultPushNotifier?.nudge();
        return result;
      },
      sealedPut: async (input) => {
        const result = await client().sealedPut(input);
        this.vaultPushNotifier?.nudge();
        return result;
      },
      approve: async (input) => {
        const result = await client().approve(input);
        this.vaultPushNotifier?.nudge();
        if (result.action !== "route_add") {
          try {
            await this.modelRuntime?.refresh?.({
              providers: [result.providerId],
              allowNetwork: false,
            });
          } catch {
            /* best-effort local state sync after approval */
          }
          try {
            await this.refreshModelCatalog();
          } catch {
            /* best-effort model catalog refresh */
          }
        }
        return result;
      },
      removeRoute: (input) => client().removeRoute(input),
    };
  }

  private async migrateVaultCredentials(agentDir: string): Promise<boolean> {
    const vault = this.vaultRuntime;
    if (!vault) return true;
    try {
      const result = await migrateAuthJsonToVault({
        authPath: join(agentDir, "auth.json"),
        broker: vault.client,
      });
      log.info("vault.migrated", {
        moved: result.moved,
        managedElsewhere: result.managedElsewhere,
        unknown: result.unknown,
        kept: result.kept,
        notProtected: result.notProtected,
        failed: result.failed.length,
      });
      return true;
    } catch (error) {
      log.warn("vault.migration_failed", { error: safeErrorMessage(error) });
      return false;
    }
  }

  /**
   * The broker usually starts after the server on boot. Retry migration and refresh the model
   * catalog once it becomes healthy so new sessions work without a server restart.
   */
  private async recoverVaultBroker(): Promise<void> {
    log.info("vault.broker_recovered");
    await this.migrateVaultCredentials(getAgentDir());
    try {
      // Let any pre-recovery refresh (started while the broker was down) settle so
      // refreshModelCatalog() starts a fresh pass against the healthy broker.
      await this.models.settled();
      await this.refreshModelCatalog();
      await this.models.settled();
      this.providerQuotas.invalidate();
      this.vaultPushNotifier?.nudge();
    } catch (error) {
      log.warn("vault.broker_recovered_refresh_failed", { error: safeErrorMessage(error) });
    }
  }

  // ─── Start / Stop ───

  private async refreshModelCatalog(options?: { force?: boolean }): Promise<void> {
    // The common GET /models path fingerprints and skips. A source change awaits
    // one reload so the picker does not return a stale extension catalog.
    // models.refresh() stays stale-while-revalidate after that.
    await this.extensionProviderCatalog.sync({ force: options?.force === true });
    await this.models.refresh();
  }

  private async ensureVaultModelsFresh(options?: {
    requestedModel?: string;
  }): Promise<VaultModelsFreshnessResult> {
    const vault = this.vaultRuntime;
    if (!vault) return { vaultUnavailable: false, refreshed: false };
    return checkVaultModelsFresh(
      {
        ...(vault.configError ? { configError: vault.configError } : {}),
        checkHealth: () =>
          this.vaultHealthWatcher
            ? this.vaultHealthWatcher.poll()
            : vault.client.health().catch(() => false),
        lastHealthy: () => this.vaultHealthWatcher?.lastHealthyState ?? this.vaultStartupHealthy,
        getCatalog: () => this.models.getAll(),
        getRuntimeError: () => this.modelRuntime?.getError(),
        settled: () => this.models.settled(),
        refreshCatalog: () => this.refreshModelCatalog(),
      },
      options,
    );
  }

  private async initializeModelServices(): Promise<void> {
    const agentDir = getAgentDir();
    const vaultConfig = this.storage.getConfig();
    const runtimeOptions = resolveModelRuntimeOptions({
      authPath: join(agentDir, "auth.json"),
      modelsPath: join(agentDir, "models.json"),
    });
    const vaultRuntime = runtimeOptions.vault;
    this.vaultRuntime = vaultRuntime;
    // One rule for routes and capabilities, computed once at startup: the experimental flag
    // turns the feature on, and the root-owned installed marker keeps it on and visible even if
    // config.json clears the flag.
    this.credentialVaultEnabled = credentialVaultServerEnabled(vaultConfig);
    this.vaultGateway = vaultRuntime ? installVaultGateway(vaultRuntime) : undefined;
    if (vaultRuntime && !vaultRuntime.configError) {
      this.vaultPushNotifier = new VaultPushNotifier(vaultRuntime.client, this.push, this.storage);
      await this.vaultPushNotifier.start();
    }
    const vaultMigratedOk = this.vaultRuntime ? await this.migrateVaultCredentials(agentDir) : true;
    this.vaultPushNotifier?.nudge();
    this.modelRuntime = await ModelRuntime.create(runtimeOptions.options);
    this.vaultStartupHealthy =
      vaultMigratedOk && !isCredentialVaultUnavailableMessage(this.modelRuntime.getError());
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
    this.mcp = new McpService({
      agentDir,
      listWorkspaces: () => this.storage.listWorkspaces(),
      ...(this.vaultRuntime ? { vault: this.vaultRuntime } : {}),
    });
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
      ...(this.vaultRuntime ? { vault: this.vaultRuntime } : {}),
      openBrowser,
      ...endpointProbeOption(
        this.modelRuntime,
        this.vaultRuntime !== undefined,
        join(agentDir, "models.json"),
      ),
      // Same global-settings id the Pi CLI uses, so both share one ChatGPT agent host.
      getDeviceId: () => SettingsManager.create(process.cwd(), agentDir).getOrCreateDeviceId(),
      getKnownApiKeyProviderIds: () => knownApiKeyProviderIds(this.modelRegistry.getAll()),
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
    // A subagents view's Stop (`oppiHost().stopSubagent`): the same stop the app's Stop asks for
    // over `POST /sessions/{id}/stop`.
    this.sessions.ownerStop = async (sessionId) => {
      const session = this.storage.getSession(sessionId);
      if (session) await this.ownerStop(session);
    };

    const serverStartedAt = Date.now();
    const serverMetrics: ServerMetricsControl = {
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
    };
    // The Server Metrics screen and its sources (`plugins/metrics-screen`) read the same sampler.
    serveServerMetricsToPlugins(serverMetrics, serverStartedAt);
    // The Usage screen's sources (`plugins/usage-screen`) read what `GET /server/stats` reads.
    serveUsageToPlugins(this.storage);
    // The jobs view links a device to a port on this machine at the host its invite names.
    serveDeviceHostToPlugins(() => this.storage.getConfig());
    // A view's `listedWhen` may read any setting: each save re-checks the listings, and apps hear
    // when the listed set changed, as for a feature switch.
    onSettingApplied(viewListingsMayHaveChanged);
    // What views offer moved (a listing, an extension switch): apps read `/server/info` again,
    // and watches of a view no longer offered end.
    announceViewListings(() => {
      this.appEventStreamMux.emitFeaturesChanged();
      this.screensStreamMux.featuresChanged();
    });
    // A chat view's `session:<id>` scope reads the server's sessions.
    serveViewSessions(this.sessions.viewSessions());
    // Plugins' server documents live in `<dataDir>/plugins/<plugin>/`.
    serveServerDocs(join(this.storage.getDataDir(), "plugins"));

    // Model/auth routes depend on the asynchronous Pi ModelRuntime.
    this.routes = new RouteHandler({
      storage: this.storage,
      sessions: this.sessions,
      sessionRuntimes: this.sessionRuntimes,
      skillRegistry: this.skillRegistry,
      serverResources: this.serverResources,
      providerAuth: this.providerAuth,
      credentialVaultEnabled: this.credentialVaultEnabled,
      vaultStatus: () => this.vaultStatus(),
      ...(this.vaultRuntime ? { vaultRelay: this.createVaultRelay() } : {}),
      mcp: this.mcp,
      // Routes show a session startup has not restored yet as `starting`.
      ensureSessionContextWindow: (session) =>
        this.sessions.presentRestoring(this.models.ensureSessionContextWindow(session)),
      resolveWorkspaceForSession: (session) => this.resolveWorkspaceForSession(session),
      refreshModelCatalog: (options) => this.refreshModelCatalog(options),
      ensureVaultModelsFresh: (options) => this.ensureVaultModelsFresh(options),
      getModelCatalog: () => this.models.getAll(),
      modelCatalog: this.models,
      getProviderQuotasStatus: () => this.providerQuotas.status(),
      getProviderAuth: async (providerId) => this.modelRuntime?.getAuth(providerId),
      getProviderBaseUrl: (providerId) => this.modelRuntime?.getProvider(providerId)?.baseUrl,
      voiceBackendHealth: this.voiceBackendHealth,
      hostFacilities: () => this.hostFacilities.current(),
      searchIndex: this.searchIndex ?? undefined,
      appEvents: this.appEventStreamMux,
      featuresChanged: () => {
        this.appEventStreamMux.emitFeaturesChanged();
        this.screensStreamMux.featuresChanged();
        void this.liveStreams.sync();
        // A tick now sees the Schedules switch flip at the moment it flipped.
        void this.scheduleRunner.runOnce();
        // Provider Sign-In off ends the sign-ins still running: none of them saves a credential.
        if (!featureOn(this.storage.getConfig(), "providerAuth")) {
          this.providerAuth.cancelActiveFlows("Provider sign-in was turned off on this server");
        }
      },
      serverStartedAt,
      serverVersion: Server.VERSION,
      networkListener: () => ({ port: this.port, listening: this.remoteAvailable }),
      piVersion: Server.readEmbeddedPiAgentVersion(),
      piCliVersion: optionalPiCliVersion(Server.readPiCliVersion(this.piExecutable)),
      serverUpdate: this.serverUpdate,
      serverRestart: this.drain,
      liveStreams: this.liveStreams,
      pins: this.pins,
      renderPreview: this.renderPreview,
      serverWarnings: () => this.crashPluginStatus.warnings(),
      onDeviceRevoked: (deviceId) => this.sockets.closeDevice(deviceId),
      endLiveActivityCard: (deviceId) =>
        this.liveActivityNotifier.endCardOf(deviceId, LIVE_ACTIVITY_REVOKE_END_MS),
      dropSessionStreams: (sessionId) => this.boundSessionStreamMux.dropSessionStreams(sessionId),
      push: {
        sender: this.push,
        serverPublicKey: this.identityPublicKey,
        serverFingerprint: this.identityFingerprint,
      },
      pairing: this.pairing,
      onOwnerTokenRotated: () => this.sockets.closeAllDevices(),
      endSessionVoiceCalls: async (sessionId) => {
        for (const connectionId of this.voiceCallController.removeSessionCalls(sessionId)) {
          await this.voiceMediaCoordinator.detach(connectionId);
        }
      },
      stopWorkspaceVm: (workspaceId) => SdkBackend.stopWorkspaceVm(workspaceId),
      metrics: this.opsMetrics,
      serverMetrics,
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

    // Sessions list `/share` only once this check says GitHub CLI can publish a gist.
    void shareAvailability.refresh();
    await this.sessions.expectDurableModelRuntime();
    await this.initializeModelServices();

    // Prime model catalog so first picker open is fast.
    await this.models.refresh();
    if (this.vaultRuntime && !this.vaultRuntime.configError) {
      this.vaultHealthWatcher = new VaultBrokerHealthWatcher(
        this.vaultRuntime.client,
        () => this.recoverVaultBroker(),
        { initialHealthy: this.vaultStartupHealthy },
      );
      void this.vaultHealthWatcher.start().catch((error: unknown) => {
        log.warn("vault.health_watch_failed", { error: safeErrorMessage(error) });
      });
    }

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
          this.bonjourAdvertisement.start({
            host: this.storage.getConfig().host,
            port: this.port,
            identityFingerprint: this.identityFingerprint,
            transportCertPath: this.transportCertPath,
          });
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
      this.uploadGc.start();
      this.scheduleRunner.start();
      this.liveActivityNotifier.start();
      void this.liveStreams.sync();
      this.resumeSessionsAfterRestartInBackground();
      // One-shot probes so the first /server/info rarely reads `checking`; no timer.
      void this.voiceBackendHealth.refresh();
      void this.hostFacilities.refresh();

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

    // Gate the first plugin load until any crash note is applied so early local requests cannot
    // import a crashed owner plugin before `ownerOff` is persisted.
    let releasePluginLoad!: () => void;
    const pluginLoadGate = new Promise<void>((r) => (releasePluginLoad = r));
    this.sessions.beforePluginLoad = () => pluginLoadGate;
    try {
      this.localApiBinding = await listenOnLocalApiSocket(this.localApiServer, this.localApiSocket);
      log.info("server.local_api_listening", { socketPath: this.localApiSocket });
      // Only the process holding the local API lock owns this data directory; run before serving.
      queueOrphanedSessionsForRestart(this.storage);
      this.renderPreview.removeLeftovers();
      const autoDisabled = await applyPluginCrashNote(this.storage, (name) =>
        this.crashPluginStatus.isInstalledOwner(name, CORE_PLUGIN),
      );
      if (autoDisabled) void notifyPluginAutoDisabled(this.push, this.storage, autoDisabled);
    } finally {
      releasePluginLoad();
    }
    // Name the durable stores to restore; they come back in the background once the server
    // listens, and a request for one of their sessions restores its store first.
    await this.sessions.planDurableRestore();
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

  /** Owner plugins currently held off in `ownerOff` because they crashed the server. */
  getAutoDisabledPlugins(): Promise<readonly AutoDisabledPlugin[]> {
    return this.crashPluginStatus.autoDisabled();
  }

  /** Addresses with a network listener, for the startup banner. */
  get listenerAddresses(): string[] {
    return this.networkListeners?.addresses ?? [];
  }

  async stop(): Promise<void> {
    this.vaultHealthWatcher?.stop();
    this.vaultPushNotifier?.stop();
    this.vaultGateway?.uninstall();
    this.drain.dispose();
    this.uploadGc.stop();
    this.voiceCallController.dispose();
    this.pairing.dispose();
    this.renderPreview.dispose();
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
    this.sessionStreams.close();
    this.opsMetrics.stop();
    this.resourceSampler.stop();
    this.bonjourAdvertisement.stop();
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
      this.sockets.clearAccessDeadlines();
      await this.uploadGc.drain();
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

  // ─── Restart Resume ───

  private liveSessions(): Session[] {
    const sessions: Session[] = [];
    for (const id of this.sessionRuntimes.getActiveSessionIds()) {
      const session = this.sessionRuntimes.getActiveSession(id);
      if (session) sessions.push(session);
    }
    return sessions;
  }

  /** The owner's Stop, as `POST /sessions/{id}/stop` runs it; a stored-only stop confirms here. */
  private async ownerStop(session: Session): Promise<void> {
    const result = await this.sessionLifecycle().stopSession(session);
    if (result.storedStopOnly && result.session)
      this.appEventStreamMux.emitStopConfirmed(result.session, "user");
  }

  private sessionLifecycle(): SessionLifecycleService {
    return new SessionLifecycleService({
      storage: this.storage,
      sessions: this.sessions,
      sessionRuntimes: this.sessionRuntimes,
      ensureSessionContextWindow: (session) => this.models.ensureSessionContextWindow(session),
      deleteSearchIndexSession: (sessionId) => this.searchIndex?.deleteSession(sessionId),
    });
  }

  private resumeSessionsAfterRestartInBackground(): void {
    const lifecycle = this.sessionLifecycle();
    const state = { cancelled: false, done: Promise.resolve() };
    const cancelled = (): boolean => state.cancelled;
    state.done = Promise.all([
      this.sessions.resumeDurableSessions(cancelled),
      resumeSessionsAfterRestart({
        storage: this.storage,
        lifecycle,
        sendPrompt: (sessionId, text) => this.sessions.sendPrompt(sessionId, text),
        sendFollowUp: (sessionId, text) => this.sessions.sendFollowUp(sessionId, text),
        reportsLostWork: (sessionId) => this.sessions.restartHold.reportsLostWork(sessionId),
        cancelled,
        skip: (sessionId) => this.sessions.restoresDurably(sessionId),
      }),
    ]).then(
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

  /**
   * Dictation's STT settings from the loaded config, read per dictation socket, so a save on the
   * Models page applies to the next one; undefined unless xAI or an endpoint is configured.
   * Never DEFAULT_DICTATION_CONFIG.sttEndpoint: that would enable Yuwp when `asr` is unset.
   */
  private dictationConfig(): DictationConfig | undefined {
    const asr = this.storage.getConfig().asr;
    if (!isDictationStreamEnabled(asr)) return undefined;
    const provider = resolveAsrProvider(asr);
    return {
      backend: "http",
      provider,
      ...(asr?.modelProvider ? { modelProvider: asr.modelProvider } : {}),
      sttEndpoint: asr?.sttEndpoint,
      sttModel:
        asr?.sttModel?.trim() ||
        (provider === "xai"
          ? DEFAULT_XAI_STT_MODEL
          : defaultSttModel(provider, asr?.modelProvider)),
      ...(asr?.language ? { language: asr.language } : {}),
    };
  }

  /** One manager per dictation socket, on the STT settings of that moment. */
  private createDictationManager(): DictationManager | undefined {
    const config = this.dictationConfig();
    if (!config) return undefined;
    return new DictationManager(createSttProvider(config, this.voiceProviders), this.opsMetrics);
  }

  /** Built per call from the voice settings on disk, so a call picks up changes without a restart. */
  private createLiveVoiceMediaAdapter(callId: string, sessionId: string): VoiceMediaAdapter {
    const { asr, tts } = this.storage.readVoiceConfig();
    // Speech to Text's Yuwp server, else a default install while Live Voice names Yuwp itself.
    const endpoint = liveVoiceYuwpEndpoint(asr);
    const { getAuth } = this.voiceProviders;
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
          ? new ReadAloudLiveVoiceTts(tts, {
              ...this.voiceProviders,
              observer: this.voiceBackendHealth,
            })
          : undefined,
      // Same xAI credential path as Grok dictation and read aloud: sign-in first, then API key.
      createGrokVoice: () =>
        new GrokVoiceMediaAdapter({
          voice: grokVoiceFromTts(tts),
          resolveApiKey: () => resolveSttBearerToken("xai", { getAuth }),
        }),
      createFishRealtimeVoice: () => createFishRealtimeVoice({ asr, tts }),
      // The voice jobs' OpenRouter models (or defaults); this server detects turn-ending pauses.
      createOpenRouterVoice: () => {
        const models = openRouterLiveVoiceModels({ asr, tts });
        const resolveApiKey = (): Promise<string | undefined> =>
          resolveSttBearerToken(OPENROUTER_PROVIDER, { getAuth });
        return new TranscriptionVoiceMediaAdapter(
          new OpenRouterLiveTranscription({
            model: models.sttModel,
            resolveApiKey,
            silenceDurationMs: LIVE_VOICE_TURN_SILENCE_MS,
          }),
          {
            tts: new OpenRouterLiveVoiceTts({
              model: models.ttsModel,
              voice: models.ttsVoice,
              resolveApiKey,
            }),
            callId,
          },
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

  private closeWebSocketServer(): Promise<void> {
    this.sockets.closeActive(WS_CLOSE_GOING_AWAY, "Server shutting down");
    this.sockets.clearAccessDeadlines();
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

  // ─── HTTP Router ───

  private async handleHttp(
    req: IncomingMessage,
    res: ServerResponse,
    scheme: "http" | "https",
  ): Promise<void> {
    const admitted = await this.httpGate.admit(req, res, scheme);
    if (!admitted) return;
    const { method, path, url } = admitted;

    if (admitted.kind === "bootstrap") {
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
        writeJsonError(res, 500, "Internal error");
      }
      return;
    }

    await this.ensureSkillsInitialized();

    try {
      await this.routes.dispatch(method, path, url, req, res, admitted.principal);
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : "Internal error";
      log.error("http.request.failed", {
        method,
        path,
        error: safeErrorMessage(err),
      });
      writeJsonError(res, 500, message);
    }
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
      // The durable-only profile runs no Mirror: a terminal Pi bridge would start a classic session.
      if (this.sessions.durableOnly) {
        writeUpgradeErrorResponse(socket, "HTTP/1.1 404 Not Found", {
          Connection: "close",
          "Content-Length": "0",
        });
        return;
      }
      this.localWss.handleUpgrade(req, socket, head, (ws) => {
        this.sockets.track(ws);
        ws.on("close", () => this.sockets.untrack(ws));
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
      clientIp: this.httpGate.clientIp(req),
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

  /** The per-device access log: one line for every admitted WebSocket upgrade. */
  private logWsAdmitted(req: IncomingMessage, path: string, principal: RequestPrincipal): void {
    const deviceId = isDeviceAccessPrincipal(principal) ? principal.deviceId : undefined;
    const deviceName =
      deviceId === undefined
        ? undefined
        : this.storage.listDevices().find((device) => device.id === deviceId)?.name;
    log.info("auth.ws_admitted", {
      principal: principal.kind,
      ...(deviceId !== undefined ? { deviceRef: deviceLogRef(deviceId) } : {}),
      ...(deviceName !== undefined ? { deviceName } : {}),
      path,
      peer: this.httpGate.clientIp(req),
    });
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

    const authResult = this.httpGate.authenticate(req);
    if (!authResult.ok) {
      logUnauthorized(req, { transport: "ws", path: url.pathname }, authResult);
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
      !isAllowedRequestOrigin(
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
      this.sockets.admit(ws, principal, gateRequest);
      this.logWsAdmitted(req, url.pathname, principal);
      if (screensStreamMatch) {
        this.sockets.track(ws);
        ws.on("close", () => this.sockets.untrack(ws));
        return this.screensStreamMux.handleWebSocket(ws);
      }
      if (liveStreamName !== undefined) {
        this.sockets.track(ws);
        ws.on("close", () => this.sockets.untrack(ws));
        return this.liveStreams.handleWebSocket(ws, liveStreamName, this.sockets.renewAccess);
      }
      this.routeAuthenticatedUpgrade(ws, {
        sessionStreamMatch,
        appEventStreamMatch,
        appEventResume: appEventStreamMatch
          ? parseAppEventResumeRequest(url.searchParams)
          : undefined,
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
      appEventResume: AppEventResumeRequest | undefined;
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
      this.sockets.notePresence(ws);
      void this.boundSessionStreamMux.handleWebSocket(
        route.sessionStreamMatch.workspaceId,
        sessionId,
        ws,
        route.upgradeReceivedAt,
        route.authenticatedDeviceId,
      );
      return;
    }
    if (route.appEventStreamMatch) {
      this.sockets.notePresence(ws);
      // Only a paired device's access token may offer to draw, as only one may watch a live
      // stream: an owner or legacy-token socket is never a render provider.
      const principal = this.sockets.principalOf(ws);
      this.appEventStreamMux.handleWebSocket(
        ws,
        route.upgradeReceivedAt,
        isDeviceAccessPrincipal(principal) ? principal.deviceId : undefined,
        route.appEventResume,
      );
      return;
    }
    if (route.dictationStreamMatch) {
      const principal = this.sockets.principalOf(ws);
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
