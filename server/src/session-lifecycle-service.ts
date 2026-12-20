import { existsSync, realpathSync } from "node:fs";
import { access, open, readFile, realpath, rm, unlink } from "node:fs/promises";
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
import { KeyedMutex } from "./keyed-mutex.js";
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
import { VaultUnavailableError } from "./vault/errors.js";
import { createLogger } from "./logger.js";
import {
  MAX_PI_IMPORT_FILE_BYTES,
  PiSessionFileError,
  readPiSessionHistory,
  type PiSessionHistory,
} from "./durable-pi-import.js";
import { DURABLE_WORKTREE_RESTORED_REQUEST_ID_PREFIX } from "./durable-request-ids.js";
import { isDurableStoreId } from "./durable-store.js";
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
  restoreWorkspaceWorktree,
  workspaceHasPendingWorktreeClaim,
  WorkspaceWorktreeError,
  type RestoredWorkspaceWorktree,
} from "./worktrees.js";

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

/**
 * Notes for agents whose worktree a resume restored, until they are in the session's context.
 * In memory, like the rebind notice: a note that cannot be written at once is tried again at
 * the session's next resume or open by this process.
 */
const pendingWorktreeRestoreNotes = new Map<string, { id: string; text: string }>();

/** Restores in flight, by workspace and worktree id. Module-wide, as the service has several instances. */
const worktreeRestores = new KeyedMutex();

/** Pi session imports in flight, by the file header's session id. Module-wide, like restores. */
const piSessionImports = new KeyedMutex();

