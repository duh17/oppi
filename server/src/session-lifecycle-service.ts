import { existsSync, realpathSync } from "node:fs";
import { access, readFile, realpath, rm, unlink } from "node:fs/promises";
import { resolve } from "node:path";

import {
  AgentLaunchService,
  DelegationPolicyError,
  type AgentDefinition,
  type AgentLaunchResult,
  type ThinkingLevel,
} from "./agent-launch-service.js";
import { AgentConfigurationError } from "./agent-launch-errors.js";
import { HttpStatusError } from "./http-status-error.js";
import { RuntimeDisconnectedError, type RuntimeCommand } from "./agent-runtime-transport.js";
import { isControlConversation, newControlSessionRow } from "./control-session.js";
import { isPathWithinRoot } from "./path-utils.js";
import {
  canResumeStoppedMirrorAsOppi,
  promoteStoppedMirrorToOppi,
} from "./mirror-session-resume.js";
import {
  deleteCatalogedLocalSessionPaths,
  invalidateLocalSessionsCache,
  validateCwdAlignment,
  validateLocalSessionPath,
} from "./local-sessions.js";
import { safeErrorMessage } from "./log-utils.js";
import { isRequiredModelUnavailableError } from "./model-resolution.js";
import { createLogger } from "./logger.js";
import type { DurableSessionAccess } from "./durable-session-access.js";
import type { SessionRuntimes } from "./runtime-router.js";
import { forkPiSessionFrom, resolveSdkSessionCwdAsync } from "./sdk-backend.js";
import { deleteSessionAttachments } from "./session-attachments.js";
import { sessionWorkRoot } from "./session-work-root.js";
import {
  DEFAULT_SESSION_JSONL_META_READ_BYTES,
  readSessionJsonlMeta,
} from "./session-jsonl-meta.js";
import { applyLifecycle } from "./session-lifecycle-state.js";
import { resolveInitialChatModel } from "./session-model-selection.js";
import { durableStoreId, requireDurableStoreId } from "./session-runtime-capabilities.js";
import type { Storage } from "./storage.js";
import type {
  ChatAttachmentRef,
  PromptContextItem,
  Session,
  SessionEngine,
  Workspace,
} from "./types.js";
import {
  listWorkspaceWorktrees,
  workspaceHasPendingWorktreeClaim,
  WorkspaceWorktreeError,
} from "./worktrees.js";

const CONTROL_LAUNCH_LEASE_OWNER = "control-session-create";
const CONTROL_LAUNCH_LEASE_TTL_MS = 2 * 60_000;

const log = createLogger({ base: { component: "session_lifecycle" } });

export const WORKTREE_REBIND_NOTICE = "Resuming on Main checkout. The worktree is gone.";

const pendingWorktreeRebindNotices = new Set<string>();

function stashWorktreeRebindNotice(sessionId: string): void {
  pendingWorktreeRebindNotices.add(sessionId);
}

/** One-shot in-memory notice. HTTP resume and focused open do not share a service instance. */
export function takePendingWorktreeRebindNotice(sessionId: string): boolean {
  return pendingWorktreeRebindNotices.delete(sessionId);
}

type WorktreeBindingState =
  "main" | "available" | "unavailable" | "main-missing" | "inspection-failed" | "pending-removal";

const REBIND_BLOCKING_STATUSES = new Set<Session["status"]>(["busy", "starting", "stopping"]);

export type OpenSessionOwner = "oppi" | "pi-tui";

export interface OpenSessionResult {
  session: Session;
  owner: OpenSessionOwner;
  startedSession: boolean;
  rebound: boolean;
}

export interface StopSessionResult {
  session: Session | undefined;
  storedStopOnly: boolean;
}

export interface ForkSessionResult {
  session: Session;
}

export interface DeleteSessionResult {
  session: Session;
  deleted: {
    sqliteMetadata: boolean;
    localPiJsonlFiles: number;
    workspaceAttachmentCopies: boolean;
    generatedMediaAttachments: boolean;
  };
}

export interface ImportLocalSessionResult {
  session: Session;
  created: boolean;
}

export interface CreateWorkspaceSessionResult {
  session: Session;
  createdSession: Session;
  summarySession?: Session;
  prompted?: boolean;
  launchKind?: AgentLaunchResult["kind"];
}

/**
 * Whether this server can bring the session back after its own restart. Pi TUI
 * mirrors reconnect from their terminal, and incognito sessions have no
 * transcript to resume.
 */
export function canResumeAfterServerRestart(session: Session): boolean {
  if (session.ephemeral) return false;
  if (session.runtime === "pi-tui") return false;
  return session.workspaceId !== undefined || isControlConversation(session);
}

export class SessionLifecycleError extends HttpStatusError {
  constructor(message: string, status = 500) {
    super(status, message);
  }
}

export interface SessionLifecycleServiceDeps {
  storage: Pick<
    Storage,
    | "claimSessionLaunchRecovery"
    | "createSession"
    | "deleteSession"
    | "clearHeldInputs"
    | "clearRestartResume"
    | "getDataDir"
    | "getSession"
    | "getWorkspace"
    | "findSessionByLaunchIdempotencyKey"
    | "listSessions"
    | "saveSession"
  >;
  sessions: {
    startSession(sessionId: string, workspace?: Workspace): Promise<Session>;
    sendPrompt(
      sessionId: string,
      message: string,
      opts?: {
        attachments?: ChatAttachmentRef[];
        context?: PromptContextItem[];
        clientTurnId?: string;
        requestId?: string;
      },
    ): Promise<unknown>;
    runCommand(sessionId: string, command: RuntimeCommand): Promise<unknown>;
    durableAccess: Pick<
      DurableSessionAccess,
      "forkServerDurableConversation" | "deleteUnusedServerDurableStore" | "abortServerDurableWork"
    >;
    stopSession(sessionId: string): Promise<void>;
    recordOwnerStop(sessionId: string): Promise<void>;
  };
  sessionRuntimes: Pick<
    SessionRuntimes,
    | "isSessionConnected"
    | "getSessionSnapshot"
    | "getActiveSession"
    | "refreshSessionState"
    | "stopSession"
    | "stopSessionIfActive"
  >;
  ensureSessionContextWindow: (session: Session) => Session;
  deleteSearchIndexSession?: (sessionId: string) => void;
  /** End the session's Live Voice calls, release their media, and forget their records. */
  endSessionVoiceCalls?: (sessionId: string) => Promise<void>;
}

