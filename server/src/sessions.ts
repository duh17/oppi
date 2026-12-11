/**
 * Session manager — pi agent lifecycle via SDK.
 *
 * Pi runs in-process via createAgentSession(). Permission prompts flow
 * through native Pi extensions and generic extension UI dialogs.
 *
 * Handles:
 * - Session lifecycle (start, stop, idle timeout)
 * - Agent event → simplified WebSocket message translation
 * - SDK command passthrough (model switching, compaction, etc.)
 */

import { EventEmitter } from "node:events";

import type { ModelRuntime } from "@earendil-works/pi-coding-agent";
import type {
  AgentRuntimeTransport,
  RuntimeClientCommand,
  RuntimeCommand,
} from "./agent-runtime-transport.js";
import { parseClientCommand } from "./session-command-parse.js";
import type { HeldTurnInput } from "./agent-runtime-transport.js";
import type { BackendRunState } from "./agent-backend.js";
import { SessionRestartHold } from "./session-restart-hold.js";
import { managedSessionMessageOrigin } from "./cli/managed-session-message.js";
import {
  abandonQueuedResume,
  openQueuedStore,
  RESTORE_CONCURRENCY,
} from "./session-restart-resume.js";
import type {
  ChatAttachmentRef,
  MessageQueueState,
  PromptContextItem,
  Session,
  ServerMessage,
  Workspace,
  ServerConfig,
} from "./types.js";
import type { Storage } from "./storage.js";
import { recordOwnerStop } from "./durable-ui.js";
import { WorkspaceRuntime, resolveRuntimeLimits } from "./workspace-runtime.js";
import { type SessionBackendEvent } from "./pi-events.js";
import { MobileRendererRegistry } from "./mobile-renderer.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import {
  createSessionCoordinatorBundle,
  type SessionCoordinatorBundle,
} from "./session-coordinators.js";
import type { DismissedSession, SessionCatchUpResponse } from "./session-broadcast.js";
import { type SessionStartActiveSession } from "./session-start.js";
import { type SessionStateActiveSession } from "./session-state.js";
import { createLogger } from "./logger.js";
import { activeAwaitsNextTurn, type AutoStopGuard } from "./session-lifecycle.js";
import { isStopping, lifecyclePhase } from "./session-lifecycle-state.js";
import { safeErrorMessage } from "./log-utils.js";
import {
  buildPendingExtensionUIRequestMessages,
  cancelPendingAskRequest,
  handleExtensionUIRequest,
  respondToExtensionUIRequest,
  settleExtensionUIRequest,
  type ExtensionUIResponse,
} from "./extension-ui-state.js";
import type { SearchIndex } from "./search-index.js";
import { updateSearchIndexForSessionEvent } from "./session-search-indexing.js";
import type { SessionRuntimeTransactionPermit } from "./session-runtime-transaction.js";
import { SDK_RUNTIME_LIFECYCLE_TIMEOUT_MS, SdkBackend } from "./sdk-backend.js";
import type { LiveEntryRendererSet } from "./trace.js";
import { noticeSource, type NoticeSource } from "./notices.js";
import type { SessionStopTimers } from "./session-stop.js";
import { sessionEventRingCapacity } from "./session-runtime-state.js";
import { notifySandboxWorkspaceActivity } from "./workspace-sandbox-lifecycle.js";
import { StartingRegistry } from "./session-starting.js";
import type { DurableSessionNaming } from "./durable-oppi-host.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import type { LayoutFiles } from "./layout-files.js";
import type { SessionMessageSubscriber } from "./session-broadcast.js";
import type { LiveVoiceSpeech } from "./live-voice-speech.js";

const log = createLogger({ base: { component: "sessions" } });
/** A store-open fence at least this slow logs at info; faster ones log at debug. */
const FENCE_SLOW_MS = 50;

// ─── Types ───

type ActiveSession = SessionStartActiveSession;

// ─── Session Manager ───

import type { DurableHarness, SessionHost } from "./durable-harness.js";
import type { DurableExtensionReport } from "./durable-plugin-catalog.js";
import { DurableSessionAccess } from "./durable-session-access.js";
import type { PluginCatalog } from "./plugin-host.js";
import {
  loadedViews,
  viewSwitchesChanged,
  type ViewHost,
  type ViewSessions,
} from "./plugin-views.js";
import { createViewSessions } from "./view-sessions.js";
import { enabledSources, type HostedSource } from "./sources.js";
import { loadDurableHarness, type ServerLiveStreams } from "./session-durable-harness.js";
import type { AgentBuiltinPluginFact } from "./agent-capabilities.js";
import { readConfigSetting } from "./settings/config-settings.js";
import { isDurableOnly } from "./server-profile.js";
import {
  durableSessionConversations,
  durableStoreId,
  hasServerDurableBinding,
} from "./session-runtime-capabilities.js";
import type { ConversationId } from "@earendil-works/pi-durable";

export class SessionManager extends EventEmitter implements AgentRuntimeTransport {
  private readonly loadDurableHarness: () => Promise<DurableHarness>;
  private durableHarnessLoad?: Promise<DurableHarness>;
  private loadedDurableHarness?: DurableHarness;
  /**
   * The Harness loads on first use, not at construction: a manager that never needs it (a
   * unit-test Server that is built and dropped) leaves no import running behind it.
   */
  private get durableHarness(): Promise<DurableHarness> {
    this.durableHarnessLoad ??= this.loadDurableHarness().then((harness) => {
      this.loadedDurableHarness = harness;
      return harness;
    });
    return this.durableHarnessLoad;
  }
  private storage: Storage;
  private active: Map<string, ActiveSession> = new Map();
  /** Sessions between `start_begun` and `start_registered`/`start_failed`; see `StartingRegistry`. */
  private readonly starting = new StartingRegistry();
  /** Callers of `withIncomingWork` per session whose work has not committed yet. */
  private readonly incomingWork = new Map<string, number>();
  /**
   * Durable stores a restart left sessions queued in, each with its bound sessions, until its
   * restore ends (`planDurableRestore`). One restore runs per store: the background pass and a
   * client asking for one of its sessions share it, and the client's starts it at once.
   */
  private readonly durableRestores = new Map<
    string,
    { sessions: Session[]; run?: Promise<void> }
  >();
  private durableRestorePlan?: Promise<void>;
  /** The sessions of `durableRestores`' stores, until their store's restore ends. */
  private readonly restoringSessions = new Set<string>();
  private readonly config: ServerConfig;
  /**
   * `experimental.serverDurable` as this server runs it: read at startup, then set by the
   * Durable Sessions setting's save (`setDurableSessionsAvailable`). Always on when `durableOnly`.
   */
  private durableSessionsOn: boolean;
  /**
   * The `durable-only` profile (`server-profile.ts`), latched from config at startup: every
   * reader (routes, the start gate, the session list, the Mirror upgrade, `/server/info`) reads
   * this, so a config edit while the server runs changes nothing until it restarts.
   */
  readonly durableOnly: boolean;
  private readonly runtimeManager: WorkspaceRuntime;

  /** Injected by the server to resolve context window for a model ID. */
  contextWindowResolver: ((modelId: string) => number) | null = null;

  /** Injected by the server to resolve skill names to host directory paths. */
  skillPathResolver: ((skillNames: string[]) => Promise<string[]>) | null = null;
  /** Injected by the server: Oppi's own plugins and their tools, for Agents that name none. */
  builtinPluginFacts: (() => Promise<readonly AgentBuiltinPluginFact[] | null>) | null = null;

  /** Injected by the server: who is offered the agent `notify` tool, and its send. */
  notifyPort: SessionNotifyPort | null = null;
  layoutFiles: LayoutFiles | null = null;

  /** Injected by the server: names a Session for durable extensions (the auto-name extension). */
  sessionNaming: DurableSessionNaming | null = null;

  /**
   * Injected by the server: the owner's Stop of a Session, as the app's Stop runs it
   * (`SessionLifecycleService.stopSession`), for `oppiHost().stopSubagent`.
   */
  ownerStop: ((sessionId: string) => Promise<void>) | null = null;

