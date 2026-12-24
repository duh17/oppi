import type { IncomingMessage, ServerResponse } from "node:http";
import {
  durableUnsupportedFeature,
  parseRequestedEngine,
  requiredModelLaunchFailureMessage,
} from "../agent-launch-service.js";
import {
  SessionLifecycleError,
  SessionLifecycleService,
  type CreateWorkspaceSessionResult,
} from "../session-lifecycle-service.js";
import {
  type ChatAttachmentRef,
  type ServerMessage,
  type Session,
  type Workspace,
} from "../types.js";
import { safeErrorMessage } from "../log-utils.js";
import {
  AiSharingRequiredError,
  readAiSharing,
  requireSharing,
  sharingRefusal,
} from "../shared/ai-sharing.js";
import type { AiSharing } from "../shared/types/protocol.js";
import { createLogger } from "../logger.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";
import { createSessionListRouteHandlers } from "./session-list-handlers.js";
import { createSessionTraceRouteHandlers } from "./session-trace-handlers.js";
import { WsMessageHandler } from "../ws-message-handler.js";
import { normalizeSessionWorktreeId, resolveWorkspaceWorktree } from "../worktrees.js";
import { admitSessionRoute } from "../session-route-scope.js";
import { parseClientCommand } from "../session-command-parse.js";
import { reservedLaunchKeyError } from "../reserved-launch-keys.js";
import { durableOnlyCreateRefusal } from "../server-profile.js";
import { isThinkingLevel } from "../shared/thinking-levels.js";
import { piToolListError } from "../pi-global-config.js";

const log = createLogger({ base: { component: "route_sessions" } });

function parseWorkspaceSessionToolPolicy(body: {
  tools?: unknown;
  excludeTools?: unknown;
  noTools?: unknown;
}): {
  tools?: string[];
  excludeTools?: string[];
  noTools?: "all" | "builtin";
  error?: string;
} {
  const tools = parseOptionalStringArray(body.tools, "tools");
  if (typeof tools === "string") return { error: tools };
  // Pi refuses a mixed list, and a `+name` / `-name` entry carrying a `*` pattern, when it starts
  // the session (`getToolListError`); say so here, before a durable session reads it as names.
  const toolsError = tools === undefined ? undefined : piToolListError(tools);
  if (toolsError) return { error: `tools: ${toolsError}` };
  const excludeTools = parseOptionalStringArray(body.excludeTools, "excludeTools");
  if (typeof excludeTools === "string") return { error: excludeTools };
  if (body.noTools !== undefined && body.noTools !== "all" && body.noTools !== "builtin") {
    return { error: "noTools must be all or builtin" };
  }
  return {
    ...(tools ? { tools } : {}),
    ...(excludeTools ? { excludeTools } : {}),
    ...(body.noTools === "all" || body.noTools === "builtin" ? { noTools: body.noTools } : {}),
  };
}

function parseOptionalStringArray(value: unknown, field: string): string[] | string | undefined {
  if (value === undefined) return undefined;
  if (!Array.isArray(value) || value.some((item) => typeof item !== "string")) {
    return `${field} must be an array of strings`;
  }
  return value;
}

function invalidDelegationFields(
  parentSessionId: unknown,
  allowNestedDelegation: unknown,
): string | undefined {
  if (
    parentSessionId !== undefined &&
    (typeof parentSessionId !== "string" || !parentSessionId.trim())
  ) {
    return "parentSessionId must be a non-empty string";
  }
  if (allowNestedDelegation !== undefined && typeof allowNestedDelegation !== "boolean") {
    return "allowNestedDelegation must be a boolean";
  }
  return undefined;
}