/**
 * Application service for session lifecycle policy.
 *
 * Transport adapters call this instead of branching on Pi SDK versus terminal
 * mirror ownership. The methods preserve the current HTTP/WS wire behavior
 * while keeping runtime transition rules in one place.
 */
export class SessionLifecycleService {
  constructor(private readonly deps: SessionLifecycleServiceDeps) {}

  async createWorkspaceSession(params: {
    workspace: Workspace;
    name?: string;
    model?: string;
    prompt?: string;
    thinking?: string;
    tools?: string[];
    excludeTools?: string[];
    noTools?: "all" | "builtin";
    ephemeral?: boolean;
    worktreeId?: string;
    attachments?: ChatAttachmentRef[];
    idempotencyKey?: string;
    leaseOwner?: string;
    parentSessionId?: string;
    allowNestedDelegation?: boolean;
    autoStop?: boolean;
    engine?: SessionEngine;
    engineDefaulted?: boolean;
  }): Promise<CreateWorkspaceSessionResult> {
    // A plain workspace session is not a saved Agent: its tool policy is this launch's only.
    const inlineAgent: AgentDefinition = {
      name: params.name?.trim() || params.workspace.name || "Workspace session",
      sessionDefaults: {
        model: params.model,
        thinkingLevel: params.thinking as ThinkingLevel | undefined,
      },
    };
    const toolPolicy = {
      ...(params.tools ? { allowed: params.tools } : {}),
      ...(params.excludeTools ? { excluded: params.excludeTools } : {}),
      ...(params.noTools ? { noTools: params.noTools } : {}),
    };
    const launchService = new AgentLaunchService({
      storage: this.deps.storage,
      sessions: this.deps.sessions,
      ensureSessionContextWindow: this.deps.ensureSessionContextWindow,
    });

    let result: AgentLaunchResult;
    try {
      result = await launchService.launch({
        agent: inlineAgent,
        ...(Object.keys(toolPolicy).length ? { toolPolicy } : {}),
        target: { workspace: params.workspace, worktreeId: params.worktreeId },
        prompt: params.prompt,
        attachments: params.attachments,
        idempotencyKey: params.idempotencyKey,
        leaseOwner: params.leaseOwner,
        parentSessionId: params.parentSessionId,
        allowNestedDelegation: params.allowNestedDelegation,
        autoStop: params.autoStop,
        sessionName: params.name,
        ephemeral: params.ephemeral,
        engine: params.engine,
        engineDefaulted: params.engineDefaulted,
        source: "workspace-wrapper",
      });
    } catch (error) {
      if (error instanceof DelegationPolicyError) {
        throw new SessionLifecycleError(error.message, 409);
      }
      throw error;
    }

    if (result.kind === "launch_in_progress") {
      throw new SessionLifecycleError("launch_in_progress", 409);
    }
    if (result.kind === "launch_delivery_unknown") {
      throw new SessionLifecycleError("launch_delivery_unknown", 409);
    }

    return {
      session: result.session,
      createdSession: result.createdSession,
      summarySession: result.summarySession,
      ...(params.prompt?.trim() ? { prompted: result.promptDispatch === "delivered" } : {}),
      launchKind: result.kind,
    };
  }

  /**
   * Create a durable Oppi Control session (`serverDurable.role: "control"`, its own store) on
   * every server, whether or not `experimental.serverDurable` is on, and deliver its first
   * prompt when the request has one. The row is saved as `launching` before the start, so a
   * replay of the same launch key finds it and never delivers the prompt twice. Classic Pi
   * Control sessions are no longer created; existing ones still resume.
   */
  async createControlSession(params: {
    name?: string;
    model?: string;
    thinking?: string;
    prompt?: string;
    /** Places from panes, sent with the prompt (`prompt-context.ts`). */
    context?: PromptContextItem[];
    idempotencyKey?: string;
  }): Promise<CreateWorkspaceSessionResult> {
    const now = Date.now();
    const requestedModel = params.model?.trim() || undefined;
    const idempotencyKey = params.idempotencyKey?.trim() || undefined;
    if (idempotencyKey) {
      const existing = this.deps.storage.findSessionByLaunchIdempotencyKey(idempotencyKey);
      if (existing) return this.existingControlLaunch(existing, params.prompt, params.context);
    }
    const session = newControlSessionRow({
      now,
      name: params.name?.trim() || "Oppi Control",
      status: "ready",
      model: requestedModel,
      thinking: params.thinking,
      launch: {
        ...(requestedModel ? { modelPolicy: "required" as const } : {}),
        status: "launching",
        requestedAt: now,
        ...(idempotencyKey
          ? {
              idempotencyKey,
              lease: {
                owner: CONTROL_LAUNCH_LEASE_OWNER,
                acquiredAt: now,
                expiresAt: now + CONTROL_LAUNCH_LEASE_TTL_MS,
              },
            }
          : {}),
      },
    });
    try {
      this.deps.storage.saveSession(session);
    } catch (error) {
      const existing = idempotencyKey
        ? this.deps.storage.findSessionByLaunchIdempotencyKey(idempotencyKey)
        : undefined;
      if (existing) return this.existingControlLaunch(existing, params.prompt, params.context);
      throw error;
    }
    const createdSession = this.deps.ensureSessionContextWindow({ ...session });
    return this.finishControlLaunch(
      session,
      params.prompt,
      createdSession,
      "created",
      params.context,
    );
  }