  /** Injected by the server for per-turn operational metrics. */
  opsMetrics: ServerTelemetry | null = null;

  /** Injected by the server for full-text search index updates. */
  searchIndex: SearchIndex | null = null;

  /** Injected by the server: the agent side of Live Voice calls (the `speak` tool). */
  liveVoiceSpeech: LiveVoiceSpeech | null = null;

  /** Injected by the server: its live streams, for `oppiHost().liveStreams(env)`. */
  liveStreams: ServerLiveStreams | null = null;

  /** Injected by the server: awaited before the plugin catalog's first load (crash note gate). */
  beforePluginLoad: (() => Promise<void>) | null = null;

  /** The session side of server restarts (session-restart-hold.ts). */
  readonly restartHold = new SessionRestartHold({
    storage: () => this.storage,
    liveSessions: () => this.active.values(),
    liveSession: (sessionId) => this.active.get(this.sessionKey(sessionId)),
    emit: (sessionId, event) => this.handlePiEvent(this.sessionKey(sessionId), event),
    broadcast: (sessionId, message) => this.broadcast(this.sessionKey(sessionId), message),
    sendPrompt: (sessionId, message, opts) => this.sendPrompt(sessionId, message, opts),
  });

  private readonly mobileRenderers: MobileRendererRegistry;
  private mobileRenderersLoadStarted = false;

  /** The durable read side (trace, stream, tool rows, fork, delete cleanup); callers use it directly. */
  readonly durableAccess: DurableSessionAccess;

  private readonly broadcaster: SessionCoordinatorBundle["broadcaster"];
  private readonly stateCoordinator: SessionCoordinatorBundle["stateCoordinator"];
  private readonly commandCoordinator: SessionCoordinatorBundle["commandCoordinator"];
  private readonly lifecycleCoordinator: SessionCoordinatorBundle["lifecycleCoordinator"];
  private readonly inputCoordinator: SessionCoordinatorBundle["inputCoordinator"];
  private readonly queueCoordinator: SessionCoordinatorBundle["queueCoordinator"];
  private readonly agentEventCoordinator: SessionCoordinatorBundle["agentEventCoordinator"];
  private readonly stopFlowCoordinator: SessionCoordinatorBundle["stopFlowCoordinator"];
  private readonly stopCoordinator: SessionCoordinatorBundle["stopCoordinator"];
  private readonly startCoordinator: SessionCoordinatorBundle["startCoordinator"];

  constructor(storage: Storage, metrics?: ServerTelemetry, stopTimers?: SessionStopTimers) {
    super();
    this.storage = storage;
    if (metrics) this.opsMetrics = metrics;
    const config = storage.getConfig();
    this.config = config;
    this.durableOnly = isDurableOnly(config);
    this.durableSessionsOn =
      this.durableOnly || readConfigSetting(config, "durableSessions").enabled;
    // Every server runs the Harness: plugin screens and the extension list read it, and a bound
    // durable session keeps resuming with `experimental.serverDurable` off. The flag decides only
    // new sessions: the engine a create that names none gets, whether one may name durable, and
    // `capabilities.sessionEngines`.
    // The server injects the inventory after construction, so both launch paths (a top-level start
    // and `subagent spawn`) read the field when they compile an Agent, never here: a launch that
    // missed it would hand a read-only Agent every built-in tool it did not name. Without one
    // (tests), `[]` excludes nothing, as no catalog does.
    const builtinPluginFacts = (): Promise<readonly AgentBuiltinPluginFact[] | null> =>
      this.builtinPluginFacts?.() ?? Promise.resolve([]);
    this.loadDurableHarness = () =>
      loadDurableHarness({
        storage,
        fenceStopped: (hosts) => this.fenceStopped(hosts),
        recoverSessions: (host, failure) => this.recoverDurableSessions(host, failure),
        threads: {
          withIncomingWork: (sessionId, workspace, submit) =>
            this.withIncomingWork(sessionId, workspace, submit),
          onCreated: (session) => this.emit("session_created", session),
          trace: (sessionId) => this.durableAccess.getServerDurableTrace(sessionId, "context"),
          getBuiltinPluginFacts: builtinPluginFacts,
        },
        activeSession: (sessionId) => this.getActiveSession(sessionId),
        sessionNaming: () => this.sessionNaming,
        ownerStop: () => this.ownerStop,
        sessions: this,
        notifyPort: () => this.notifyPort,
        liveVoiceSpeech: () => this.liveVoiceSpeech,
        liveStreams: () => this.liveStreams,
        beforePluginLoad: () => this.beforePluginLoad?.() ?? Promise.resolve(),
      });
    const runtimeManager = new WorkspaceRuntime(resolveRuntimeLimits(config));
    this.runtimeManager = runtimeManager;
    this.mobileRenderers = new MobileRendererRegistry();
    this.durableAccess = new DurableSessionAccess({
      storage,
      harness: () => this.durableHarness,
      renderers: this.mobileRenderers,
      entryRenderers: (sessionId) => this.getEntryRenderers(sessionId),
      notices: (sessionId) => this.getNotices(sessionId),
    });

    const bundle = createSessionCoordinatorBundle({
      storage,
      config,
      durableHarness: () => this.durableHarness,
      durableSessionsAvailable: () => this.durableSessionsAvailable(),
      durableOnly: this.durableOnly,
      runtimeManager,
      active: this.active,
      mobileRenderers: this.mobileRenderers,
      eventRingCapacity: sessionEventRingCapacity(),
      stopAbortTimeoutMs: this.stopAbortTimeoutMs,
      stopAbortRetryTimeoutMs: this.stopAbortRetryTimeoutMs,
      stopSessionGraceMs: this.stopSessionGraceMs,
      stopSessionBoundMs: this.stopSessionBoundMs,
      stopTimers,
      getContextWindowResolver: () => this.contextWindowResolver,
      getSkillPathResolver: () => this.skillPathResolver,
      getBuiltinPluginFacts: builtinPluginFacts,
      getNotifyPort: () => this.notifyPort,
      getLayoutFiles: () => this.layoutFiles,
      emitSessionEvent: (payload) => this.emit("session_event", payload),
      onProgramStatusChange: (session, change) =>
        this.emit("program_status_change", session, change),
      onPiEvent: (key, event) => this.handlePiEvent(key, event),
      onRunState: (key, state) => this.handleRunState(key, state),
      // Sockets streaming the branch left follow the session to its new one (`stream.ts`).
      onConversationSwitched: (key) => {
        const session = this.active.get(key)?.session;
        if (session) this.broadcast(key, { type: "state", session });
        if (session) this.searchIndex?.reindexSession(session.id);
      },
      hasUI: (key) =>
        (this.starting.get(key)?.subscribers.size ?? 0) > 0 ||
        (this.active.get(key)?.subscribers.size ?? 0) > 0,
      onUIBridgeReady: (key, bridge) => {
        const entry = this.starting.get(key);
        if (!entry) return;
        if (bridge)
          entry.dialogs = { bridge, state: { session: { id: key }, pendingUIRequests: new Map() } };
        else if (!entry.dialogs?.state.pendingUIRequests.size) entry.dialogs = undefined;
      },
      takeStartupUIRequests: (key) => {
        const entry = this.starting.get(key);
        const requests = entry?.dialogs?.state.pendingUIRequests;
        if (entry) entry.dialogs = undefined;
        return requests;
      },
      onSessionEnd: (key, reason, stopConfirmationReason) =>
        this.handleSessionEnd(key, reason, stopConfirmationReason),
      persistSessionNow: (key, session) => this.persistSessionNow(key, session),
      markSessionDirty: (key) => this.markSessionDirty(key),
      resetIdleTimer: (key) => this.resetIdleTimer(key),
      bootstrapSessionState: (key) => this.bootstrapSessionState(key),
      isClosed: () => this.closed,
      sendCommand: (key, command, permit, onPreflightAccepted) =>
        this.sendCommand(key, command, permit, onPreflightAccepted),
      broadcast: (key, message) => this.broadcast(key, message),
      stopSession: (sessionId) => this.stopSession(sessionId),
      autoStopSession: (sessionId, guard) => this.autoStopSession(sessionId, guard),
      metrics: this.opsMetrics ?? undefined,
      getLiveVoiceExtension: () => {
        const speech = this.liveVoiceSpeech;
        return speech ? (sessionId) => speech.extension(sessionId) : undefined;
      },
    });

    this.broadcaster = bundle.broadcaster;
    this.stateCoordinator = bundle.stateCoordinator;
    this.commandCoordinator = bundle.commandCoordinator;
    this.lifecycleCoordinator = bundle.lifecycleCoordinator;
    this.inputCoordinator = bundle.inputCoordinator;
    this.queueCoordinator = bundle.queueCoordinator;
    this.agentEventCoordinator = bundle.agentEventCoordinator;
    this.stopFlowCoordinator = bundle.stopFlowCoordinator;
    this.stopCoordinator = bundle.stopCoordinator;
    this.startCoordinator = bundle.startCoordinator;
    this.ensureMobileRenderersLoaded();
  }

