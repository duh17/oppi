import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

import { describe, expect, it, vi } from "vitest";

vi.mock("../src/sdk-backend.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/sdk-backend.js")>();
  return {
    ...actual,
    forkPiSessionFrom: vi.fn((sourcePath: string, _cwd: string, id: string) => ({
      sessionFile: `/tmp/forked-${id}.jsonl`,
      sessionId: id,
      sourcePath,
    })),
  };
});

import { requiredModelLaunchFailureMessage } from "../src/agent-launch-service.js";
import { RuntimeDisconnectedError } from "../src/agent-runtime-transport.js";
import {
  SessionLifecycleError,
  SessionLifecycleService,
  SessionWorktreeGoneError,
  type ImportLocalSessionResult,
  type SessionLifecycleServiceDeps,
} from "../src/session-lifecycle-service.js";
import { getPiSessionsRoot } from "../src/local-sessions.js";
import type { Session, Workspace } from "../src/types.js";
import {
  createWorkspaceWorktree,
  listWorkspaceWorktrees,
  removeWorkspaceWorktree,
  WorkspaceWorktreeError,
} from "../src/worktrees.js";
import * as worktrees from "../src/worktrees.js";
import { makeTempDir } from "./harness/temp-dir.js";

const WORKTREE_REBIND_NOTICE = "Resuming on Main checkout. The worktree is gone.";

function makeWorkspace(overrides: Partial<Workspace> = {}): Workspace {
  return {
    id: "ws-1",
    name: "Workspace",
    hostMount: tmpdir(),
    runtime: "host",
    ...overrides,
  } as Workspace;
}