  private async existingControlLaunch(
    existing: Session,
    requestedPrompt: string | undefined,
    context: PromptContextItem[] | undefined,
  ): Promise<CreateWorkspaceSessionResult> {
    if (!isControlConversation(existing)) {
      throw new SessionLifecycleError(
        "Control-session idempotency key belongs to a different session scope",
        409,
      );
    }
    const launch = existing.launch;
    if (launch?.status === "launching") {
      // `launching` is deliberately conservative. A process can die after Pi
      // accepts the prompt but before the delivered receipt is saved, and the
      // current persistence boundary cannot distinguish that from a pre-send
      // crash. Expiry releases contention, not permission to duplicate a turn.
      const leaseIsActive = launch.lease && launch.lease.expiresAt > Date.now();
      throw new SessionLifecycleError(
        leaseIsActive ? "launch_in_progress" : "launch_delivery_unknown",
        409,
      );
    }
    const shouldDispatchPersistedPrompt =
      Boolean(requestedPrompt?.trim()) && launch?.promptDispatch === "not_sent";
    if (shouldDispatchPersistedPrompt) {
      const now = Date.now();
      if (launch?.lease && launch.lease.expiresAt > now) {
        throw new SessionLifecycleError("launch_in_progress", 409);
      }
      const recovered = this.deps.storage.claimSessionLaunchRecovery(
        existing,
        CONTROL_LAUNCH_LEASE_OWNER,
        now,
        CONTROL_LAUNCH_LEASE_TTL_MS,
      );
      if (!recovered) throw new SessionLifecycleError("launch_in_progress", 409);
      const createdSession = this.deps.ensureSessionContextWindow(recovered);
      return this.finishControlLaunch(
        recovered,
        requestedPrompt,
        createdSession,
        "existing",
        context,
      );
    }
    const session = this.deps.ensureSessionContextWindow(existing);
    return {
      session,
      createdSession: session,
      ...(requestedPrompt?.trim()
        ? { prompted: existing.launch?.promptDispatch === "delivered" }
        : {}),
      launchKind: "existing",
    };
  }

  private async finishControlLaunch(
    session: Session,
    requestedPrompt: string | undefined,
    createdSession: Session,
    launchKind: "created" | "existing",
    context?: PromptContextItem[],
  ): Promise<CreateWorkspaceSessionResult> {
    const launch = session.launch;
    if (!launch) throw new SessionLifecycleError("Control session launch metadata is unavailable");
    const prompt = requestedPrompt?.trim();
    if (!prompt) {
      session.launch = {
        ...launch,
        status: "accepted",
        promptDispatch: "not_sent",
        completedAt: Date.now(),
        lease: undefined,
      };
      this.deps.storage.saveSession(session);
      return {
        session: this.deps.ensureSessionContextWindow(session),
        createdSession,
        launchKind,
      };
    }

    const turnId = launch.idempotencyKey ? `control-launch:${launch.idempotencyKey}` : undefined;
    try {
      await this.deps.sessions.startSession(session.id, undefined);
      await this.deps.sessions.sendPrompt(session.id, prompt, {
        ...(context ? { context } : {}),
        ...(turnId ? { clientTurnId: turnId, requestId: turnId } : {}),
      });
    } catch (error: unknown) {
      // SessionManager resolves sendPrompt only after authoritative preflight
      // acceptance. Errors here are therefore safe to persist as retryable.
      const failed = this.liveRow(session);
      if (isRequiredModelUnavailableError(error)) applyLifecycle(failed, "launch_failed");
      failed.launch = {
        ...launch,
        status: "failed",
        promptDispatch: "not_sent",
        promptError: error instanceof Error ? error.message : String(error),
        completedAt: Date.now(),
        lease: undefined,
      };
      this.deps.storage.saveSession(failed);
      return {
        session: this.deps.ensureSessionContextWindow(failed),
        createdSession,
        prompted: false,
        launchKind,
      };
    }

    // Do not catch this save with prompt preflight failures. If persistence
    // fails after acceptance, the durable row remains `launching`; recovery
    // must conservatively refuse redispatch because acceptance is ambiguous.
    const started = this.liveRow(session);
    started.firstMessage = prompt.slice(0, 200);
    started.launch = {
      ...launch,
      status: "accepted",
      promptDispatch: "delivered",
      completedAt: Date.now(),
      lease: undefined,
    };
    this.deps.storage.saveSession(started);
    const summarySession = this.deps.ensureSessionContextWindow(started);
    return {
      session: summarySession,
      createdSession,
      summarySession,
      prompted: true,
      launchKind,
    };
  }

  /**
   * The row a launch outcome is written to after a start: the runtime's live copy, which later
   * persists of the running session write back, else the stored row, which carries the
   * conversation binding the start saved.
   */
  private liveRow(session: Session): Session {
    return (
      this.deps.sessionRuntimes.getActiveSession(session.id) ??
      this.deps.storage.getSession(session.id) ??
      session
    );
  }

