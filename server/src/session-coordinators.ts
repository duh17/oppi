import { trustedSessionAttachmentSourceRoots } from "./chat-attachments.js";
import type { InlineExtension } from "@earendil-works/pi-coding-agent";
import { applyHostEnv } from "./host-env.js";
import type { MobileRendererRegistry } from "./shared/mobile-renderer.js";
import type { BackendRunState } from "./agent-backend.js";
import type { SessionBackendEvent } from "./pi-events.js";
import type { ProgramStatusChangeListener } from "./program-status.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import type { PhoneTools } from "./phone-tools.js";
import type { SessionStartCoordinatorDeps } from "./session-start.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import {
  SessionAgentEventCoordinator,
  type SessionAgentEventState,
} from "./session-agent-events.js";
import { SessionBroadcaster, type SessionBroadcastEvent } from "./session-broadcast.js";
import { SessionCommandCoordinator, type CommandSessionState } from "./session-commands.js";
import { SessionEventProcessor } from "./session-events.js";
import { SessionInputCoordinator, type SessionInputSessionState } from "./session-input.js";
import {
  SessionLifecycleCoordinator,
  type SessionLifecycleCoordinatorDeps,
  type SessionLifecycleSessionState,
} from "./session-lifecycle.js";
import { SessionMessageQueueCoordinator, type SessionMessageQueueState } from "./session-queue.js";
import { SessionStartCoordinator, type SessionStartActiveSession } from "./session-start.js";
import { SessionStateCoordinator } from "./session-state.js";
import {
  SessionStopFlowCoordinator,
  type SessionStopFlowSessionState,
} from "./session-stop-flow.js";
import { SessionStopCoordinator, type SessionStopTimers } from "./session-stop.js";
import { SessionTurnCoordinator } from "./session-turns.js";
import type { Storage } from "./storage.js";
import { attachmentWorkRoot } from "./session-work-root.js";
import { resolveUploadStoreConfig } from "./uploads/local-upload-store.js";
import type { ServerConfig, ServerMessage, Session } from "./types.js";
import type { WorkspaceRuntime } from "./workspace-runtime.js";
import type { SessionRuntimeTransactionPermit } from "./session-runtime-transaction.js";
import type { SdkUiBridge } from "./sdk-ui-bridge.js";
import type { DurableHarness } from "./durable-harness.js";

export interface SessionCoordinatorBundle {
  broadcaster: SessionBroadcaster;
  eventProcessor: SessionEventProcessor;
  stopCoordinator: SessionStopCoordinator;
  stateCoordinator: SessionStateCoordinator;
  commandCoordinator: SessionCommandCoordinator;
  startCoordinator: SessionStartCoordinator;
  lifecycleCoordinator: SessionLifecycleCoordinator;
  inputCoordinator: SessionInputCoordinator;
  turnCoordinator: SessionTurnCoordinator;
  queueCoordinator: SessionMessageQueueCoordinator;
  agentEventCoordinator: SessionAgentEventCoordinator;
  stopFlowCoordinator: SessionStopFlowCoordinator;
}

export interface SessionCoordinatorBundleDeps {
  storage: Storage;
  config: ServerConfig;
  runtimeManager: WorkspaceRuntime;
  active: Map<string, SessionStartActiveSession>;
  mobileRenderers: MobileRendererRegistry;
  /** Lazy accessor for server telemetry. */
  getMetrics?: () => ServerTelemetry | null;
  eventRingCapacity: number;
  stopAbortTimeoutMs: number;
  stopAbortRetryTimeoutMs: number;
  stopSessionGraceMs: number;
  stopSessionBoundMs: number;
  stopTimers?: SessionStopTimers;
  getContextWindowResolver: () => ((modelId: string) => number) | null;
  getSkillPathResolver: () => ((skillNames: string[]) => Promise<string[]>) | null;
  getBuiltinPluginFacts: NonNullable<SessionStartCoordinatorDeps["getBuiltinPluginFacts"]>;
  getNotifyPort: () => SessionNotifyPort | null;
  /** Phone tools, set by the server once it built them. */
  getPhoneTools?: () => PhoneTools | null;
  emitSessionEvent: (payload: SessionBroadcastEvent) => void;
  onProgramStatusChange?: ProgramStatusChangeListener;
  onPiEvent: (key: string, event: SessionBackendEvent) => void;
  onRunState: (key: string, state: BackendRunState) => void;
  /** A durable session now runs on another branch (`SessionStartCoordinatorDeps`). */
  onConversationSwitched: (key: string) => void;
  onSessionEnd: (key: string, reason: string, stopConfirmationReason?: string) => Promise<void>;
  persistSessionNow: (key: string, session: Session) => void;
  markSessionDirty: (key: string) => void;
  resetIdleTimer: (key: string) => void;
  bootstrapSessionState: (key: string) => Promise<void>;
  isClosed: () => boolean;
  sendCommand: (
    key: string,
    command: Record<string, unknown>,
    permit?: SessionRuntimeTransactionPermit,
    onPreflightAccepted?: () => void,
  ) => void | Promise<unknown>;
  broadcast: (key: string, message: ServerMessage) => void;
  stopSession: (sessionId: string) => Promise<void>;
  autoStopSession: SessionLifecycleCoordinatorDeps["autoStopSession"];
  /** Called when a session's firstMessage is first captured. */
  /** Server telemetry for session lifecycle timing. */
  metrics?: ServerTelemetry;
  durableHarness: () => Promise<DurableHarness>;
  /** Whether ordinary durable sessions are on now (`SessionManager.durableSessionsAvailable`). */
  durableSessionsAvailable: () => boolean;
  /** The `durable-only` profile, latched at startup (`SessionManager.durableOnly`). */
  durableOnly: boolean;
  onUIBridgeReady?: (key: string, bridge: SdkUiBridge | undefined) => void;
  hasUI?: (key: string) => boolean;
  takeStartupUIRequests?: (
    key: string,
  ) => SessionStartActiveSession["pendingUIRequests"] | undefined;
  getLiveVoiceExtension?: () => ((sessionId: string) => InlineExtension) | undefined;
}