export function createSessionRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  const lifecycle = new SessionLifecycleService({
    storage: ctx.storage,
    sessions: ctx.sessions,
    sessionRuntimes: ctx.sessionRuntimes,
    ensureSessionContextWindow: ctx.ensureSessionContextWindow,
    deleteSearchIndexSession: (sessionId) => ctx.searchIndex?.deleteSession(sessionId),
    endSessionVoiceCalls: ctx.endSessionVoiceCalls,
  });
  const commandHandler = new WsMessageHandler({
    sessions: ctx.sessionRuntimes,
    ensureSessionContextWindow: ctx.ensureSessionContextWindow,
    getModelCatalog: ctx.getModelCatalog,
    switchRecipient: ctx.switchRecipient,
    emitSessionSummary: (session) => ctx.appEvents?.emitSessionSummary(session),
    ownerStop: async (session) => {
      await ownerStop(session);
    },
  });
  const {
    handleSearchSessions,
    handleWorkspaceAttention,
    handleListRecentWorkspaceSessionSummaries,
    handleWorkspaceSessionBuckets,
    handleWorkspaceSessionCollection,
    handleGenericSessionCollection,
  } = createSessionListRouteHandlers(ctx, helpers);
  const {
    sessionFileHandlers,
    handleGetSessionAttachment,
    handleGetSessionOverallDiff,
    handleGenericGetSession,
    handleGenericGetSessionTrace,
    handleGenericGetSessionDialogs,
    handleGenericGetSessionEvents,
    handleGetFullToolOutputForSession,
    handleGetToolOutputForSession,
    handleGetInputCardOutput,
    handleGetInternalUrl,
    handleStopInternalUrl,
    handleGetSessionEventsForSession,
    handleGetSessionForSession,
    handleGetSessionTracePageForSession,
    handleGetSessionTraceOutlineForSession,
  } = createSessionTraceRouteHandlers(ctx, helpers);
  function requireWorkspaceSession(
    workspaceId: string,
    sessionId: string,
    res: ServerResponse,
  ): { session: Session; workspace: Workspace } | null {
    const result = admitSessionRoute(ctx.storage, {
      scope: "workspace",
      workspaceId,
      sessionId,
    });
    switch (result.kind) {
      case "ok":
        return { session: result.session, workspace: result.workspace };
      case "workspace-missing":
        helpers.error(res, 404, "Workspace not found");
        return null;
      case "session-missing":
        helpers.error(res, 404, "Session not found");
        return null;
      case "wrong-workspace":
        helpers.error(res, 400, "Session does not belong to this workspace");
        return null;
    }
  }

  async function handleCreateWorkspaceSession(
    workspaceId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(workspaceId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const body = await helpers.parseBody<{
      name?: string;
      model?: string;
      piSessionFile?: string;
      prompt?: string;
      thinking?: string;
      tools?: unknown;
      excludeTools?: unknown;
      noTools?: unknown;
      ephemeral?: boolean;
      worktreeId?: string;
      attachments?: ChatAttachmentRef[];
      images?: unknown;
      idempotencyKey?: string;
      launchIdempotencyKey?: string;
      launchLeaseOwner?: string;
      parentSessionId?: string;
      allowNestedDelegation?: boolean;
      autoStop?: boolean;
      engine?: unknown;
      sharing?: unknown;
    }>(req);
    let sharing: AiSharing | undefined;
    try {
      sharing = readAiSharing(body.sharing);
    } catch (error) {
      helpers.error(res, 400, safeErrorMessage(error));
      return;
    }
    // What the durable engine cannot carry stays classic when the request names no engine, and is
    // refused when it names durable. An import that names no engine stays classic too, except on
    // a durable-only server, where it is a durable copy.
    const durableUnsupported = durableUnsupportedFeature({ ephemeral: body.ephemeral === true });
    const requestedEngine = parseRequestedEngine(
      body.engine,
      () => ctx.sessions.durableSessionsAvailable(),
      undefined,
      (Boolean(body.piSessionFile) && !ctx.sessions.durableOnly) ||
        durableUnsupported !== undefined,
    );
    if ("error" in requestedEngine) {
      helpers.error(res, requestedEngine.status, requestedEngine.error);
      return;
    }
    const profileRefusal = durableOnlyCreateRefusal(ctx.sessions.durableOnly, {
      engine: requestedEngine.engine,
      ephemeral: body.ephemeral === true,
    });
    if (profileRefusal) {
      helpers.error(res, profileRefusal.status, profileRefusal.message);
      return;
    }
    if (durableUnsupported && requestedEngine.engine === "durable") {
      helpers.error(
        res,
        400,
        `${durableUnsupported} cannot run on the durable engine; omit engine`,
      );
      return;
    }
    const delegationFieldError = invalidDelegationFields(
      body.parentSessionId,
      body.allowNestedDelegation,
    );
    if (delegationFieldError) {
      helpers.error(res, 400, delegationFieldError);
      return;
    }
    if (body.autoStop !== undefined && typeof body.autoStop !== "boolean") {
      helpers.error(res, 400, "autoStop must be a boolean");
      return;
    }
    const reservedKey = reservedLaunchKeyError(body.launchIdempotencyKey, body.idempotencyKey);
    if (reservedKey) {
      helpers.error(res, 400, reservedKey);
      return;
    }
    if (Array.isArray(body.images) && body.images.length > 0) {
      helpers.error(
        res,
        400,
        "Raw base64 image transport is not supported; upload images as chat attachments first",
      );
      return;
    }
    if (body.thinking !== undefined && !isThinkingLevel(body.thinking)) {
      helpers.error(res, 400, "Invalid thinking level");
      return;
    }
    const toolPolicy = parseWorkspaceSessionToolPolicy(body);
    if (toolPolicy.error) {
      helpers.error(res, 400, toolPolicy.error);
      return;
    }
    const requestedModel = body.model;
    const worktreeSelection = await normalizeSessionWorktreeId(workspace, body.worktreeId, {
      dataDir: ctx.storage.getDataDir(),
    });
    if (worktreeSelection.error) {
      helpers.error(res, 400, worktreeSelection.error);
      return;
    }

    // ── Local session import: validate path confinement + CWD alignment ──
    if (body.piSessionFile) {
      try {
        const selectedWorktree = await resolveWorkspaceWorktree(
          workspace,
          worktreeSelection.worktreeId,
          {
            dataDir: ctx.storage.getDataDir(),
          },
        );
        const importWorkspace = selectedWorktree
          ? { ...workspace, hostMount: selectedWorktree.path }
          : workspace;
        const result = await lifecycle.importLocalSession({
          workspace: importWorkspace,
          piSessionFile: body.piSessionFile,
          name: body.name,
          model: requestedModel,
          worktreeId: worktreeSelection.worktreeId,
          engine: requestedEngine.engine,
        });
        await ctx.searchIndex?.indexSession(result.session.id);
        ctx.appEvents?.emitSessionImported(result.session);
        helpers.json(res, { session: result.session }, result.created ? 201 : 200);
      } catch (error: unknown) {
        if (answerStatusError(helpers, res, error)) return;
        helpers.error(res, 500, safeErrorMessage(error));
      }
      return;
    }

    try {
      // Before a session is made for it: a refused prompt leaves nothing behind.
      if (sharing && body.prompt?.trim())
        requireSharing(sharing, await ctx.newSessionRecipient(requestedModel));
      const result = await lifecycle.createWorkspaceSession({
        workspace,
        name: body.name,
        model: requestedModel,
        prompt: body.prompt,
        thinking: body.thinking,
        tools: toolPolicy.tools,
        excludeTools: toolPolicy.excludeTools,
        noTools: toolPolicy.noTools,
        ephemeral: body.ephemeral,
        worktreeId: worktreeSelection.worktreeId,
        attachments: body.attachments,
        sharing,
        idempotencyKey: body.launchIdempotencyKey ?? body.idempotencyKey,
        leaseOwner: body.launchLeaseOwner,
        parentSessionId: body.parentSessionId,
        allowNestedDelegation: body.allowNestedDelegation === true,
        autoStop: body.autoStop,
        engine: requestedEngine.engine,
        engineDefaulted: requestedEngine.defaulted,
      });
      respondToLaunch(res, result);
    } catch (error: unknown) {
      respondToLaunchFailure(res, error);
    }
  }

  /** Answer a workspace session launch: 409 when the required model failed, else 200/201. */
  function respondToLaunch(res: ServerResponse, result: CreateWorkspaceSessionResult): void {
    const requiredModelFailure = requiredModelLaunchFailureMessage(result.session);
    if (requiredModelFailure) {
      if (result.launchKind !== "existing") {
        ctx.appEvents?.emitSessionCreated(result.session);
      }
      helpers.json(res, { error: requiredModelFailure, sessionId: result.session.id }, 409);
      return;
    }
    if (result.launchKind !== "existing") {
      ctx.appEvents?.emitSessionCreated(result.createdSession);
    }
    if (result.summarySession) {
      ctx.appEvents?.emitSessionSummary(result.summarySession);
    }
    helpers.json(
      res,
      {
        session: result.session,
        ...(result.prompted !== undefined ? { prompted: result.prompted } : {}),
        ...(result.launchKind === "existing" ? { launch: { existing: true } } : {}),
      },
      result.launchKind === "existing" ? 200 : 201,
    );
  }

  function respondToLaunchFailure(res: ServerResponse, error: unknown): void {
    if (error instanceof AiSharingRequiredError) {
      helpers.json(res, sharingRefusal(error), 409);
      return;
    }
    if (error instanceof SessionLifecycleError && error.message === "launch_in_progress") {
      helpers.json(res, { error: "launch_in_progress", retryable: true }, error.status);
      return;
    }
    if (answerStatusError(helpers, res, error)) return;
    helpers.error(res, 500, safeErrorMessage(error));
  }

  function requireSession(sessionId: string, res: ServerResponse): Session | null {
    const result = admitSessionRoute(ctx.storage, { scope: "generic", sessionId });
    if (result.kind === "ok") return result.session;
    helpers.error(res, 404, "Session not found");
    return null;
  }

  async function dispatchSessionCommand(
    session: Session,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const body = await helpers.parseBody<unknown>(req);
    const parsed = parseClientCommand(body);
    if (!parsed.ok) {
      if (parsed.code === "not_object") {
        helpers.error(res, 400, "Command body must be an object");
        return;
      }
      if (parsed.code === "missing_type") {
        helpers.error(res, 400, "Command type required");
        return;
      }
      if (parsed.code === "unknown_type") {
        helpers.json(res, {
          messages: [
            {
              type: "command_result",
              command: parsed.command,
              requestId: parsed.requestId,
              success: false,
              error: parsed.error,
            },
          ],
        });
        return;
      }
      helpers.error(res, 400, parsed.error);
      return;
    }

    const messages: ServerMessage[] = [];
    try {
      await commandHandler.handleClientMessage(
        session,
        parsed.message,
        (message) => messages.push(message),
        { connId: "http-session-command", captureRuntimeResult: true },
      );
    } catch (error) {
      helpers.error(res, 500, safeErrorMessage(error));
      return;
    }

    helpers.json(res, { messages });
  }

  async function handleResumeWorkspaceSession(
    workspaceId: string,
    sessionId: string,
    res: ServerResponse,
  ): Promise<void> {
    const admitted = requireWorkspaceSession(workspaceId, sessionId, res);
    if (!admitted) return;
    const { session, workspace } = admitted;

    if (session.ephemeral) {
      helpers.error(res, 400, "Incognito sessions cannot be resumed");
      return;
    }

    try {
      // A subagent whose worktree was removed gets it back at its path.
      const result = await lifecycle.resumeWorkspaceSession({
        session,
        workspace,
        restoreChildWorktree: true,
      });
      helpers.json(res, {
        session: result.session,
        ...(result.rebound ? { rebound: true } : {}),
      });
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : "Resume failed";
      if (answerStatusError(helpers, res, err)) return;
      log.error("sessions.resume.failed", {
        sessionId,
        workspaceId,
        error: safeErrorMessage(err),
      });
      helpers.error(res, 500, message);
    }
  }

  async function handleForkWorkspaceSession(
    workspaceId: string,
    sourceSessionId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const admitted = requireWorkspaceSession(workspaceId, sourceSessionId, res);
    if (!admitted) return;
    const { session: sourceSession, workspace } = admitted;

    const body = await helpers.parseBody<{ entryId?: string; name?: string }>(req);
    const entryId = body.entryId?.trim() || "";
    if (!entryId) {
      helpers.error(res, 400, "entryId required");
      return;
    }
    // A classic source forks into a classic session, which a durable-only server does not run:
    // refuse before the Pi file is copied.
    const forkRefusal =
      sourceSession.serverDurable === undefined
        ? durableOnlyCreateRefusal(ctx.sessions.durableOnly, { engine: "classic" })
        : undefined;
    if (forkRefusal) {
      helpers.error(res, forkRefusal.status, forkRefusal.message);
      return;
    }

    try {
      const result = await lifecycle.forkSession({
        workspace,
        sourceSession,
        entryId,
        name: body.name,
      });
      ctx.appEvents?.emitSessionCreated(result.session);
      helpers.json(res, { session: result.session }, 201);
    } catch (err: unknown) {
      const message = err instanceof Error ? err.message : "Fork failed";
      if (answerStatusError(helpers, res, err)) return;

      log.error("sessions.fork.failed", {
        workspaceId,
        sourceSessionId,
        entryId,
        error: safeErrorMessage(err),
      });
      helpers.error(res, 500, message);
    }
  }

  /** The owner's Stop: `POST /sessions/{id}/stop` and the `stop_session` command. */
  async function ownerStop(session: Session): Promise<Session | undefined> {
    const result = await lifecycle.stopSession(session);
    if (result.storedStopOnly && result.session) {
      ctx.appEvents?.emitStopConfirmed(result.session, "user");
    }
    return result.session;
  }

  async function stopKnownSession(session: Session, res: ServerResponse): Promise<void> {
    try {
      helpers.json(res, { ok: true, session: await ownerStop(session) });
    } catch (error: unknown) {
      helpers.error(res, 500, safeErrorMessage(error));
    }
  }

  async function deleteKnownSession(session: Session, res: ServerResponse): Promise<void> {
    try {
      const result = await lifecycle.deleteSession(session);
      ctx.appEvents?.emitSessionDeleted(result.session);
      helpers.json(res, { ok: true, deleted: result.deleted });
    } catch (error: unknown) {
      if (answerStatusError(helpers, res, error)) return;
      helpers.error(res, 500, safeErrorMessage(error));
    }
  }

  return async ({ method, path, url, req, res }) => {
    // ── Session search ──
    if (path === "/sessions/search" && method === "GET") {
      handleSearchSessions(url, res);
      return true;
    }

    if (path === "/sessions/recent" && method === "GET") {
      handleListRecentWorkspaceSessionSummaries(req, res);
      return true;
    }

    if (path === "/sessions" && method === "GET") {
      handleGenericSessionCollection(url, res);
      return true;
    }

    const sessionCommandMatch = path.match(/^\/sessions\/([^/]+)\/command$/);
    if (sessionCommandMatch && method === "POST") {
      const session = requireSession(sessionCommandMatch[1], res);
      if (session) await dispatchSessionCommand(session, req, res);
      return true;
    }

    const sessionStopMatch = path.match(/^\/sessions\/([^/]+)\/stop$/);
    if (sessionStopMatch && method === "POST") {
      const session = requireSession(sessionStopMatch[1], res);
      if (session) await stopKnownSession(session, res);
      return true;
    }

    // Dismiss: a session resting on an error reads idle (`capabilities.sessionDismiss`).
    const sessionDismissMatch = path.match(/^\/sessions\/([^/]+)\/dismiss$/);
    if (sessionDismissMatch && method === "POST") {
      const session = requireSession(sessionDismissMatch[1], res);
      if (!session) return true;
      const result = ctx.sessionRuntimes.dismissError(session.id) ?? { session, changed: false };
      helpers.json(res, {
        ok: true,
        dismissed: result.changed,
        session: ctx.ensureSessionContextWindow(result.session),
      });
      return true;
    }

    const sessionEventsMatch = path.match(/^\/sessions\/([^/]+)\/events$/);
    if (sessionEventsMatch && method === "GET") {
      await handleGenericGetSessionEvents(sessionEventsMatch[1], url, res);
      return true;
    }

    const sessionDialogsMatch = path.match(/^\/sessions\/([^/]+)\/dialogs$/);
    if (sessionDialogsMatch && method === "GET") {
      handleGenericGetSessionDialogs(sessionDialogsMatch[1], res);
      return true;
    }

    const sessionTraceMatch = path.match(/^\/sessions\/([^/]+)\/trace$/);
    if (sessionTraceMatch && method === "GET") {
      await handleGenericGetSessionTrace(sessionTraceMatch[1], url, res);
      return true;
    }

    const sessionAttachmentMatch = path.match(/^\/sessions\/([^/]+)\/attachments\/([^/]+)$/);
    if (sessionAttachmentMatch && (method === "GET" || method === "HEAD")) {
      await handleGetSessionAttachment(
        sessionAttachmentMatch[1],
        sessionAttachmentMatch[2],
        req,
        res,
        method,
      );
      return true;
    }

    const sessionMatch = path.match(/^\/sessions\/([^/]+)$/);
    if (sessionMatch && method === "GET") {
      await handleGenericGetSession(sessionMatch[1], res);
      return true;
    }

    // ── Workspace-scoped session routes (v2 API) ──

    const wsAttentionMatch = path.match(/^\/workspaces\/([^/]+)\/attention$/);
    if (wsAttentionMatch && method === "GET") {
      handleWorkspaceAttention(wsAttentionMatch[1], res);
      return true;
    }

    const wsSessionBucketsMatch = path.match(/^\/workspaces\/([^/]+)\/session-buckets$/);
    if (wsSessionBucketsMatch && method === "GET") {
      await handleWorkspaceSessionBuckets(wsSessionBucketsMatch[1], req, res);
      return true;
    }

    const wsSessionsMatch = path.match(/^\/workspaces\/([^/]+)\/sessions$/);
    if (wsSessionsMatch && method === "GET") {
      await handleWorkspaceSessionCollection(wsSessionsMatch[1], req, res);
      return true;
    }
    if (wsSessionsMatch && method === "POST") {
      await handleCreateWorkspaceSession(wsSessionsMatch[1], req, res);
      return true;
    }

    const wsSessionCommandMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/command$/);
    if (wsSessionCommandMatch && method === "POST") {
      const admitted = requireWorkspaceSession(
        wsSessionCommandMatch[1],
        wsSessionCommandMatch[2],
        res,
      );
      if (admitted) await dispatchSessionCommand(admitted.session, req, res);
      return true;
    }

    const wsSessionStopMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/stop$/);
    if (wsSessionStopMatch && method === "POST") {
      const admitted = requireWorkspaceSession(wsSessionStopMatch[1], wsSessionStopMatch[2], res);
      if (admitted) await stopKnownSession(admitted.session, res);
      return true;
    }

    const wsSessionResumeMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/resume$/);
    if (wsSessionResumeMatch && method === "POST") {
      await handleResumeWorkspaceSession(wsSessionResumeMatch[1], wsSessionResumeMatch[2], res);
      return true;
    }

    const wsSessionForkMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/fork$/);
    if (wsSessionForkMatch && method === "POST") {
      await handleForkWorkspaceSession(wsSessionForkMatch[1], wsSessionForkMatch[2], req, res);
      return true;
    }

    const wsCardOutputMatch = path.match(
      /^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/input-card-output\/([^/]+)$/,
    );
    if (wsCardOutputMatch && method === "GET") {
      const admitted = requireWorkspaceSession(wsCardOutputMatch[1], wsCardOutputMatch[2], res);
      if (admitted) await handleGetInputCardOutput(admitted.session, wsCardOutputMatch[3], res);
      return true;
    }

    const wsInternalUrlMatch = path.match(
      /^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/internal-url(\/stop)?$/,
    );
    if (wsInternalUrlMatch && method === (wsInternalUrlMatch[3] ? "POST" : "GET")) {
      const admitted = requireWorkspaceSession(wsInternalUrlMatch[1], wsInternalUrlMatch[2], res);
      if (admitted)
        await (wsInternalUrlMatch[3] ? handleStopInternalUrl : handleGetInternalUrl)(
          admitted.session,
          url,
          res,
        );
      return true;
    }

    const wsSessionToolOutputMatch = path.match(
      /^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/tool-output\/([^/]+)$/,
    );
    if (wsSessionToolOutputMatch && (method === "GET" || method === "HEAD")) {
      const admitted = requireWorkspaceSession(
        wsSessionToolOutputMatch[1],
        wsSessionToolOutputMatch[2],
        res,
      );
      if (admitted) {
        if (url.searchParams.get("full") === "true" || method === "HEAD") {
          await handleGetFullToolOutputForSession(
            admitted.session,
            wsSessionToolOutputMatch[3],
            req,
            res,
            method,
          );
        } else {
          await handleGetToolOutputForSession(admitted.session, wsSessionToolOutputMatch[3], res);
        }
      }
      return true;
    }

    const wsSessionChangesMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/changes$/);
    if (wsSessionChangesMatch && method === "GET") {
      await sessionFileHandlers.handleListSessionChanges(
        wsSessionChangesMatch[1],
        wsSessionChangesMatch[2],
        res,
      );
      return true;
    }

    const wsSessionDiffMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/diff$/);
    if (wsSessionDiffMatch && method === "GET") {
      const admitted = requireWorkspaceSession(wsSessionDiffMatch[1], wsSessionDiffMatch[2], res);
      if (admitted) await handleGetSessionOverallDiff(admitted.session, url, res);
      return true;
    }

    const wsSessionEventsMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/events$/);
    if (wsSessionEventsMatch && method === "GET") {
      const admitted = requireWorkspaceSession(
        wsSessionEventsMatch[1],
        wsSessionEventsMatch[2],
        res,
      );
      if (admitted) await handleGetSessionEventsForSession(admitted.session, url, res);
      return true;
    }

    const wsSessionTracePageMatch = path.match(
      /^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/trace-page$/,
    );
    if (wsSessionTracePageMatch && method === "GET") {
      const admitted = requireWorkspaceSession(
        wsSessionTracePageMatch[1],
        wsSessionTracePageMatch[2],
        res,
      );
      if (admitted) await handleGetSessionTracePageForSession(admitted.session, url, res);
      return true;
    }

    const wsSessionTraceOutlineMatch = path.match(
      /^\/workspaces\/([^/]+)\/sessions\/([^/]+)\/trace-outline$/,
    );
    if (wsSessionTraceOutlineMatch && method === "GET") {
      const admitted = requireWorkspaceSession(
        wsSessionTraceOutlineMatch[1],
        wsSessionTraceOutlineMatch[2],
        res,
      );
      if (admitted) await handleGetSessionTraceOutlineForSession(admitted.session, res);
      return true;
    }

    const wsSessionMatch = path.match(/^\/workspaces\/([^/]+)\/sessions\/([^/]+)$/);
    if (wsSessionMatch) {
      if (method === "GET") {
        const admitted = requireWorkspaceSession(wsSessionMatch[1], wsSessionMatch[2], res);
        if (admitted) await handleGetSessionForSession(admitted.session, url, res);
        return true;
      }
      if (method === "DELETE") {
        const admitted = requireWorkspaceSession(wsSessionMatch[1], wsSessionMatch[2], res);
        if (admitted) await deleteKnownSession(admitted.session, res);
        return true;
      }
    }

    return false;
  };
}