  async resumeWorkspaceSession(params: {
    session: Session;
    workspace: Workspace;
  }): Promise<OpenSessionResult> {
    const binding = await this.ensureManagedWorktreeBinding(params.session, params.workspace);
    const session = this.prepareMirrorSessionForOpen(binding.session);
    if (session.owner === "pi-tui") {
      const active =
        this.deps.sessionRuntimes.getSessionSnapshot(params.session.id) ?? binding.session;
      return {
        session: this.deps.ensureSessionContextWindow(active),
        owner: "pi-tui",
        startedSession: false,
        rebound: binding.rebound,
      };
    }

    if (!binding.rebound && this.deps.sessionRuntimes.isSessionConnected(params.session.id)) {
      const active = this.deps.sessionRuntimes.getActiveSession(params.session.id);
      return {
        session: active ? this.deps.ensureSessionContextWindow(active) : binding.session,
        owner: "oppi",
        startedSession: false,
        rebound: false,
      };
    }

    const started = await this.startManagedSession(binding.session, params.workspace);
    return {
      session: this.deps.ensureSessionContextWindow(started),
      owner: "oppi",
      startedSession: true,
      rebound: binding.rebound,
    };
  }

  /** Attach a durable Oppi Control session to a runtime. It has no workspace. */
  async resumeControlConversation(session: Session): Promise<OpenSessionResult> {
    if (session.workspaceId !== undefined || !isControlConversation(session)) {
      throw new SessionLifecycleError("Session is not a durable control session", 400);
    }
    if (this.deps.sessionRuntimes.isSessionConnected(session.id)) {
      const active = this.deps.sessionRuntimes.getActiveSession(session.id);
      return {
        session: active ? this.deps.ensureSessionContextWindow(active) : session,
        owner: "oppi",
        startedSession: false,
        rebound: false,
      };
    }

    const started = await this.startManagedSession(session, undefined);
    return {
      session: this.deps.ensureSessionContextWindow(started),
      owner: "oppi",
      startedSession: true,
      rebound: false,
    };
  }

  async openFocusedSession(params: {
    session: Session;
    workspace?: Workspace;
  }): Promise<OpenSessionResult> {
    const binding = await this.ensureManagedWorktreeBinding(params.session, params.workspace);
    const session = this.prepareMirrorSessionForOpen(binding.session);
    if (session.owner === "pi-tui") {
      const snapshot =
        this.deps.sessionRuntimes.getSessionSnapshot(params.session.id) ?? binding.session;
      return {
        session: this.deps.ensureSessionContextWindow(snapshot),
        owner: "pi-tui",
        startedSession: false,
        rebound: binding.rebound,
      };
    }

    const hadActiveSession =
      !binding.rebound && this.deps.sessionRuntimes.isSessionConnected(params.session.id);
    const started = await this.startManagedSession(binding.session, params.workspace);
    return {
      session: this.deps.ensureSessionContextWindow(started),
      owner: "oppi",
      startedSession: !hadActiveSession,
      rebound: binding.rebound,
    };
  }

  async importLocalSession(params: {
    workspace: Workspace;
    piSessionFile: string;
    name?: string;
    model?: string;
    worktreeId?: string;
  }): Promise<ImportLocalSessionResult> {
    const validation = validateLocalSessionPath(params.piSessionFile);
    if ("error" in validation) {
      throw new SessionLifecycleError(`Invalid session file: ${validation.error}`, 400);
    }

    // Read identity and CWD from the JSONL header for alignment/coalescing.
    const localHeader = await this.readLocalSessionHeader(validation.path);
    if (!localHeader?.cwd) {
      throw new SessionLifecycleError("Cannot read session CWD from file", 400);
    }

    if (!validateCwdAlignment(localHeader.cwd, params.workspace.hostMount)) {
      throw new SessionLifecycleError(
        `Session CWD (${localHeader.cwd}) is not within workspace path (${params.workspace.hostMount})`,
        400,
      );
    }

    // Extract name and first message from the local session JSONL.
    const localMeta = await this.readLocalSessionMeta(validation.path);
    const existingSession = this.findImportedSession({
      path: validation.path,
      sessionId: localHeader.sessionId,
    });
    if (existingSession) {
      existingSession.workspaceId = params.workspace.id;
      if (params.worktreeId) {
        existingSession.worktreeId = params.worktreeId;
      }
      existingSession.piSessionFile = validation.path;
      existingSession.piSessionFiles = Array.from(
        new Set([...(existingSession.piSessionFiles ?? []), validation.path]),
      );
      if (!existingSession.firstMessage && localMeta?.firstMessage) {
        existingSession.firstMessage = localMeta.firstMessage.slice(0, 200);
      }
      if (!existingSession.name && params.name) {
        existingSession.name = params.name;
      }
      this.deps.storage.saveSession(existingSession);
      invalidateLocalSessionsCache({ dataDir: this.deps.storage.getDataDir() });
      return {
        session: this.deps.ensureSessionContextWindow(existingSession),
        created: false,
      };
    }

    let sessionName = params.name;
    if (!sessionName) {
      sessionName = localMeta?.name || localMeta?.firstMessage?.slice(0, 80);
    }

    const modelSelection = resolveInitialChatModel({
      requestModel: params.model,
      // Imports preserve the source trace model when the client does not
      // explicitly override it. Undefined lets Pi restore the JSONL state.
    });
    if (!localHeader.sessionId) {
      throw new SessionLifecycleError("Cannot read session identity from file", 400);
    }
    const session = this.deps.storage.createSession(sessionName, modelSelection.model, {
      id: localHeader.sessionId,
    });

    session.workspaceId = params.workspace.id;
    if (params.worktreeId) {
      session.worktreeId = params.worktreeId;
    }
    if (localMeta?.firstMessage) {
      session.firstMessage = localMeta.firstMessage.slice(0, 200);
    }
    session.piSessionFile = validation.path;
    session.piSessionFiles = [validation.path];
    session.runtime = "pi-tui";
    // A terminal's Pi session: no runtime here until its bridge says hello.
    applyLifecycle(session, "runtime_ended");
    session.mirror = { status: "disconnected" };
    if (modelSelection.source === "request" && modelSelection.model) {
      session.model = modelSelection.model;
      const now = Date.now();
      session.launch = {
        source: "human",
        target: {
          workspaceId: params.workspace.id,
          ...(params.worktreeId ? { worktreeId: params.worktreeId } : {}),
          runtime: params.workspace.runtime === "sandbox" ? "sandbox" : "host",
        },
        model: modelSelection.model,
        modelPolicy: "required",
        status: "accepted",
        promptDispatch: "not_sent",
        requestedAt: now,
        completedAt: now,
      };
    }
    this.deps.storage.saveSession(session);
    invalidateLocalSessionsCache({ dataDir: this.deps.storage.getDataDir() });

    return {
      session: this.deps.ensureSessionContextWindow(session),
      created: true,
    };
  }

