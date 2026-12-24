import type { IncomingMessage, ServerResponse } from "node:http";
import { isAbsolute, resolve } from "node:path";

import { getAgentDir } from "@earendil-works/pi-coding-agent";

import { isCredentialPath } from "../shared/credential-paths.js";
import {
  CREDENTIAL_EXCLUDED,
  EXCLUDE_CREDENTIALS_HEADER,
  protectedRoots,
} from "../file-edit-owner.js";
import {
  hasParentSegment,
  isBroadPageFolder,
  isInsidePageFolder,
  PAGE_FOLDER_REFUSED,
  PAGE_ROOT_QUERY,
} from "../page-folder-read.js";
import { canonicalRealPath, expandHome, isPathWithinRoot } from "../shared/path-utils.js";

import { serveGitBlob } from "../git-blob-response.js";
import { getCommitDetail, getCommitFileDiff, getCommitGraph } from "../shared/git-commits.js";
import { defaultSessionEngine } from "../agent-launch-service.js";
import { gitTrustForWorkspace } from "../shared/git-safe.js";
import { getGitStatus } from "../shared/git-status.js";
import { isRecord } from "../shared/json-shape.js";
import { safeErrorMessage } from "../log-utils.js";
import { resolveInitialChatModel } from "../session-model-selection.js";
import { isPiTuiTaskRecordSession } from "../pi-tui-session-classification.js";
import { validateSetting } from "../settings/registry.js";
import { SettingValidationError } from "../shared/settings/validation-error.js";
import {
  assertWorkspaceSupportsWorktrees,
  claimInFlightWorkspaceCreate,
  ensureWorkspaceWorktree,
  hasManagedWorkspaceWorktreeDirectory,
  listWorkspaceWorktrees,
  openWorkspaceWorktree,
  previewWorkspaceWorktree,
  releaseInFlightWorkspaceCreate,
  removeWorkspaceWorktree,
  resolveWorkspaceWorktree,
  workspaceHasPendingWorktreeClaim,
} from "../worktrees.js";
import type {
  CreateWorkspaceRequest,
  CreateWorkspaceQuickActionSessionRequest,
  Session,
  UpdateWorkspaceRequest,
  Workspace,
  GitGraphResponse,
  WorkspaceListSummary,
  WorkspaceQuickActionsResponse,
  WorkspaceQuickActionSelectionResponse,
  WorkspaceQuickActionSessionResponse,
  CreateWorkspaceWorktreeRequest,
  OpenWorkspaceWorktreeRequest,
  PreviewWorkspaceWorktreeRequest,
} from "../types.js";
import { WorkspaceGitSummaries } from "../workspace-git-summaries.js";
import { buildWorkspaceReviewDiff } from "../shared/workspace-review-diff.js";
import {
  loadWorkspaceQuickActionOptions,
  prepareWorkspaceQuickActionSession,
} from "../workspace-quick-action-session.js";
import { answerStatusError } from "./http.js";
import type { RouteContext, RouteDispatcher, RouteHelpers } from "./types.js";
import { deleteWorkspaceAndStopVm } from "../workspace-sandbox-lifecycle.js";
import {
  hasPendingBlockingUIRequest,
  type PendingUIRequestProvider,
} from "../session-attention.js";

