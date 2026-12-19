import type { AgentDefinition } from "./agent-launch-service.js";
import type { AgentBuiltinPluginFact } from "./agent-capabilities.js";
import type { SessionBackendEvent } from "./pi-events.js";
import { resolveSdkSessionCwdAsync, SdkBackend } from "./sdk-backend.js";
import {
  DURABLE_STORE_MISSING,
  durableSessionConversations,
  durableStoreId,
  requireDurableStoreId,
  usesDurableEngine,
} from "./session-runtime-capabilities.js";
import type { ConversationId } from "@earendil-works/pi-durable";
import type { DurableHarness, SessionHost } from "./durable-harness.js";
import type { DurableBackend as DurableBackendType } from "./durable-backend.js";
import { createLogger } from "./logger.js";
import { featureOn } from "./server-features.js";
import { safeErrorMessage } from "./log-utils.js";
import type { AgentBackend, BackendRunState } from "./agent-backend.js";
import { replayCacheMissHistory } from "./cache-miss.js";
import type { SdkUiBridge } from "./sdk-ui-bridge.js";
import {
  createRuntimeSessionStateScaffold,
  type RuntimeSessionStateScaffold,
} from "./session-runtime-state.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import type { SessionNotifyPort } from "./session-push-notifier.js";
import type { PhoneTools } from "./phone-tools.js";
import { NOTIFY_EXTENSION } from "../plugins/notify/contract.js";
import { applyLifecycle, isStopping } from "./session-lifecycle-state.js";
import { viewSessionBound } from "./plugin-views.js";
import type { SessionMessageQueueStore } from "./session-queue.js";
import { workspaceMountRoot } from "./session-work-root.js";
import { DurableOnlyError } from "./server-profile.js";
import type { Storage } from "./storage.js";
import type { Session, Workspace } from "./types.js";
import type { WorkspaceRuntime, WorkspaceSessionIdentity } from "./workspace-runtime.js";
import type { InlineExtension } from "@earendil-works/pi-coding-agent";

const log = createLogger({ base: { component: "session_start" } });

export interface SessionStartActiveSession extends Omit<
  RuntimeSessionStateScaffold<SessionMessageQueueStore>,
  "messageQueue"
> {
  messageQueue?: SessionMessageQueueStore;
  sdkBackend: AgentBackend;
  workspaceId: string;
  releaseDurableHold?: () => void;
}

export interface SessionStartCoordinatorDeps {
  storage: Storage;
  runtimeManager: WorkspaceRuntime;
  eventRingCapacity: number;
  getSkillPathResolver: () => ((skillNames: string[]) => Promise<string[]>) | null;
  /**
   * Oppi's own plugins and their tools, read from the server's catalog once and cached there. A
   * read-only Agent may not use one it did not name, and both engines compile from this answer.
   */
  getBuiltinPluginFacts?: () => Promise<readonly AgentBuiltinPluginFact[] | null>;
  getNotifyPort: () => SessionNotifyPort | null;
  /** Phone tools: the built-in `phone` MCP server of durable host sessions. */
  getPhoneTools?: () => PhoneTools | null;
  onPiEvent: (key: string, event: SessionBackendEvent) => void;
  /** A durable run's start or settle, which session status follows. */
  onRunState: (key: string, state: BackendRunState) => void;
  /** Tears the registered runtime down; a start that fails after registering ends through it. */
  onSessionEnd: (key: string, reason: string) => void | Promise<void>;
  registerActiveSession: (key: string, active: SessionStartActiveSession) => void;
  getActiveSession: (key: string) => SessionStartActiveSession | undefined;
  /**
   * A durable session's row changed under it (another branch, or a fallback model Oppi switched
   * to): tell its clients and its search row.
   */
  onConversationSwitched: (key: string) => void;
  persistSessionNow: (key: string, session: Session) => void;
  resetIdleTimer: (key: string) => void;
  bootstrapSessionState: (key: string) => Promise<void>;
  /** True once the owning SessionManager is closed for server shutdown. */
  isClosed?: () => boolean;
  metrics?: ServerTelemetry;
  durableHarness: () => Promise<DurableHarness>;
  /** Whether ordinary durable sessions are on now (`SessionManager.durableSessionsAvailable`). */
  durableSessionsAvailable: () => boolean;
  /** The `durable-only` profile, latched at startup (`SessionManager.durableOnly`): no classic start. */
  durableOnly: boolean;
  onUIBridgeReady?: (key: string, bridge: SdkUiBridge | undefined) => void;
  hasUI?: (key: string) => boolean;
  liveVoiceExtension?: (sessionId: string) => InlineExtension | undefined;
}