  async forkSession(params: {
    workspace: Workspace;
    sourceSession: Session;
    entryId: string;
    name?: string;
  }): Promise<ForkSessionResult> {
    const binding = await this.ensureManagedWorktreeBinding(params.sourceSession, params.workspace);
    const durableSource = params.sourceSession.serverDurable !== undefined;
    // Durable sources have no Pi session file or Pi tree state to refresh.
    if (!durableSource)
      await this.deps.sessionRuntimes.refreshSessionState(params.sourceSession.id);

    const latestSource = this.deps.storage.getSession(params.sourceSession.id) || binding.session;
    // A durable source forks its conversation first, so an unknown entry fails before any
    // Session row exists, and never falls back to a Pi JSONL fork.
    let forkConversationId: number | undefined;
    let sourceSessionFile: string | undefined;
    if (durableSource) {
      if (latestSource.serverDurable?.conversationId === undefined) {
        throw new SessionLifecycleError("Source session has no durable conversation to fork", 409);
      }
      forkConversationId = await this.deps.sessions.durableAccess.forkServerDurableConversation(
        latestSource.id,
        params.entryId,
      );
      if (forkConversationId === undefined) {
        throw new SessionLifecycleError("Fork entry not found in this session", 404);
      }
    } else {
      sourceSessionFile =
        latestSource.piSessionFile ||
        latestSource.piSessionFiles?.[latestSource.piSessionFiles.length - 1];
      if (!sourceSessionFile) {
        throw new SessionLifecycleError("Source session has no trace file to fork from", 409);
      }
    }

    const sourceName = latestSource.name?.trim() || `Session ${latestSource.id.slice(0, 8)}`;
    const requestedName = params.name?.trim();
    const forkName = (
      requestedName && requestedName.length > 0 ? requestedName : `Fork: ${sourceName}`
    ).slice(0, 160);

    const forkModelSelection = resolveInitialChatModel({
      sourceSessionModel: latestSource.model,
    });
    const forkSession = this.deps.storage.createSession(forkName, forkModelSelection.model);

    // Pi records file-level ancestry for forks in the JSONL header (`parentSession`).
    // Timeline forks stay independent root sessions in the workspace list.
    forkSession.workspaceId = params.workspace.id;
    if (latestSource.worktreeId) {
      forkSession.worktreeId = latestSource.worktreeId;
    }

    if (latestSource.thinkingLevel) forkSession.thinkingLevel = latestSource.thinkingLevel;
    if (latestSource.contextWindow) forkSession.contextWindow = latestSource.contextWindow;

    if (sourceSessionFile === undefined) {
      // Bound before start: the backend attaches to this conversation instead of creating one.
      forkSession.serverDurable = {
        storeId: requireDurableStoreId(latestSource),
        conversationId: forkConversationId,
      };
    } else {
      const forkCwd = await resolveSdkSessionCwdAsync(params.workspace, forkSession, {
        dataDir: this.deps.storage.getDataDir(),
      });
      let forkedFile: string;
      try {
        const forked = forkPiSessionFrom(sourceSessionFile, forkCwd, forkSession.id);
        if (!forked.sessionFile) {
          throw new SessionLifecycleError("Failed to create forked session file", 500);
        }
        forkedFile = forked.sessionFile;
      } catch (error: unknown) {
        this.deps.storage.deleteSession(forkSession.id);
        throw error;
      }
      forkSession.piSessionFile = forkedFile;
      forkSession.piSessionFiles = [forkedFile];
    }

    this.deps.storage.saveSession(forkSession);

    try {
      await this.deps.sessions.startSession(forkSession.id, params.workspace);
      if (sourceSessionFile !== undefined) {
        await this.deps.sessions.runCommand(forkSession.id, {
          type: "navigate_tree",
          targetId: params.entryId,
        });
        await this.deps.sessionRuntimes.refreshSessionState(forkSession.id);
      }
    } catch (error: unknown) {
      await this.deps.sessions.stopSession(forkSession.id).catch(() => {});
      this.deps.storage.deleteSession(forkSession.id);
      throw error;
    }

    const created = this.deps.storage.getSession(forkSession.id) || forkSession;
    return { session: this.deps.ensureSessionContextWindow(created) };
  }