function git(cwd: string, args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

function installHeldWorktreeRemove(bin: string, cwd: string, stateDir: string): void {
  const realGit = execFileSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" }).trim();
  const state = JSON.stringify(stateDir);
  writeFileSync(
    join(bin, "git"),
    `#!/bin/sh
expected=${JSON.stringify(cwd)}
expected_p=$(cd "$expected" && pwd -P)
pwd_p=$(pwd -P)
if [ "$pwd_p" = "$expected_p" ] && [ "$1" = "worktree" ] && [ "$2" = "remove" ]; then
  touch ${state}/remove-started
  while [ ! -f ${state}/release-remove ]; do
    sleep 0.02
  done
  if [ -f ${state}/fail-remove ]; then
    echo "remove failed" >&2
    exit 1
  fi
fi
exec ${JSON.stringify(realGit)} "$@"
`,
  );
  chmodSync(join(bin, "git"), 0o755);
}

function makeGitWorkspace(root: string): Workspace {
  git(root, ["init", "--initial-branch=main"]);
  git(root, ["config", "user.email", "oppi-test@example.invalid"]);
  git(root, ["config", "user.name", "Oppi Test"]);
  writeFileSync(join(root, "README.md"), "main checkout\n");
  git(root, ["add", "README.md"]);
  git(root, ["commit", "-m", "initial"]);
  return makeWorkspace({ hostMount: root });
}

function makeSession(overrides: Partial<Session> = {}): Session {
  return {
    id: "sess-1",
    workspaceId: "ws-1",
    status: "ready",
    createdAt: 1,
    lastActivity: 1,
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  };
}

function makeService(
  options: {
    mirrorConnected?: boolean;
    live?: boolean;
    snapshot?: Session;
    active?: Session;
    started?: Session;
    storedSession?: Session;
    stopError?: Error;
    forkSession?: Session;
    durableForkConversationId?: number;
    runCommandError?: Error;
    sendPromptError?: Error;
    startSessionError?: Error;
    workspace?: Workspace;
    dataDir?: string;
    onStartSession?: () => void;
    /** Awaited by each `startSession` call, after `onStartSession`. */
    startSessionHandler?: () => Promise<void>;
    saveSessionErrorAtCall?: number;
    sendPromptHandler?: () => Promise<void>;
    /** What a spawning parent recorded of the session's worktree. */
    worktreeRecord?: { branch?: string; head?: string };
    /** Whether each `appendContextNote` call writes the note; all do when omitted. */
    noteWritten?: boolean[];
  } = {},
): {
  appendContextNote: ReturnType<typeof vi.fn>;
  service: SessionLifecycleService;
  createSession: ReturnType<typeof vi.fn>;
  deleteSession: ReturnType<typeof vi.fn>;
  deleteSearchIndexSession: ReturnType<typeof vi.fn>;
  getDataDir: ReturnType<typeof vi.fn>;
  getSession: ReturnType<typeof vi.fn>;
  getWorkspace: ReturnType<typeof vi.fn>;
  listSessions: ReturnType<typeof vi.fn>;
  saveSession: ReturnType<typeof vi.fn>;
  runCommand: ReturnType<typeof vi.fn>;
  forkServerDurableConversation: ReturnType<typeof vi.fn>;
  sendPrompt: ReturnType<typeof vi.fn>;
  startSession: ReturnType<typeof vi.fn>;
  stopSession: ReturnType<typeof vi.fn>;
  recordOwnerStop: ReturnType<typeof vi.fn>;
  dismissError: ReturnType<typeof vi.fn>;
  stopSessionIfActive: ReturnType<typeof vi.fn>;
  isSessionConnected: ReturnType<typeof vi.fn>;
  getSessionSnapshot: ReturnType<typeof vi.fn>;
  getActiveSession: ReturnType<typeof vi.fn>;
  refreshSessionState: ReturnType<typeof vi.fn>;
  claimSessionLaunchRecovery: ReturnType<typeof vi.fn>;
  findSessionByLaunchIdempotencyKey: ReturnType<typeof vi.fn>;
  getPersistedSession: (sessionId: string) => Session | undefined;
} {
  const createSession = vi.fn((name?: string, model?: string, createOptions?: { id?: string }) =>
    options.forkSession
      ? { ...options.forkSession, name, model }
      : makeSession({ id: createOptions?.id ?? "fork-1", name, model }),
  );
  const deleteSession = vi.fn((sessionId: string) => {
    persistedSessions.delete(sessionId);
    return true;
  });
  const deleteSearchIndexSession = vi.fn();
  let fallbackDataDir: string | undefined;
  const getDataDir = vi.fn(
    () => options.dataDir ?? (fallbackDataDir ??= makeTempDir("oppi-lifecycle-service-test-")),
  );
  const persistedSessions = new Map<string, Session>();
  if (options.storedSession) {
    persistedSessions.set(options.storedSession.id, structuredClone(options.storedSession));
  }
  const getPersistedSession = (sessionId: string): Session | undefined => {
    const session = persistedSessions.get(sessionId);
    return session ? structuredClone(session) : undefined;
  };
  const getSession = vi.fn((sessionId: string) => getPersistedSession(sessionId));
  const getWorkspace = vi.fn(() => options.workspace);
  const listSessions = vi.fn(() =>
    Array.from(persistedSessions.values(), (session) => structuredClone(session)),
  );
  let saveSessionCall = 0;
  const saveSession = vi.fn((session: Session) => {
    saveSessionCall += 1;
    if (saveSessionCall === options.saveSessionErrorAtCall) {
      throw new Error("simulated session receipt persistence failure");
    }
    persistedSessions.set(session.id, structuredClone(session));
  });
  const findSessionByLaunchIdempotencyKey = vi.fn((key: string) => {
    const session = Array.from(persistedSessions.values()).find(
      (candidate) => candidate.launch?.idempotencyKey === key,
    );
    return session ? structuredClone(session) : undefined;
  });
  const claimSessionLaunchRecovery = vi.fn(
    (session: Session, leaseOwner: string, nowMs: number, leaseTtlMs: number) => {
      const persisted = persistedSessions.get(session.id);
      const launch = session.launch;
      const persistedLaunch = persisted?.launch;
      if (!persisted || !launch?.idempotencyKey || !persistedLaunch) return undefined;
      if (
        persistedLaunch.idempotencyKey !== launch.idempotencyKey ||
        persistedLaunch.status !== launch.status ||
        persistedLaunch.lease?.owner !== launch.lease?.owner ||
        persistedLaunch.lease?.expiresAt !== launch.lease?.expiresAt
      ) {
        return undefined;
      }
      const recovered: Session = {
        ...session,
        launch: {
          ...launch,
          status: "launching",
          lease: {
            owner: leaseOwner,
            acquiredAt: nowMs,
            expiresAt: nowMs + leaseTtlMs,
          },
        },
      };
      persistedSessions.set(session.id, structuredClone(recovered));
      return structuredClone(recovered);
    },
  );
  const runCommand = vi.fn(async () => {
    if (options.runCommandError) throw options.runCommandError;
  });
  const forkServerDurableConversation = vi.fn(async () => options.durableForkConversationId);
  const noteWritten = [...(options.noteWritten ?? [])];
  const appendContextNote = vi.fn(
    async (_sessionId: string, _note: { id: string; text: string }) => noteWritten.shift() ?? true,
  );
  const sendPrompt = vi.fn(async () => {
    if (options.sendPromptHandler) await options.sendPromptHandler();
    if (options.sendPromptError) throw options.sendPromptError;
  });
  const startSession = vi.fn(async () => {
    options.onStartSession?.();
    await options.startSessionHandler?.();
    if (options.startSessionError) throw options.startSessionError;
    return options.started ?? makeSession({ status: "ready" });
  });
  const stopSession = vi.fn(async () => {
    if (options.stopError) throw options.stopError;
  });
  const recordOwnerStop = vi.fn(async () => {});
  const dismissError = vi.fn(() => undefined);
  const stopSessionIfActive = vi.fn(async () => null);
  const isSessionConnected = vi.fn(() => options.mirrorConnected === true || options.live === true);
  const getSessionSnapshot = vi.fn(() => options.snapshot);
  const getActiveSession = vi.fn(() => options.active);
  const refreshSessionState = vi.fn(async () => null);

  const deps: SessionLifecycleServiceDeps = {
    storage: {
      createSession,
      deleteSession,
      getDataDir,
      getSession,
      getWorkspace,
      listSessions,
      saveSession,
      findSessionByLaunchIdempotencyKey,
      claimSessionLaunchRecovery,
      clearRestartResume: vi.fn(),
      clearHeldInputs: vi.fn(() => 0),
    },
    sessions: {
      runCommand,
      durableAccess: {
        forkServerDurableConversation,
        deleteUnusedServerDurableStore: vi.fn(async () => false),
        abortServerDurableWork: vi.fn(async () => {}),
        subagentWorktreeRecord: vi.fn(async () => options.worktreeRecord),
        importPiSessionHistory: vi.fn(async () => {}),
      },
      appendContextNote,
      sendPrompt,
      startSession,
      stopSession,
      recordOwnerStop,
    },
    sessionRuntimes: {
      isSessionConnected,
      getSessionSnapshot,
      getActiveSession,
      refreshSessionState,
      stopSession,
      stopSessionIfActive,
      dismissError,
    },
    ensureSessionContextWindow: (session) => ({
      ...session,
      contextWindow: session.contextWindow ?? 200_000,
    }),
    deleteSearchIndexSession,
  };

  return {
    service: new SessionLifecycleService(deps),
    appendContextNote,
    createSession,
    deleteSession,
    deleteSearchIndexSession,
    getDataDir,
    getSession,
    getWorkspace,
    listSessions,
    saveSession,
    runCommand,
    forkServerDurableConversation,
    sendPrompt,
    startSession,
    stopSession,
    recordOwnerStop,
    dismissError,
    stopSessionIfActive,
    isSessionConnected,
    getSessionSnapshot,
    getActiveSession,
    refreshSessionState,
    claimSessionLaunchRecovery,
    findSessionByLaunchIdempotencyKey,
    getPersistedSession,
  };
}

describe("SessionLifecycleService", () => {
  describe("createWorkspaceSession", () => {
    it("creates promptless managed sessions with Pi defaults and explicit thinking state", async () => {
      const createdSession = makeSession({ id: "created-1" });
      const { service, createSession, saveSession, startSession, sendPrompt } = makeService({
        forkSession: createdSession,
      });

      const result = await service.createWorkspaceSession({
        workspace: makeWorkspace({ name: "Project" }),
        name: "New session",
        thinking: "high",
        ephemeral: true,
      });

      expect(createSession).toHaveBeenCalledWith("New session", undefined);
      expect(saveSession).toHaveBeenCalledTimes(2);
      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        id: "created-1",
        workspaceId: "ws-1",
        thinkingLevel: "high",
        ephemeral: true,
        launch: { status: "accepted", promptDispatch: "not_sent" },
      });
      expect(startSession).not.toHaveBeenCalled();
      expect(sendPrompt).not.toHaveBeenCalled();
      expect(result.prompted).toBeUndefined();
      expect(result.session).toMatchObject({ id: "created-1", contextWindow: 200_000 });
      expect(result.createdSession).toMatchObject({ id: "created-1", contextWindow: 200_000 });
      expect(result.summarySession).toBeUndefined();
      expect(result.session.launch?.modelPolicy).toBeUndefined();
    });

    it("applies inline sessionDefaults tool policy from workspace session create", async () => {
      const createdSession = makeSession({ id: "created-1" });
      const { service, saveSession } = makeService({
        forkSession: createdSession,
      });

      await service.createWorkspaceSession({
        workspace: makeWorkspace(),
        tools: ["read", "grep"],
        excludeTools: ["bash"],
        noTools: "builtin",
      });

      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        launch: {
          tools: {
            allowed: ["read", "grep"],
            excluded: ["bash"],
            noTools: "builtin",
          },
        },
      });
    });

    it("persists caller lineage for managed CLI child sessions", async () => {
      const parent = makeSession({ id: "parent-1" });
      const createdSession = makeSession({ id: "created-1" });
      const { service, saveSession } = makeService({
        forkSession: createdSession,
        storedSession: parent,
      });

      await service.createWorkspaceSession({
        workspace: makeWorkspace(),
        parentSessionId: parent.id,
      });

      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        id: "created-1",
        launch: { parentSessionId: "parent-1" },
      });
    });

    it("starts prompted sessions, records the first message, and reports summary updates", async () => {
      const createdSession = makeSession({ id: "created-1" });
      const { service, saveSession, startSession, sendPrompt } = makeService({
        forkSession: createdSession,
      });

      const result = await service.createWorkspaceSession({
        workspace: makeWorkspace(),
        prompt: "  Tell me about TypeScript  ",
        attachments: [
          {
            type: "attachment",
            id: "att-1",
            source: "workspace",
            name: "README.md",
            mimeType: "text/markdown",
            sizeBytes: 123,
            workspacePath: "README.md",
          },
        ],
      });

      expect(startSession).toHaveBeenCalledWith(
        "created-1",
        expect.objectContaining({ id: "ws-1" }),
      );
      expect(sendPrompt).toHaveBeenCalledWith("created-1", "Tell me about TypeScript", {
        attachments: [expect.objectContaining({ id: "att-1" })],
      });
      expect(saveSession).toHaveBeenCalledTimes(2);
      expect(saveSession.mock.calls[1]![0]).toMatchObject({
        id: "created-1",
        firstMessage: "Tell me about TypeScript",
      });
      expect(result.prompted).toBe(true);
      expect(result.session).toMatchObject({
        id: "created-1",
        firstMessage: "Tell me about TypeScript",
      });
      expect(result.summarySession).toMatchObject({
        id: "created-1",
        firstMessage: "Tell me about TypeScript",
      });
    });

    it("marks an explicit model as required and never dispatches its prompt after startup rejects it", async () => {
      const createdSession = makeSession({
        id: "created-1",
        model: "openai-codex/gpt-5.6-sol",
      });
      const modelError = new Error(
        'Required model "openai-codex/gpt-5.6-sol" is not available; refusing model fallback',
      );
      const { service, saveSession, startSession, sendPrompt } = makeService({
        forkSession: createdSession,
        startSessionError: modelError,
      });

      const result = await service.createWorkspaceSession({
        workspace: makeWorkspace(),
        model: "openai-codex/gpt-5.6-sol",
        prompt: "private implementation prompt",
      });

      expect(startSession).toHaveBeenCalledOnce();
      expect(sendPrompt).not.toHaveBeenCalled();
      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        id: "created-1",
        model: "openai-codex/gpt-5.6-sol",
        status: "error",
        launch: {
          model: "openai-codex/gpt-5.6-sol",
          modelPolicy: "required",
          status: "failed",
          promptDispatch: "not_sent",
          promptError: modelError.message,
        },
      });
      expect(result).toMatchObject({
        prompted: false,
        session: {
          status: "error",
          launch: { modelPolicy: "required", promptError: modelError.message },
        },
      });
    });

    it("reports Credential vault unavailable when a required-model session cannot start with the broker down", async () => {
      const { VaultUnavailableError } = await import("../src/vault/errors.js");
      const createdSession = makeSession({
        id: "created-1",
        model: "anthropic/fake-claude-1",
      });
      const { service, saveSession, startSession, sendPrompt } = makeService({
        forkSession: createdSession,
        startSessionError: new VaultUnavailableError(),
      });

      await expect(
        service.createWorkspaceSession({
          workspace: makeWorkspace(),
          model: "anthropic/fake-claude-1",
          prompt: "hi",
        }),
      ).rejects.toMatchObject({
        name: "SessionLifecycleError",
        status: 409,
        message: "Credential vault unavailable",
      });

      expect(startSession).toHaveBeenCalledOnce();
      expect(sendPrompt).not.toHaveBeenCalled();
      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        id: "created-1",
        status: "error",
        launch: {
          model: "anthropic/fake-claude-1",
          modelPolicy: "required",
          status: "failed",
          promptDispatch: "not_sent",
          promptError: "Credential vault unavailable",
        },
      });
    });

    it("keeps non-model startup failures recoverable when an explicit model was requested", async () => {
      const createdSession = makeSession({
        id: "created-1",
        model: "openai-codex/gpt-5.6-sol",
      });
      const { service, saveSession, sendPrompt } = makeService({
        forkSession: createdSession,
        startSessionError: new Error("transport temporarily unavailable"),
      });

      const result = await service.createWorkspaceSession({
        workspace: makeWorkspace(),
        model: "openai-codex/gpt-5.6-sol",
        prompt: "retry this prompt later",
      });

      expect(sendPrompt).not.toHaveBeenCalled();
      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        status: "ready",
        launch: {
          modelPolicy: "required",
          status: "failed",
          promptDispatch: "not_sent",
          promptError: "transport temporarily unavailable",
        },
      });
      expect(requiredModelLaunchFailureMessage(result.session)).toBeUndefined();
      expect(result.prompted).toBe(false);
    });

    it("keeps created sessions when initial prompt dispatch fails", async () => {
      const createdSession = makeSession({ id: "created-1" });
      const { service, saveSession, sendPrompt } = makeService({
        forkSession: createdSession,
        sendPromptError: new Error("pi not ready"),
      });

      const result = await service.createWorkspaceSession({
        workspace: makeWorkspace(),
        prompt: "hello",
      });

      expect(sendPrompt).toHaveBeenCalledWith("created-1", "hello", {});
      expect(saveSession).toHaveBeenCalledTimes(2);
      expect(saveSession.mock.calls.at(-1)?.[0]).toMatchObject({
        id: "created-1",
        launch: { status: "failed", promptDispatch: "not_sent", promptError: "pi not ready" },
      });
      expect(result.prompted).toBe(false);
      expect(result.summarySession).toBeUndefined();
      expect(result.session).toMatchObject({ id: "created-1" });
      expect(result.session).not.toHaveProperty("firstMessage");
    });
  });

  describe("resumeWorkspaceSession", () => {
    it("keeps connected terminal mirror sessions terminal-owned", async () => {
      const mirrorSession = makeSession({
        runtime: "pi-tui",
        mirror: { status: "disconnected" },
        piSessionFile: "/tmp/mirror.jsonl",
      });
      const snapshot = makeSession({
        id: "sess-1",
        runtime: "pi-tui",
        mirror: { status: "connected" },
      });
      const { service, startSession, saveSession, getSessionSnapshot } = makeService({
        mirrorConnected: true,
        snapshot,
      });

      const result = await service.resumeWorkspaceSession({
        session: mirrorSession,
        workspace: makeWorkspace(),
      });

      expect(result).toMatchObject({ owner: "pi-tui", startedSession: false });
      expect(result.session).toMatchObject({
        id: "sess-1",
        runtime: "pi-tui",
        mirror: { status: "connected" },
        contextWindow: 200_000,
      });
      expect(getSessionSnapshot).toHaveBeenCalledWith("sess-1");
      expect(startSession).not.toHaveBeenCalled();
      expect(saveSession).not.toHaveBeenCalled();
    });

    it("promotes stopped disconnected mirrors before managed construction reads latest settings", async () => {
      const mirrorSession = makeSession({
        runtime: "pi-tui",
        status: "stopped",
        mirror: { status: "disconnected" },
        piSessionFile: "/tmp/stopped-mirror.jsonl",
      });
      const started = makeSession({ runtime: "oppi", status: "ready" });
      let currentSettings = { enabled: false };
      const settingsReadAtManagedConstruction = vi.fn(() => currentSettings);
      const { service, startSession, saveSession } = makeService({
        started,
        onStartSession: settingsReadAtManagedConstruction,
      });
      currentSettings = { enabled: true };

      const result = await service.resumeWorkspaceSession({
        session: mirrorSession,
        workspace: makeWorkspace(),
      });

      expect(saveSession).toHaveBeenCalledWith(
        expect.objectContaining({
          id: "sess-1",
          runtime: "oppi",
          mirror: undefined,
          piSessionFile: "/tmp/stopped-mirror.jsonl",
          piSessionFiles: ["/tmp/stopped-mirror.jsonl"],
        }),
      );
      expect(startSession).toHaveBeenCalledWith("sess-1", expect.objectContaining({ id: "ws-1" }));
      expect(settingsReadAtManagedConstruction).toHaveReturnedWith({ enabled: true });
      expect(result).toMatchObject({ owner: "oppi", startedSession: true });
      expect(result.session).toMatchObject({ runtime: "oppi", status: "ready" });
    });

    it("refuses to resume a disconnected host mirror as an Oppi session", async () => {
      const hostSession = makeSession({
        runtime: "pi-tui",
        status: "stopped",
        mirror: { status: "disconnected", host: { id: "pi-roam", name: "Pi Roam" } },
        piSessionFile: "/tmp/host-mirror.jsonl",
      });
      const { service, startSession, saveSession } = makeService({ mirrorConnected: false });

      await expect(
        service.resumeWorkspaceSession({ session: hostSession, workspace: makeWorkspace() }),
      ).rejects.toMatchObject({ status: 409, message: expect.stringContaining("Pi Roam") });
      expect(startSession).not.toHaveBeenCalled();
      expect(saveSession).not.toHaveBeenCalled();
      expect(hostSession).toMatchObject({ runtime: "pi-tui", mirror: { status: "disconnected" } });
    });

    it("rebinds removed-worktree sessions onto main and resumes the same id", async () => {
      const root = makeTempDir("oppi-lifecycle-resume-main-");
      const dataDir = makeTempDir("oppi-lifecycle-resume-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: "wt_removed",
          piSessionFile: "/tmp/sess-1.jsonl",
          launch: {
            status: "accepted",
            requestedAt: 1,
            target: { workspaceId: "ws-1", worktreeId: "wt_removed", runtime: "host" },
          },
        });
        const started = makeSession({
          ...session,
          status: "ready",
          worktreeId: "main",
        });
        const { service, startSession, saveSession, getPersistedSession } = makeService({
          started,
          dataDir,
        });

        const result = await service.resumeWorkspaceSession({ session, workspace });

        expect(getPersistedSession("sess-1")).toMatchObject({
          id: "sess-1",
          worktreeId: "main",
          piSessionFile: "/tmp/sess-1.jsonl",
        });
        expect(getPersistedSession("sess-1")?.warnings).toBeUndefined();
        expect(getPersistedSession("sess-1")?.launch?.target?.worktreeId).toBeUndefined();
        expect(saveSession).toHaveBeenCalled();
        expect(startSession).toHaveBeenCalledWith(
          "sess-1",
          expect.objectContaining({ id: "ws-1" }),
        );
        expect(result).toMatchObject({
          owner: "oppi",
          startedSession: true,
          rebound: true,
          session: {
            id: "sess-1",
            worktreeId: "main",
          },
        });
        expect(result.session.warnings).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    describe("a subagent child whose worktree was removed", () => {
      /** A child session in a worktree of `branch` that held one commit and was then removed. */
      async function removedChildWorktree(branch: string) {
        const root = makeTempDir("oppi-lifecycle-child-worktree-");
        const dataDir = makeTempDir("oppi-lifecycle-child-data-");
        const workspace = makeGitWorkspace(root);
        const created = await createWorkspaceWorktree(workspace, { branch }, { dataDir });
        writeFileSync(join(created.path, "work.txt"), "child work\n");
        git(created.path, ["add", "work.txt"]);
        git(created.path, ["commit", "-m", "child work"]);
        const tip = git(created.path, ["rev-parse", "HEAD"]);
        writeFileSync(join(created.path, "scratch.txt"), "never committed\n");
        await removeWorkspaceWorktree(workspace, { dataDir, worktreeId: created.id, force: true });
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: created.id,
          launch: {
            status: "accepted",
            requestedAt: 1,
            parentSessionId: "parent-1",
            target: { workspaceId: "ws-1", worktreeId: created.id, runtime: "host" },
          },
        });
        const restored = async () =>
          (await listWorkspaceWorktrees(workspace, { dataDir })).find(
            (worktree) => worktree.id === created.id,
          );
        return { root, dataDir, workspace, created, tip, session, restored };
      }

      it("fails an open and an unasked resume without starting, moving, or restoring it", async () => {
        const f = await removedChildWorktree("feature/kept");
        const { service, startSession, saveSession, appendContextNote } = makeService({
          // Attaching in the main checkout is exactly what must not happen.
          started: makeSession({ ...f.session, status: "ready", worktreeId: "main" }),
          dataDir: f.dataDir,
        });

        // The error class is what tells a session stream to end instead of reconnecting.
        await expect(
          service.openFocusedSession({ session: f.session, workspace: f.workspace }),
        ).rejects.toBeInstanceOf(SessionWorktreeGoneError);
        // A restart's resume: nobody asked for the worktree back.
        await expect(
          service.resumeWorkspaceSession({ session: f.session, workspace: f.workspace }),
        ).rejects.toBeInstanceOf(SessionWorktreeGoneError);
        expect(saveSession).not.toHaveBeenCalled();
        expect(startSession).not.toHaveBeenCalled();
        expect(appendContextNote).not.toHaveBeenCalled();
        expect(await f.restored()).toBeUndefined();
        expect(existsSync(f.created.path)).toBe(false);
      });

      it("is restored by the owner's resume at the same path on its branch, with one note", async () => {
        const f = await removedChildWorktree("feature/kept");
        const { service, startSession, saveSession, appendContextNote } = makeService({
          started: makeSession({ ...f.session, status: "ready" }),
          dataDir: f.dataDir,
        });

        const result = await service.resumeWorkspaceSession({
          session: f.session,
          workspace: f.workspace,
          restoreChildWorktree: true,
        });

        // The same id at the same path, so the session's working directory does not change.
        expect(await f.restored()).toMatchObject({ path: f.created.path, branch: "feature/kept" });
        expect(git(f.created.path, ["rev-parse", "HEAD"])).toBe(f.tip);
        expect(existsSync(join(f.created.path, "work.txt"))).toBe(true);
        expect(existsSync(join(f.created.path, "scratch.txt"))).toBe(false);
        // Still bound to its worktree: nothing moved it to the main checkout.
        expect(saveSession).not.toHaveBeenCalled();
        expect(result).toMatchObject({
          startedSession: true,
          rebound: false,
          session: { worktreeId: f.created.id },
        });
        expect(startSession).toHaveBeenCalledTimes(1);
        expect(appendContextNote).toHaveBeenCalledTimes(1);
        // The note names where the agent now works and what it was restored from.
        const note = appendContextNote.mock.calls[0]?.[1].text;
        expect(note).toContain(f.created.path);
        expect(note).toContain("feature/kept");

        // The worktree is back, so a later resume restores nothing and adds no second note.
        await service.resumeWorkspaceSession({
          session: f.session,
          workspace: f.workspace,
          restoreChildWorktree: true,
        });
        expect(appendContextNote).toHaveBeenCalledTimes(1);
      });

      it("restores once when two resumes of it race", async () => {
        const f = await removedChildWorktree("feature/kept");
        const { service, appendContextNote } = makeService({
          started: makeSession({ ...f.session, status: "ready" }),
          dataDir: f.dataDir,
        });
        const resume = () =>
          service.resumeWorkspaceSession({
            session: f.session,
            workspace: f.workspace,
            restoreChildWorktree: true,
          });

        // A double tap: the second waits for the first's worktree instead of failing on it.
        const results = await Promise.all([resume(), resume()]);

        expect(results.map((result) => result.startedSession)).toEqual([true, true]);
        expect(await f.restored()).toMatchObject({ path: f.created.path, branch: "feature/kept" });
        expect(appendContextNote).toHaveBeenCalledTimes(1);
      });

      it("recreates a deleted branch under its name from the commit it landed as", async () => {
        const f = await removedChildWorktree("subagent/worker");
        // The branch landed by fast-forward, main moved on, and cleanup deleted the branch.
        git(f.root, ["merge", "--ff-only", "subagent/worker"]);
        git(f.root, ["commit", "--allow-empty", "-m", "later work on main"]);
        git(f.root, ["branch", "-D", "subagent/worker"]);
        const { service, appendContextNote } = makeService({
          started: makeSession({ ...f.session, status: "ready" }),
          dataDir: f.dataDir,
          worktreeRecord: { branch: "subagent/worker", head: f.tip },
        });

        await service.resumeWorkspaceSession({
          session: f.session,
          workspace: f.workspace,
          restoreChildWorktree: true,
        });

        expect(await f.restored()).toMatchObject({
          path: f.created.path,
          branch: "subagent/worker",
        });
        // At the landed commit, not at main's newer HEAD, and the note names that commit.
        expect(git(f.created.path, ["rev-parse", "HEAD"])).toBe(f.tip);
        expect(git(f.root, ["rev-parse", "HEAD"])).not.toBe(f.tip);
        const note = appendContextNote.mock.calls[0]?.[1].text;
        expect(note).toContain("subagent/worker");
        expect(note).toContain(f.tip.slice(0, 12));
      });

      it("recreates a deleted branch from the main checkout's HEAD when it landed as another commit", async () => {
        const f = await removedChildWorktree("fix/squashed-away");
        // A squash landing: main holds the work as a commit of its own, and the branch is gone.
        git(f.root, ["merge", "--squash", "fix/squashed-away"]);
        git(f.root, ["commit", "-m", "squashed child work"]);
        git(f.root, ["branch", "-D", "fix/squashed-away"]);
        const mainHead = git(f.root, ["rev-parse", "HEAD"]);
        // No record names the branch (a child `oppi session create --worktree` made): the
        // worktree id still spells it.
        const { service, appendContextNote } = makeService({
          started: makeSession({ ...f.session, status: "ready" }),
          dataDir: f.dataDir,
        });

        await service.resumeWorkspaceSession({
          session: f.session,
          workspace: f.workspace,
          restoreChildWorktree: true,
        });

        expect(await f.restored()).toMatchObject({
          path: f.created.path,
          branch: "fix/squashed-away",
        });
        expect(git(f.created.path, ["rev-parse", "HEAD"])).toBe(mainHead);
        const note = appendContextNote.mock.calls[0]?.[1].text;
        expect(note).toContain("fix/squashed-away");
        expect(note).toContain(mainHead.slice(0, 12));
      });

      it("keeps a note it could not write for the next resume", async () => {
        const f = await removedChildWorktree("feature/kept");
        // A classic session takes the note only while it runs, and this start fails.
        const { service, appendContextNote } = makeService({
          dataDir: f.dataDir,
          noteWritten: [false, true],
          startSessionError: new Error("model auth expired"),
        });
        const resume = () =>
          service.resumeWorkspaceSession({
            session: f.session,
            workspace: f.workspace,
            restoreChildWorktree: true,
          });

        await expect(resume()).rejects.toThrow("model auth expired");
        expect(appendContextNote).toHaveBeenCalledTimes(1);
        await expect(resume()).rejects.toThrow("model auth expired");
        // The second resume restored nothing, and still handed over the first one's note.
        expect(appendContextNote).toHaveBeenCalledTimes(2);
        expect(appendContextNote.mock.calls[1]?.[1]).toEqual(appendContextNote.mock.calls[0]?.[1]);
        await expect(resume()).rejects.toThrow("model auth expired");
        expect(appendContextNote).toHaveBeenCalledTimes(2);
      });

      it("fails a resume as retryable while its repository cannot be read, and never moves it to main", async () => {
        const f = await removedChildWorktree("feature/kept");
        // The checkout is unreadable for now, as on an unmounted volume: it can come back.
        const away = `${f.root}-unmounted`;
        renameSync(f.root, away);
        const { service, startSession, saveSession, appendContextNote } = makeService({
          dataDir: f.dataDir,
        });
        const resume = () =>
          service.resumeWorkspaceSession({
            session: f.session,
            workspace: f.workspace,
            restoreChildWorktree: true,
          });

        try {
          const failed = await resume().catch((error: unknown) => error);
          // Not the terminal error: a stream keeps retrying and a restart keeps what it held.
          expect(failed).toBeInstanceOf(SessionLifecycleError);
          expect(failed).not.toBeInstanceOf(SessionWorktreeGoneError);
          expect(failed).toMatchObject({ status: 409 });
          expect(startSession).not.toHaveBeenCalled();
          expect(saveSession).not.toHaveBeenCalled();
          expect(appendContextNote).not.toHaveBeenCalled();
        } finally {
          renameSync(away, f.root);
        }

        // Once the repository is back, the same resume restores the worktree.
        await resume();
        expect(await f.restored()).toMatchObject({ path: f.created.path, branch: "feature/kept" });
        expect(startSession).toHaveBeenCalledTimes(1);
      });

      it("fails an open once, with the terminal error, when its workspace no longer exists", async () => {
        const f = await removedChildWorktree("feature/kept");
        const { service, startSession, saveSession } = makeService({ dataDir: f.dataDir });

        await expect(service.openFocusedSession({ session: f.session })).rejects.toBeInstanceOf(
          SessionWorktreeGoneError,
        );
        expect(startSession).not.toHaveBeenCalled();
        expect(saveSession).not.toHaveBeenCalled();
      });

      it("refuses a path that holds files without leaving a branch behind", async () => {
        const f = await removedChildWorktree("feature/taken");
        git(f.root, ["branch", "-D", "feature/taken"]);
        // Something else put files where the worktree was.
        mkdirSync(f.created.path, { recursive: true });
        writeFileSync(join(f.created.path, "stray.txt"), "not a checkout\n");
        const { service, startSession } = makeService({ dataDir: f.dataDir });

        await expect(
          service.resumeWorkspaceSession({
            session: f.session,
            workspace: f.workspace,
            restoreChildWorktree: true,
          }),
        ).rejects.toBeInstanceOf(SessionWorktreeGoneError);

        // `git worktree add -b` would have made the branch before failing on the path.
        expect(git(f.root, ["branch", "--list", "feature/taken"])).toBe("");
        expect(readdirSync(f.created.path)).toEqual(["stray.txt"]);
        expect(startSession).not.toHaveBeenCalled();
      });

      it("fails a resume with git's reason when the branch is checked out elsewhere", async () => {
        const f = await removedChildWorktree("feature/kept");
        git(f.root, ["checkout", "feature/kept"]);
        const { service, startSession } = makeService({ dataDir: f.dataDir });

        const failed = await service
          .resumeWorkspaceSession({
            session: f.session,
            workspace: f.workspace,
            restoreChildWorktree: true,
          })
          .catch((error: unknown) => error);

        expect(failed).toBeInstanceOf(SessionWorktreeGoneError);
        // Git's refusal names the branch; the error carries it to whoever resumed.
        expect((failed as Error).message).toContain("feature/kept");
        expect(startSession).not.toHaveBeenCalled();
        expect(existsSync(f.created.path)).toBe(false);
      });
    });

    it("does not notice a second resume after the session is already on main", async () => {
      const root = makeTempDir("oppi-lifecycle-resume-second-");
      const dataDir = makeTempDir("oppi-lifecycle-resume-second-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: "main",
          piSessionFile: "/tmp/sess-1.jsonl",
        });
        const started = makeSession({
          ...session,
          status: "ready",
        });
        const { service, saveSession, getPersistedSession } = makeService({
          started,
          dataDir,
        });

        const result = await service.resumeWorkspaceSession({ session, workspace });

        expect(result).toMatchObject({
          owner: "oppi",
          startedSession: true,
          rebound: false,
          session: { id: "sess-1", worktreeId: "main" },
        });
        expect(saveSession).not.toHaveBeenCalled();
        expect(getPersistedSession("sess-1")).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("does not treat a missing workspace checkout as a removed worktree", async () => {
      const session = makeSession({
        runtime: "oppi",
        status: "stopped",
        worktreeId: "wt_removed",
      });
      const { service, startSession, saveSession } = makeService();

      await expect(
        service.resumeWorkspaceSession({
          session,
          workspace: makeWorkspace({
            hostMount: join(tmpdir(), "oppi-lifecycle-missing-checkout"),
          }),
        }),
      ).rejects.toMatchObject({
        name: "SessionLifecycleError",
        status: 409,
        message: "Workspace main checkout is unavailable",
      } satisfies Partial<SessionLifecycleError>);
      expect(startSession).not.toHaveBeenCalled();
      expect(saveSession).not.toHaveBeenCalled();
      expect(session.worktreeId).toBe("wt_removed");
    });

    it("refuses to rebind a busy session and keeps its worktree binding", async () => {
      const root = makeTempDir("oppi-lifecycle-busy-main-");
      const dataDir = makeTempDir("oppi-lifecycle-busy-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "busy",
          worktreeId: "wt_removed",
        });
        const { service, startSession, saveSession } = makeService({
          live: true,
          active: session,
          dataDir,
        });

        await expect(service.resumeWorkspaceSession({ session, workspace })).rejects.toMatchObject({
          name: "SessionLifecycleError",
          status: 409,
        } satisfies Partial<SessionLifecycleError>);
        expect(saveSession).not.toHaveBeenCalled();
        expect(startSession).not.toHaveBeenCalled();
        expect(session.worktreeId).toBe("wt_removed");
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("quiesces a connected idle runtime before clearing worktree bindings", async () => {
      const root = makeTempDir("oppi-lifecycle-quiesce-main-");
      const dataDir = makeTempDir("oppi-lifecycle-quiesce-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "ready",
          worktreeId: "wt_removed",
          piSessionFile: "/tmp/sess-1.jsonl",
        });
        const started = makeSession({
          ...session,
          worktreeId: "main",
        });
        const { service, startSession, saveSession, stopSession, getPersistedSession } =
          makeService({
            live: true,
            active: session,
            started,
            dataDir,
          });

        const result = await service.resumeWorkspaceSession({ session, workspace });

        expect(stopSession).toHaveBeenCalledWith("sess-1");
        expect(saveSession).toHaveBeenCalled();
        expect(stopSession.mock.invocationCallOrder[0]).toBeLessThan(
          saveSession.mock.invocationCallOrder[0] ?? Number.POSITIVE_INFINITY,
        );
        expect(saveSession.mock.invocationCallOrder[0]).toBeLessThan(
          startSession.mock.invocationCallOrder[0] ?? Number.POSITIVE_INFINITY,
        );
        expect(getPersistedSession("sess-1")?.worktreeId).toBe("main");
        expect(getPersistedSession("sess-1")?.warnings).toBeUndefined();
        expect(startSession).toHaveBeenCalledWith(
          "sess-1",
          expect.objectContaining({ id: "ws-1" }),
        );
        expect(result.rebound).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("keeps the rebound binding if a later runtime start fails", async () => {
      const root = makeTempDir("oppi-lifecycle-start-fail-main-");
      const dataDir = makeTempDir("oppi-lifecycle-start-fail-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: "wt_removed",
        });
        const { service, getPersistedSession } = makeService({
          startSessionError: new Error("Required model is not available"),
          dataDir,
        });

        await expect(service.resumeWorkspaceSession({ session, workspace })).rejects.toMatchObject({
          message: "Required model is not available",
        });
        expect(getPersistedSession("sess-1")).toMatchObject({
          worktreeId: "main",
        });
        expect(getPersistedSession("sess-1")?.warnings).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("retries a failed required-model session when the model becomes available", async () => {
      const session = makeSession({
        runtime: "oppi",
        status: "error",
        launch: {
          modelPolicy: "required",
          status: "failed",
          requestedAt: 1,
          promptDispatch: "not_sent",
          promptError: 'Required model "ds4/deepseek-v4-flash" is not available',
        },
      });
      const started = makeSession({ ...session, status: "ready" });
      const { service, startSession } = makeService({ started });

      const result = await service.resumeWorkspaceSession({
        session,
        workspace: makeWorkspace(),
      });

      expect(startSession).toHaveBeenCalledOnce();
      expect(result).toMatchObject({ owner: "oppi", startedSession: true });
      expect(result.session).toMatchObject({ status: "ready" });
    });

    it("returns a live explicit-model session after an unrelated initial prompt failure", async () => {
      const session = makeSession({
        runtime: "oppi",
        status: "error",
        model: "openai-codex/gpt-5.6-sol",
        launch: {
          model: "openai-codex/gpt-5.6-sol",
          modelPolicy: "required",
          status: "failed",
          requestedAt: 1,
          promptDispatch: "not_sent",
          promptError: "transport temporarily unavailable",
        },
      });
      const active = makeSession({ ...session, status: "ready" });
      const { service, startSession } = makeService({ live: true, active });

      const result = await service.resumeWorkspaceSession({
        session,
        workspace: makeWorkspace(),
      });

      expect(startSession).not.toHaveBeenCalled();
      expect(result).toMatchObject({ owner: "oppi", startedSession: false });
      expect(result.session).toMatchObject({ status: "ready" });
    });

    it("persists and reports required-model failure when starting a promptless session", async () => {
      const session = makeSession({
        runtime: "oppi",
        status: "ready",
        model: "openai-codex/gpt-5.6-sol",
        launch: {
          model: "openai-codex/gpt-5.6-sol",
          modelPolicy: "required",
          status: "accepted",
          requestedAt: 1,
          promptDispatch: "not_sent",
        },
      });
      const modelError = new Error(
        'Required model "openai-codex/gpt-5.6-sol" is not available; refusing model fallback',
      );
      const { service, saveSession, startSession } = makeService({
        startSessionError: modelError,
      });

      await expect(
        service.resumeWorkspaceSession({ session, workspace: makeWorkspace() }),
      ).rejects.toMatchObject({
        name: "SessionLifecycleError",
        status: 409,
        message: modelError.message,
      } satisfies Partial<SessionLifecycleError>);
      expect(startSession).toHaveBeenCalledOnce();
      expect(saveSession).toHaveBeenCalledWith(
        expect.objectContaining({
          status: "error",
          launch: expect.objectContaining({
            status: "accepted",
            modelPolicy: "required",
            promptDispatch: "not_sent",
          }),
        }),
      );
      expect(session.launch?.promptError).toBeUndefined();

      startSession.mockResolvedValueOnce(makeSession({ ...session, status: "ready" }));
      await expect(
        service.resumeWorkspaceSession({ session, workspace: makeWorkspace() }),
      ).resolves.toMatchObject({ startedSession: true, session: { status: "ready" } });
      expect(startSession).toHaveBeenCalledTimes(2);
    });

    it("keeps a model switch that lands while a required-model start is failing", async () => {
      const session = makeSession({
        runtime: "oppi",
        status: "ready",
        model: "openai-codex/gpt-6.1-sol",
        contextWindow: 200_000,
        launch: {
          model: "openai-codex/gpt-6.1-sol",
          modelPolicy: "required",
          status: "accepted",
          requestedAt: 1,
        },
      });
      // The offline set_model takes the session lock that startup just released,
      // before the lifecycle catch persists the failure.
      let persistSwitch = (): void => {};
      const harness = makeService({
        storedSession: session,
        onStartSession: () => persistSwitch(),
        startSessionError: new Error(
          'Required model "openai-codex/gpt-6.1-sol" is not available; refusing model fallback',
        ),
      });
      persistSwitch = () =>
        harness.saveSession({
          ...harness.getPersistedSession(session.id)!,
          model: "openai/gpt-6.1-sol",
          contextWindow: 272_000,
        });

      await expect(
        harness.service.resumeWorkspaceSession({ session, workspace: makeWorkspace() }),
      ).rejects.toMatchObject({ status: 409 });

      expect(harness.getPersistedSession(session.id)).toMatchObject({
        status: "error",
        model: "openai/gpt-6.1-sol",
        contextWindow: 272_000,
      });
    });

    it("returns already-live managed sessions without restarting", async () => {
      const session = makeSession({ runtime: "oppi", status: "ready" });
      const active = makeSession({ id: "sess-1", runtime: "oppi", status: "busy" });
      const { service, startSession, getActiveSession } = makeService({ live: true, active });

      const result = await service.resumeWorkspaceSession({ session, workspace: makeWorkspace() });

      expect(getActiveSession).toHaveBeenCalledWith("sess-1");
      expect(startSession).not.toHaveBeenCalled();
      expect(result).toMatchObject({ owner: "oppi", startedSession: false, rebound: false });
      expect(result.session).toMatchObject({ status: "busy", contextWindow: 200_000 });
    });

    it("treats a git worktree record with a missing directory as gone", async () => {
      const root = makeTempDir("oppi-lifecycle-resume-missing-dir-");
      const dataDir = makeTempDir("oppi-lifecycle-resume-missing-dir-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const created = await createWorkspaceWorktree(
          workspace,
          { branch: "feature/vanished-dir" },
          { dataDir },
        );
        rmSync(created.path, { recursive: true, force: true });
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: created.id,
        });
        const started = makeSession({
          ...session,
          status: "ready",
          worktreeId: "main",
        });
        const { service, getPersistedSession } = makeService({ started, dataDir });

        const result = await service.resumeWorkspaceSession({ session, workspace });

        expect(result.rebound).toBe(true);
        expect(getPersistedSession("sess-1")?.worktreeId).toBe("main");
        expect(getPersistedSession("sess-1")?.warnings).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("does not rebind when the worktree still exists", async () => {
      const root = makeTempDir("oppi-lifecycle-resume-existing-");
      const dataDir = makeTempDir("oppi-lifecycle-resume-existing-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const created = await createWorkspaceWorktree(
          workspace,
          { branch: "feature/still-here" },
          { dataDir },
        );
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: created.id,
        });
        const started = makeSession({
          ...session,
          status: "ready",
        });
        const { service, saveSession, getPersistedSession } = makeService({
          started,
          dataDir,
        });

        const result = await service.resumeWorkspaceSession({ session, workspace });

        expect(existsSync(created.path)).toBe(true);
        expect(result).toMatchObject({
          rebound: false,
          session: { worktreeId: created.id },
        });
        expect(saveSession).not.toHaveBeenCalled();
        expect(getPersistedSession("sess-1")).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("fails closed when git worktree listing fails", async () => {
      const root = makeTempDir("oppi-lifecycle-resume-list-fail-");
      const dataDir = makeTempDir("oppi-lifecycle-resume-list-fail-data-");
      const spy = vi.spyOn(worktrees, "listWorkspaceWorktrees");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "ready",
          worktreeId: "wt_feature",
        });
        const { service, saveSession, startSession, stopSession } = makeService({ dataDir });
        spy.mockImplementation(() => {
          throw new WorkspaceWorktreeError(409, "Worktree inspection failed");
        });

        await expect(service.resumeWorkspaceSession({ session, workspace })).rejects.toMatchObject({
          name: "SessionLifecycleError",
          status: 409,
          message: "Worktree inspection failed",
        } satisfies Partial<SessionLifecycleError>);
        expect(saveSession).not.toHaveBeenCalled();
        expect(stopSession).not.toHaveBeenCalled();
        expect(startSession).not.toHaveBeenCalled();
        expect(session.worktreeId).toBe("wt_feature");
      } finally {
        spy.mockRestore();
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });
  });

  describe("openFocusedSession", () => {
    it("keeps reloading mirror sessions bound to the mirror runtime", async () => {
      const mirrorSession = makeSession({
        runtime: "pi-tui",
        status: "ready",
        mirror: {
          status: "connected",
          terminal: { disconnectReason: "reload" },
        },
        piSessionFile: "/tmp/reloading.jsonl",
      });
      const { service, startSession, saveSession } = makeService({ mirrorConnected: false });

      const result = await service.openFocusedSession({ session: mirrorSession });

      expect(result).toMatchObject({ owner: "pi-tui", startedSession: false });
      expect(result.session).toMatchObject({ runtime: "pi-tui", contextWindow: 200_000 });
      expect(startSession).not.toHaveBeenCalled();
      expect(saveSession).not.toHaveBeenCalled();
    });

    it("keeps a busy disconnected mirror terminal-owned instead of taking over mid-turn", async () => {
      const mirrorSession = makeSession({
        runtime: "pi-tui",
        status: "busy",
        currentTurnStartedAt: 10,
        mirror: { status: "disconnected" },
        piSessionFile: "/tmp/busy-mirror.jsonl",
      });
      const { service, startSession, saveSession } = makeService({ mirrorConnected: false });

      const result = await service.openFocusedSession({
        session: mirrorSession,
        workspace: makeWorkspace(),
      });

      expect(result).toMatchObject({ owner: "pi-tui", startedSession: false });
      expect(result.session).toMatchObject({
        runtime: "pi-tui",
        status: "busy",
        currentTurnStartedAt: 10,
        mirror: { status: "disconnected" },
      });
      expect(startSession).not.toHaveBeenCalled();
      expect(saveSession).not.toHaveBeenCalled();
    });

    it("promotes ready disconnected mirror sessions when a focused stream opens", async () => {
      const mirrorSession = makeSession({
        runtime: "pi-tui",
        status: "ready",
        mirror: { status: "disconnected" },
        piSessionFile: "/tmp/ready-mirror.jsonl",
      });
      const started = makeSession({ runtime: "oppi", status: "ready" });
      const { service, startSession, saveSession } = makeService({ started });

      const result = await service.openFocusedSession({
        session: mirrorSession,
        workspace: makeWorkspace(),
      });

      expect(saveSession).toHaveBeenCalledWith(expect.objectContaining({ runtime: "oppi" }));
      expect(startSession).toHaveBeenCalledWith("sess-1", expect.objectContaining({ id: "ws-1" }));
      expect(result).toMatchObject({ owner: "oppi", startedSession: true });
    });

    it("keeps a stopped disconnected host mirror read-only when a focused stream opens", async () => {
      const host = { id: "pi-roam", name: "Pi Roam" };
      const hostSession = makeSession({
        runtime: "pi-tui",
        status: "stopped",
        mirror: { status: "disconnected", host },
        piSessionFile: "/tmp/host-mirror.jsonl",
      });
      const { service, startSession, saveSession } = makeService({ mirrorConnected: false });

      const result = await service.openFocusedSession({
        session: hostSession,
        workspace: makeWorkspace(),
      });

      expect(result).toMatchObject({ owner: "pi-tui", startedSession: false });
      expect(result.session).toMatchObject({ runtime: "pi-tui", mirror: { host } });
      expect(startSession).not.toHaveBeenCalled();
      expect(saveSession).not.toHaveBeenCalled();
    });

    it("rebinds removed-worktree sessions onto main when a focused stream opens", async () => {
      const root = makeTempDir("oppi-lifecycle-open-main-");
      const dataDir = makeTempDir("oppi-lifecycle-open-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: "wt_removed",
          piSessionFile: "/tmp/sess-1.jsonl",
        });
        const started = makeSession({
          ...session,
          status: "ready",
          worktreeId: "main",
        });
        const { service, startSession, getPersistedSession } = makeService({
          started,
          dataDir,
        });

        const result = await service.openFocusedSession({ session, workspace });

        expect(getPersistedSession("sess-1")).toMatchObject({
          id: "sess-1",
          worktreeId: "main",
        });
        expect(getPersistedSession("sess-1")?.warnings).toBeUndefined();
        expect(startSession).toHaveBeenCalledWith(
          "sess-1",
          expect.objectContaining({ id: "ws-1" }),
        );
        expect(result).toMatchObject({
          owner: "oppi",
          startedSession: true,
          rebound: true,
          session: { id: "sess-1", worktreeId: "main" },
        });
        expect(result.session.warnings).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("fails open with 409 while removal is pending instead of rebinding to main", async () => {
      const root = makeTempDir("oppi-lifecycle-open-pending-remove-");
      const dataDir = makeTempDir("oppi-lifecycle-open-pending-remove-data-");
      const stateDir = makeTempDir("oppi-lifecycle-open-pending-remove-state-");
      const bin = makeTempDir("oppi-lifecycle-open-pending-remove-bin-");
      const previousPath = process.env.PATH;
      let removal: Promise<unknown> = Promise.resolve();
      try {
        const workspace = makeGitWorkspace(root);
        const created = await createWorkspaceWorktree(
          workspace,
          { branch: "feature/open-pending" },
          { dataDir },
        );
        const session = makeSession({
          runtime: "oppi",
          status: "stopped",
          worktreeId: created.id,
        });
        const { service, saveSession, startSession, getPersistedSession } = makeService({
          dataDir,
          storedSession: session,
        });
        installHeldWorktreeRemove(bin, root, stateDir);
        process.env.PATH = `${bin}${delimiter}${previousPath ?? ""}`;
        removal = removeWorkspaceWorktree(workspace, {
          dataDir,
          worktreeId: created.id,
          force: true,
        });
        await vi.waitFor(() => {
          expect(existsSync(join(stateDir, "remove-started"))).toBe(true);
        });

        await expect(service.openFocusedSession({ session, workspace })).rejects.toMatchObject({
          name: "SessionLifecycleError",
          status: 409,
          message: "Worktree removal is in progress",
        } satisfies Partial<SessionLifecycleError>);
        expect(saveSession).not.toHaveBeenCalled();
        expect(startSession).not.toHaveBeenCalled();
        expect(getPersistedSession("sess-1")?.worktreeId).toBe(created.id);
        expect(session.worktreeId).toBe(created.id);

        writeFileSync(join(stateDir, "fail-remove"), "1");
        writeFileSync(join(stateDir, "release-remove"), "1");
        await expect(removal).rejects.toMatchObject({ status: 409 });
        expect(existsSync(created.path)).toBe(true);
        expect(getPersistedSession("sess-1")?.worktreeId).toBe(created.id);
      } finally {
        writeFileSync(join(stateDir, "release-remove"), "1");
        await removal.catch(() => undefined);
        process.env.PATH = previousPath;
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
        rmSync(stateDir, { recursive: true, force: true });
        rmSync(bin, { recursive: true, force: true });
      }
    });

    it("refuses to relocate a terminal-owned session when its worktree is gone", async () => {
      const root = makeTempDir("oppi-lifecycle-mirror-main-");
      const dataDir = makeTempDir("oppi-lifecycle-mirror-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const session = makeSession({
          runtime: "pi-tui",
          status: "stopped",
          worktreeId: "wt_removed",
          mirror: { status: "disconnected" },
          piSessionFile: "/tmp/mirror.jsonl",
        });
        const { service, startSession, saveSession } = makeService({ dataDir });

        await expect(service.openFocusedSession({ session, workspace })).rejects.toMatchObject({
          name: "SessionLifecycleError",
          status: 409,
          message: "Session worktree is no longer available",
        } satisfies Partial<SessionLifecycleError>);
        expect(startSession).not.toHaveBeenCalled();
        expect(saveSession).not.toHaveBeenCalled();
        expect(session.worktreeId).toBe("wt_removed");
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });

    it("opens a failed required-model session when the model becomes available", async () => {
      const session = makeSession({
        runtime: "oppi",
        status: "error",
        launch: {
          modelPolicy: "required",
          status: "failed",
          requestedAt: 1,
          promptDispatch: "not_sent",
          promptError: 'Required model "ds4/deepseek-v4-flash" is not available',
        },
      });
      const started = makeSession({ ...session, status: "ready" });
      const { service, startSession } = makeService({ started });

      const result = await service.openFocusedSession({
        session,
        workspace: makeWorkspace(),
      });

      expect(startSession).toHaveBeenCalledOnce();
      expect(result).toMatchObject({ startedSession: true, session: { status: "ready" } });
    });

    it("keeps the focused stream started-session metric false for active managed sessions", async () => {
      const session = makeSession({ runtime: "oppi" });
      const started = makeSession({ runtime: "oppi", status: "busy" });
      const { service, startSession } = makeService({ live: true, started });

      const result = await service.openFocusedSession({ session, workspace: makeWorkspace() });

      expect(startSession).toHaveBeenCalledWith("sess-1", expect.objectContaining({ id: "ws-1" }));
      expect(result).toMatchObject({ owner: "oppi", startedSession: false, rebound: false });
      expect(result.session).toMatchObject({ status: "busy", contextWindow: 200_000 });
    });
  });

  describe("importLocalSession", () => {
    it("imports local Pi JSONL sessions as stopped terminal-owned sessions", async () => {
      const piSessionsRoot = getPiSessionsRoot();
      mkdirSync(piSessionsRoot, { recursive: true });
      const piSessionDir = mkdtempSync(join(piSessionsRoot, "oppi-lifecycle-import-"));
      const workspaceDir = makeTempDir("oppi-lifecycle-workspace-");
      const jsonlPath = join(piSessionDir, "session.jsonl");
      writeFileSync(
        jsonlPath,
        [
          JSON.stringify({
            type: "session",
            id: "pi-session-1",
            cwd: workspaceDir,
            timestamp: "2026-05-03T00:00:00.000Z",
          }),
          JSON.stringify({ type: "session_info", name: "Imported Name" }),
          JSON.stringify({ type: "message", message: { role: "user", content: "Hello import" } }),
          "",
        ].join("\n"),
      );
      const importedSession = makeSession({ id: "pi-session-1" });
      const { service, createSession, saveSession } = makeService({
        forkSession: importedSession,
      });

      try {
        const result = await service.importLocalSession({
          workspace: makeWorkspace({ name: "Project", hostMount: workspaceDir }),
          piSessionFile: jsonlPath,
          model: "openai-codex/gpt-5.6-sol",
        });

        expect(createSession).toHaveBeenCalledWith("Imported Name", "openai-codex/gpt-5.6-sol", {
          id: "pi-session-1",
        });
        expect(saveSession).toHaveBeenCalledWith(
          expect.objectContaining({
            id: "pi-session-1",
            workspaceId: "ws-1",
            firstMessage: "Hello import",
            piSessionFile: jsonlPath,
            piSessionFiles: [jsonlPath],
            runtime: "pi-tui",
            status: "stopped",
            mirror: { status: "disconnected" },
            launch: expect.objectContaining({
              source: "human",
              model: "openai-codex/gpt-5.6-sol",
              modelPolicy: "required",
              status: "accepted",
              promptDispatch: "not_sent",
              target: { workspaceId: "ws-1", runtime: "host" },
            }),
          }),
        );
        expect(result.created).toBe(true);
        expect(result.session).toMatchObject({ id: "pi-session-1", contextWindow: 200_000 });
      } finally {
        rmSync(piSessionDir, { recursive: true, force: true });
        rmSync(workspaceDir, { recursive: true, force: true });
      }
    });

    it("runs concurrent durable imports of one Pi session one at a time", async () => {
      const piSessionsRoot = getPiSessionsRoot();
      mkdirSync(piSessionsRoot, { recursive: true });
      const piSessionDir = mkdtempSync(join(piSessionsRoot, "oppi-lifecycle-import-"));
      const workspaceDir = makeTempDir("oppi-lifecycle-workspace-");
      const jsonlPath = join(piSessionDir, "session.jsonl");
      writeFileSync(
        jsonlPath,
        [
          JSON.stringify({ type: "session", id: "pi-concurrent-1", cwd: workspaceDir }),
          JSON.stringify({
            type: "message",
            id: "u",
            parentId: null,
            message: { role: "user", content: "Hello import" },
          }),
          "",
        ].join("\n"),
      );
      // The import that takes the lock first fails its start once the other has had every chance
      // to run. Each import reads the file before it takes the lock, so either may be first.
      let release!: () => void;
      const released = new Promise<void>((resolve) => (release = resolve));
      let starts = 0;
      const { service, createSession, startSession, getPersistedSession } = makeService({
        startSessionHandler: async () => {
          starts += 1;
          if (starts > 1) return;
          await released;
          throw new Error("simulated start failure");
        },
      });
      const params = {
        workspace: makeWorkspace({ hostMount: workspaceDir }),
        piSessionFile: jsonlPath,
        engine: "durable" as const,
      };

      try {
        const results = Promise.allSettled([
          service.importLocalSession(params),
          service.importLocalSession(params),
        ]);
        await vi.waitFor(() => expect(startSession).toHaveBeenCalledTimes(1));
        await new Promise((resolve) => setTimeout(resolve, 50));
        // The other import still waits for the lock.
        expect(createSession).toHaveBeenCalledTimes(1);
        release();

        const settled = await results;
        const failed = settled.filter(
          (result): result is PromiseRejectedResult => result.status === "rejected",
        );
        const imported = settled.filter(
          (result): result is PromiseFulfilledResult<ImportLocalSessionResult> =>
            result.status === "fulfilled",
        );
        expect(failed).toHaveLength(1);
        expect(failed[0]?.reason).toMatchObject({ message: "simulated start failure" });
        // The other waited for the failed one, then imported anew instead of returning the row
        // the failed import deleted.
        expect(imported[0]?.value).toMatchObject({
          created: true,
          session: { id: "pi-concurrent-1" },
        });
        expect(createSession).toHaveBeenCalledTimes(2);
        expect(getPersistedSession("pi-concurrent-1")?.serverDurable).toEqual({
          storeId: "pi-concurrent-1",
        });
      } finally {
        rmSync(piSessionDir, { recursive: true, force: true });
        rmSync(workspaceDir, { recursive: true, force: true });
      }
    });
  });

  describe("forkSession", () => {
    it("binds a durable fork to its own conversation without a Pi file fork or tree navigation", async () => {
      const { service, saveSession, startSession, runCommand, refreshSessionState } = makeService({
        durableForkConversationId: 42,
      });
      const result = await service.forkSession({
        workspace: makeWorkspace(),
        sourceSession: makeSession({ serverDurable: { storeId: "sess-1", conversationId: 1 } }),
        entryId: "7",
      });
      expect(result.session.serverDurable).toEqual({
        storeId: "sess-1",
        conversationId: 42,
      });
      expect(result.session.piSessionFile).toBeUndefined();
      expect(saveSession).toHaveBeenCalledWith(
        expect.objectContaining({
          serverDurable: { storeId: "sess-1", conversationId: 42 },
        }),
      );
      expect(startSession).toHaveBeenCalledTimes(1);
      expect(runCommand).not.toHaveBeenCalled();
      expect(refreshSessionState).not.toHaveBeenCalled();
    });
    it("rejects a durable fork at an unknown entry before creating a session", async () => {
      const { service, createSession, startSession } = makeService();
      await expect(
        service.forkSession({
          workspace: makeWorkspace(),
          sourceSession: makeSession({ serverDurable: { conversationId: 1 } }),
          entryId: "entry-1",
        }),
      ).rejects.toMatchObject({ status: 404 });
      expect(createSession).not.toHaveBeenCalled();
      expect(startSession).not.toHaveBeenCalled();
    });
    it("creates a timeline fork with source trace ancestry and inherited settings", async () => {
      const sourceSession = makeSession({
        id: "source-1",
        workspaceId: "ws-1",
        name: "Original Session",
        model: "anthropic/claude-sonnet-4",
        piSessionFile: "/tmp/current.jsonl",
        piSessionFiles: ["/tmp/older.jsonl", "/tmp/current.jsonl"],
        thinkingLevel: "high",
        contextWindow: 200_000,
      });
      const forkSession = makeSession({ id: "fork-1" });
      const { service, createSession, saveSession, startSession, runCommand, refreshSessionState } =
        makeService({ forkSession });

      const result = await service.forkSession({
        workspace: makeWorkspace({ name: "Project" }),
        sourceSession,
        entryId: "entry-user-1",
      });

      expect(refreshSessionState).toHaveBeenCalledWith("source-1");
      expect(createSession).toHaveBeenCalledWith(
        "Fork: Original Session",
        "anthropic/claude-sonnet-4",
      );
      expect(saveSession).toHaveBeenCalledWith(
        expect.objectContaining({
          id: "fork-1",
          workspaceId: "ws-1",
          piSessionFile: "/tmp/forked-fork-1.jsonl",
          piSessionFiles: ["/tmp/forked-fork-1.jsonl"],
          thinkingLevel: "high",
          contextWindow: 200_000,
        }),
      );
      expect(startSession).toHaveBeenCalledWith("fork-1", expect.objectContaining({ id: "ws-1" }));
      expect(runCommand).toHaveBeenCalledWith("fork-1", {
        type: "navigate_tree",
        targetId: "entry-user-1",
      });
      expect(refreshSessionState).toHaveBeenCalledWith("fork-1");
      expect(result.session).toMatchObject({ id: "fork-1", contextWindow: 200_000 });
    });

    it("uses requested fork names and defers to Pi when the source has no model", async () => {
      const sourceSession = makeSession({ id: "source-1", piSessionFile: "/tmp/current.jsonl" });
      const { service, createSession } = makeService();

      await service.forkSession({
        workspace: makeWorkspace(),
        sourceSession,
        entryId: "entry-user-1",
        name: "  Custom fork name  ",
      });

      expect(createSession).toHaveBeenCalledWith("Custom fork name", undefined);
    });

    it("returns a typed conflict error when the source has no trace file", async () => {
      const sourceSession = makeSession({ id: "source-1", piSessionFile: undefined });
      const { service, createSession } = makeService();

      await expect(
        service.forkSession({
          workspace: makeWorkspace(),
          sourceSession,
          entryId: "entry-user-1",
        }),
      ).rejects.toMatchObject({
        name: "SessionLifecycleError",
        status: 409,
        message: "Source session has no trace file to fork from",
      } satisfies Partial<SessionLifecycleError>);
      expect(createSession).not.toHaveBeenCalled();
    });

    it("cleans up the created fork if the Pi navigate_tree command fails", async () => {
      const sourceSession = makeSession({ id: "source-1", piSessionFile: "/tmp/current.jsonl" });
      const { service, deleteSession, stopSession } = makeService({
        runCommandError: new Error("navigate_tree command failed"),
      });

      await expect(
        service.forkSession({
          workspace: makeWorkspace(),
          sourceSession,
          entryId: "entry-user-1",
        }),
      ).rejects.toThrow("navigate_tree command failed");

      expect(stopSession).toHaveBeenCalledWith("fork-1");
      expect(deleteSession).toHaveBeenCalledWith("fork-1");
    });

    it("rebinds the source onto main before forking without copying a worktree notice", async () => {
      const root = makeTempDir("oppi-lifecycle-fork-main-");
      const dataDir = makeTempDir("oppi-lifecycle-fork-data-");
      try {
        const workspace = makeGitWorkspace(root);
        const sourceSession = makeSession({
          id: "source-1",
          workspaceId: workspace.id,
          runtime: "oppi",
          status: "stopped",
          worktreeId: "wt_removed",
          piSessionFile: "/tmp/current.jsonl",
          warnings: [
            "Configured Agent tool is unavailable and was dropped from this session: foo.",
          ],
        });
        const forkSession = makeSession({ id: "fork-1" });
        const { service, saveSession, getPersistedSession, startSession } = makeService({
          forkSession,
          storedSession: sourceSession,
          dataDir,
        });

        const result = await service.forkSession({
          workspace,
          sourceSession,
          entryId: "entry-user-1",
        });

        expect(getPersistedSession("source-1")).toMatchObject({
          id: "source-1",
          worktreeId: "main",
          piSessionFile: "/tmp/current.jsonl",
        });
        expect(getPersistedSession("source-1")?.warnings).toEqual([
          "Configured Agent tool is unavailable and was dropped from this session: foo.",
        ]);
        expect(saveSession).toHaveBeenCalledWith(
          expect.objectContaining({
            id: "fork-1",
            worktreeId: "main",
          }),
        );
        expect(
          saveSession.mock.calls.some(
            ([saved]) => saved.id === "fork-1" && saved.warnings?.includes(WORKTREE_REBIND_NOTICE),
          ),
        ).toBe(false);
        expect(startSession).toHaveBeenCalledWith(
          "fork-1",
          expect.objectContaining({ id: "ws-1" }),
        );
        expect(result.session).toMatchObject({
          id: "fork-1",
          worktreeId: "main",
        });
        expect(result.session.warnings).toBeUndefined();
      } finally {
        rmSync(root, { recursive: true, force: true });
        rmSync(dataDir, { recursive: true, force: true });
      }
    });
  });

  describe("stopSession", () => {
    it("aborts a not-connected durable conversation before persisting stopped", async () => {
      const { service, stopSession, saveSession, recordOwnerStop, dismissError } = makeService();
      await service.stopSession(
        makeSession({ serverDurable: { conversationId: 1 }, status: "stopped" }),
      );
      expect(stopSession).toHaveBeenCalledWith("sess-1");
      // The owner's Stop, also of a stopped session: it dismisses a failed child's failure, and
      // the session's own error, so it rests idle.
      expect(recordOwnerStop).toHaveBeenCalledWith("sess-1");
      expect(dismissError).toHaveBeenCalledWith("sess-1");
      expect(stopSession.mock.invocationCallOrder[0]).toBeLessThan(
        saveSession.mock.invocationCallOrder[0]!,
      );
    });
    it("keeps what a start in flight saved when Stop waits for it", async () => {
      const starting = makeSession({ status: "starting" });
      const { service, stopSession, saveSession, getPersistedSession } = makeService({
        storedSession: starting,
      });
      // The runtime lets the start finish, then ends it: the row now names its Pi session file.
      stopSession.mockImplementationOnce(async () => {
        saveSession({ ...starting, status: "stopped", piSessionFile: "/tmp/pi-session.jsonl" });
      });

      const result = await service.stopSession(starting);

      expect(getPersistedSession("sess-1")).toMatchObject({
        status: "stopped",
        piSessionFile: "/tmp/pi-session.jsonl",
      });
      expect(result.session?.piSessionFile).toBe("/tmp/pi-session.jsonl");
    });
    it("does not persist a stopped durable session when offline abort fails", async () => {
      const { service, saveSession } = makeService({
        stopError: new Error("durable abort failed"),
      });
      await expect(
        service.stopSession(
          makeSession({ serverDurable: { conversationId: 1 }, status: "stopped" }),
        ),
      ).rejects.toThrow("durable abort failed");
      expect(saveSession).not.toHaveBeenCalled();
    });
    it("stops connected terminal mirror sessions through the runtime", async () => {
      const session = makeSession({ runtime: "pi-tui", status: "busy" });
      const storedSession = makeSession({ runtime: "pi-tui", status: "stopped" });
      const { service, stopSession, saveSession } = makeService({
        mirrorConnected: true,
        storedSession,
      });

      const result = await service.stopSession(session);

      expect(stopSession).toHaveBeenCalledWith("sess-1");
      expect(saveSession).not.toHaveBeenCalled();
      expect(result).toMatchObject({ storedStopOnly: false });
      expect(result.session).toMatchObject({ status: "stopped", contextWindow: 200_000 });
    });

    it("marks disconnected terminal mirror sessions stopped in storage", async () => {
      const session = makeSession({
        runtime: "pi-tui",
        status: "busy",
        currentTurnStartedAt: 10,
        mirror: {
          status: "disconnected",
          terminal: { lastSeenAt: 9 },
        },
      });
      const { service, stopSession, saveSession, getSession } = makeService();
      getSession.mockImplementation(() => saveSession.mock.calls.at(-1)?.[0] as Session);

      const result = await service.stopSession(session);

      expect(stopSession).not.toHaveBeenCalled();
      expect(saveSession).toHaveBeenCalledOnce();
      expect(result.storedStopOnly).toBe(true);
      expect(result.session).toMatchObject({
        runtime: "pi-tui",
        status: "stopped",
        currentTurnStartedAt: undefined,
        mirror: {
          status: "disconnected",
          terminal: { disconnectReason: "oppi_stop_disconnected_terminal" },
        },
      });
    });

    it("marks disconnected terminal mirrors stopped when the runtime reports a typed disconnect", async () => {
      const session = makeSession({ runtime: "pi-tui", status: "busy" });
      const { service, saveSession, getSession } = makeService({
        mirrorConnected: true,
        stopError: new RuntimeDisconnectedError("pi-tui", "pi-tui disconnected"),
      });
      getSession.mockImplementation(() => saveSession.mock.calls.at(-1)?.[0] as Session);

      const result = await service.stopSession(session);

      expect(saveSession).toHaveBeenCalledWith(
        expect.objectContaining({
          runtime: "pi-tui",
          status: "stopped",
          mirror: expect.objectContaining({ status: "disconnected" }),
        }),
      );
      expect(result.storedStopOnly).toBe(true);
    });

    it("does not recover from untyped disconnect-looking stop errors", async () => {
      const session = makeSession({ runtime: "pi-tui", status: "busy" });
      const { service, saveSession } = makeService({
        mirrorConnected: true,
        stopError: new Error("pi-tui disconnected"),
      });

      await expect(service.stopSession(session)).rejects.toThrow("pi-tui disconnected");
      expect(saveSession).not.toHaveBeenCalled();
    });

    it("throws non-disconnect runtime stop errors", async () => {
      const session = makeSession({ runtime: "pi-tui", status: "busy" });
      const { service, saveSession } = makeService({
        mirrorConnected: true,
        stopError: new Error("permission denied"),
      });

      await expect(service.stopSession(session)).rejects.toThrow("permission denied");
      expect(saveSession).not.toHaveBeenCalled();
    });
  });

  describe("deleteSession", () => {
    it("stops active runtimes and deletes session metadata/search rows", async () => {
      const session = makeSession({ id: "delete-1", workspaceId: "ws-1" });
      const { service, stopSessionIfActive, deleteSession, deleteSearchIndexSession } =
        makeService();

      const result = await service.deleteSession(session);

      expect(stopSessionIfActive).toHaveBeenCalledWith("delete-1");
      expect(deleteSession).toHaveBeenCalledWith("delete-1");
      expect(deleteSearchIndexSession).toHaveBeenCalledWith("delete-1");
      expect(result).toEqual({
        session,
        deleted: {
          sqliteMetadata: true,
          localPiJsonlFiles: 0,
          workspaceAttachmentCopies: false,
          generatedMediaAttachments: false,
        },
      });
    });

    it("does not delete main-checkout attachments for removed-worktree sessions", async () => {
      const workspaceDir = makeTempDir("oppi-lifecycle-removed-worktree-delete-");
      const mainAttachment = join(workspaceDir, ".pi", "attachments", "delete-1", "keep.txt");
      mkdirSync(join(workspaceDir, ".pi", "attachments", "delete-1"), { recursive: true });
      writeFileSync(mainAttachment, "keep main attachment");
      const workspace = makeWorkspace({ hostMount: workspaceDir });
      const session = makeSession({
        id: "delete-1",
        workspaceId: workspace.id,
        worktreeId: "wt_removed",
      });
      const { service } = makeService({ workspace });

      try {
        const result = await service.deleteSession(session);

        expect(result.deleted.workspaceAttachmentCopies).toBe(false);
        expect(existsSync(mainAttachment)).toBe(true);
      } finally {
        rmSync(workspaceDir, { recursive: true, force: true });
      }
    });

    it("deletes main-checkout attachments only after an honest detach", async () => {
      const workspaceDir = makeTempDir("oppi-lifecycle-detached-delete-");
      const mainAttachment = join(workspaceDir, ".pi", "attachments", "delete-1", "keep.txt");
      mkdirSync(join(workspaceDir, ".pi", "attachments", "delete-1"), { recursive: true });
      writeFileSync(mainAttachment, "main attachment after detach");
      const workspace = makeWorkspace({ hostMount: workspaceDir });
      const session = makeSession({
        id: "delete-1",
        workspaceId: workspace.id,
        worktreeId: "main",
      });
      const { service } = makeService({ workspace });

      try {
        const result = await service.deleteSession(session);

        expect(result.deleted.workspaceAttachmentCopies).toBe(true);
        expect(existsSync(mainAttachment)).toBe(false);
      } finally {
        rmSync(workspaceDir, { recursive: true, force: true });
      }
    });

    it("reports when session metadata was already absent", async () => {
      const session = makeSession({ id: "delete-1", workspaceId: "ws-1" });
      const { service, deleteSession } = makeService();
      deleteSession.mockReturnValue(false);

      const result = await service.deleteSession(session);

      expect(result.deleted.sqliteMetadata).toBe(false);
    });
  });
});