export class SessionStartCoordinator {
  constructor(private readonly deps: SessionStartCoordinatorDeps) {}

  /**
   * `isStopRequested` answers for the starting session's own stop race: the `starting` phase
   * owns it (`SessionManager.stopSession`), so a stop that wins ends this start without
   * registering a runtime, the same as a failed build.
   */
  async startSessionInner(
    key: string,
    sessionId: string,
    workspace?: Workspace,
    isStopRequested: () => boolean = () => false,
  ): Promise<Session> {
    const session = this.deps.storage.getSession(sessionId);
    if (!session) {
      throw new Error(`Session not found: ${sessionId}`);
    }

    const identity = this.buildWorkspaceIdentity(session, workspace);
    // No runtime exists before a start succeeds, so a failed start leaves the row stopped, or
    // failed when it showed a launch failure already.
    const failedStart = session.status === "error" ? "launch_failed" : "start_failed";
    const assertOpen = (): void => {
      if (this.deps.isClosed?.()) throw new Error("Server is stopping; session not started");
    };
    const endWithoutRuntime = (event: "start_failed" | "launch_failed"): void => {
      applyLifecycle(session, event);
      session.currentTurnStartedAt = undefined;
      session.lastActivity = Date.now();
      this.deps.persistSessionNow(key, session);
    };

    return this.deps.runtimeManager.withWorkspaceLock(identity.workspaceId, async () => {
      assertOpen();
      this.deps.runtimeManager.reserveSessionStart(identity);
      applyLifecycle(session, "start_begun");
      session.lastActivity = Date.now();
      this.deps.persistSessionNow(key, session);

      let abandoned = false;
      let registered = false;
      try {
        const createStart = Date.now();
        const agentDefinition = this.resolveAgentDefinition(session);
        const sandboxRequired =
          workspace?.runtime === "sandbox" ||
          session.launch?.target?.runtime === "sandbox" ||
          agentDefinition?.launchConstraints?.requiredRuntime === "sandbox";
        // The setting decides whether durable sessions can be created. A bound
        // conversation always resumes on DurableBackend; a durable request that
        // never bound one goes back to the classic SDK backend while it is off.
        if (
          session.serverDurable &&
          session.serverDurable.conversationId === undefined &&
          !this.deps.durableSessionsAvailable()
        ) {
          if (agentDefinition?.launchConstraints?.requiredEngine === "durable") {
            throw new Error(
              `Agent ${agentDefinition.name} runs only on the durable engine, and durable sessions are off on this server`,
            );
          }
          delete session.serverDurable;
          session.warnings = [
            ...(session.warnings ?? []),
            "Durable sessions are no longer available on this server; this session uses the classic engine",
          ];
        }
        if (session.serverDurable && sandboxRequired && workspace?.runtime !== "sandbox") {
          throw new Error("Server durable sandbox sessions require a sandbox workspace");
        }
        const useDurable = usesDurableEngine(session);
        // The one gate every classic start passes: a create, a resume, an import, a schedule run,
        // a promoted Mirror session, and a restart's resume of a running classic session.
        if (!useDurable && this.deps.durableOnly) {
          throw new DurableOnlyError("classic");
        }
        if (useDurable && durableStoreId(session) === undefined) {
          throw new Error(DURABLE_STORE_MISSING);
        }
        // Before anything below makes the sandbox's folder or boots its VM on it.
        if (workspace?.runtime === "sandbox") {
          const { assertSandboxWorkspaceFolder } = await import("./gondolin-manager.js");
          assertSandboxWorkspaceFolder(
            workspace,
            workspaceMountRoot(workspace, { create: false }),
            () => this.deps.storage.listWorkspaces(),
          );
        }
        const durableHarness = useDurable ? await this.deps.durableHarness() : undefined;
        const DurableBackend = useDurable
          ? (await import("./durable-backend.js")).DurableBackend
          : undefined;
        let durableHost: SessionHost | undefined;
        let releaseStart: (() => void) | undefined;
        if (DurableBackend && durableHarness) {
          const cwd = await resolveSdkSessionCwdAsync(workspace, session, {
            dataDir: this.deps.storage.getDataDir(),
          });
          const { durableStoreMetaFromSession } = await import("./durable-store.js");
          durableHost = await durableHarness.openHost(
            requireDurableStoreId(session),
            durableStoreMetaFromSession(session, cwd),
          );
          releaseStart = durableHost.retain("start");
        }
        let sdkBackend: AgentBackend;
        try {
          sdkBackend =
            DurableBackend && durableHarness && durableHost
              ? await this.createDurableBackend(key, durableHost, session, workspace)
              : await SdkBackend.create({
                  session,
                  workspace,
                  agentDefinition,
                  ...(this.deps.getBuiltinPluginFacts
                    ? { getBuiltinPluginFacts: this.deps.getBuiltinPluginFacts }
                    : {}),
                  onEvent: (event) => this.deps.onPiEvent(key, event),
                  onEnd: (reason) => this.deps.onSessionEnd(key, reason),
                  dataDir: this.deps.storage.getDataDir(),
                  listWorkspaces: () => this.deps.storage.listWorkspaces(),
                  getMobileOutputGuideSettings: () =>
                    this.deps.storage.getMobileOutputGuideSettings(),
                  mcpEnabled: () => featureOn(this.deps.storage.getConfig(), "mcp"),
                  metrics: this.deps.metrics,
                  getPromptHints: () => this.deps.storage.getConfig(),
                  onUIBridgeReady: (bridge) => this.deps.onUIBridgeReady?.(key, bridge),
                  hasUI: () => this.deps.hasUI?.(key) ?? false,
                  notify: this.deps.getNotifyPort() ?? undefined,
                  // The same switch as the plugin row's for durable sessions.
                  notifyEnabled: () =>
                    !(
                      this.deps.storage.getConfig().experimental?.durableExtensions?.disabled ?? []
                    ).includes(NOTIFY_EXTENSION),
                  ...(this.deps.liveVoiceExtension
                    ? { liveVoiceExtension: this.deps.liveVoiceExtension }
                    : {}),
                });
          this.deps.metrics?.record(
            "server.session_create",
            { duration_ms: Date.now() - createStart },
            {},
          );

          // Shutdown already ran stopAll() and cannot see this runtime. Drop it
          // without registering or persisting: after an in-process update
          // restart, a replacement server shares this storage and owns the row.
          if (this.deps.isClosed?.()) {
            abandoned = true;
            await sdkBackend.dispose().catch(() => undefined);
            assertOpen();
          }

          const activeSession: SessionStartActiveSession = {
            ...createRuntimeSessionStateScaffold<SessionMessageQueueStore>(
              session,
              this.deps.eventRingCapacity,
            ),
            sdkBackend,
            workspaceId: identity.workspaceId,
          };
          // The first answer after a restart or resume is compared with the last saved one.
          // Durable events start only after this, so no live answer can precede the seed.
          try {
            replayCacheMissHistory(
              activeSession.cacheMissTracker,
              await sdkBackend.cacheMissSeed(),
              sdkBackend.cacheMissModelPriceSource,
            );
          } catch (error) {
            log.warn("session_start.cache_miss_seed_failed", {
              sessionId: session.id,
              error: safeErrorMessage(error),
            });
          }

          // A stop requested while the start ran wins here, with no await before the runtime
          // registers: the start ends like a failed build, but resolves, since the stop is a
          // cooperative end (it dismisses startup dialogs to get here). No `ready` row is saved.
          if (isStopRequested()) {
            await sdkBackend.dispose().catch(() => undefined);
            endWithoutRuntime("start_failed");
            this.deps.runtimeManager.releaseSession(identity);
            return session;
          }

          if (sdkBackend.nativeMessageQueue) delete activeSession.messageQueue;
          if (durableHost) activeSession.releaseDurableHold = durableHost.retain("attach");
          this.deps.registerActiveSession(key, activeSession);
          registered = true;
          this.deps.runtimeManager.markSessionReady(identity);

          applyLifecycle(session, "start_registered");
          session.currentTurnStartedAt = undefined;
          session.lastActivity = Date.now();
          this.deps.persistSessionNow(key, session);
          this.deps.resetIdleTimer(key);

          if (DurableBackend && sdkBackend instanceof DurableBackend && durableHost) {
            await sdkBackend.startEvents();
            // Snapshot replay can restore a live turn. Persist it before serving
            // reads: event projection normally saves on a debounce, which would
            // otherwise expose the earlier ready row during crash recovery.
            this.deps.persistSessionNow(key, session);
            // submit/abort also enables this store's scheduler. Explicitly
            // resume after attaching the projection, never via a new user prompt.
            await durableHost.resume();
          }
          void this.deps.bootstrapSessionState(key);

          return session;
        } finally {
          releaseStart?.();
        }
      } catch (err) {
        if (registered) {
          // The runtime is registered and its backend runs: end it like any session end so the
          // failure leaves no live session behind. It saves `stopped`, which stays: the
          // failed-start status below describes a session with no runtime.
          try {
            await this.deps.onSessionEnd(key, "start_error");
          } catch (endError) {
            log.warn("session_start.cleanup_failed", {
              sessionId: session.id,
              error: safeErrorMessage(endError),
            });
          }
        }
        if (!abandoned && !registered) endWithoutRuntime(failedStart);
        this.deps.runtimeManager.releaseSession(identity);
        throw err;
      }
    });
  }