  /** Focused streams can relay startup dialogs before the SDK runtime exists. */
  subscribeStartupUI(sessionId: string, send: (message: ServerMessage) => void): () => void {
    const key = this.sessionKey(sessionId);
    const entry = this.starting.claim(key);
    entry.subscribers.add(send);
    if (entry.dialogs)
      for (const message of buildPendingExtensionUIRequestMessages(entry.dialogs.state))
        send({ ...message, sessionId });
    let detached = false;
    return () => {
      if (detached) return;
      detached = true;
      entry.subscribers.delete(send);
      this.starting.release(key, entry);
    };
  }

  private broadcastStartupUI(key: string, message: ServerMessage): void {
    const framed: ServerMessage = { ...message, sessionId: key };
    // Same app-event ingress live notifies use (`emitSessionEvent` → mux).
    // Startup runs before `active`, so SessionBroadcaster cannot emit this.
    this.emit("session_event", { sessionId: key, event: framed });
    for (const send of this.starting.get(key)?.subscribers ?? []) send(framed);
  }

  get mobileRenderer(): MobileRendererRegistry {
    return this.mobileRenderers;
  }

  private resolveStoredWorkspace(sessionId: string): Workspace | undefined {
    const session = this.storage.getSession(sessionId);
    if (!session?.workspaceId) {
      return undefined;
    }

    return this.storage.getWorkspace(session.workspaceId) ?? undefined;
  }

  private ensureMobileRenderersLoaded(): void {
    if (this.mobileRenderersLoadStarted) return;
    this.mobileRenderersLoadStarted = true;

    this.mobileRenderers
      .loadAllRenderers()
      .then(({ loaded, errors }) => {
        if (loaded.length > 0) {
          log.info("sessions.mobile_renderer.loaded", {
            count: loaded.length,
            loaded,
          });
        }
        for (const err of errors) {
          log.error("sessions.mobile_renderer_load.error", {
            error: String(err),
          });
        }
      })
      .catch((err: unknown) => {
        const message = err instanceof Error ? err.message : String(err);
        log.error("sessions.mobile_renderer_load.error", {
          error: message,
        });
      });
  }

  // ─── Session Lifecycle ───

  /**
   * Single-user session key.
   */
  private sessionKey(sessionId: string): string {
    return sessionId;
  }

  /**
   * Starts a session. Concurrent callers share one start; a stop before it registers wins. A
   * session whose durable store startup has not restored yet waits for that store's restore,
   * which starts now if the background pass has not reached it.
   */
  async startSession(sessionId: string, workspace?: Workspace): Promise<Session> {
    await this.awaitDurableRestore(sessionId);
    return this.startSessionNow(sessionId, workspace);
  }

  private async startSessionNow(sessionId: string, workspace?: Workspace): Promise<Session> {
    const key = this.sessionKey(sessionId);
    this.ensureMobileRenderersLoaded();
    const startWorkspace = workspace ?? this.resolveStoredWorkspace(sessionId);

    const activeNow = this.active.get(key);
    if (activeNow) {
      this.resetIdleTimer(key);
      return activeNow.session;
    }

    const entry = this.starting.claim(key);
    if (entry.start) return entry.start.promise;
    // Read before the start can save `starting`.
    const priorStatus = this.storage.getSession(sessionId)?.status ?? "stopped";
    const promise = this.runtimeManager.withSessionLock(sessionId, async () => {
      const activeAgain = this.active.get(key);
      if (activeAgain) {
        this.resetIdleTimer(key);
        return activeAgain.session;
      }
      return this.startCoordinator.startSessionInner(
        key,
        sessionId,
        startWorkspace,
        () => entry.start?.stopRequested === true,
      );
    });
    entry.start = { promise, priorStatus, stopRequested: false };

    try {
      return await promise;
    } finally {
      entry.start = undefined;
      this.starting.release(key, entry);
    }
  }

  /**
   * Retarget a session without a live runtime so its next start seeds `model`.
   * Runs under the activation lock: a concurrent start reads either the old or the
   * new model. Returns undefined when the session went live; callers then forward
   * set_model to the runtime instead.
   */
  async setInactiveSessionModel(sessionId: string, model: string): Promise<Session | undefined> {
    const key = this.sessionKey(sessionId);
    return this.runtimeManager.withSessionLock(sessionId, async () => {
      if (this.active.has(key)) return undefined;
      const session = this.storage.getSession(sessionId);
      if (!session) throw new Error(`Session not found: ${sessionId}`);
      session.model = model;
      const contextWindow = this.contextWindowResolver?.(model);
      if (typeof contextWindow === "number") session.contextWindow = contextWindow;
      this.storage.saveSession(session);
      return session;
    });
  }