export function createWorkspaceRoutes(ctx: RouteContext, helpers: RouteHelpers): RouteDispatcher {
  const gitSummaries = new WorkspaceGitSummaries((workspaceId) =>
    ctx.appEvents?.emitWorkspaceGitChanged(workspaceId),
  );
  const removedDefaultModelError =
    "Workspace defaultModel is no longer supported; Pi settings own the default model. Configure defaultProvider and defaultModel in ~/.pi/agent/settings.json.";

  /** What the store cannot judge: the prompt mode, and that the folder exists. */
  function workspaceFieldError(body: {
    systemPromptMode?: unknown;
    hostMount?: unknown;
  }): string | undefined {
    try {
      validateSetting("workspace.systemPromptMode", body.systemPromptMode);
      validateSetting("workspace.hostMount", body.hostMount);
      return undefined;
    } catch (error) {
      if (error instanceof SettingValidationError) return error.message;
      throw error;
    }
  }

  function pendingUIRequestProvider(): PendingUIRequestProvider {
    return ctx.sessionRuntimes;
  }

  async function handleListWorkspaces(url: URL, res: ServerResponse): Promise<void> {
    const workspaces = ctx.storage.listWorkspaces();
    const { serverNow, summaries } = buildWorkspaceListSummarySnapshot(workspaces);
    if (url.searchParams.get("includeGitSummary") !== "true") {
      helpers.json(res, { serverNow, workspaces, summaries });
      return;
    }

    const gitSummaryByIndex = await gitSummaries.catalog(workspaces);
    helpers.json(res, {
      serverNow,
      workspaces,
      summaries: summaries.map((summary, index) => ({
        ...summary,
        ...(gitSummaryByIndex[index] ? { gitSummary: gitSummaryByIndex[index] } : {}),
      })),
    });
  }

  function buildWorkspaceListSummarySnapshot(workspaces: Workspace[]): {
    serverNow: number;
    summaries: WorkspaceListSummary[];
  } {
    const snapshotByWorkspaceId = new Map(
      ctx.storage
        .listWorkspaceSessionSummarySnapshots()
        .map((snapshot) => [snapshot.workspaceId, snapshot] as const),
    );

    const nowMs = Date.now();
    const attentionWorkspaceIds = new Set<string>();
    const provider = pendingUIRequestProvider();
    for (const sessionId of provider.getActiveSessionIds()) {
      const session = provider.getActiveSession(sessionId);
      if (!session?.workspaceId) {
        continue;
      }

      if (hasPendingBlockingUIRequest(provider, sessionId)) {
        attentionWorkspaceIds.add(session.workspaceId);
      }
    }

    const summaries: WorkspaceListSummary[] = workspaces.map((workspace) => {
      const snapshot = snapshotByWorkspaceId.get(workspace.id);
      const hasAttention =
        attentionWorkspaceIds.has(workspace.id) || snapshot?.hasErrorRoot === true;

      return {
        workspaceId: workspace.id,
        activeCount: snapshot?.activeCount ?? 0,
        stoppedCount: snapshot?.stoppedCount ?? 0,
        hasAttention,
        hasErrorRoot: snapshot?.hasErrorRoot === true,
        ...(snapshot?.latestActivity !== undefined
          ? { latestActivity: snapshot.latestActivity }
          : {}),
      };
    });

    return { serverNow: nowMs, summaries };
  }

  async function parseWorkspaceMutationBody<T>(
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<T | null> {
    const rawBody = await helpers.parseBody<unknown>(req);
    if (!rejectNonObjectBody(rawBody, res)) return null;
    if (Object.hasOwn(rawBody, "defaultModel")) {
      helpers.error(res, 400, removedDefaultModelError);
      return null;
    }
    return rawBody as T;
  }

  async function handleCreateWorkspace(req: IncomingMessage, res: ServerResponse): Promise<void> {
    const body = await parseWorkspaceMutationBody<CreateWorkspaceRequest>(req, res);
    if (!body) return;

    if (!body.name) {
      helpers.error(res, 400, "name required");
      return;
    }

    const fieldError = workspaceFieldError(body);
    if (fieldError) {
      helpers.error(res, 400, fieldError);
      return;
    }

    try {
      const workspace = ctx.storage.createWorkspace(body);
      ctx.appEvents?.emitWorkspacesChanged();
      helpers.json(res, { workspace }, 201);
    } catch (error) {
      helpers.error(res, 400, safeErrorMessage(error));
    }
  }

  function handleGetWorkspace(wsId: string, res: ServerResponse): void {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    helpers.json(res, { workspace });
  }

  async function handleUpdateWorkspace(
    wsId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const body = await parseWorkspaceMutationBody<UpdateWorkspaceRequest>(req, res);
    if (!body) return;

    const fieldError = workspaceFieldError(body);
    if (fieldError) {
      helpers.error(res, 400, fieldError);
      return;
    }

    try {
      const updated = ctx.storage.updateWorkspace(wsId, body);
      if (!updated) {
        helpers.error(res, 404, "Workspace not found");
        return;
      }

      ctx.appEvents?.emitWorkspacesChanged();
      helpers.json(res, { workspace: updated });
    } catch (error) {
      helpers.error(res, 400, safeErrorMessage(error));
    }
  }

  async function handleDeleteWorkspace(wsId: string, res: ServerResponse): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    // Sandbox workspaces have no worktree operations, so a leftover managed
    // worktree could never be removed to unblock this delete.
    if (workspace && workspace.runtime !== "sandbox") {
      const dataDir = ctx.storage.getDataDir();
      // A create claims the workspace before its first await and holds the catalog's add lock
      // while git writes the new worktree; the claim is already a reason to refuse, so do not
      // wait on that add only to find it.
      if (workspaceHasPendingWorktreeClaim(wsId)) {
        helpers.error(
          res,
          409,
          "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
        );
        return;
      }
      const listed = await listWorkspaceWorktrees(workspace, { dataDir });
      // Create holds a workspace sentinel before its first await, and the
      // per-id key only once the id is known. A stale catalog misses both,
      // so re-check the directory and the claim set after this await.
      const hasManagedWorktrees =
        hasManagedWorkspaceWorktreeDirectory(dataDir, wsId) ||
        listed.some((worktree) => worktree.managedByOppi === true) ||
        workspaceHasPendingWorktreeClaim(wsId);
      if (hasManagedWorktrees) {
        helpers.error(
          res,
          409,
          "Workspace has Oppi-managed worktrees; remove them before deleting the workspace",
        );
        return;
      }
    }

    const deleted = await deleteWorkspaceAndStopVm(wsId, {
      deleteWorkspace: (workspaceId) => ctx.storage.deleteWorkspace(workspaceId),
      stopWorkspaceVm: ctx.stopWorkspaceVm,
    });
    if (deleted) ctx.appEvents?.emitWorkspacesChanged();
    helpers.json(res, { ok: true });
  }

  function rejectNonObjectBody(
    value: unknown,
    res: ServerResponse,
  ): value is Record<string, unknown> {
    if (isRecord(value)) return true;
    helpers.error(res, 400, "Request body must be an object");
    return false;
  }

  async function handleListWorkspaceWorktrees(wsId: string, res: ServerResponse): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    try {
      assertWorkspaceSupportsWorktrees(workspace);
      helpers.json(res, {
        workspaceId: wsId,
        worktrees: await listWorkspaceWorktrees(workspace, {
          dataDir: ctx.storage.getDataDir(),
          sessionCountsByWorktreeId: workspaceWorktreeSessionCounts(wsId),
        }),
      });
    } catch (error) {
      handleWorktreeLifecycleError(error, res);
    }
  }

  function handleWorktreeLifecycleError(error: unknown, res: ServerResponse): void {
    if (answerStatusError(helpers, res, error)) return;

    const message = error instanceof Error ? error.message : "Workspace worktree operation failed";
    helpers.error(res, 500, message);
  }

  async function handleCreateWorkspaceWorktree(
    wsId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    // Reading the body is an await too: hold a workspace sentinel across it, so a delete cannot
    // pass its post-await re-check and leave the later checkout orphaned.
    const createKey = claimInFlightWorkspaceCreate(wsId);
    try {
      const body = await helpers.parseBody<unknown>(req);
      if (!rejectNonObjectBody(body, res)) return;
      // The shared function holds the claim again across the git checks and the create; the
      // route keeps refusing a branch that already has a worktree instead of adopting it.
      try {
        const worktree = await ensureWorkspaceWorktree(
          workspace,
          body as CreateWorkspaceWorktreeRequest,
          {
            dataDir: ctx.storage.getDataDir(),
            reservedWorktreeIds: new Set(workspaceWorktreeSessionCounts(wsId).keys()),
          },
        );
        helpers.json(res, { workspaceId: wsId, worktree }, 201);
      } catch (error) {
        handleWorktreeLifecycleError(error, res);
      }
    } finally {
      releaseInFlightWorkspaceCreate(createKey);
    }
  }

  async function handleOpenWorkspaceWorktree(
    wsId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const body = await helpers.parseBody<unknown>(req);
    if (!rejectNonObjectBody(body, res)) return;
    try {
      const worktree = await openWorkspaceWorktree(
        workspace,
        body as OpenWorkspaceWorktreeRequest,
        {
          dataDir: ctx.storage.getDataDir(),
        },
      );
      helpers.json(res, { workspaceId: wsId, worktree });
    } catch (error) {
      handleWorktreeLifecycleError(error, res);
    }
  }

  async function handleGetWorkspaceWorktreeStatus(
    wsId: string,
    worktreeId: string,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const worktree = await resolveWorkspaceWorktree(workspace, worktreeId, {
      dataDir: ctx.storage.getDataDir(),
    });
    if (!worktree) {
      helpers.error(res, 404, "Worktree not found");
      return;
    }

    const sessionCounts = workspaceWorktreeSessionCounts(wsId);
    const activeSessionCounts = workspaceWorktreeActiveSessionCounts(wsId);
    try {
      const status = await getGitStatus(worktree.path, gitTrustForWorkspace(workspace));
      helpers.json(res, {
        workspaceId: wsId,
        worktree: {
          ...worktree,
          sessionCount: sessionCounts.get(worktree.id) ?? 0,
          activeSessionCount: activeSessionCounts.get(worktree.id) ?? 0,
        },
        status,
      });
    } catch (error) {
      if (!answerStatusError(helpers, res, error)) throw error;
    }
  }

  async function handlePreviewWorkspaceWorktree(
    wsId: string,
    worktreeId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const body = await helpers.parseBody<unknown>(req);
    if (!rejectNonObjectBody(body, res)) return;
    try {
      const preview = await previewWorkspaceWorktree(
        workspace,
        worktreeId,
        body as PreviewWorkspaceWorktreeRequest,
        {
          dataDir: ctx.storage.getDataDir(),
        },
      );
      helpers.json(res, { workspaceId: wsId, preview });
    } catch (error) {
      handleWorktreeLifecycleError(error, res);
    }
  }

  async function handleRemoveWorkspaceWorktree(
    wsId: string,
    worktreeId: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const normalizedWorktreeId = worktreeId.trim();
    const activeSessionCounts = workspaceWorktreeActiveSessionCounts(wsId);
    try {
      const worktree = await removeWorkspaceWorktree(workspace, {
        dataDir: ctx.storage.getDataDir(),
        worktreeId: normalizedWorktreeId,
        force: url.searchParams.get("force") === "true",
        activeSessionCount: activeSessionCounts.get(normalizedWorktreeId) ?? 0,
      });
      helpers.json(res, { ok: true, workspaceId: wsId, worktree });
    } catch (error) {
      handleWorktreeLifecycleError(error, res);
    }
  }

  function workspaceWorktreeSessionCounts(workspaceId: string): Map<string, number> {
    const counts = new Map<string, number>();
    const countedSessionIds = new Set<string>();

    const addSession = (session: Session | undefined): void => {
      if (!session || session.workspaceId !== workspaceId) return;
      if (countedSessionIds.has(session.id)) return;
      if (isPiTuiTaskRecordSession(session)) return;

      countedSessionIds.add(session.id);
      // Reservations follow the current binding. Detached/migrated sessions count as main.
      const worktreeId = session.worktreeId?.trim() || "main";
      counts.set(worktreeId, (counts.get(worktreeId) ?? 0) + 1);
    };

    for (const session of ctx.storage.listAllWorkspaceSessionSnapshots(workspaceId)) {
      addSession(session);
    }

    for (const sessionId of ctx.sessionRuntimes.getActiveSessionIds()) {
      addSession(ctx.sessionRuntimes.getActiveSession(sessionId));
    }

    return counts;
  }

  function workspaceWorktreeActiveSessionCounts(workspaceId: string): Map<string, number> {
    const counts = new Map<string, number>();
    const countedSessionIds = new Set<string>();
    const addBlockingSession = (session: Session | undefined): void => {
      if (!session || session.workspaceId !== workspaceId) return;
      if (countedSessionIds.has(session.id)) return;
      if (isPiTuiTaskRecordSession(session)) return;
      if (session.status === "stopped" || session.status === "error") return;

      countedSessionIds.add(session.id);
      const worktreeId = session.worktreeId?.trim() || "main";
      counts.set(worktreeId, (counts.get(worktreeId) ?? 0) + 1);
    };

    // Removal is synchronous after this snapshot, so no new activation can
    // interleave on the Node event loop before git worktree remove completes.
    for (const session of ctx.storage.listAllWorkspaceSessionSnapshots(workspaceId)) {
      addBlockingSession(session);
    }
    for (const sessionId of ctx.sessionRuntimes.getActiveSessionIds()) {
      addBlockingSession(ctx.sessionRuntimes.getActiveSession(sessionId));
    }
    return counts;
  }

  function selectedSessionFromQuery(
    workspaceId: string,
    url: URL,
    res: ServerResponse,
  ): { ok: true; selectedSession?: Session } | { ok: false } {
    const selectedSessionId = url.searchParams.get("selectedSessionId")?.trim();
    if (!selectedSessionId) return { ok: true };

    const selectedSession = ctx.storage.getSession(selectedSessionId);
    if (!selectedSession || selectedSession.workspaceId !== workspaceId) {
      helpers.error(res, 404, "Session not found");
      return { ok: false };
    }
    return { ok: true, selectedSession };
  }

  async function workspaceCheckoutFromQuery(
    workspace: Workspace,
    workspaceId: string,
    url: URL,
    res: ServerResponse,
  ): Promise<{ path: string; selectedSession?: Session } | undefined> {
    const selected = selectedSessionFromQuery(workspaceId, url, res);
    if (!selected.ok) return undefined;

    const worktreeId =
      url.searchParams.get("worktreeId")?.trim() ||
      selected.selectedSession?.worktreeId?.trim() ||
      undefined;
    if (!worktreeId) {
      return { path: workspace.hostMount, selectedSession: selected.selectedSession };
    }

    const worktree = await resolveWorkspaceWorktree(workspace, worktreeId, {
      dataDir: ctx.storage.getDataDir(),
    });
    if (!worktree) {
      helpers.error(res, 404, "Worktree not found");
      return undefined;
    }

    return { path: worktree.path, selectedSession: selected.selectedSession };
  }

  async function handleGetWorkspaceGitSummary(wsId: string, res: ServerResponse): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    if (workspace.gitStatusEnabled === false) {
      helpers.json(res, { isGitRepo: false, changedCount: 0, ahead: null, behind: null });
      return;
    }

    const summary = await gitSummaries.read(workspace);
    if (!summary) {
      helpers.error(res, 503, "Workspace Git summary unavailable");
      return;
    }
    helpers.json(res, summary);
  }

  async function handleGetWorkspaceGitStatus(
    wsId: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const checkout = await workspaceCheckoutFromQuery(workspace, wsId, url, res);
    if (!checkout) return;

    try {
      helpers.json(res, await getGitStatus(checkout.path, gitTrustForWorkspace(workspace)));
    } catch (error) {
      if (!answerStatusError(helpers, res, error)) throw error;
    }
  }

  /**
   * A page of the commit graph of the queried checkout (`worktreeId`, or the
   * selected session's). The first page also lists the repository's
   * checkouts, so the graph can mark the branches they have out.
   */
  async function handleGetWorkspaceGitGraph(
    wsId: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }
    const checkout = await workspaceCheckoutFromQuery(workspace, wsId, url, res);
    if (!checkout) return;

    const offset = Math.max(0, parseInt(url.searchParams.get("offset") ?? "0", 10) || 0);
    // A reload re-fetches every page the app has shown; with the commit-graph
    // file, 500 commits is one ~20 ms `git log` and about 90 KB.
    const limit = Math.min(
      500,
      Math.max(1, parseInt(url.searchParams.get("limit") ?? "50", 10) || 50),
    );
    try {
      const [page, worktrees] = await Promise.all([
        getCommitGraph(checkout.path, gitTrustForWorkspace(workspace), offset, limit),
        offset === 0
          ? listWorkspaceWorktrees(workspace, { dataDir: ctx.storage.getDataDir() })
          : undefined,
      ]);
      const response: GitGraphResponse = worktrees ? { ...page, worktrees } : page;
      helpers.json(res, response);
    } catch (error) {
      helpers.error(res, 500, safeErrorMessage(error));
    }
  }

  async function handleGetWorkspaceCommitDetail(
    wsId: string,
    sha: string,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    try {
      const detail = await getCommitDetail(
        workspace.hostMount,
        gitTrustForWorkspace(workspace),
        sha,
      );
      helpers.json(res, detail);
    } catch (error) {
      const message = error instanceof Error ? error.message : "Failed to get commit detail";
      helpers.error(res, 404, message);
    }
  }

  async function handleGetWorkspaceCommitFileDiff(
    wsId: string,
    sha: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const filePath = url.searchParams.get("path") ?? "";

    try {
      const diff = await getCommitFileDiff(
        workspace.hostMount,
        gitTrustForWorkspace(workspace),
        sha,
        filePath,
        wsId,
      );
      helpers.json(res, diff);
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return;
      const message = error instanceof Error ? error.message : "Failed to get commit diff";
      helpers.error(res, 500, message);
    }
  }

  /** File bytes at a revision (`rev`: a commit, its parent, or HEAD) in the selected checkout. */
  async function handleGetWorkspaceGitBlob(
    wsId: string,
    url: URL,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }
    const checkout = await workspaceCheckoutFromQuery(workspace, wsId, url, res);
    if (!checkout) return;

    const path = url.searchParams.get("path") ?? "";
    const pageRoot = url.searchParams.get(PAGE_ROOT_QUERY);
    const checkoutPath = canonicalRealPath(expandHome(checkout.path)) ?? expandHome(checkout.path);
    if (pageRoot !== null && !allowsPageBlobRead(checkoutPath, pageRoot, path)) {
      helpers.json(res, PAGE_FOLDER_REFUSED, 403);
      return;
    }
    // An export's or a page's read leaves credential files out, by the name in the checkout.
    if (
      (req.headers[EXCLUDE_CREDENTIALS_HEADER] === "1" || pageRoot !== null) &&
      isCredentialBlob(resolve(checkoutPath, path))
    ) {
      helpers.json(res, CREDENTIAL_EXCLUDED, 403);
      return;
    }

    try {
      await serveGitBlob(req, res, {
        trust: gitTrustForWorkspace(workspace),
        cwd: checkout.path,
        revision: url.searchParams.get("rev") ?? "",
        path,
        // A page reads files only: Git lists a folder's names, dot files included.
        blobOnly: pageRoot !== null,
      });
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return;
      throw error;
    }
  }

  /**
   * Whether a page at a revision, in `pageRoot` (checkout-relative), may read
   * `path`: Git serves a symlink as its text, so the folder bounds the path by
   * name, and the folder must not be broad where it is in the working tree.
   */
  function allowsPageBlobRead(checkoutPath: string, pageRoot: string, path: string): boolean {
    if (isAbsolute(pageRoot) || isAbsolute(path) || hasParentSegment(path)) return false;
    const folder = resolve(checkoutPath, pageRoot);
    // A folder gone from the working tree (a deleted page's revision) is none of the broad ones.
    const realFolder = canonicalRealPath(folder);
    return (
      isPathWithinRoot(folder, checkoutPath) &&
      (realFolder === null || !isBroadPageFolder(realFolder)) &&
      isInsidePageFolder(folder, resolve(checkoutPath, path))
    );
  }

  /** Whether a checkout file is a credential (`isCredentialPath`); with no home, every file is. */
  function isCredentialBlob(absolutePath: string): boolean {
    const roots = protectedRoots({ dataDir: ctx.storage.getDataDir(), agentDir: getAgentDir });
    return !roots || isCredentialPath(absolutePath, roots);
  }

  function sessionWithinWorkspace(
    session: Session | undefined,
    workspaceId: string,
  ): session is Session {
    return !!session && session.workspaceId === workspaceId;
  }

  async function handleGetWorkspaceReviewDiff(
    wsId: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const checkout = await workspaceCheckoutFromQuery(workspace, wsId, url, res);
    if (!checkout) return;

    try {
      const diff = await buildWorkspaceReviewDiff({
        workspaceId: wsId,
        workspaceRoot: checkout.path,
        trust: gitTrustForWorkspace(workspace),
        path: url.searchParams.get("path") ?? "",
      });
      helpers.json(res, diff);
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return;
      throw error;
    }
  }

  async function parseWorkspaceQuickActionSelection(
    wsId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<{
    workspace: Workspace;
    body: CreateWorkspaceQuickActionSessionRequest;
    selectedSession: Session | undefined;
  } | null> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return null;
    }

    const rawBody = await helpers.parseBody<unknown>(req);
    if (!rejectNonObjectBody(rawBody, res)) return null;
    const body = rawBody as unknown as CreateWorkspaceQuickActionSessionRequest;

    if (body.selectedSessionId !== undefined && typeof body.selectedSessionId !== "string") {
      helpers.error(res, 400, "selectedSessionId must be a string");
      return null;
    }
    const selectedSessionId = body.selectedSessionId?.trim();
    const selectedSession = selectedSessionId
      ? ctx.storage.getSession(selectedSessionId)
      : undefined;

    if (selectedSessionId && !sessionWithinWorkspace(selectedSession, wsId)) {
      helpers.error(res, 404, "Session not found");
      return null;
    }

    if (body.promptTemplateName !== undefined && typeof body.promptTemplateName !== "string") {
      helpers.error(res, 400, "promptTemplateName must be a string");
      return null;
    }
    const promptTemplateName = body.promptTemplateName?.trim();
    if (!promptTemplateName) {
      helpers.error(res, 400, "promptTemplateName required");
      return null;
    }
    body.promptTemplateName = promptTemplateName;

    if (body.worktreeId !== undefined) {
      const worktreeId = typeof body.worktreeId === "string" ? body.worktreeId.trim() : "";
      if (!worktreeId) {
        helpers.error(res, 400, "worktreeId must not be empty");
        return null;
      }
      body.worktreeId = worktreeId;
    }

    if (body.commitSha !== undefined) {
      const commitSha = typeof body.commitSha === "string" ? body.commitSha.trim() : "";
      if (!commitSha) {
        helpers.error(res, 400, "commitSha must not be empty");
        return null;
      }
      body.commitSha = commitSha;
    }

    return { workspace, body, selectedSession };
  }

  async function handleGetWorkspaceQuickActions(
    wsId: string,
    url: URL,
    res: ServerResponse,
  ): Promise<void> {
    const workspace = ctx.storage.getWorkspace(wsId);
    if (!workspace) {
      helpers.error(res, 404, "Workspace not found");
      return;
    }

    const selected = selectedSessionFromQuery(wsId, url, res);
    if (!selected.ok) return;

    try {
      const response: WorkspaceQuickActionsResponse = {
        actions: await loadWorkspaceQuickActionOptions(workspace, {
          workspaces: ctx.storage.listWorkspaces(),
          selectedSession: selected.selectedSession,
          dataDir: ctx.storage.getDataDir(),
          worktreeId: url.searchParams.get("worktreeId")?.trim() || undefined,
        }),
      };
      helpers.json(res, response);
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return;

      const message = error instanceof Error ? error.message : "Failed to load quick actions";
      helpers.error(res, 500, message);
    }
  }

  async function handlePrepareWorkspaceQuickActionSelection(
    wsId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const parsed = await parseWorkspaceQuickActionSelection(wsId, req, res);
    if (!parsed) {
      return;
    }

    try {
      const selection = await prepareWorkspaceQuickActionSession({
        workspaceId: wsId,
        workspace: parsed.workspace,
        workspaces: ctx.storage.listWorkspaces(),
        paths: Array.isArray(parsed.body.paths) ? parsed.body.paths : [],
        selectedSession: parsed.selectedSession,
        worktreeId: parsed.body.worktreeId,
        commitSha: parsed.body.commitSha,
        promptTemplateName: parsed.body.promptTemplateName,
        dataDir: ctx.storage.getDataDir(),
      });
      const response: WorkspaceQuickActionSelectionResponse = {
        promptTemplateName: selection.promptTemplateName,
        selectedPathCount: selection.files.length,
        visiblePrompt: selection.visiblePrompt,
        filePaths: selection.files.map((f) => f.path),
      };
      helpers.json(res, response);
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return;

      const message =
        error instanceof Error ? error.message : "Failed to prepare quick-action selection";
      helpers.error(res, 500, message);
    }
  }

  async function handleCreateWorkspaceQuickActionSession(
    wsId: string,
    req: IncomingMessage,
    res: ServerResponse,
  ): Promise<void> {
    const parsed = await parseWorkspaceQuickActionSelection(wsId, req, res);
    if (!parsed) {
      return;
    }

    try {
      await handleQuickAction(wsId, parsed.workspace, parsed.body, parsed.selectedSession, res);
    } catch (error) {
      if (answerStatusError(helpers, res, error)) return;

      const message =
        error instanceof Error ? error.message : "Failed to create quick-action session";
      helpers.error(res, 500, message);
    }
  }

  async function handleQuickAction(
    wsId: string,
    workspace: Workspace,
    body: CreateWorkspaceQuickActionSessionRequest,
    selectedSession: Session | undefined,
    res: ServerResponse,
  ): Promise<void> {
    const launch = await prepareWorkspaceQuickActionSession({
      workspaceId: wsId,
      workspace,
      workspaces: ctx.storage.listWorkspaces(),
      paths: Array.isArray(body.paths) ? body.paths : [],
      selectedSession,
      worktreeId: body.worktreeId,
      commitSha: body.commitSha,
      promptTemplateName: body.promptTemplateName,
      dataDir: ctx.storage.getDataDir(),
    });

    const modelSelection = resolveInitialChatModel({
      sourceSessionModel: selectedSession?.model,
    });
    const session = ctx.storage.createSession(launch.sessionName, modelSelection.model);
    session.workspaceId = workspace.id;
    // The request names no engine, so the session starts on the server's default, like any other
    // create that names none.
    if (defaultSessionEngine(ctx.sessions.durableSessionsAvailable()) === "durable") {
      session.serverDurable = { storeId: session.id };
    }
    const quickActionWorktreeId = body.worktreeId?.trim() || selectedSession?.worktreeId?.trim();
    if (quickActionWorktreeId && quickActionWorktreeId !== "main") {
      session.worktreeId = quickActionWorktreeId;
    }
    ctx.storage.saveSession(session);

    try {
      await ctx.sessions.startSession(session.id, workspace);
    } catch (error) {
      await ctx.sessions.stopSession(session.id).catch(() => {});
      ctx.storage.deleteSession(session.id);
      throw error;
    }

    const launchedSession = ctx.sessionRuntimes.getSessionSnapshot(session.id) || session;
    const hydratedSession = ctx.ensureSessionContextWindow(launchedSession);
    ctx.appEvents?.emitSessionCreated(hydratedSession);
    const response: WorkspaceQuickActionSessionResponse = {
      promptTemplateName: launch.promptTemplateName,
      selectedPathCount: launch.files.length,
      session: hydratedSession,
      visiblePrompt: launch.visiblePrompt,
      filePaths: launch.files.map((f) => f.path),
    };
    helpers.json(res, response, 201);
  }

  return async ({ method, path, url, req, res }) => {
    if (path === "/workspaces" && method === "GET") {
      await handleListWorkspaces(url, res);
      return true;
    }

    if (path === "/workspaces" && method === "POST") {
      await handleCreateWorkspace(req, res);
      return true;
    }

    const wsMatch = path.match(/^\/workspaces\/([^/]+)$/);
    if (wsMatch) {
      if (method === "GET") {
        handleGetWorkspace(wsMatch[1], res);
        return true;
      }

      if (method === "PUT") {
        await handleUpdateWorkspace(wsMatch[1], req, res);
        return true;
      }

      if (method === "DELETE") {
        await handleDeleteWorkspace(wsMatch[1], res);
        return true;
      }
    }

    const wsWorktreesMatch = path.match(/^\/workspaces\/([^/]+)\/worktrees$/);
    if (wsWorktreesMatch && method === "GET") {
      await handleListWorkspaceWorktrees(wsWorktreesMatch[1], res);
      return true;
    }
    if (wsWorktreesMatch && method === "POST") {
      await handleCreateWorkspaceWorktree(wsWorktreesMatch[1], req, res);
      return true;
    }

    const wsWorktreesOpenMatch = path.match(/^\/workspaces\/([^/]+)\/worktrees\/open$/);
    if (wsWorktreesOpenMatch && method === "POST") {
      await handleOpenWorkspaceWorktree(wsWorktreesOpenMatch[1], req, res);
      return true;
    }

    const wsWorktreeStatusMatch = path.match(/^\/workspaces\/([^/]+)\/worktrees\/([^/]+)\/status$/);
    if (wsWorktreeStatusMatch && method === "GET") {
      await handleGetWorkspaceWorktreeStatus(
        wsWorktreeStatusMatch[1],
        decodeURIComponent(wsWorktreeStatusMatch[2]),
        res,
      );
      return true;
    }

    const wsWorktreePreviewMatch = path.match(
      /^\/workspaces\/([^/]+)\/worktrees\/([^/]+)\/preview$/,
    );
    if (wsWorktreePreviewMatch && method === "POST") {
      await handlePreviewWorkspaceWorktree(
        wsWorktreePreviewMatch[1],
        decodeURIComponent(wsWorktreePreviewMatch[2]),
        req,
        res,
      );
      return true;
    }

    const wsWorktreeMatch = path.match(/^\/workspaces\/([^/]+)\/worktrees\/([^/]+)$/);
    if (wsWorktreeMatch && method === "DELETE") {
      await handleRemoveWorkspaceWorktree(
        wsWorktreeMatch[1],
        decodeURIComponent(wsWorktreeMatch[2]),
        url,
        res,
      );
      return true;
    }

    const wsGitSummaryMatch = path.match(/^\/workspaces\/([^/]+)\/git\/summary$/);
    if (wsGitSummaryMatch && method === "GET") {
      await handleGetWorkspaceGitSummary(wsGitSummaryMatch[1], res);
      return true;
    }

    const wsGitStatusResourceMatch = path.match(/^\/workspaces\/([^/]+)\/git\/status$/);
    if (wsGitStatusResourceMatch && method === "GET") {
      await handleGetWorkspaceGitStatus(wsGitStatusResourceMatch[1], url, res);
      return true;
    }

    const wsGitDiffMatch = path.match(/^\/workspaces\/([^/]+)\/git\/diff$/);
    if (wsGitDiffMatch && method === "GET") {
      await handleGetWorkspaceReviewDiff(wsGitDiffMatch[1], url, res);
      return true;
    }

    const wsGitGraphMatch = path.match(/^\/workspaces\/([^/]+)\/git\/graph$/);
    if (wsGitGraphMatch && method === "GET") {
      await handleGetWorkspaceGitGraph(wsGitGraphMatch[1], url, res);
      return true;
    }

    const wsGitCommitDetailMatch = path.match(/^\/workspaces\/([^/]+)\/git\/commits\/([^/]+)$/);
    if (wsGitCommitDetailMatch && method === "GET") {
      await handleGetWorkspaceCommitDetail(
        wsGitCommitDetailMatch[1],
        wsGitCommitDetailMatch[2],
        res,
      );
      return true;
    }

    const wsGitCommitDiffMatch = path.match(/^\/workspaces\/([^/]+)\/git\/commits\/([^/]+)\/diff$/);
    if (wsGitCommitDiffMatch && method === "GET") {
      await handleGetWorkspaceCommitFileDiff(
        wsGitCommitDiffMatch[1],
        wsGitCommitDiffMatch[2],
        url,
        res,
      );
      return true;
    }

    const wsGitBlobMatch = path.match(/^\/workspaces\/([^/]+)\/git\/blob$/);
    if (wsGitBlobMatch && (method === "GET" || method === "HEAD")) {
      await handleGetWorkspaceGitBlob(wsGitBlobMatch[1], url, req, res);
      return true;
    }

    const wsQuickActionsMatch = path.match(/^\/workspaces\/([^/]+)\/quick-actions$/);
    if (wsQuickActionsMatch && method === "GET") {
      await handleGetWorkspaceQuickActions(wsQuickActionsMatch[1], url, res);
      return true;
    }

    const wsQuickActionSelectionMatch = path.match(
      /^\/workspaces\/([^/]+)\/quick-actions\/selection$/,
    );
    if (wsQuickActionSelectionMatch && method === "POST") {
      await handlePrepareWorkspaceQuickActionSelection(wsQuickActionSelectionMatch[1], req, res);
      return true;
    }

    const wsQuickActionSessionMatch = path.match(/^\/workspaces\/([^/]+)\/quick-actions\/session$/);
    if (wsQuickActionSessionMatch && method === "POST") {
      await handleCreateWorkspaceQuickActionSession(wsQuickActionSessionMatch[1], req, res);
      return true;
    }

    return false;
  };
}