  private async createDurableBackend(
    key: string,
    host: SessionHost,
    session: Session,
    workspace: Workspace | undefined,
  ): Promise<DurableBackendType> {
    const { DurableBackend } = await import("./durable-backend.js");
    const phoneTools = this.deps.getPhoneTools?.();
    return DurableBackend.create({
      ...(await host.open()),
      host,
      session,
      workspace,
      agentDefinition: this.resolveAgentDefinition(session),
      ...(this.deps.getBuiltinPluginFacts
        ? { getBuiltinPluginFacts: this.deps.getBuiltinPluginFacts }
        : {}),
      dataDir: this.deps.storage.getDataDir(),
      listWorkspaces: () => this.deps.storage.listWorkspaces(),
      persistBinding: () => {
        this.deps.persistSessionNow(key, session);
        // A chat view opened before the chat had its conversation draws and follows it now.
        viewSessionBound(session.id);
      },
      onEvent: (event) => this.deps.onPiEvent(key, event),
      onRunState: (state) => this.deps.onRunState(key, state),
      onUIBridgeReady: (bridge) => this.deps.onUIBridgeReady?.(key, bridge),
      hasUI: () => this.deps.hasUI?.(key) ?? false,
      metrics: this.deps.metrics,
      getPromptHints: () => this.deps.storage.getConfig(),
      getMobileOutputGuideSettings: () => this.deps.storage.getMobileOutputGuideSettings(),
      mcpEnabled: () => featureOn(this.deps.storage.getConfig(), "mcp"),
      ...(phoneTools ? { phoneTools } : {}),
      navigation: {
        lock: (fn) =>
          this.deps.runtimeManager.withWorkspaceLock(
            this.resolveSessionWorkspaceId(session, workspace),
            fn,
          ),
        switchTo: (id) => this.switchDurableConversation(key, host, id),
      },
      // The Agent as it is now, so an edit to the list reaches a long-lived session.
      fallbackModels: () => this.currentAgentDefinition(session)?.sessionDefaults?.fallbackModels,
      onModelSwitched: () => {
        this.deps.persistSessionNow(key, session);
        this.deps.onConversationSwitched(key);
      },
    });
  }