/** Identity fields from a Pi session JSONL header (its first line). */
function parseLocalSessionHeader(content: string): { cwd: string; sessionId?: string } | null {
  const end = content.indexOf("\n");
  const firstLine = end < 0 ? content : content.slice(0, end);
  if (!firstLine) return null;
  try {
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

/** What a restored subagent reads before its next turn: where its worktree came from. */
function worktreeRestoredNote(restored: RestoredWorkspaceWorktree): string {
  const { worktree, branch, from, startSha } = restored;
  const start = startSha?.slice(0, 12);
  const source =
    from === "branch"
      ? `Its branch ${branch} still existed and is checked out again.`
      : from === "landed-commit"
        ? `Its branch ${branch} had been deleted and was created again from ${start}, the commit it landed as.`
        : `Its branch ${branch} had been deleted and was created again from the main checkout's HEAD (${start}).`;
  return (
    `[Oppi] Your worktree had been removed and was restored at the same path (${worktree.path}). ` +
    `${source} Work you had not committed there is gone.`
  );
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
  return session.workspaceId !== undefined;
}

export class SessionLifecycleError extends HttpStatusError {
  constructor(message: string, status = 500) {
    super(status, message);
  }
}

/**
 * A subagent's worktree is gone and this request did not put it back: an open or wake never
 * restores it, and a resume could not. The same request fails the same way again, so a caller
 * that retries on failure (a session stream) must end instead.
 */
export class SessionWorktreeGoneError extends SessionLifecycleError {
  constructor(message: string) {
    super(message, 409);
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
      | "forkServerDurableConversation"
      | "deleteUnusedServerDurableStore"
      | "abortServerDurableWork"
      | "subagentWorktreeRecord"
      | "importPiSessionHistory"
    >;
    /** Whether the note is now in the session's context; false while it cannot be written yet. */
    appendContextNote(sessionId: string, note: { id: string; text: string }): Promise<boolean>;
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
    | "dismissError"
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
      if (error instanceof VaultUnavailableError) {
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
   * `restoreChildWorktree`: the owner's Resume (the route, `oppi session resume`) puts a
   * subagent's removed worktree back at its path. A restart's resume never does: nobody asked.
   */
  async resumeWorkspaceSession(params: {
    session: Session;
    workspace: Workspace;
    restoreChildWorktree?: boolean;
  }): Promise<OpenSessionResult> {
    const host = params.session.mirror?.host;
    if (host && !this.deps.sessionRuntimes.isSessionConnected(params.session.id)) {
      throw new SessionLifecycleError(
        `This session belongs to ${host.name}; continue it in ${host.name}, which reconnects it here`,
        409,
      );
    }
    const binding = await this.ensureManagedWorktreeBinding(params.session, params.workspace, {
      restoreChildWorktree: params.restoreChildWorktree === true,
    });
    // Before a start: a durable conversation takes the note while its session is stopped, so
    // work that the start continues reads it too.
    await this.deliverWorktreeRestoreNote(params.session.id);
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
    await this.deliverWorktreeRestoreNote(params.session.id);
    return {
      session: this.deps.ensureSessionContextWindow(started),
      owner: "oppi",
      startedSession: true,
      rebound: binding.rebound,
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
    await this.deliverWorktreeRestoreNote(params.session.id);
    return {
      session: this.deps.ensureSessionContextWindow(started),
      owner: "oppi",
      startedSession: !hadActiveSession,
      rebound: binding.rebound,
    };
  }

  /**
   * Import a terminal Pi session file. Classic adopts the file as a disconnected mirror that a
   * terminal and the app both continue. Durable copies its current branch into a new durable
   * conversation as finished history (`durable-pi-import.ts`) and never touches the file again.
   * Either way, a Pi session id already imported returns its session, and imports of one Pi
   * session run one at a time: a second waits for the first, then returns the first's session
   * (or imports anew when the first failed and deleted it).
   */
  async importLocalSession(params: {
    workspace: Workspace;
    piSessionFile: string;
    name?: string;
    model?: string;
    worktreeId?: string;
    engine?: SessionEngine;
  }): Promise<ImportLocalSessionResult> {
    const validation = validateLocalSessionPath(params.piSessionFile);
    if ("error" in validation) {
      throw new SessionLifecycleError(`Invalid session file: ${validation.error}`, 400);
    }

    // A durable import reads the whole file, once and capped, before anything is stored.
    const content =
      params.engine === "durable" ? await this.readPiSessionFile(validation.path) : undefined;
    // Read identity and CWD from the JSONL header for alignment/coalescing.
    const localHeader =
      content === undefined
        ? await this.readLocalSessionHeader(validation.path)
        : parseLocalSessionHeader(content);
    if (!localHeader?.cwd) {
      throw new SessionLifecycleError("Cannot read session CWD from file", 400);
    }

    if (!validateCwdAlignment(localHeader.cwd, params.workspace.hostMount)) {
      throw new SessionLifecycleError(
        `Session CWD (${localHeader.cwd}) is not within workspace path (${params.workspace.hostMount})`,
        400,
      );
    }

    return piSessionImports.withLock(localHeader.sessionId ?? validation.path, () =>
      this.importCheckedLocalSession(params, validation.path, localHeader, content),
    );
  }

  private async importCheckedLocalSession(
    params: Parameters<SessionLifecycleService["importLocalSession"]>[0],
    path: string,
    localHeader: { cwd: string; sessionId?: string },
    content: string | undefined,
  ): Promise<ImportLocalSessionResult> {
    // Extract name and first message from the local JSONL session.
    const localMeta = await this.readLocalSessionMeta(path);
    const existingSession = this.findImportedSession({ path, sessionId: localHeader.sessionId });
    if (existingSession?.serverDurable) {
      // A durable copy keeps its own place; this only finishes an import a crash cut short.
      await this.completeDurableImport(
        existingSession,
        existingSession.workspaceId ?? params.workspace.id,
        this.parsePiHistory(content ?? (await this.readPiSessionFile(path))),
      );
      return {
        session: this.deps.ensureSessionContextWindow(
          this.deps.storage.getSession(existingSession.id) ?? existingSession,
        ),
        created: false,
      };
    }
    if (existingSession) {
      existingSession.workspaceId = params.workspace.id;
      if (params.worktreeId) {
        existingSession.worktreeId = params.worktreeId;
      }
      existingSession.piSessionFile = path;
      existingSession.piSessionFiles = Array.from(
        new Set([...(existingSession.piSessionFiles ?? []), path]),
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
    // Parsed before any row exists, so a file this import cannot read leaves nothing behind.
    const history = content === undefined ? undefined : this.parsePiHistory(content);
    if (history && !isDurableStoreId(localHeader.sessionId)) {
      throw new SessionLifecycleError(
        `Pi session id ${localHeader.sessionId} cannot name a durable session`,
        400,
      );
    }
    // Without a requested model, a durable copy names the branch's last model, as Pi restores
    // it; its start keeps it while that provider is signed in, else takes the default
    // (`seedModel`).
    const session = this.deps.storage.createSession(
      sessionName,
      modelSelection.model ?? history?.model,
      { id: localHeader.sessionId },
    );

    session.workspaceId = params.workspace.id;
    if (params.worktreeId) {
      session.worktreeId = params.worktreeId;
    }
    if (localMeta?.firstMessage) {
      session.firstMessage = localMeta.firstMessage.slice(0, 200);
    }
    if (history) {
      session.serverDurable = { storeId: session.id };
    } else {
      session.piSessionFile = path;
      session.piSessionFiles = [path];
      session.runtime = "pi-tui";
      // A terminal's Pi session: no runtime here until its bridge says hello.
      applyLifecycle(session, "runtime_ended");
      session.mirror = { status: "disconnected" };
    }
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

    if (history) {
      try {
        await this.completeDurableImport(session, params.workspace.id, history);
      } catch (error: unknown) {
        await this.deps.sessions.stopSession(session.id).catch(() => {});
        this.deps.storage.deleteSession(session.id);
        await this.deps.sessions.durableAccess
          .deleteUnusedServerDurableStore(session.id)
          .catch(() => {});
        if (error instanceof VaultUnavailableError) {
          throw new SessionLifecycleError(error.message, 409);
        }
        if (isRequiredModelUnavailableError(error))
          throw new SessionLifecycleError(safeErrorMessage(error), 409);
        throw error;
      }
      return {
        session: this.deps.ensureSessionContextWindow(
          this.deps.storage.getSession(session.id) ?? session,
        ),
        created: true,
      };
    }

    return {
      session: this.deps.ensureSessionContextWindow(session),
      created: true,
    };
  }

  /** The whole file a durable import copies, refused (413) over `MAX_PI_IMPORT_FILE_BYTES`. */
  private async readPiSessionFile(path: string): Promise<string> {
    const file = await open(path, "r");
    try {
      const { size } = await file.stat();
      if (size > MAX_PI_IMPORT_FILE_BYTES)
        throw new SessionLifecycleError(
          `The Pi session file is ${Math.ceil(size / 1024 / 1024)} MB; a durable import takes files up to ${MAX_PI_IMPORT_FILE_BYTES / 1024 / 1024} MB`,
          413,
        );
      return await file.readFile("utf8");
    } finally {
      await file.close();
    }
  }

  private parsePiHistory(content: string): PiSessionHistory {
    try {
      return readPiSessionHistory(content);
    } catch (error: unknown) {
      if (error instanceof PiSessionFileError)
        throw new SessionLifecycleError(`Invalid session file: ${error.message}`, 400);
      throw error;
    }
  }

  /**
   * Bind the durable session to a new conversation the way any durable session starts (its
   * model, tools, and prompt resolved by the durable backend), stop it again, then commit the
   * Pi history into the still empty conversation, with no session attached to react to it.
   */
  private async completeDurableImport(
    session: Session,
    workspaceId: string,
    history: PiSessionHistory,
  ): Promise<void> {
    if (session.serverDurable?.conversationId === undefined) {
      // The stored workspace: a worktree import's own folder comes from the session's worktree.
      await this.deps.sessions.startSession(
        session.id,
        this.deps.storage.getWorkspace(workspaceId),
      );
      await this.deps.sessions.stopSession(session.id);
    }
    await this.deps.sessions.durableAccess.importPiSessionHistory(session.id, history);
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
    // A person who stops a session has seen how its last run ended: it rests idle, not on an
    // error (an auto-stop keeps the error for the list to show).
    this.deps.sessionRuntimes.dismissError(session.id);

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
      if (error instanceof VaultUnavailableError) {
        this.persistStartFailure(session, (target) => applyLifecycle(target, "launch_failed"));
        throw new SessionLifecycleError(error.message, 409);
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

  /**
   * Recreate a subagent's removed worktree at its path. The branch and commit its parent's
   * `oppi.subagents` recorded for it, when it is a `subagent spawn` child, tell git what to
   * make it from; any other child's worktree only git describes.
   */
  private async restoreChildWorktree(
    session: Session,
    workspace: Workspace,
    worktreeId: string,
  ): Promise<void> {
    let record: { branch?: string; head?: string } | undefined;
    try {
      record = await this.deps.sessions.durableAccess.subagentWorktreeRecord(session.id);
    } catch (error) {
      // The record only refines the restore; git alone still names an existing branch.
      log.warn("sessions.worktree_restore.record_unavailable", {
        sessionId: session.id,
        error: safeErrorMessage(error),
      });
    }
    let restored: RestoredWorkspaceWorktree;
    try {
      restored = await restoreWorkspaceWorktree(
        workspace,
        {
          worktreeId,
          ...(record?.branch ? { branch: record.branch } : {}),
          ...(record?.head ? { commit: record.head } : {}),
        },
        { dataDir: this.deps.storage.getDataDir() },
      );
    } catch (error) {
      if (!(error instanceof WorkspaceWorktreeError)) throw error;
      throw new SessionWorktreeGoneError(
        `This subagent's worktree was removed and could not be restored: ${error.message}`,
      );
    }
    log.info("sessions.worktree_restored", {
      sessionId: session.id,
      worktreeId: restored.worktree.id,
      branch: restored.branch,
      from: restored.from,
    });
    pendingWorktreeRestoreNotes.set(session.id, {
      // A durable conversation writes a note id once, however often it is handed over.
      id: `${DURABLE_WORKTREE_RESTORED_REQUEST_ID_PREFIX}${session.id}:${Date.now()}`,
      text: worktreeRestoredNote(restored),
    });
  }

  /**
   * Put a restore's note into the agent's context. One that cannot be written now stays for
   * the next resume or open; it never fails the resume, whose worktree is already back.
   */
  private async deliverWorktreeRestoreNote(sessionId: string): Promise<void> {
    const note = pendingWorktreeRestoreNotes.get(sessionId);
    if (!note) return;
    // Taken before the write, so a resume racing this one cannot write it a second time.
    pendingWorktreeRestoreNotes.delete(sessionId);
    let written = false;
    try {
      written = await this.deps.sessions.appendContextNote(sessionId, note);
    } catch (error) {
      log.warn("sessions.worktree_restore.note_failed", {
        sessionId,
        error: safeErrorMessage(error),
      });
    }
    if (!written && !pendingWorktreeRestoreNotes.has(sessionId))
      pendingWorktreeRestoreNotes.set(sessionId, note);
  }

  private async ensureManagedWorktreeBinding(
    session: Session,
    workspace?: Workspace,
    options: { restoreChildWorktree?: boolean } = {},
  ): Promise<{ session: Session; rebound: boolean }> {
    const binding = await this.inspectWorktreeBinding(session, workspace);
    const worktreeId = session.worktreeId?.trim();
    // No worktree id is the main checkout, as `inspectWorktreeBinding` reads it.
    if (!worktreeId || binding === "main" || binding === "available") {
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
    // A delegated child was launched into its worktree's source; moving it to the main checkout
    // would run work somewhere nobody asked for. It stays bound to its worktree, which only
    // the owner's Resume puts back.
    const child = session.launch?.parentSessionId !== undefined;
    if (!workspace) {
      if (child) {
        throw new SessionWorktreeGoneError(
          "This subagent's worktree was removed and cannot be restored: its workspace no longer exists",
        );
      }
      throw new SessionLifecycleError("Workspace main checkout is unavailable", 409);
    }
    // A main checkout that cannot be read can come back (an unmounted volume, a git timeout),
    // so this is not the terminal error, for a child either: the next attempt may find it.
    if (binding === "main-missing") {
      throw new SessionLifecycleError("Workspace main checkout is unavailable", 409);
    }
    if (!child) return this.persistMainCheckoutRebind({ session, workspace });
    if (!options.restoreChildWorktree) {
      throw new SessionWorktreeGoneError(
        "This subagent's worktree was removed. Resume the session to restore it at the same path.",
      );
    }
    // One restore of a worktree at a time: a second resume (a double tap, or another session
    // bound to the same worktree) waits, finds it back, and restores nothing.
    await worktreeRestores.withLock(`${workspace.id}\0${worktreeId}`, async () => {
      if ((await this.inspectWorktreeBinding(session, workspace)) === "available") return;
      await this.restoreChildWorktree(session, workspace, worktreeId);
    });
    return { session, rebound: false };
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
      return parseLocalSessionHeader(await readFile(filePath, "utf8"));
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