  /** Process a pi agent event from the SDK subscribe callback. */
  private handlePiEvent(key: string, data: SessionBackendEvent): void {
    try {
      const startup = !this.active.has(key) ? this.starting.get(key)?.dialogs : undefined;
      if (startup && data.type === "extension_ui_request") {
        handleExtensionUIRequest(startup.state, data, {
          broadcast: (message) => this.broadcastStartupUI(key, message),
        });
        return;
      }
      if (startup && data.type === "extension_ui_request_settled") {
        settleExtensionUIRequest(startup.state, data.id, {
          broadcastSettled: (message) => this.broadcastStartupUI(key, message),
        });
        return;
      }
      this.agentEventCoordinator.handlePiEvent(key, data);
      this.liveVoiceSpeech?.observe(key, data);
      updateSearchIndexForSessionEvent(this.searchIndex, key, data);
    } catch (error: unknown) {
      log.error("sessions.pi_event_handler.failed", {
        sessionId: key,
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }

  /** A durable run's start, progress or settle. A throw would end the backend's view watch. */
  private handleRunState(key: string, state: BackendRunState): void {
    try {
      this.agentEventCoordinator.handleRunState(key, state);
    } catch (error: unknown) {
      log.error("sessions.run_state_handler.failed", {
        sessionId: key,
        state: typeof state === "string" ? state : "progress",
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }

  // ─── Extension UI Protocol ───

  /**
   * Send extension_ui_response back to pi (in-process gate).
   * Called by server.ts when phone responds to a UI dialog.
   */
  respondToUIRequest(sessionId: string, response: ExtensionUIResponse): boolean | Promise<boolean> {
    const key = this.sessionKey(sessionId);
    const active = this.active.get(key);
    if (!active) {
      const startup = this.starting.get(key)?.dialogs;
      return respondToExtensionUIRequest(startup?.state, response, {
        deliver: (payload) => startup?.bridge.respond(payload) ?? false,
        broadcastSettled: (message) => this.broadcastStartupUI(key, message),
      });
    }
    return respondToExtensionUIRequest(active, response, {
      metrics: this.opsMetrics ?? undefined,
      deliver: (payload) => {
        return active.sdkBackend.respondToExtensionUIRequest(payload);
      },
      broadcastSettled: (message) => this.broadcast(key, message),
    });
  }

  /**
   * Send a prompt to pi. Handles streaming state.
   *
   * SDK prompt rules:
   * - If agent is idle: send as `prompt`
   * - If agent is streaming: must specify behavior
   */
  async sendPrompt(
    sessionId: string,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      streamingBehavior?: "steer" | "followUp";
      clientTurnId?: string;
      requestId?: string;
      timestamp?: number;
    },
  ): Promise<void | HeldTurnInput> {
    const held = this.restartHold.hold(sessionId, message, opts);
    if (held) return held;
    // Input to a session startup has not restored yet waits for it, and restores it first.
    await this.awaitDurableRestore(sessionId);
    const key = this.sessionKey(sessionId);
    // Another session's message (`oppi session send`, `oppi session create`) is stored as that
    // session's, so people see its card instead of a bubble of their own. Context items lead
    // the text a backend places, so only a message without them can carry the header.
    const agentMessage = opts?.context?.length
      ? undefined
      : managedSessionMessageOrigin(message, sessionId, (id) => this.storage.getSession(id));
    await this.inputCoordinator.sendPrompt(key, message, {
      ...opts,
      ...(agentMessage ? { agentMessage } : {}),
    });
    this.claimFromRestartResume(sessionId);
  }

  /**
   * Input to a session supersedes its pending post-restart continuation: the
   * sender now directs the turn. A client merely opening or reconnecting to the
   * session does not, so the continuation still goes out. The resume's own
   * continuation also lands here, after the entry has done its job.
   */
  private claimFromRestartResume(sessionId: string): void {
    this.storage.clearRestartResume(sessionId);
  }

  /**
   * Send a steer message (interrupt agent after current tool).
   *
   * Guard: steer is only valid while the session is actively streaming.
   * If called while idle, throw a deterministic error so the client can
   * surface feedback instead of appearing stuck.
   */
  async sendSteer(
    sessionId: string,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      clientTurnId?: string;
      requestId?: string;
    },
  ): Promise<void> {
    await this.awaitDurableRestore(sessionId);
    const key = this.sessionKey(sessionId);
    await this.inputCoordinator.sendSteer(key, message, opts);
    this.claimFromRestartResume(sessionId);
  }

  /**
   * Send a follow-up message (delivered after agent finishes).
   *
   * Guard: follow-up queueing is only meaningful while a turn is streaming.
   */
  async sendFollowUp(
    sessionId: string,
    message: string,
    opts?: {
      attachments?: ChatAttachmentRef[];
      context?: PromptContextItem[];
      clientTurnId?: string;
      requestId?: string;
    },
  ): Promise<void | HeldTurnInput> {
    const held = this.restartHold.hold(sessionId, message, opts, true);
    if (held) return held;
    await this.awaitDurableRestore(sessionId);
    const key = this.sessionKey(sessionId);
    await this.inputCoordinator.sendFollowUp(key, message, opts);
    this.claimFromRestartResume(sessionId);
  }

  getMessageQueue(sessionId: string): MessageQueueState | Promise<MessageQueueState> {
    const key = this.sessionKey(sessionId);
    return this.queueCoordinator.getQueue(key);
  }

  removeQueuedMessage(sessionId: string, itemId: string): Promise<MessageQueueState> {
    return this.queueCoordinator.removeQueuedMessage(this.sessionKey(sessionId), itemId);
  }

  takeMessageQueue(sessionId: string): Promise<MessageQueueState> {
    return this.queueCoordinator.takeQueue(this.sessionKey(sessionId));
  }

  /**
   * Best-effort bootstrap of pi session metadata (session file/UUID).
   *
   * Needed so stopped sessions can still reconstruct trace history.
   */
  private async bootstrapSessionState(key: string): Promise<void> {
    const active = this.active.get(key);
    if (!active) return;

    await this.stateCoordinator.bootstrapSessionState(key, active as SessionStateActiveSession);
  }

  /**
   * Refresh live pi state for an active session and return trace metadata.
   * Used by REST trace endpoint to recover session traces.
   */
  async refreshSessionState(
    sessionId: string,
  ): Promise<{ sessionFile?: string; sessionId?: string; leafId?: string | null } | null> {
    const key = this.sessionKey(sessionId);
    const active = this.active.get(key);
    if (!active) return null;

    return this.stateCoordinator.refreshSessionState(key, active as SessionStateActiveSession);
  }

  /**
   * Put a note from the server into the session's context for its next turn, starting none.
   * A durable conversation takes it stopped or running; a classic session only while it runs.
   * Resolves whether it was written.
   */
  async appendContextNote(sessionId: string, note: { id: string; text: string }): Promise<boolean> {
    if (await this.durableAccess.appendContextNote(sessionId, note)) return true;
    const backend = this.active.get(this.sessionKey(sessionId))?.sdkBackend;
    if (!backend?.appendContextNote) return false;
    await backend.appendContextNote(note.text);
    return true;
  }

  /** The owner's Stop of a durable session (`recordOwnerStop`); auto-stop does not call it. */
  async recordOwnerStop(sessionId: string): Promise<void> {
    await this.durableAccess.withDurableConversation(sessionId, recordOwnerStop);
  }

  /** Dismiss: a session resting on an error reads idle (`SessionBroadcaster.dismissError`). */
  dismissError(sessionId: string): DismissedSession | undefined {
    return this.broadcaster.dismissError(this.sessionKey(sessionId));
  }

  /**
   * Whether Durable Sessions is on: a create that names no engine is durable
   * (`defaultSessionEngine`), and one may name either. Off, both are classic and naming durable
   * is refused. Read from config at startup and changed live by the Durable Sessions setting;
   * already-bound durable sessions run either way.
   * Every server runs the Harness (plugin screens, the extension list, bound durable sessions),
   * so nothing else follows it. Always on under the `durable-only` profile.
   */
  durableSessionsAvailable(): boolean {
    return this.durableSessionsOn;
  }

  /** Applies a saved Durable Sessions setting to new creates, without a restart. */
  setDurableSessionsAvailable(enabled: boolean): void {
    this.durableSessionsOn = this.durableOnly || enabled;
  }

  /** Discover and load every plugin again into the Harness registry. */
  async reloadDurableExtensions(): Promise<DurableExtensionReport> {
    return (await this.durableHarness).reloadExtensions();
  }

  /** The plugins' views and their objects, loading the plugins first. */
  async pluginViews(): Promise<ViewHost | undefined> {
    await (await this.durableHarness).ensureShared();
    return loadedViews();
  }

  /** The sessions chat views reach (`serveViewSessions`): durable ones with their conversation. */
  viewSessions(): ViewSessions {
    return createViewSessions(this.storage, () => this.durableHarness);
  }

  /** The sources of enabled extensions, loading the plugins first (`routes/sources.ts`). */
  async pluginSources(): Promise<readonly HostedSource[]> {
    const harness = await this.durableHarness;
    await harness.ensureShared();
    return enabledSources((extension) => harness.isExtensionEnabled(extension));
  }

  /** Every plugin, installed or failed, as the extension list shows it (`listPlugins`). */
  async listPlugins(): Promise<PluginCatalog> {
    const harness = await this.durableHarness;
    await harness.ensureShared();
    return harness.listPlugins();
  }

  /**
   * Owner plugin names from the catalog's last load or reload (including held-off ones), read
   * synchronously without starting plugin load or running npm. Returns `null` before the catalog
   * has loaded, and `undefined` when its last owner discovery failed.
   */
  discoveredOwnerPlugins(): ReadonlySet<string> | undefined | null {
    if (!this.loadedDurableHarness) return null;
    return this.loadedDurableHarness.discoveredOwnerPlugins();
  }

  /**
   * Enable or disable the installed durable extension `name` in the server config: in
   * `experimental.durableExtensions.enabled` for a built-in that ships off, else in `disabled`.
   * New sessions follow at once; a bound session at its next attach or `/reload`. A required built-in stays on
   * whatever the config says.
   */
  async setPluginEnabled(name: string, enabled: boolean): Promise<void> {
    const harness = await this.durableHarness;
    // The plugins say which built-ins ship off.
    await harness.ensureShared();
    const list = harness.offByDefault(name) ? "enabled" : "disabled";
    const listed = list === "enabled" ? enabled : !enabled;
    // From the file as it is now: `oppi config set` writes it from another process.
    this.storage.mutateConfig((latest) => {
      const experimental = latest.experimental ?? {};
      const switches = experimental.durableExtensions ?? {};
      const others = (switches[list] ?? []).filter((other) => other !== name);
      // A built-in that ships off has one list, `enabled`: a `disabled` entry left from before
      // it shipped off goes, so the two never disagree.
      const disabled =
        list === "enabled" && switches.disabled
          ? { disabled: switches.disabled.filter((other) => other !== name) }
          : {};
      return {
        experimental: {
          ...experimental,
          durableExtensions: {
            ...switches,
            ...disabled,
            [list]: listed ? [...others, name] : others,
          },
        },
      };
    });
    // Its views follow the switch: chats' pills, `/server/info`, and pages watched now.
    viewSwitchesChanged();
  }

  /**
   * Remove the built-in plugin `name` (it no longer loads), or restore it, in the server config's
   * `experimental.durableExtensions.removed`, then reload the plugins so it unloads or loads now.
   * A session that selected it loses it at its next request, as with an uninstalled package.
   */
  async setPluginRemoved(name: string, removed: boolean): Promise<void> {
    const knownExtension = removed ? await this.knownExtensionNameFor(name) : undefined;
    this.storage.mutateConfig((latest) => {
      const experimental = latest.experimental ?? {};
      const switches = experimental.durableExtensions ?? {};
      const others = (switches.removed ?? []).filter((other) => other !== name);
      const pluginExtensions =
        removed && knownExtension && knownExtension !== name
          ? { ...(switches.pluginExtensions ?? {}), [name]: knownExtension }
          : switches.pluginExtensions;
      return {
        experimental: {
          ...experimental,
          durableExtensions: {
            ...switches,
            removed: removed ? [...others, name] : others,
            ...(pluginExtensions ? { pluginExtensions } : {}),
          },
        },
      };
    });
    await (await this.durableHarness).reloadExtensions();
    viewSwitchesChanged();
  }

  /**
   * Turn owner plugin `name` off (unloaded and not imported) or on again in the server config's
   * `experimental.durableExtensions.ownerOff`, separate from built-ins' `removed`, then reload the
   * plugins. Turning it off records its extension name when different so saved Agents naming it by
   * extension name still fail closed. Turning it back on clears any persisted crash-disabled reason
   * and any legacy `disabled` entry of the same name, then lets the reload load it once so
   * `switchOwnerPlugin` can clear a differently named extension entry.
   */
  async setOwnerPluginOff(name: string, off: boolean): Promise<void> {
    const knownExtension = off ? await this.knownExtensionNameFor(name) : undefined;
    this.storage.mutateConfig((latest) => {
      const experimental = latest.experimental ?? {};
      const switches = experimental.durableExtensions ?? {};
      const others = (switches.ownerOff ?? []).filter((other) => other !== name);
      const nextSwitches = { ...switches };
      if (!off) {
        if (nextSwitches.disabled?.includes(name)) {
          nextSwitches.disabled = nextSwitches.disabled.filter((other) => other !== name);
        }
        if (nextSwitches.crashDisabled && name in nextSwitches.crashDisabled) {
          const remaining = { ...nextSwitches.crashDisabled };
          delete remaining[name];
          if (Object.keys(remaining).length > 0) nextSwitches.crashDisabled = remaining;
          else delete nextSwitches.crashDisabled;
        }
      } else if (knownExtension && knownExtension !== name) {
        nextSwitches.pluginExtensions = {
          ...(nextSwitches.pluginExtensions ?? {}),
          [name]: knownExtension,
        };
      }
      nextSwitches.ownerOff = off ? [...others, name] : others;
      return {
        experimental: {
          ...experimental,
          durableExtensions: nextSwitches,
        },
      };
    });
    await (await this.durableHarness).reloadExtensions(off ? undefined : { enablingOwner: name });
    viewSwitchesChanged();
  }

  /** Best-known extension name for plugin `name` from the currently loaded catalog, if open. */
  private async knownExtensionNameFor(name: string): Promise<string | undefined> {
    if (!this.durableHarnessLoad) return undefined;
    const listing = (await this.durableHarness)
      .listPlugins()
      .plugins.find((entry) => entry.name === name);
    return listing?.extension ?? listing?.knownExtension;
  }

  /**
   * Run a server-authored command (a fork's `navigate_tree`, a durable extension's session
   * name) against an active session and await its result. It passes the same field check a
   * client's command passes at its boundary (`parseClientCommand`), with the same message.
   */
  async runCommand(sessionId: string, command: RuntimeCommand): Promise<unknown> {
    const key = this.sessionKey(sessionId);
    if (!this.active.has(key)) {
      throw new Error(`Session not active: ${sessionId}`);
    }

    const parsed = parseClientCommand(command);
    if (!parsed.ok) throw new Error(parsed.error);
    return this.sendCommandAsync(key, command);
  }

  // ─── SDK Command Handlers ───

  /**
   * Forward a client WebSocket command to the pi SDK.
   *
   * Used for commands that map 1:1 to SDK methods (model switching,
   * thinking level, session management, etc.). The response is
   * broadcast back as a `command_result` ServerMessage.
   */
  async forwardClientCommand(
    sessionId: string,
    message: RuntimeClientCommand,
    requestId?: string,
  ): Promise<void> {
    const key = this.sessionKey(sessionId);
    if (this.restartHold.refuseCommand(sessionId, message, requestId)) return;
    await this.commandCoordinator.forwardClientCommand(
      key,
      message,
      requestId,
      (commandKey, command) => this.sendCommandAsync(commandKey, command),
    );
  }

  /**
   * Abort the current agent operation.
   *
   * Abort the current turn. Does NOT stop the session — the SDK backend
   * stays alive and ready for the next prompt.
   */
  async sendAbort(sessionId: string): Promise<void> {
    const key = this.sessionKey(sessionId);
    // cancelPendingAsk runs inside the session lock (via preAbort callback)
    // to serialize with respondToUIRequest. This prevents the race where a
    // stop message arriving before an ask answer silently discards the answer.
    await this.stopFlowCoordinator.sendAbort(key, sessionId, () => {
      this.cancelPendingAsk(sessionId);
    });
  }

  /** Graceful abort budget before escalating. */
  private readonly stopAbortTimeoutMs = 8_000;

  /** After escalation, wait this long before giving up (session stays alive). */
  private readonly stopAbortRetryTimeoutMs = 5_000;

  /** Grace period between abort and dispose in force-stop flow. */
  private readonly stopSessionGraceMs = 1_000;

  /**
   * Documented stop/stopAll bound from permit wait through forced disposal.
   * Sessions stop in parallel, so the same bound applies to stopAll.
   */
  private readonly stopSessionBoundMs = this.stopSessionGraceMs + SDK_RUNTIME_LIFECYCLE_TIMEOUT_MS;

  // ─── SDK Commands ───

  /**
   * Send a fire-and-forget command (a turn input or `abort`) to the session's backend, classic
   * or durable.
   */
  sendCommand(
    key: string,
    command: Record<string, unknown>,
    permit?: SessionRuntimeTransactionPermit,
    onPreflightAccepted?: () => void,
  ): void | Promise<unknown> {
    const result = this.commandCoordinator.sendCommand(key, command, permit, onPreflightAccepted);
    this.resetIdleTimer(key);
    return result;
  }

  /**
   * Send a command to the session's backend, classic or durable, and await the result.
   * Dispatches through `SessionCommandCoordinator`'s `SERVER_LOGIC_HANDLERS` and
   * `SESSION_PASSTHROUGH_HANDLERS`.
   */
  async sendCommandAsync(key: string, command: RuntimeCommand): Promise<unknown> {
    return this.commandCoordinator.sendCommandAsync(key, command);
  }

  // ─── Persistence ───

  private markSessionDirty(key: string): void {
    const active = this.active.get(key);
    if (active) this.syncSandboxWorkspaceActivity(active.session);
    this.broadcaster.markSessionDirty(key);
  }

  private persistSessionNow(key: string, session: Session): void {
    this.broadcaster.persistSessionNow(key, session);
    this.syncSandboxWorkspaceActivity(session);
  }

  private syncSandboxWorkspaceActivity(session: Session): void {
    const workspace = session.workspaceId
      ? this.storage.getWorkspace(session.workspaceId)
      : undefined;
    notifySandboxWorkspaceActivity(session, workspace, SdkBackend);
  }

  // ─── Session End ───

  private async handleSessionEnd(
    key: string,
    reason: string,
    stopConfirmationReason?: string,
  ): Promise<void> {
    this.commandCoordinator.cancelQueuedCompactions(key);
    const releaseDurableHold = this.active.get(key)?.releaseDurableHold;
    await this.lifecycleCoordinator.handleSessionEnd(key, reason, stopConfirmationReason);
    releaseDurableHold?.();
  }

  // ─── Subscribe / Broadcast ───

  subscribe(sessionId: string, callback: SessionMessageSubscriber): () => void {
    return this.broadcaster.subscribe(this.sessionKey(sessionId), callback);
  }

  broadcastSessionMessage(sessionId: string, message: ServerMessage): number {
    return this.broadcaster.broadcast(this.sessionKey(sessionId), message);
  }

  /** Persist an assistant fixture on the active Pi branch for deterministic E2E replay. */
  appendE2EAssistantMessage(sessionId: string, content: string): boolean {
    if (process.env.OPPI_E2E_UI_HARNESS !== "1") return false;

    const active = this.active.get(this.sessionKey(sessionId));
    if (!active) return false;

    active.sdkBackend.appendAssistantMessage(content, active.session.model);
    return true;
  }

  private broadcast(key: string, message: ServerMessage): void {
    this.broadcaster.broadcast(key, message);
  }

  // ─── Stop ───

  async stopSession(sessionId: string, preserveRestartResume = false): Promise<void> {
    if (!preserveRestartResume) this.storage.clearRestartResume(sessionId);
    const key = this.sessionKey(sessionId);
    // A start in flight sees `stopRequested` before it registers a runtime and ends without
    // one: the stop wins before the row is ever saved `ready`.
    const starting = this.starting.get(key);
    if (starting?.start) {
      starting.start.stopRequested = true;
      // A dialog an extension opened at startup holds the start until it is answered: Stop
      // dismisses it rather than wait for an answer that may never come.
      starting.dialogs?.bridge.cancelDialogs();
      await starting.start.promise.catch(() => undefined);
    }
    if (!this.isActive(sessionId)) {
      const session = this.storage.getSession(sessionId);
      const ids = session ? (durableSessionConversations(session) as ConversationId[]) : [];
      if (session && ids.length && durableStoreId(session)) {
        await (
          await this.durableHarness
        ).withSession(session, (_harness, host) => host.abortConversations(new Set(ids)));
      }
      return;
    }
    // cancelPendingAsk runs inside the session lock (via preStop callback)
    // so it serializes with respondToUIRequest, matching the sendAbort pattern.
    await this.stopFlowCoordinator.stopSession(key, sessionId, () => {
      this.cancelPendingAsk(sessionId);
    });
  }

  /**
   * Auto-stop's Stop. Under the session lock it reads the backend (`guard.idle`) and then,
   * with no await between, rechecks the session and the incoming work that
   * `withIncomingWork` announces, and marks the stop pending. Work announced first keeps
   * the session; work announced after waits for the stop and attaches the session again.
   */
  private async autoStopSession(sessionId: string, guard: AutoStopGuard): Promise<boolean> {
    const key = this.sessionKey(sessionId);
    const decided = await this.runtimeManager.withSessionLock(sessionId, async () => {
      if (!this.active.has(key) || this.incomingWork.has(sessionId)) return false;
      if (!(await guard.idle())) return false;
      const active = this.active.get(key);
      if (!active || isStopping(active.session)) return false;
      if (this.incomingWork.has(sessionId) || !guard.still()) return false;
      this.stopCoordinator.beginPendingStop(key, active, "terminate", "user");
      return true;
    });
    if (decided) await this.stopSession(sessionId);
    return decided;
  }

  /**
   * Attach a session for work that reaches it from outside its socket (a parent's message to
   * its durable child), then run `submit`, the commit that delivers the work. From this call
   * until `submit` settles the session counts as having incoming work, so auto-stop keeps it;
   * a stop already under way finishes first and the session starts again. When the count
   * drops to zero on a ready session, auto-stop decides again: the work either started a run
   * (which settles later) or never came (its caller went away, or it was already answered).
   */
  private async withIncomingWork<T>(
    sessionId: string,
    workspace: Workspace | undefined,
    submit: () => Promise<T>,
  ): Promise<{ attached: true; value: T } | { attached: false; error: unknown; closing: boolean }> {
    this.incomingWork.set(sessionId, (this.incomingWork.get(sessionId) ?? 0) + 1);
    try {
      try {
        await this.attachForWork(sessionId, workspace);
      } catch (error) {
        return { attached: false, error, closing: this.closed };
      }
      return { attached: true, value: await submit() };
    } finally {
      this.releaseIncomingWork(sessionId);
    }
  }

  private async attachForWork(sessionId: string, workspace?: Workspace): Promise<void> {
    const key = this.sessionKey(sessionId);
    const state = await this.runtimeManager.withSessionLock(sessionId, async () => {
      const active = this.active.get(key);
      if (!active) return "stopped";
      if (lifecyclePhase(active.session).name === "terminating") return "stopping";
      this.resetIdleTimer(key);
      return "running";
    });
    if (state === "running") return;
    if (state === "stopping") await this.stopSession(sessionId);
    await this.startSession(sessionId, workspace);
  }

  private releaseIncomingWork(sessionId: string): void {
    const left = (this.incomingWork.get(sessionId) ?? 1) - 1;
    if (left > 0) {
      this.incomingWork.set(sessionId, left);
      return;
    }
    this.incomingWork.delete(sessionId);
    const key = this.sessionKey(sessionId);
    const active = this.active.get(key);
    if (active?.session.status === "ready") this.lifecycleCoordinator.handleSessionSettled(key);
  }

  /** Set by close(); no session starts or registers afterward. */
  private closed = false;

  /**
   * Server shutdown: refuse new starts, drop starts still in flight, and stop
   * every running session. A SessionManager is not reopened after this.
   */
  async close(): Promise<void> {
    this.closed = true;
    // A Harness that never loaded has nothing to close; do not load one to close it.
    const runtime = await this.durableHarnessLoad;
    if (runtime) runtime.shuttingDown = true;
    const pending = new Set(this.storage.listRestartResume().map((entry) => entry.sessionId));
    try {
      await Promise.all(
        [...this.active.entries()].map(async ([key, active]) => {
          if (pending.has(active.session.id) && active.sdkBackend.detachForRestart) {
            await active.sdkBackend.detachForRestart();
            await this.handleSessionEnd(key, "server_restart");
          } else await this.stopSession(active.session.id, pending.has(active.session.id));
        }),
      );
    } finally {
      await runtime?.closeAll();
    }
  }

  /** Fail closed if production opens the Harness without the catalog model runtime. */
  async expectDurableModelRuntime(): Promise<void> {
    await this.durableHarness.then((harness) => harness.requireDiscoveredModels());
  }

  /** Share the server ModelRuntime so global provider overlays apply to durable inference. */
  async bindDurableModels(models: ModelRuntime): Promise<void> {
    await this.durableHarness.then((harness) => harness.bindModelRuntime(models));
    log.info("sessions.durable_models_bound");
  }

  /**
   * A storage error closed a store's Harness. Recovered: move each running session of that
   * tree onto the reopened Harness and say so once. Given up: end those sessions with the error,
   * since nothing can run or commit there.
   */
  private async recoverDurableSessions(host: SessionHost, failure: unknown): Promise<void> {
    for (const [key, active] of [...this.active]) {
      if (durableStoreId(active.session) !== host.storeId) continue;
      let error: string;
      if (failure === undefined) {
        try {
          await this.startCoordinator.reattachDurable(key, active, host);
          this.handlePiEvent(key, {
            type: "notice",
            id: `durable-store-recovered:${Date.now()}`,
            message: "Session store recovered after a storage error",
          });
          continue;
        } catch (reattachError) {
          log.error("sessions.durable_reattach_failed", {
            sessionId: active.session.id,
            error: safeErrorMessage(reattachError),
          });
          // The store failed again while this re-attached: its next recovery re-attaches
          // the session or ends it.
          if (host.failedWithStore(reattachError)) continue;
          // Only this session: the store reopened, and the others re-attach on their own.
          error = `This session could not re-attach after a storage error: ${safeErrorMessage(reattachError)}`;
        }
      } else {
        error = `This session's store failed and could not reopen: ${safeErrorMessage(failure)}`;
      }
      this.handlePiEvent(key, { type: "prompt_error", error });
      // The backend's own dispose would need the store; release its sandbox work directly.
      await active.sdkBackend.detachForRestart?.().catch(() => undefined);
      for (const conversationId of durableSessionConversations(active.session))
        await host.unbindSandboxEnv(conversationId as ConversationId, true).catch(() => undefined);
      await this.handleSessionEnd(key, "store_failed");
    }
  }

  /** Abort leftover work of conversations that are neither active nor queued to resume. */
  private async fenceStopped(hosts: readonly SessionHost[]): Promise<void> {
    if (!hosts.length) return;
    const queued = new Set(this.storage.listRestartResume().map((entry) => entry.sessionId));
    for (const host of hosts) {
      // Each store open fences, and a startup opens hundreds of stores: read only this store's
      // sessions, not a sorted copy of every session on the server.
      const ids = new Set<ConversationId>();
      for (const session of this.storage.listDurableStoreSessions(host.storeId)) {
        const conversationId = session.serverDurable?.conversationId as ConversationId | undefined;
        if (conversationId === undefined) continue;
        // Only a queued session needs its workspace read (a file read per session per open). One
        // with none (a former Oppi Control row) never resumes, so its work is fenced too.
        const noWorkspace = (): boolean =>
          !session.workspaceId || !this.storage.getWorkspace(session.workspaceId);
        if (this.isActive(session.id) || (queued.has(session.id) && !noWorkspace())) continue;
        // `startSession` opens the store after writing "starting": keep a live session's work, but
        // still fence a stopped one being reopened so leftover jobs stay aborted.
        const prior = this.starting.get(this.sessionKey(session.id))?.start?.priorStatus;
        if (prior !== undefined && prior !== "stopped" && prior !== "stopping") continue;
        for (const id of durableSessionConversations(session)) ids.add(id as ConversationId);
      }
      if (!ids.size) continue;
      const started = Date.now();
      await host.abortConversations(ids, { background: true });
      const elapsedMs = Date.now() - started;
      // A first start after an upgrade opens every store; only a slow fence is worth an info line.
      (elapsedMs >= FENCE_SLOW_MS ? log.info : log.debug)("sessions.fence_stopped", {
        storeId: host.storeId,
        count: ids.size,
        elapsedMs,
      });
    }
  }

  /**
   * Name the durable stores startup restores: those holding a session queued to resume. Runs
   * before the server accepts connections, so only these stores hold their scheduler until
   * restored, and a client's start of one of their sessions waits for its store's restore.
   */
  planDurableRestore(): Promise<void> {
    this.durableRestorePlan ??= this.planDurableRestoreNow();
    return this.durableRestorePlan;
  }

  private async planDurableRestoreNow(): Promise<void> {
    const runtime = await this.durableHarness;
    runtime.startupHeld = true;
    const queued = new Set(this.storage.listRestartResume().map((entry) => entry.sessionId));
    const byStore = new Map<string, Session[]>();
    for (const session of this.storage.listSessions()) {
      const storeId = durableStoreId(session);
      if (storeId === undefined || !hasServerDurableBinding(session)) continue;
      const sessions = byStore.get(storeId);
      if (sessions) sessions.push(session);
      else byStore.set(storeId, [session]);
    }
    for (const [storeId, sessions] of byStore) {
      if (!sessions.some((session) => queued.has(session.id))) continue;
      this.durableRestores.set(storeId, { sessions });
      for (const session of sessions) this.restoringSessions.add(session.id);
    }
    runtime.restoring = (storeId) => this.durableRestores.has(storeId);
  }

  /** Whether startup still restores this session (its store's restore resumes it). */
  restoresDurably(sessionId: string): boolean {
    return this.restoringSessions.has(sessionId);
  }

  /**
   * How clients see `session`: one startup has yet to restore reads `starting`, so a supervisor's
   * wait does not take its stored `stopped` for a settled session. Its stored row is unchanged.
   */
  presentRestoring(session: Session): Session {
    if (!this.restoresDurably(session.id)) return session;
    const queued = this.storage.listRestartResume().some((entry) => entry.sessionId === session.id);
    return queued ? { ...session, status: "starting" } : session;
  }

  /** Wait for the restore of the session's durable store, starting it now when it is pending. */
  private async awaitDurableRestore(sessionId: string): Promise<void> {
    if (!this.durableRestores.size) return;
    const storeId = durableStoreId(this.storage.getSession(sessionId) ?? {});
    if (storeId !== undefined) await this.restoreDurableStore(storeId);
  }

  /**
   * Restore every planned durable store, `RESTORE_CONCURRENCY` at a time, then open every
   * store's scheduler. Once `cancelled` (server shutdown) it starts no further store; those not
   * reached stay queued for the next start.
   */
  async resumeDurableSessions(cancelled: () => boolean = () => false): Promise<void> {
    await this.planDurableRestore();
    const runtime = await this.durableHarness;
    const startedAt = Date.now();
    const stores = this.durableRestores.size;
    const stopped = (): boolean => this.closed || cancelled();
    const order = [...this.durableRestores.keys()];
    const worker = async (): Promise<void> => {
      for (let storeId = order.shift(); storeId !== undefined; storeId = order.shift()) {
        if (stopped()) return;
        await this.restoreDurableStore(storeId);
      }
    };
    try {
      await Promise.all(Array.from({ length: RESTORE_CONCURRENCY }, worker));
      // A restore a client started on demand may still run.
      await Promise.all([...this.durableRestores.values()].map((restore) => restore.run));
    } finally {
      // A later call plans again from the queue as it is then.
      this.durableRestorePlan = undefined;
      if (!stopped()) await this.finishDurableStartup(runtime);
    }
    if (stores > 0)
      log.info("sessions.durable_restore_complete", { stores, elapsedMs: Date.now() - startedAt });
  }

  /**
   * Open every store's scheduler. A store still held (opened before startup named its stores, or
   * one whose restore failed) is fenced first; one that cannot be fenced is closed, never left to
   * run work no session is attached to.
   */
  private async finishDurableStartup(runtime: DurableHarness): Promise<void> {
    for (const host of runtime.openHosts().filter((open) => open.isResumeHeld)) {
      try {
        await this.fenceStopped([host]);
      } catch (error) {
        log.error("sessions.durable_startup_fence_failed", {
          storeId: host.storeId,
          error: safeErrorMessage(error),
        });
        await host.close().catch(() => undefined);
      }
    }
    await runtime.finishStartup();
  }

  /** Restore store `storeId` once; later callers share that run. Resolves at once when not pending. */
  private restoreDurableStore(storeId: string): Promise<void> {
    const restore = this.durableRestores.get(storeId);
    if (!restore) return Promise.resolve();
    restore.run ??= this.restoreDurableStoreNow(storeId, restore.sessions)
      .catch((error: unknown) => {
        log.error("sessions.durable_restore_failed", { storeId, error: safeErrorMessage(error) });
        // Shutdown keeps the queue for the next start.
        if (this.closed) return;
        // Sessions already attached are back. The rest stay stopped with the reason; the store
        // stays held until startup fences it (`finishDurableStartup`).
        const queued = new Set(this.storage.listRestartResume().map((entry) => entry.sessionId));
        for (const session of restore.sessions) {
          if (!queued.has(session.id)) continue;
          if (this.isActive(session.id)) this.storage.clearRestartResume(session.id);
          else abandonQueuedResume(this.storage, session.id, error);
        }
      })
      .finally(() => {
        this.durableRestores.delete(storeId);
        for (const session of restore.sessions) this.restoringSessions.delete(session.id);
      });
    return restore.run;
  }

  /** Attach the store's crash-resumed projections before enabling its scheduler. */
  private async restoreDurableStoreNow(storeId: string, bound: readonly Session[]): Promise<void> {
    const runtime = await this.durableHarness;
    const opened = await openQueuedStore(runtime, storeId, (hosts) => this.fenceStopped(hosts));
    for (const session of bound) {
      // Shutdown keeps every entry still queued for the next start.
      if (this.closed) return;
      // Only a workspace session resumes: a former Oppi Control row, which has none, stays stopped.
      const workspace = session.workspaceId
        ? this.storage.getWorkspace(session.workspaceId)
        : undefined;
      if (!workspace) continue;
      if (!this.storage.listRestartResume().some((entry) => entry.sessionId === session.id))
        continue;
      if (opened) {
        abandonQueuedResume(this.storage, session.id, opened.failure);
        continue;
      }
      try {
        await this.startSessionNow(session.id, workspace);
      } catch (error) {
        if (this.closed) return;
        abandonQueuedResume(this.storage, session.id, error);
      }
    }
    if (this.closed) return;
    for (;;) {
      const pending = new Set(this.storage.listRestartResume().map((entry) => entry.sessionId));
      const attachedStops = bound.filter((session) => {
        const workspaceGone = Boolean(
          session.workspaceId && !this.storage.getWorkspace(session.workspaceId),
        );
        return this.isActive(session.id) && (!pending.has(session.id) || workspaceGone);
      });
      const host = runtime.host(storeId);
      if (host) await this.fenceStopped([host]);
      if (!attachedStops.length) break;
      for (const session of attachedStops) await this.stopSession(session.id);
    }
    if (this.closed) return;
    for (const session of bound) this.storage.clearRestartResume(session.id);
    await runtime.host(storeId)?.releaseResume();
  }

  async stopAll(): Promise<void> {
    const sessionIds = Array.from(this.active.values()).map((active) => active.session.id);
    await Promise.all(sessionIds.map((sessionId) => this.stopSession(sessionId)));
  }

  // ─── State Queries ───

  isActive(sessionId: string): boolean {
    return this.active.has(this.sessionKey(sessionId));
  }

  isSessionConnected(sessionId: string): boolean {
    return this.isActive(sessionId);
  }

  /**
   * Whether a `ready` live session will start its next turn: a background job or supervised
   * child still waits to wake it, or the turn it started is not running yet. A job or child
   * clears its wake as it starts that turn, but status turns `busy` only on `agent_start`,
   * after Pi's before-start hooks, so the pending-work check closes that gap (auto-stop reads
   * the same pair). Any other status skips the backend read. A failed check reads as no wake:
   * a supervisor's wait must settle, not hang.
   */
  async awaitsNextTurn(sessionId: string): Promise<boolean> {
    const active = this.active.get(this.sessionKey(sessionId));
    if (!active) return false;
    return activeAwaitsNextTurn(active);
  }

  /** Number of bound session-stream subscribers for the active session. */
  getSubscriberCount(sessionId: string): number {
    return this.active.get(this.sessionKey(sessionId))?.subscribers.size ?? 0;
  }

  /** Set of session IDs currently held in memory (genuinely running). */
  getActiveSessionIds(): Set<string> {
    const ids = new Set<string>();
    for (const active of this.active.values()) {
      ids.add(active.session.id);
    }
    return ids;
  }

  getActiveSession(sessionId: string): Session | undefined {
    return this.active.get(this.sessionKey(sessionId))?.session;
  }

  /** Return replayable extension UI notifications and pending dialogs for stream re-subscribe. */
  getPendingUIRequestMessages(sessionId: string): ServerMessage[] {
    return buildPendingExtensionUIRequestMessages(this.active.get(this.sessionKey(sessionId)));
  }

  /** Inject a synthetic extension UI request into runtime state, then broadcast it. */
  injectExtensionUIRequest(
    sessionId: string,
    message: Extract<ServerMessage, { type: "extension_ui_request" }>,
  ): number {
    const key = this.sessionKey(sessionId);
    const active = this.active.get(key);
    if (!active) {
      return 0;
    }

    handleExtensionUIRequest(active, message, {
      broadcast: (broadcastMessage) => this.broadcast(key, broadcastMessage),
    });
    return active.subscribers.size;
  }

  /** Cancel a pending ask request. */
  cancelPendingAsk(sessionId: string): void {
    const key = this.sessionKey(sessionId);
    const active = this.active.get(key);
    if (!active) {
      return;
    }

    if (active.sdkBackend.cancelsExtensionUIOnAbort) return;
    cancelPendingAskRequest(active, {
      metrics: this.opsMetrics ?? undefined,
      deliver: (payload) => {
        const delivered = active.sdkBackend.respondToExtensionUIRequest(payload);
        if (typeof delivered !== "boolean")
          throw new Error("Backends with async UI answers must own Abort cancellation");
        return delivered;
      },
      broadcastSettled: (message) => this.broadcast(key, message),
    });
  }

  getEntryRenderers(sessionId: string): LiveEntryRendererSet | undefined {
    return this.active.get(this.sessionKey(sessionId))?.sdkBackend.getEntryRenderers();
  }

  /** Where history derives its cache-miss notices: set while the session's Pi settings show them. */
  getNotices(sessionId: string): NoticeSource | undefined {
    return noticeSource(this.active.get(this.sessionKey(sessionId))?.sdkBackend);
  }

  getToolFullOutputPath(sessionId: string, toolCallId: string): string | null {
    const active = this.active.get(this.sessionKey(sessionId));
    if (!active) {
      return null;
    }

    const normalizedToolCallId = toolCallId.trim();
    if (normalizedToolCallId.length === 0) {
      return null;
    }

    return active.toolFullOutputPaths.get(normalizedToolCallId) ?? null;
  }

  getToolPartialOutput(sessionId: string, toolCallId: string): string | null {
    const key = toolCallId.trim();
    return key
      ? (this.active.get(this.sessionKey(sessionId))?.toolOutputSnapshots.fullOutput(key) ?? null)
      : null;
  }

  /** Return the event ring for an active session (for utilization sampling). */
  getEventRing(sessionId: string): { length: number; capacity: number } | null {
    const active = this.active.get(this.sessionKey(sessionId));
    if (!active) return null;
    return { length: active.eventRing.length, capacity: active.eventRing.capacity };
  }

  getCurrentSeq(sessionId: string): number {
    return this.broadcaster.getCurrentSeq(this.sessionKey(sessionId));
  }

  getCatchUp(sessionId: string, sinceSeq: number): SessionCatchUpResponse | null {
    return this.broadcaster.getCatchUp(this.sessionKey(sessionId), sinceSeq);
  }

  hasPendingUIRequest(sessionId: string, requestId: string): boolean {
    return this.active.get(this.sessionKey(sessionId))?.pendingUIRequests.has(requestId) ?? false;
  }

  // ─── Idle Management ───

  private resetIdleTimer(key: string): void {
    this.lifecycleCoordinator.resetIdleTimer(key);
  }
}