  /**
   * Rebind an idle durable session to conversation `id`, its new current branch, which its
   * branch list already names: the row, then a new attachment on that branch, as a store
   * recovery re-attaches. A session stopping meanwhile keeps the attachment its stop ends. A
   * re-attach that fails ends the session, as a failed store recovery does: nothing would take
   * its input, and a Stop could not reach its branches through a disposed attachment. The
   * caller holds the workspace lock (`DurableNavigation.lock`).
   */
  private async switchDurableConversation(
    key: string,
    host: SessionHost,
    id: number,
  ): Promise<void> {
    const active = this.deps.getActiveSession(key);
    if (!active) throw new Error("The session is not running");
    const session = active.session;
    const left = session.serverDurable?.conversationId;
    const known = session.serverDurable?.branches ?? (left === undefined ? [] : [left]);
    const branches = known.includes(id) ? known : [...known, id];
    session.serverDurable = { ...session.serverDurable, conversationId: id, branches };
    this.deps.persistSessionNow(key, session);
    if (isStopping(session)) return;
    try {
      await this.reattachDurableLocked(key, active, host);
    } catch (error) {
      this.deps.onPiEvent(key, {
        type: "prompt_error",
        error: `This session could not switch branches: ${safeErrorMessage(error)}`,
      });
      for (const conversationId of durableSessionConversations(session)) {
        await host.abortConversation(conversationId as ConversationId).catch(() => undefined);
        await host.unbindSandboxEnv(conversationId as ConversationId, true).catch(() => undefined);
      }
      await this.deps.onSessionEnd(key, "branch_switch_failed");
      throw error;
    }
    // The session ended while it re-attached: its end disposed the attachment it had then.
    if (this.deps.getActiveSession(key) !== active) {
      await active.sdkBackend.dispose().catch(() => undefined);
      return;
    }
    this.deps.onConversationSwitched(key);
  }