export function createSessionCoordinatorBundle(
  deps: SessionCoordinatorBundleDeps,
): SessionCoordinatorBundle {
  const broadcaster = new SessionBroadcaster({
    getActiveSession: (key) => deps.active.get(key),
    emitSessionEvent: (payload) => deps.emitSessionEvent(payload),
    saveSession: (session) => deps.storage.saveSession(session),
    getStoredSession: (sessionId) => deps.storage.getSession(sessionId),
    onProgramStatusChange: deps.onProgramStatusChange,
  });

  const eventProcessor = new SessionEventProcessor({
    storage: deps.storage,
    mobileRenderers: deps.mobileRenderers,
    broadcast: (key, message) => broadcaster.broadcast(key, message),
    persistSessionNow: (key, session) => deps.persistSessionNow(key, session),
    markSessionDirty: (key) => deps.markSessionDirty(key),
    onProgramStatusChange: deps.onProgramStatusChange,
    metrics: deps.metrics,
  });

  const stopCoordinator = new SessionStopCoordinator(
    {
      getActiveSession: (key) => deps.active.get(key),
      persistSessionNow: (key, session) => broadcaster.persistSessionNow(key, session),
      broadcast: (key, message) => broadcaster.broadcast(key, message),
      handleSessionEnd: (key, reason, stopConfirmationReason) =>
        deps.onSessionEnd(key, reason, stopConfirmationReason),
    },
    deps.stopAbortTimeoutMs,
    deps.stopAbortRetryTimeoutMs,
    deps.stopTimers,
  );

  const stateCoordinator = new SessionStateCoordinator({
    storage: deps.storage,
    getContextWindowResolver: () => deps.getContextWindowResolver(),
    persistSessionNow: (key, session) => deps.persistSessionNow(key, session),
  });

  const commandCoordinator = new SessionCommandCoordinator({
    getActiveSession: (key) => deps.active.get(key) as CommandSessionState | undefined,
    persistSessionNow: (key, session) => deps.persistSessionNow(key, session),
    broadcast: (key, message) => deps.broadcast(key, message),
    applyPiStateSnapshot: (session, state) => stateCoordinator.applyPiStateSnapshot(session, state),
    getContextWindowResolver: () => deps.getContextWindowResolver(),
    reloadRuntimeConfig: () => {
      applyHostEnv(deps.storage.getConfig());
    },
  });

  const startCoordinator = new SessionStartCoordinator({
    storage: deps.storage,
    runtimeManager: deps.runtimeManager,
    durableHarness: deps.durableHarness,
    durableSessionsAvailable: deps.durableSessionsAvailable,
    durableOnly: deps.durableOnly,
    eventRingCapacity: deps.eventRingCapacity,
    getSkillPathResolver: () => deps.getSkillPathResolver(),
    getBuiltinPluginFacts: deps.getBuiltinPluginFacts,
    getNotifyPort: () => deps.getNotifyPort(),
    getPhoneTools: () => deps.getPhoneTools?.() ?? null,
    onPiEvent: (key, event) => deps.onPiEvent(key, event),
    onRunState: (key, state) => deps.onRunState(key, state),
    onSessionEnd: (key, reason) => deps.onSessionEnd(key, reason),
    getActiveSession: (key) => deps.active.get(key),
    onConversationSwitched: (key) => deps.onConversationSwitched(key),
    registerActiveSession: (key, active) => {
      // Unawaited session_start dialogs still belong to this bridge after activation.
      const requests = deps.takeStartupUIRequests?.(key);
      if (requests) active.pendingUIRequests = requests;
      deps.active.set(key, active);
    },
    onUIBridgeReady: deps.onUIBridgeReady,
    hasUI: deps.hasUI,
    persistSessionNow: (key, session) => deps.persistSessionNow(key, session),
    resetIdleTimer: (key) => deps.resetIdleTimer(key),
    bootstrapSessionState: (key) => deps.bootstrapSessionState(key),
    isClosed: deps.isClosed,
    metrics: deps.metrics,
    liveVoiceExtension: (sessionId) => deps.getLiveVoiceExtension?.()?.(sessionId),
  });

  const lifecycleCoordinator = new SessionLifecycleCoordinator({
    getActiveSession: (key) => deps.active.get(key) as SessionLifecycleSessionState | undefined,
    removeActiveSession: (key) => deps.active.delete(key),
    endStop: (stop) => stopCoordinator.endStop(stop),
    broadcast: (key, message) => deps.broadcast(key, message),
    persistSessionNow: (key, session) => deps.persistSessionNow(key, session),
    releaseSession: (identity) => deps.runtimeManager.releaseSession(identity),
    stopSession: (sessionId) => deps.stopSession(sessionId),
    autoStopSession: (sessionId, guard) => deps.autoStopSession(sessionId, guard),
    getSessionIdleTimeoutMs: () => deps.runtimeManager.getLimits().sessionIdleTimeoutMs,
    metrics: deps.metrics,
  });

  const turnCoordinator = new SessionTurnCoordinator({
    broadcast: (key, message) => broadcaster.broadcast(key, message),
  });

  const resolveWorkspaceRoot = (session: Session): Promise<string | null> =>
    attachmentWorkRoot(session, deps.storage);

  const uploadStoreConfig = resolveUploadStoreConfig(deps.config);

  const queueCoordinator = new SessionMessageQueueCoordinator({
    getActiveSession: (key) => deps.active.get(key) as SessionMessageQueueState | undefined,
    broadcast: (key, message) => deps.broadcast(key, message),
    resolveWorkspaceRoot,
    uploadStoreConfig,
  });

  const inputCoordinator = new SessionInputCoordinator({
    config: deps.config,
    getActiveSession: (key) => deps.active.get(key) as SessionInputSessionState | undefined,
    turnCoordinator,
    sendCommand: (key, command, permit, onPreflightAccepted) =>
      deps.sendCommand(key, command, permit, onPreflightAccepted),
    modelRecipient: async (key) => deps.active.get(key)?.sdkBackend.modelRecipient(),
    uploadStoreConfig,
    enqueueQueuedMessage: (
      key,
      kind,
      message,
      attachments,
      idHint,
      sdkMessage,
      sdkImages,
      context,
    ) =>
      queueCoordinator.enqueueQueuedMessage(
        key,
        kind,
        message,
        attachments,
        idHint,
        sdkMessage,
        sdkImages,
        context,
      ),
    resolveWorkspaceRoot,
    assertModelTurnAdmissionAllowed: (key) => queueCoordinator.assertModelTurnAdmissionAllowed(key),
  });

  const agentEventCoordinator = new SessionAgentEventCoordinator({
    getActiveSession: (key) => deps.active.get(key) as SessionAgentEventState | undefined,
    eventProcessor,
    stopCoordinator,
    turnCoordinator,
    broadcast: (key, message) => deps.broadcast(key, message),
    resetIdleTimer: (key) => deps.resetIdleTimer(key),
    handleSessionSettled: (key) => lifecycleCoordinator.handleSessionSettled(key),
    refreshQueuedMessages: (key) => queueCoordinator.refreshQueuedMessages(key),
    markQueuedMessageStarted: (key, message) =>
      queueCoordinator.markQueuedMessageStarted(key, message),
    schedulePostCompactionQueueFlush: (key) =>
      queueCoordinator.schedulePostCompactionQueueFlush(key),
    resumeQueuedCompactions: (key) => commandCoordinator.resumeQueuedCompactions(key),
    dataDir: deps.storage.getDataDir(),
    trustedAttachmentSourceRoots: trustedSessionAttachmentSourceRoots(),
  });

  const stopFlowCoordinator = new SessionStopFlowCoordinator(
    {
      runtimeManager: deps.runtimeManager,
      getActiveSession: (key) => deps.active.get(key) as SessionStopFlowSessionState | undefined,
      stopCoordinator,
      broadcast: (key, message) => deps.broadcast(key, message),
      clearQueueOnAbort: (key, permit) => queueCoordinator.clearQueueOnAbort(key, permit),
      acceptQueueClearOnAbort: (clear) => queueCoordinator.acceptQueueClearOnAbort(clear),
      restoreQueueAfterAbortFailure: (clear, permit) =>
        queueCoordinator.restoreQueueAfterAbortFailure(clear, permit),
    },
    deps.stopSessionGraceMs,
    deps.stopSessionBoundMs,
  );

  return {
    broadcaster,
    eventProcessor,
    stopCoordinator,
    stateCoordinator,
    commandCoordinator,
    startCoordinator,
    lifecycleCoordinator,
    inputCoordinator,
    turnCoordinator,
    queueCoordinator,
    agentEventCoordinator,
    stopFlowCoordinator,
  };
}
