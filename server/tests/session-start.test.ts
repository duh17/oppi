import { mkdirSync, mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";

afterEach(() => vi.restoreAllMocks());

import type { RevisionedEnabled } from "../src/settings/config-settings.js";
import { SdkBackend } from "../src/sdk-backend.js";
import { SessionStartCoordinator, type SessionStartCoordinatorDeps } from "../src/session-start.js";
import type { Storage } from "../src/storage.js";
import type { ServerConfig, Session, Workspace } from "../src/types.js";
import type { WorkspaceRuntime } from "../src/workspace-runtime.js";

const TEST_CONFIG: ServerConfig = {
  port: 7749,
  host: "127.0.0.1",
  dataDir: "/tmp/oppi-session-start-tests",
  sessionIdleTimeoutMs: 600_000,
  maxSessionsPerWorkspace: 10,
  maxSessionsGlobal: 20,
};

function makeSession(overrides: Partial<Session> = {}): Session {
  const now = Date.now();
  return {
    id: "s1",
    status: "ready",
    createdAt: now,
    lastActivity: now,
    model: "anthropic/claude-sonnet-4-0",
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  };
}

function makeWorkspace(): Workspace {
  const now = Date.now();
  return {
    id: "w1",
    name: "Workspace",
    systemPromptMode: "append",
    createdAt: now,
    updatedAt: now,
    hostMount: "/tmp/workspace",
  };
}

function makeDeps(session: Session): SessionStartCoordinatorDeps & {
  persistedStatuses: Session["status"][];
} {
  const persistedStatuses: Session["status"][] = [];
  const storage = {
    getSession: vi.fn(() => session),
    listSessions: vi.fn(() => [session]),
    getDataDir: vi.fn(() => TEST_CONFIG.dataDir),
    listWorkspaces: vi.fn((): Workspace[] => []),
    getConfig: vi.fn(() => TEST_CONFIG),
    getMobileOutputGuideSettings: vi.fn((): RevisionedEnabled => ({
      enabled: false,
      revision: 0,
    })),
  } as unknown as Storage;

  const runtimeManager = {
    withWorkspaceLock: vi.fn(async (_workspaceId: string, fn: () => Promise<Session>) => fn()),
    reserveSessionStart: vi.fn(),
    markSessionReady: vi.fn(),
    releaseSession: vi.fn(),
    getLimits: vi.fn(() => ({
      maxSessionsPerWorkspace: 20,
      maxSessionsGlobal: 40,
      sessionIdleTimeoutMs: 600_000,
    })),
  } as unknown as WorkspaceRuntime;

  const deps: SessionStartCoordinatorDeps & { persistedStatuses: Session["status"][] } = {
    storage,
    runtimeManager,
    eventRingCapacity: 20,
    getSkillPathResolver: vi.fn(() => null),
    getNotifyPort: vi.fn(() => null),
    onPiEvent: vi.fn(),
    onRunState: vi.fn(),
    onSessionEnd: vi.fn(),
    registerActiveSession: vi.fn(),
    persistSessionNow: vi.fn((_key, s) => {
      persistedStatuses.push(s.status);
    }),
    resetIdleTimer: vi.fn(),
    bootstrapSessionState: vi.fn(async () => {}),
    // These sessions are classic; nothing awaits the harness.
    durableHarness: new Promise<never>(() => {}),
    durableSessionsAvailable: () => false,
    durableOnly: false,
    persistedStatuses,
  };

  return deps;
}

describe("SessionStartCoordinator status persistence", () => {
  it("never opens a durable Harness for the disabled SDK path", async () => {
    const session = makeSession();
    const deps = makeDeps(session);
    const create = vi.spyOn(SdkBackend, "create").mockResolvedValue({} as SdkBackend);
    await new SessionStartCoordinator(deps).startSessionInner("key", session.id, makeWorkspace());
    expect(create).toHaveBeenCalledOnce();
    expect(session.serverDurable).toBeUndefined();
  });

  it("starts an unbound durable request classic, with a warning, once the flag is off", async () => {
    const session = makeSession({ serverDurable: {} });
    const deps = makeDeps(session);
    const workspace = { ...makeWorkspace(), runtime: "sandbox" as const };
    const create = vi.spyOn(SdkBackend, "create").mockResolvedValue({} as SdkBackend);
    await new SessionStartCoordinator(deps).startSessionInner("key", session.id, workspace);
    expect(create).toHaveBeenCalledOnce();
    expect(session.serverDurable).toBeUndefined();
    expect(session.warnings).toContain(
      "Durable sessions are no longer available on this server; this session uses the classic engine",
    );
  });
  it("persists starting during SDK startup, then ready after registration", async () => {
    const session = makeSession({ status: "ready" });
    const deps = makeDeps(session);
    const workspace = makeWorkspace();
    vi.spyOn(SdkBackend, "create").mockResolvedValue({} as SdkBackend);

    await new SessionStartCoordinator(deps).startSessionInner("key", session.id, workspace);

    expect(deps.persistedStatuses).toEqual(["starting", "ready"]);
    expect(deps.runtimeManager.reserveSessionStart).toHaveBeenCalledWith({
      workspaceId: workspace.id,
      sessionId: session.id,
    });
    expect(deps.runtimeManager.markSessionReady).toHaveBeenCalledWith({
      workspaceId: workspace.id,
      sessionId: session.id,
    });
  });

  it("passes one atomic Mobile Output Guide reader to managed backend construction", async () => {
    const session = makeSession({ status: "ready" });
    const deps = makeDeps(session);
    const latest: RevisionedEnabled = { enabled: true, revision: 8 };
    const getMobileOutputGuideSettings = vi.fn(() => latest);
    Object.assign(deps.storage, { getMobileOutputGuideSettings });
    const createSpy = vi.spyOn(SdkBackend, "create").mockResolvedValue({} as SdkBackend);

    await new SessionStartCoordinator(deps).startSessionInner("key", session.id, makeWorkspace());

    const config = createSpy.mock.calls.at(-1)?.[0];
    expect(config?.getMobileOutputGuideSettings).toBeTypeOf("function");
    expect(config?.getMobileOutputGuideSettings?.()).toBe(latest);
    expect(getMobileOutputGuideSettings).toHaveBeenCalledOnce();
  });

  it("uses the saved Agent definition version recorded on the session", async () => {
    const session = makeSession({
      status: "ready",
      launch: {
        status: "accepted",
        source: "agent",
        agentId: "agent-1",
        agentVersion: 1,
        requestedAt: 1,
      },
    });
    const deps = makeDeps(session);
    const getAgentVersion = vi.fn(() => ({
      id: "agent-1",
      version: 1,
      definition: { name: "Reviewer v1", instructions: { mode: "append", text: "v1" } },
      createdAt: 1,
    }));
    const getAgent = vi.fn(() => ({
      definition: { name: "Reviewer v2", instructions: { mode: "append", text: "v2" } },
    }));
    Object.assign(deps.storage, {
      getAgentDefinitionStore: () => ({ getAgentVersion, getAgent }),
    });
    const createSpy = vi.spyOn(SdkBackend, "create").mockResolvedValue({} as SdkBackend);

    await new SessionStartCoordinator(deps).startSessionInner("key", session.id, makeWorkspace());

    expect(getAgentVersion).toHaveBeenCalledWith("agent-1", 1);
    expect(getAgent).not.toHaveBeenCalled();
    expect(createSpy).toHaveBeenCalledWith(
      expect.objectContaining({
        agentDefinition: expect.objectContaining({ name: "Reviewer v1" }),
      }),
    );
  });

  it.each(["starting", "ready", "busy"] as const)(
    "leaves a %s row stopped when SDK startup fails: no runtime exists",
    async (status) => {
      const session = makeSession({ status });
      const deps = makeDeps(session);
      vi.spyOn(SdkBackend, "create").mockRejectedValue(new Error("boom"));

      await expect(
        new SessionStartCoordinator(deps).startSessionInner("key", session.id),
      ).rejects.toThrow("boom");

      expect(deps.persistedStatuses).toEqual(["starting", "stopped"]);
      expect(session.status).toBe("stopped");
    },
  );

  it("names the outer sandbox when a sandbox's folder is that sandbox's link to nothing", async () => {
    const root = mkdtempSync(join(tmpdir(), "oppi-session-start-nested-"));
    try {
      // What the outer guest can do: `rm -r proj && ln -s ../missing proj`. Making the folder
      // through that link fails with `ENOENT: mkdir`, which names no one.
      const outer: Workspace = {
        ...makeWorkspace(),
        id: "outer",
        name: "Outer",
        runtime: "sandbox",
        hostMount: join(root, "a"),
      };
      mkdirSync(outer.hostMount);
      symlinkSync("../missing", join(outer.hostMount, "proj"));
      const inner: Workspace = {
        ...makeWorkspace(),
        name: "Inner",
        runtime: "sandbox",
        hostMount: join(outer.hostMount, "proj"),
      };
      const session = makeSession();
      const deps = makeDeps(session);
      vi.mocked(deps.storage.listWorkspaces).mockReturnValue([outer, inner]);
      // The real backend, up to the folder: it makes the folder first, then boots the VM.
      const create = vi.spyOn(SdkBackend, "create");

      await expect(
        new SessionStartCoordinator(deps).startSessionInner("key", session.id, inner),
      ).rejects.toThrow(/"Inner" did not start: \S+\/a\/proj is a link .* the sandbox "Outer"/);

      expect(create).not.toHaveBeenCalled();
      expect(session.status).toBe("stopped");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  it("keeps an error row an error when SDK startup fails", async () => {
    const session = makeSession({ status: "error" });
    const deps = makeDeps(session);
    vi.spyOn(SdkBackend, "create").mockRejectedValue(new Error("boom"));

    await expect(
      new SessionStartCoordinator(deps).startSessionInner("key", session.id),
    ).rejects.toThrow("boom");

    expect(session.status).toBe("error");
  });

  it("frees the workspace slot when SDK startup fails", async () => {
    const session = makeSession({ status: "starting" });
    const deps = makeDeps(session);
    vi.spyOn(SdkBackend, "create").mockRejectedValue(new Error("boom"));

    await expect(
      new SessionStartCoordinator(deps).startSessionInner("key", session.id),
    ).rejects.toThrow("boom");

    expect(deps.runtimeManager.releaseSession).toHaveBeenCalledWith({
      workspaceId: `session-${session.id}`,
      sessionId: session.id,
    });
  });

  it("ends a row stopped without registering when a stop wins the start race", async () => {
    const session = makeSession({ status: "ready" });
    const deps = makeDeps(session);
    const workspace = makeWorkspace();
    const dispose = vi.fn(async () => {});
    let stopRequested = false;
    // The stop lands during the start's last await before registration.
    const cacheMissSeed = vi.fn(async () => {
      stopRequested = true;
      return [];
    });
    vi.spyOn(SdkBackend, "create").mockResolvedValue({
      dispose,
      cacheMissSeed,
    } as unknown as SdkBackend);

    // The start resolves rather than rejects: a stop that wins the race is a cooperative
    // return, not a failure.
    const result = await new SessionStartCoordinator(deps).startSessionInner(
      "key",
      session.id,
      workspace,
      () => stopRequested,
    );

    expect(result).toBe(session);
    expect(deps.persistedStatuses).toEqual(["starting", "stopped"]);
    expect(session.status).toBe("stopped");
    expect(dispose).toHaveBeenCalledOnce();
    expect(deps.registerActiveSession).not.toHaveBeenCalled();
  });
});