  /**
   * Swap a running durable session onto its store's reopened Harness after a storage error
   * closed the old one. Same as a start's attach, minus status changes: the session stays
   * active, and the new projection replays the conversation's live state to the socket.
   */
  async reattachDurable(
    key: string,
    active: SessionStartActiveSession,
    host: SessionHost,
  ): Promise<void> {
    await this.deps.runtimeManager.withWorkspaceLock(active.workspaceId, () =>
      this.reattachDurableLocked(key, active, host),
    );
  }

  private async reattachDurableLocked(
    key: string,
    active: SessionStartActiveSession,
    host: SessionHost,
  ): Promise<void> {
    const session = active.session;
    const workspace = session.workspaceId
      ? this.deps.storage.getWorkspace(session.workspaceId)
      : undefined;
    // The old projection watched the failed Harness; its teardown may only find it closed.
    await active.sdkBackend.detachForRestart?.().catch((error: unknown) => {
      log.warn("session_start.durable_detach_failed", {
        sessionId: session.id,
        error: safeErrorMessage(error),
      });
    });
    const release = host.retain("reattach");
    try {
      const backend = await this.createDurableBackend(key, host, session, workspace);
      active.sdkBackend = backend;
      await backend.startEvents();
      this.deps.persistSessionNow(key, session);
      await host.resume();
    } finally {
      release();
    }
  }

  /** The session's saved Agent's current definition; undefined without one or once deleted. */
  private currentAgentDefinition(session: Session): AgentDefinition | undefined {
    const agentId = session.launch?.agentId;
    return agentId
      ? this.deps.storage.getAgentDefinitionStore().getAgent(agentId)?.definition
      : undefined;
  }

  private resolveAgentDefinition(session: Session): AgentDefinition | undefined {
    const agentId = session.launch?.agentId;
    if (!agentId) return undefined;
    const store = this.deps.storage.getAgentDefinitionStore();
    const agentVersion = session.launch?.agentVersion;
    let definition: AgentDefinition | undefined;
    if (agentVersion !== undefined) {
      definition = store.getAgentVersion(agentId, agentVersion)?.definition;
    }
    definition = definition ?? store.getAgent(agentId)?.definition;
    return definition;
  }

  buildWorkspaceIdentity(session: Session, workspace?: Workspace): WorkspaceSessionIdentity {
    return {
      workspaceId: this.resolveSessionWorkspaceId(session, workspace),
      sessionId: session.id,
    };
  }

  resolveSessionWorkspaceId(session: Session, workspace?: Workspace): string {
    if (workspace?.id && workspace.id.trim().length > 0) {
      return workspace.id;
    }

    if (session.workspaceId && session.workspaceId.trim().length > 0) {
      return session.workspaceId;
    }

    return `session-${session.id}`;
  }
}