  private async persistMainCheckoutRebind(params: {
    session: Session;
    workspace: Workspace;
  }): Promise<{ session: Session; rebound: boolean }> {
    this.assertSessionIdleForRebind(params.session);
    const wasConnected = this.deps.sessionRuntimes.isSessionConnected(params.session.id);
    if (wasConnected) {
      await this.deps.sessionRuntimes.stopSession(params.session.id);
    }

    const next: Session = {
      ...(this.deps.storage.getSession(params.session.id) ?? params.session),
    };
    next.worktreeId = "main";
    if (next.launch?.target) {
      const { worktreeId: _cleared, ...target } = next.launch.target;
      next.launch = { ...next.launch, target };
    }
    this.deps.storage.saveSession(next);
    stashWorktreeRebindNotice(next.id);
    if (!wasConnected) {
      return { session: this.hydratedSnapshot(next), rebound: true };
    }

    const started = await this.startManagedSession(next, params.workspace);
    return { session: this.deps.ensureSessionContextWindow(started), rebound: true };
  }

  async stopSession(session: Session): Promise<StopSessionResult> {
    // An explicit stop outranks a pending post-restart resume, including for
    // a session that is not running yet, and withdraws messages held for after it.
    this.deps.storage.clearRestartResume(session.id);
    this.deps.storage.clearHeldInputs(session.id);
    let storedStopOnly = false;
    const markStoredSessionStopped = (reason?: string): void => {
      storedStopOnly = true;
      // The stored row, not the caller's copy: a start this stop waited for saved its Pi session
      // file or durable binding there.
      const hydratedSession = this.deps.ensureSessionContextWindow(
        this.deps.storage.getSession(session.id) ?? session,
      );
      const stoppedAt = Date.now();
      applyLifecycle(hydratedSession, "runtime_ended");
      hydratedSession.currentTurnStartedAt = undefined;
      hydratedSession.lastActivity = stoppedAt;
      if (hydratedSession.runtime === "pi-tui") {
        hydratedSession.mirror = {
          ...(hydratedSession.mirror ?? { status: "disconnected" }),
          status: "disconnected",
          terminal: {
            ...(hydratedSession.mirror?.terminal ?? {}),
            disconnectedAt: hydratedSession.mirror?.terminal?.disconnectedAt ?? stoppedAt,
            disconnectReason: hydratedSession.mirror?.terminal?.disconnectReason ?? reason,
          },
        };
      }
      this.deps.storage.saveSession(hydratedSession);
    };

    try {
      if (session.runtime === "pi-tui") {
        if (this.deps.sessionRuntimes.isSessionConnected(session.id)) {
          await this.deps.sessionRuntimes.stopSession(session.id);
        } else {
          markStoredSessionStopped("oppi_stop_disconnected_terminal");
        }
      } else if (this.deps.sessionRuntimes.isSessionConnected(session.id)) {
        await this.deps.sessionRuntimes.stopSession(session.id);
      } else {
        // Not connected yet may still mean starting: the manager lets this stop win over the
        // start, and aborts a durable conversation that never attached.
        await this.deps.sessions.stopSession(session.id);
        markStoredSessionStopped();
      }
    } catch (error: unknown) {
      if (
        session.runtime === "pi-tui" &&
        error instanceof RuntimeDisconnectedError &&
        error.runtime === "pi-tui"
      ) {
        markStoredSessionStopped("oppi_stop_disconnected_terminal");
      } else {
        throw error;
      }
    }

    // The owner's Stop, not an idle child's auto-stop: it also dismisses a failure the parent's
    // subagent pill keeps under Needs You.
    if (session.serverDurable) await this.deps.sessions.recordOwnerStop(session.id);

    const updatedSession = this.deps.storage.getSession(session.id);
    return {
      session: updatedSession
        ? this.deps.ensureSessionContextWindow(updatedSession)
        : updatedSession,
      storedStopOnly,
    };
  }

  async deleteSession(session: Session): Promise<DeleteSessionResult> {
    // First, so a call cannot keep sending the caller's words into a session being deleted.
    await this.deps.endSessionVoiceCalls?.(session.id);
    await this.deps.sessionRuntimes.stopSessionIfActive(session.id);
    // Stop leaves background jobs running to wake the session; a deleted one has nothing to wake.
    // A store that cannot open (locked, corrupt, sealed) runs nothing either: delete goes on.
    const storeId = durableStoreId(session);
    if (storeId !== undefined) {
      try {
        await this.deps.sessions.durableAccess.abortServerDurableWork(session);
      } catch (error: unknown) {
        log.error("sessions.delete.durable_work_abort_failed", {
          sessionId: session.id,
          storeId,
          error: safeErrorMessage(error),
        });
      }
    }

    let deletedTracePaths: string[];
    let deletedWorkspaceAttachmentCopies: boolean;
    try {
      deletedTracePaths = await this.deleteReferencedLocalPiSessionJsonlFiles(session);
      if (deletedTracePaths.length > 0) {
        log.info("sessions.delete.local_pi_traces_deleted", {
          sessionId: session.id,
          deletedTraceCount: deletedTracePaths.length,
        });
      }
      deletedWorkspaceAttachmentCopies = await this.deleteWorkspaceSessionAttachmentCopies(session);
    } catch (error: unknown) {
      log.error("sessions.delete.files_delete_failed", {
        sessionId: session.id,
        error: safeErrorMessage(error),
      });
      throw new SessionLifecycleError("Failed to delete session files", 500);
    }

    const deletedSqliteMetadata = this.deps.storage.deleteSession(session.id);
    this.deps.deleteSearchIndexSession?.(session.id);
    const deletedGeneratedMediaAttachments = deleteSessionAttachments(
      this.deps.storage.getDataDir(),
      session.id,
    );
    // A durable store holds a whole session tree, so it goes with the tree's last session.
    // Removed after the row, so a failure leaves only an unreferenced store behind.
    if (storeId !== undefined) {
      try {
        if (await this.deps.sessions.durableAccess.deleteUnusedServerDurableStore(storeId))
          log.info("sessions.delete.durable_store_deleted", { sessionId: session.id, storeId });
      } catch (error: unknown) {
        log.error("sessions.delete.durable_store_delete_failed", {
          sessionId: session.id,
          storeId,
          error: safeErrorMessage(error),
        });
      }
    }

    return {
      session,
      deleted: {
        sqliteMetadata: deletedSqliteMetadata,
        localPiJsonlFiles: deletedTracePaths.length,
        workspaceAttachmentCopies: deletedWorkspaceAttachmentCopies,
        generatedMediaAttachments: deletedGeneratedMediaAttachments,
      },
    };
  }

  private hydratedSnapshot(session: Session): Session {
    return { ...this.deps.ensureSessionContextWindow(session) };
  }

  private async startManagedSession(
    session: Session,
    workspace: Workspace | undefined,
  ): Promise<Session> {
    try {
      return await this.deps.sessions.startSession(session.id, workspace);
    } catch (error) {
      if (error instanceof AgentConfigurationError) {
        // A focused-session open can target a previously announced shell. Keep
        // that row and its trace metadata intact; only pre-start launch checks
        // may discard a never-announced shell.
        this.persistStartFailure(session, (target) => {
          applyLifecycle(target, "launch_failed");
          if (target.launch) {
            target.launch = {
              ...target.launch,
              status: "failed",
              completedAt: Date.now(),
              promptDispatch: target.launch.promptDispatch ?? "not_sent",
              promptError: error.code,
              failure: error.toFailure(),
              lease: undefined,
            };
          }
        });
        throw new SessionLifecycleError(error.message, 422);
      }
      if (session.launch?.modelPolicy !== "required" || !isRequiredModelUnavailableError(error)) {
        throw error;
      }
      const message = error instanceof Error ? error.message : String(error);
      // Preserve the immutable launch receipt on restart failures. In particular, do not
      // rewrite a previously delivered prompt as not_sent or make model outages sticky.
      this.persistStartFailure(session, (target) => applyLifecycle(target, "launch_failed"));
      throw new SessionLifecycleError(message, 409);
    }
  }

  /**
   * Startup releases the session lock before this catch runs, so an offline set_model
   * can land in between. Apply failure fields to the stored row rather than saving the
   * pre-start snapshot, which would revert that model switch.
   */
  private persistStartFailure(session: Session, apply: (target: Session) => void): void {
    apply(session);
    const stored = this.deps.storage.getSession(session.id);
    if (stored) apply(stored);
    this.deps.storage.saveSession(stored ?? session);
  }

  private async inspectWorktreeBinding(
    session: Session,
    workspace?: Workspace,
  ): Promise<WorktreeBindingState> {
    const requested = session.worktreeId?.trim();
    if (!requested || requested === "main") return "main";
    if (!workspace) return "main-missing";
    // A pending removal is hidden from the catalog. That is not "gone": if the
    // remove fails, rebinding now would strand the session on the main checkout.
    const removalPending = (): boolean => workspaceHasPendingWorktreeClaim(workspace.id, requested);
    if (removalPending()) return "pending-removal";

    let worktrees;
    try {
      worktrees = await listWorkspaceWorktrees(workspace, {
        dataDir: this.deps.storage.getDataDir(),
        listingFailure: "throw",
      });
    } catch (error) {
      if (error instanceof WorkspaceWorktreeError) {
        if (removalPending()) return "pending-removal";
        return "inspection-failed";
      }
      throw error;
    }
    if (removalPending()) return "pending-removal";
    const main = worktrees.find((worktree) => worktree.isMain);
    if (!main || !main.isGitRepo || !existsSync(main.path)) return "main-missing";

    const worktree = worktrees.find((candidate) => candidate.id === requested);
    if (!worktree || !existsSync(worktree.path)) return "unavailable";
    return "available";
  }

  private assertSessionIdleForRebind(session: Session): void {
    const active = this.deps.sessionRuntimes.getActiveSession(session.id);
    if (
      REBIND_BLOCKING_STATUSES.has(session.status) ||
      (active && REBIND_BLOCKING_STATUSES.has(active.status))
    ) {
      throw new SessionLifecycleError(
        "Cannot rebind a session that is busy, starting, or stopping",
        409,
      );
    }
  }

  private async ensureManagedWorktreeBinding(
    session: Session,
    workspace?: Workspace,
  ): Promise<{ session: Session; rebound: boolean }> {
    const binding = await this.inspectWorktreeBinding(session, workspace);
    if (binding === "main" || binding === "available") {
      return { session, rebound: false };
    }
    if (binding === "pending-removal") {
      throw new SessionLifecycleError("Worktree removal is in progress", 409);
    }
    if (binding === "inspection-failed") {
      throw new SessionLifecycleError("Worktree inspection failed", 409);
    }
    if (session.runtime === "pi-tui") {
      throw new SessionLifecycleError("Session worktree is no longer available", 409);
    }
    if (binding === "main-missing" || !workspace) {
      throw new SessionLifecycleError("Workspace main checkout is unavailable", 409);
    }
    // A delegated child was launched into its worktree's source; moving it to the main checkout
    // would run work somewhere nobody asked for, so it fails closed instead.
    if (session.launch?.parentSessionId !== undefined) {
      throw new SessionLifecycleError(
        "This subagent's worktree is no longer available; it cannot continue in the main checkout",
        409,
      );
    }
    return this.persistMainCheckoutRebind({ session, workspace });
  }

  private prepareMirrorSessionForOpen(session: Session): { owner: OpenSessionOwner } {
    if (session.runtime !== "pi-tui") {
      return { owner: "oppi" };
    }

    const mirrorConnected = this.deps.sessionRuntimes.isSessionConnected(session.id);
    if (!canResumeStoppedMirrorAsOppi(session, mirrorConnected)) {
      return { owner: "pi-tui" };
    }

    promoteStoppedMirrorToOppi(session);
    this.deps.storage.saveSession(session);
    return { owner: "oppi" };
  }

  private canonicalSessionFilePath(path: string): string {
    const resolved = resolve(path);
    if (!existsSync(resolved)) return resolved;
    try {
      return realpathSync(resolved);
    } catch {
      return resolved;
    }
  }

  private sessionMatchesImportedIdentity(
    session: Session,
    identity: { path: string; sessionId?: string },
  ): boolean {
    if (identity.sessionId && session.id === identity.sessionId) {
      return true;
    }
    if (
      session.piSessionFile &&
      this.canonicalSessionFilePath(session.piSessionFile) === identity.path
    ) {
      return true;
    }
    return (session.piSessionFiles ?? []).some(
      (file) => this.canonicalSessionFilePath(file) === identity.path,
    );
  }

  private findImportedSession(identity: { path: string; sessionId?: string }): Session | undefined {
    return this.deps.storage
      .listSessions()
      .find((session) => this.sessionMatchesImportedIdentity(session, identity));
  }

  /** Read identity fields from a pi session JSONL header (first line). */
  private async readLocalSessionHeader(
    filePath: string,
  ): Promise<{ cwd: string; sessionId?: string } | null> {
    try {
      const content = await readFile(filePath, "utf8");
      const firstLine = content.split("\n")[0];
      if (!firstLine) return null;
      const header = JSON.parse(firstLine) as Record<string, unknown>;
      const cwd = typeof header.cwd === "string" ? header.cwd : "";
      if (!cwd) return null;
      return {
        cwd,
        ...(typeof header.id === "string" ? { sessionId: header.id } : {}),
      };
    } catch {
      return null;
    }
  }

  /** Read name and first message from a local JSONL session (first 16KB only). */
  private async readLocalSessionMeta(
    filePath: string,
  ): Promise<{ name?: string; firstMessage?: string } | null> {
    // Import keeps the raw firstMessage. Call sites slice to 200 for storage
    // and 80 for the fallback session name; truncation is not a file-format rule.
    // The shared reader uses a 16KB byte budget instead of reading the whole
    // file and slicing the decoded string, which matches the documented cap.
    const meta = readSessionJsonlMeta(filePath, {
      maxBytes: DEFAULT_SESSION_JSONL_META_READ_BYTES,
      stopWhen: ["name", "firstMessage"],
    });
    if (!meta.name && !meta.firstMessage) return null;
    return { name: meta.name, firstMessage: meta.firstMessage };
  }

  private async collectExistingSessionJsonlPaths(session: Session): Promise<string[]> {
    const candidates = [...(session.piSessionFiles ?? [])];
    if (session.piSessionFile) {
      candidates.push(session.piSessionFile);
    }

    const uniquePaths = Array.from(new Set(candidates));
    const existing = await Promise.all(
      uniquePaths.map(async (candidate) => ({
        candidate,
        exists: await pathExists(candidate),
      })),
    );

    return existing.filter((entry) => entry.exists).map((entry) => entry.candidate);
  }

  /**
   * The session's Pi JSONL trace files that `deleteSession` unlinks: the referenced ones that
   * exist and are local Pi session files. Other referenced paths are never deleted.
   */
  private async localPiTraceFiles(session: Session): Promise<string[]> {
    const existingPaths = await this.collectExistingSessionJsonlPaths(session);
    const traces = new Set<string>();

    for (const candidate of existingPaths) {
      const validation = validateLocalSessionPath(candidate);
      if ("error" in validation) {
        // Only local pi session files can reappear in local-session discovery.
        // Never unlink arbitrary paths from session metadata.
        log.debug("sessions.delete.skip_non_local_pi_trace", {
          sessionId: session.id,
          path: candidate,
          reason: validation.error,
        });
        continue;
      }
      traces.add(validation.path);
    }
    return Array.from(traces);
  }

  private async deleteReferencedLocalPiSessionJsonlFiles(session: Session): Promise<string[]> {
    const deletedPaths = await this.localPiTraceFiles(session);
    if (deletedPaths.length > 0) {
      deleteCatalogedLocalSessionPaths(deletedPaths, { dataDir: this.deps.storage.getDataDir() });
    }

    for (const target of deletedPaths) {
      await unlink(target);
    }

    if (deletedPaths.length > 0) {
      invalidateLocalSessionsCache({ dataDir: this.deps.storage.getDataDir() });
    }

    return deletedPaths;
  }

  private async deleteWorkspaceSessionAttachmentCopies(session: Session): Promise<boolean> {
    // Cleanup must never create the directory it is cleaning.
    const resolved = await sessionWorkRoot(session, this.deps.storage, { create: false });
    if (resolved.kind === "invalid-root") throw new Error(resolved.message);
    if (resolved.kind !== "ok") return false;
    const workRoot = resolved.root;

    const workRootReal = await realpath(workRoot);
    const attachmentsRoot = resolve(workRootReal, ".pi", "attachments");
    const sessionAttachmentsDir = resolve(attachmentsRoot, session.id);
    if (!isPathWithinRoot(sessionAttachmentsDir, attachmentsRoot)) {
      throw new Error("Refusing to delete session attachments outside workspace attachment root");
    }

    const existed = await pathExists(sessionAttachmentsDir);
    await rm(sessionAttachmentsDir, { recursive: true, force: true });
    return existed;
  }
}

async function pathExists(path: string): Promise<boolean> {
  try {
    await access(path);
    return true;
  } catch {
    return false;
  }
}
