import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { EventEmitter } from "node:events";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { basename, join } from "node:path";

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

import { canResumeStoppedMirrorAsOppi } from "../src/mirror-session-resume.js";
import { PiTuiMirrorRuntime } from "../src/pi-tui-mirror-runtime.js";
import type { Storage } from "../src/storage.js";
import type { ServerMessage, Session, Workspace } from "../src/types.js";
import { WsMessageHandler, type WsSessionCommands } from "../src/ws-message-handler.js";
import { makeTempDir } from "./harness/temp-dir.js";

class FakeBridgeWebSocket extends EventEmitter {
  readyState = WebSocket.OPEN;
  sent: Array<Record<string, unknown>> = [];
  closeCode?: number;
  closeReason?: string;
  private sendWaiters: Array<() => void> = [];

  send(data: string): void {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
    const waiters = this.sendWaiters.splice(0);
    for (const resolve of waiters) resolve();
  }

  waitForSend(timeoutMs = 1_000): Promise<void> {
    return new Promise((resolve, reject) => {
      const resolveAndCleanup = () => {
        clearTimeout(timer);
        resolve();
      };
      const timer = setTimeout(() => {
        const index = this.sendWaiters.indexOf(resolveAndCleanup);
        if (index >= 0) this.sendWaiters.splice(index, 1);
        reject(new Error("Timed out waiting for bridge WebSocket send"));
      }, timeoutMs);
      this.sendWaiters.push(resolveAndCleanup);
    });
  }

  close(code?: number, reason?: string): void {
    this.readyState = WebSocket.CLOSED;
    this.closeCode = code;
    this.closeReason = reason;
  }

  receive(message: Record<string, unknown>): void {
    this.emit("message", Buffer.from(JSON.stringify(message)), false);
  }
}

function makeRuntime(
  options: {
    hostMount?: string;
    dataDir?: string;
    includeDefaultWorkspace?: boolean;
    isOppiSessionActive?: (sessionId: string) => boolean;
    stopOppiSession?: (sessionId: string) => Promise<void>;
  } = {},
) {
  const defaultWorkspace: Workspace = {
    id: "w1",
    name: "Workspace",
    hostMount: options.hostMount ?? "/tmp/oppi-mirror-test",
  };
  const workspaces = new Map<string, Workspace>();
  if (options.includeDefaultWorkspace !== false) {
    workspaces.set(defaultWorkspace.id, defaultWorkspace);
  }
  const sessions = new Map<string, Session>();
  let nextId = 1;
  let nextWorkspaceId = 2;

  const storage = {
    getWorkspace: (id: string) => workspaces.get(id) ?? null,
    listWorkspaces: () => Array.from(workspaces.values()),
    createWorkspace: (req: {
      name: string;
      description?: string;
      icon?: string;
      skills: string[];
      systemPrompt?: string;
      systemPromptMode?: "append";
      hostMount?: string;
      tools?: string[];
      extensions?: string[];
      gitStatusEnabled?: boolean;
      runtime?: "host" | "sandbox";
    }) => {
      const now = Date.now();
      const workspace: Workspace = {
        id: `w${nextWorkspaceId++}`,
        name: req.name,
        description: req.description,
        icon: req.icon,
        skills: req.skills,
        systemPrompt: req.systemPrompt,
        systemPromptMode: req.systemPromptMode ?? "append",
        hostMount: req.hostMount,
        tools: req.tools,
        extensions: req.extensions,
        gitStatusEnabled: req.gitStatusEnabled,
        runtime: req.runtime,
        createdAt: now,
        updatedAt: now,
      };
      workspaces.set(workspace.id, workspace);
      return workspace;
    },
    listSessions: () => Array.from(sessions.values()),
    getSession: (id: string) => sessions.get(id) ?? null,
    createSession: (name?: string, model?: string) => {
      const now = Date.now();
      const session: Session = {
        id: `sess-${nextId++}`,
        name,
        model,
        status: "ready",
        createdAt: now,
        lastActivity: now,
        messageCount: 0,
        tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        cost: 0,
      };
      sessions.set(session.id, session);
      return session;
    },
    saveSession: (session: Session) => {
      sessions.set(session.id, session);
    },
    getConfig: () => ({ dataDir: options.dataDir ?? "/tmp/oppi-mirror-test-config" }),
    getDataDir: () => options.dataDir ?? "/tmp/oppi-mirror-test-config",
  } as unknown as Storage;

  return {
    runtime: new PiTuiMirrorRuntime(storage, {
      mobileRenderers: new MobileRendererRegistry(),
      isOppiSessionActive: options.isOppiSessionActive,
      stopOppiSession: options.stopOppiSession,
    }),
    sessions,
    workspaces,
  };
}

async function waitForBridgeResult(ws: FakeBridgeWebSocket): Promise<void> {
  await vi.waitFor(
    () => {
      expect(ws.sent.length).toBeGreaterThan(0);
    },
    { timeout: 2_000 },
  );
}

async function connectBridge(
  runtime: PiTuiMirrorRuntime,
  options: {
    bridgeId?: string;
    cwd?: string;
    workspaceId?: string | null;
    createWorkspace?: boolean;
    takeoverConfirmationSessionId?: string;
    piSessionId?: string;
    sessionFile?: string | null;
    sessionName?: string;
    isIdle?: boolean;
    protocolVersion?: number;
    capabilities?: string[];
  } = {},
): Promise<{
  ws: FakeBridgeWebSocket;
  sessionId: string;
}> {
  const ws = new FakeBridgeWebSocket();
  runtime.handleBridgeWebSocket(ws as unknown as WebSocket);
  ws.receive({
    type: "hello",
    protocolVersion: options.protocolVersion ?? 2,
    bridgeId: options.bridgeId ?? "bridge-1",
    ...(options.workspaceId === null ? {} : { workspaceId: options.workspaceId ?? "w1" }),
    ...(options.createWorkspace ? { createWorkspace: true } : {}),
    ...(options.takeoverConfirmationSessionId
      ? { takeoverConfirmation: { sessionId: options.takeoverConfirmationSessionId } }
      : {}),
    cwd: options.cwd ?? "/tmp/oppi-mirror-test",
    capabilities: options.capabilities ?? ["input_preflight:v1"],
    state: {
      piSessionId: options.piSessionId ?? "pi-1",
      ...(options.sessionFile === null
        ? {}
        : { sessionFile: options.sessionFile ?? "/tmp/oppi-mirror-test/session.jsonl" }),
      sessionName: options.sessionName,
      ...(options.isIdle === undefined ? {} : { isIdle: options.isIdle }),
    },
  });
  await vi.waitFor(
    () => {
      expect(
        ws.sent.some((message) => message.type === "hello_ack" || message.type === "error"),
      ).toBe(true);
    },
    { timeout: 2_000 },
  );
  const ack = ws.sent.find((message) => message.type === "hello_ack");
  expect(ack).toBeTruthy();
  return { ws, sessionId: String(ack?.sessionId) };
}

function receiveCacheAssistantEvent(
  ws: FakeBridgeWebSocket,
  timestamp: number,
  cached: boolean,
): void {
  ws.receive({
    type: "event",
    event: {
      type: "message_end",
      message: {
        role: "assistant",
        provider: "anthropic",
        model: "claude-sonnet",
        timestamp,
        stopReason: "stop",
        content: [{ type: "text", text: cached ? "cached" : "uncached" }],
        usage: {
          input: cached ? 1_000 : 70_000,
          output: 0,
          cacheRead: cached ? 69_000 : 0,
          cacheWrite: 0,
          totalTokens: 70_000,
          cost: {
            input: cached ? 0.012 : 0.84,
            output: 0,
            cacheRead: cached ? 0.069 : 0,
            cacheWrite: 0,
            total: cached ? 0.081 : 0.84,
          },
        },
      },
    },
  });
}

function latestCommand(ws: FakeBridgeWebSocket): Record<string, unknown> {
  const command = ws.sent.findLast((message) => message.type === "command");
  expect(command).toBeTruthy();
  return command!;
}

async function waitForLatestCommand(ws: FakeBridgeWebSocket): Promise<Record<string, unknown>> {
  for (let attempt = 0; attempt < 20; attempt += 1) {
    const command = ws.sent.findLast((message) => message.type === "command");
    if (command) return command;
    await ws.waitForSend();
  }
  return latestCommand(ws);
}

async function waitForNextCommand(
  ws: FakeBridgeWebSocket,
  previousCommandId: unknown,
): Promise<Record<string, unknown>> {
  for (let attempt = 0; attempt < 20; attempt += 1) {
    const command = ws.sent.findLast((message) => message.type === "command");
    if (command && command.id !== previousCommandId) return command;
    await ws.waitForSend();
  }
  throw new Error("Timed out waiting for next bridge command");
}

describe("PiTuiMirrorRuntime queue bridge", () => {
  it("matches home-relative workspace mounts against terminal cwd", async () => {
    const cwd = `${homedir()}/workspace/oppi/server`;
    const { runtime } = makeRuntime({ hostMount: "~/workspace/oppi" });

    const { sessionId } = await connectBridge(runtime, {
      cwd,
      workspaceId: null,
      sessionFile: `${cwd}/session.jsonl`,
    });

    expect(runtime.getActiveSession(sessionId)?.workspaceId).toBe("w1");
  });

  it.each([
    ["missing protocolVersion", false, undefined, true, []],
    ["null protocolVersion", true, null, true, []],
    ["NaN protocolVersion", true, Number.NaN, true, []],
    ["coercive protocolVersion", true, "2", true, []],
    ["fractional protocolVersion", true, 2.5, true, []],
    ["unsupported old protocolVersion", true, 1, true, ["input_preflight:v1"]],
    ["unsupported future protocolVersion", true, 3, true, []],
    ["missing capabilities", true, 2, false, undefined],
    ["missing required input preflight capability", true, 2, true, []],
    ["non-array capabilities", true, 2, true, "input_preflight:v1"],
    ["non-string capability", true, 2, true, ["input_preflight:v1", 2]],
    ["empty capability", true, 2, true, [""]],
    ["duplicate capabilities", true, 2, true, ["state", "state"]],
  ] as const)(
    "rejects %s before resolving or promoting a mirror session",
    (_name, includeProtocol, protocolVersion, includeCapabilities, capabilities) => {
      const stopOppiSession = vi.fn(async () => {});
      const { runtime, sessions } = makeRuntime({ stopOppiSession });
      sessions.set("oppi-1", {
        id: "oppi-1",
        workspaceId: "w1",
        workspaceName: "Workspace",
        runtime: "oppi",
        status: "busy",
        createdAt: 1,
        lastActivity: 1,
        messageCount: 0,
        tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        cost: 0,
        piSessionId: "pi-malformed",
      });
      const ws = new FakeBridgeWebSocket();
      runtime.handleBridgeWebSocket(ws as unknown as WebSocket);
      const hello: Record<string, unknown> = {
        type: "hello",
        bridgeId: "bridge-malformed",
        workspaceId: "w1",
        takeoverConfirmation: { sessionId: "oppi-1" },
        cwd: "/tmp/oppi-mirror-test",
        state: { piSessionId: "pi-malformed" },
      };
      if (includeProtocol) hello.protocolVersion = protocolVersion;
      if (includeCapabilities) hello.capabilities = capabilities;

      ws.receive(hello);

      expect(ws.sent.at(-1)).toMatchObject({ type: "error" });
      expect(ws.closeCode).toBe(1008);
      expect(ws.sent.some((message) => message.type === "hello_ack")).toBe(false);
      expect(stopOppiSession).not.toHaveBeenCalled();
      expect(sessions.get("oppi-1")).toMatchObject({ runtime: "oppi", status: "busy" });
      expect(sessions.size).toBe(1);
    },
  );

  it("reports the received shape when protocolVersion is missing", async () => {
    const { runtime } = makeRuntime();
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      bridgeId: "bridge-missing-version",
      workspaceId: "w1",
      cwd: "/tmp/oppi-mirror-test",
      capabilities: ["input_preflight:v1"],
      state: { piSessionId: "pi-missing-version" },
    });

    expect(ws.sent.at(-1)).toEqual({
      type: "error",
      code: "invalid_bridge_hello",
      error:
        "Bridge hello protocolVersion must be an explicit supported safe integer; received <missing>; supported: 2",
      receivedProtocolVersion: "<missing>",
      receivedProtocolVersionType: "missing",
      supportedProtocolVersions: [2],
    });
    expect(ws.closeCode).toBe(1008);
  });

  it("reports a missing workspace with the suggested git-root workspace", async () => {
    const root = makeTempDir("oppi-mirror-missing-workspace-");
    const cwd = join(root, "packages", "app");
    await mkdir(cwd, { recursive: true });
    await writeFile(join(root, ".git"), "gitdir: .git-test\n");
    const { runtime, workspaces } = makeRuntime({ includeDefaultWorkspace: false });
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      cwd,
      capabilities: ["input_preflight:v1"],
      state: { piSessionId: "pi-1", sessionFile: join(cwd, "session.jsonl") },
    });

    await waitForBridgeResult(ws);
    expect(ws.sent.at(-1)).toMatchObject({
      type: "error",
      code: "workspace_missing",
      cwd,
      suggestedHostMount: root,
      suggestedName: basename(root),
      error: expect.stringContaining("No Oppi workspace hostMount contains terminal cwd"),
    });
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(workspaces.size).toBe(0);
  });

  it("creates a mirror workspace when the terminal requests creation", async () => {
    const root = makeTempDir("oppi-mirror-create-workspace-");
    const { runtime, workspaces } = makeRuntime({ includeDefaultWorkspace: false });
    const workspacesChanged = vi.fn();
    runtime.on("workspaces_changed", workspacesChanged);

    const { sessionId } = await connectBridge(runtime, {
      cwd: root,
      workspaceId: null,
      createWorkspace: true,
      sessionFile: join(root, "session.jsonl"),
    });

    const created = Array.from(workspaces.values())[0];
    expect(created).toMatchObject({
      name: basename(root),
      description: "Created from an interactive Pi terminal session.",
      hostMount: root,
      gitStatusEnabled: true,
      runtime: "host",
    });
    expect(runtime.getActiveSession(sessionId)?.workspaceId).toBe(created?.id);
    // Apps hear of it (`workspaces_changed`), so the session's workspace is known.
    expect(workspacesChanged).toHaveBeenCalledTimes(1);
  });

  describe("a terminal in the home folder or above it", () => {
    let previousHome: string | undefined;
    let parent: string;
    let home: string;

    beforeEach(async () => {
      parent = makeTempDir("oppi-mirror-home-");
      home = join(parent, "home");
      await mkdir(join(home, "scratch"), { recursive: true });
      previousHome = process.env.HOME;
      process.env.HOME = home;
    });

    afterEach(() => {
      if (previousHome === undefined) delete process.env.HOME;
      else process.env.HOME = previousHome;
    });

    it.each([
      ["the home folder", (h: string) => h],
      ["a folder above home", (h: string) => join(h, "..")],
    ])(
      "creates no workspace for %s, even when asked to, and suggests none",
      async (_name, pick) => {
        const cwd = pick(home);
        const { runtime, workspaces } = makeRuntime({ includeDefaultWorkspace: false });
        const ws = new FakeBridgeWebSocket();
        runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

        ws.receive({
          type: "hello",
          protocolVersion: 2,
          bridgeId: "bridge-home",
          cwd,
          createWorkspace: true,
          capabilities: ["input_preflight:v1"],
          state: { piSessionId: "pi-home", sessionFile: join(cwd, "session.jsonl") },
        });

        await waitForBridgeResult(ws);
        const rejection = ws.sent.at(-1) as Record<string, unknown>;
        expect(rejection).toMatchObject({
          type: "error",
          code: "workspace_missing",
          cwd,
          error: expect.stringContaining("home folder or above it"),
        });
        expect(rejection).not.toHaveProperty("suggestedHostMount");
        expect(workspaces.size).toBe(0);
      },
    );

    it("roots a workspace at the folder, not at home, when home is itself a git repository", async () => {
      await writeFile(join(home, ".git"), "gitdir: .git-test\n");
      const cwd = join(home, "scratch");
      const { runtime, workspaces } = makeRuntime({ includeDefaultWorkspace: false });

      await connectBridge(runtime, {
        cwd,
        workspaceId: null,
        createWorkspace: true,
        sessionFile: join(cwd, "session.jsonl"),
      });

      expect(Array.from(workspaces.values())[0]?.hostMount).toBe(cwd);
    });
  });

  it("uses the nearest git root for requested mirror workspaces", async () => {
    const root = makeTempDir("oppi-mirror-git-workspace-");
    const cwd = join(root, "packages", "app");
    await mkdir(cwd, { recursive: true });
    await writeFile(join(root, ".git"), "gitdir: .git-test\n");
    const { runtime, workspaces } = makeRuntime({ includeDefaultWorkspace: false });

    const { sessionId } = await connectBridge(runtime, {
      cwd,
      workspaceId: null,
      createWorkspace: true,
      sessionFile: join(cwd, "session.jsonl"),
    });

    const created = Array.from(workspaces.values())[0];
    expect(created?.hostMount).toBe(root);
    expect(created?.name).toBe(basename(root));
    expect(runtime.getActiveSession(sessionId)?.workspaceId).toBe(created?.id);
  });

  it("rejects workspaceId bridge hellos when cwd is outside the workspace mount", async () => {
    const { runtime } = makeRuntime({ hostMount: "/tmp/oppi-mirror-test" });
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      workspaceId: "w1",
      cwd: "/tmp/not-in-a-workspace",
      capabilities: ["input_preflight:v1"],
      state: { piSessionId: "pi-1" },
    });

    await waitForBridgeResult(ws);
    expect(ws.sent.at(-1)).toMatchObject({
      type: "error",
      error: expect.stringContaining("Terminal cwd is outside Oppi workspace hostMount"),
    });
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(ws.closeCode).toBe(1008);
  });

  it("closes the bridge when hello registration fails", async () => {
    const { runtime } = makeRuntime({ hostMount: "/tmp/oppi-mirror-test" });
    const ws = new FakeBridgeWebSocket();
    const missingCwd = makeTempDir("oppi-mirror-missing-cwd-");
    await rm(missingCwd, { recursive: true, force: true });
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      cwd: missingCwd,
      capabilities: ["input_preflight:v1"],
      state: { piSessionId: "pi-1" },
    });

    await waitForBridgeResult(ws);
    expect(ws.sent.at(-1)).toMatchObject({
      type: "error",
      error: expect.stringContaining("Terminal cwd is not an existing directory"),
    });
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(ws.closeCode).toBe(1008);
  });

  it("does not register no-trace Pi Agent task records as openable mirror sessions", async () => {
    const { runtime, sessions, workspaces } = makeRuntime({ includeDefaultWorkspace: false });
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-task",
      cwd: "/tmp/oppi-mirror-test",
      capabilities: ["input_preflight:v1"],
      state: {
        piSessionId: "pi-task",
        sessionName: "general-purpose#738f21e6",
      },
    });

    expect(ws.sent.at(-1)).toMatchObject({
      type: "error",
      code: "pi_tui_task_record_not_openable",
      sessionName: "general-purpose#738f21e6",
    });
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(sessions.size).toBe(0);
    expect(workspaces.size).toBe(0);
  });

  it("requires terminal confirmation before taking over a stopped Oppi session", async () => {
    const { runtime, sessions } = makeRuntime({ hostMount: "/tmp/oppi-mirror-test" });
    sessions.set("oppi-1", {
      id: "oppi-1",
      workspaceId: "w1",
      workspaceName: "Workspace",
      name: "Research WWDC Announcements",
      runtime: "oppi",
      status: "ready",
      createdAt: 1,
      lastActivity: 1,
      messageCount: 0,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
      piSessionId: "pi-1",
      piSessionFile: "/tmp/oppi-mirror-test/session.jsonl",
    });
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      workspaceId: "w1",
      cwd: "/tmp/oppi-mirror-test",
      capabilities: ["input_preflight:v1"],
      state: {
        piSessionId: "pi-1",
        sessionFile: "/tmp/oppi-mirror-test/session.jsonl",
      },
    });

    expect(ws.sent).toHaveLength(1);
    expect(ws.sent[0]).toMatchObject({
      type: "error",
      code: "oppi_takeover_confirmation_required",
      sessionId: "oppi-1",
      sessionName: "Research WWDC Announcements",
      sessionStatus: "ready",
      error: expect.stringContaining("Confirm taking over Oppi session oppi-1"),
    });
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(sessions.get("oppi-1")?.runtime).toBe("oppi");
  });

  it("promotes a stopped Oppi session after terminal confirmation", async () => {
    const { runtime, sessions } = makeRuntime({ hostMount: "/tmp/oppi-mirror-test" });
    sessions.set("oppi-1", {
      id: "oppi-1",
      workspaceId: "w1",
      workspaceName: "Workspace",
      runtime: "oppi",
      status: "ready",
      createdAt: 1,
      lastActivity: 1,
      messageCount: 0,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
      piSessionId: "pi-1",
      piSessionFile: "/tmp/oppi-mirror-test/session.jsonl",
    });

    const { sessionId } = await connectBridge(runtime, {
      takeoverConfirmationSessionId: "oppi-1",
      piSessionId: "pi-1",
      sessionFile: "/tmp/oppi-mirror-test/session.jsonl",
    });

    expect(sessionId).toBe("oppi-1");
    expect(sessions.get("oppi-1")?.runtime).toBe("pi-tui");
    expect(sessions.get("oppi-1")?.mirror?.status).toBe("connected");
  });

  it("does not treat heartbeat-only mirror state as session activity", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = runtime.getActiveSession(sessionId);
    expect(session).toBeTruthy();
    session!.lastActivity = 1;
    session!.mirror = {
      ...(session!.mirror ?? { status: "connected" }),
      status: "connected",
      terminal: {
        ...(session!.mirror?.terminal ?? {}),
        lastSeenAt: 1,
      },
    };
    sessions.set(sessionId, session!);

    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "heartbeat",
      state: {
        piSessionId: "pi-1",
        sessionFile: "/tmp/oppi-mirror-test/session.jsonl",
      },
    });

    const updated = runtime.getActiveSession(sessionId);
    expect(updated?.lastActivity).toBe(1);
    expect(updated?.mirror?.terminal?.lastSeenAt).toBe(1);
    expect(received.some((message) => message.type === "state")).toBe(false);
  });

  it("requires terminal confirmation before taking over an active Oppi session", async () => {
    const { runtime, sessions } = makeRuntime({
      hostMount: "/tmp/oppi-mirror-test",
      isOppiSessionActive: (sessionId) => sessionId === "oppi-1",
    });
    sessions.set("oppi-1", {
      id: "oppi-1",
      workspaceId: "w1",
      workspaceName: "Workspace",
      status: "busy",
      createdAt: 1,
      lastActivity: 1,
      messageCount: 0,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
      piSessionId: "pi-1",
      piSessionFile: "/tmp/oppi-mirror-test/session.jsonl",
    });
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      workspaceId: "w1",
      cwd: "/tmp/oppi-mirror-test",
      capabilities: ["input_preflight:v1"],
      state: {
        piSessionId: "pi-1",
        sessionFile: "/tmp/oppi-mirror-test/session.jsonl",
      },
    });
    ws.receive({ type: "heartbeat", state: { piSessionId: "pi-1" } });

    expect(ws.sent).toHaveLength(1);
    expect(ws.sent[0]).toMatchObject({
      type: "error",
      code: "oppi_takeover_confirmation_required",
      sessionId: "oppi-1",
      sessionStatus: "busy",
      requiresStop: true,
      error: expect.stringContaining("Confirm taking over Oppi session oppi-1"),
    });
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(ws.closeCode).toBe(1008);
  });

  it("waits for a busy Oppi runtime to stop before terminal takeover", async () => {
    let oppiActive = true;
    const stoppedSessions: string[] = [];
    let finishStop: (() => void) | undefined;
    const { runtime, sessions } = makeRuntime({
      hostMount: "/tmp/oppi-mirror-test",
      isOppiSessionActive: (sessionId) => oppiActive && sessionId === "oppi-1",
      stopOppiSession: (sessionId) => {
        stoppedSessions.push(sessionId);
        return new Promise<void>((resolve) => {
          finishStop = () => {
            oppiActive = false;
            resolve();
          };
        });
      },
    });
    sessions.set("oppi-1", {
      id: "oppi-1",
      workspaceId: "w1",
      workspaceName: "Workspace",
      runtime: "oppi",
      status: "busy",
      createdAt: 1,
      lastActivity: 1,
      messageCount: 0,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
      piSessionId: "pi-1",
      piSessionFile: "/tmp/oppi-mirror-test/session.jsonl",
    });
    const ws = new FakeBridgeWebSocket();
    runtime.handleBridgeWebSocket(ws as unknown as WebSocket);

    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      workspaceId: "w1",
      takeoverConfirmation: { sessionId: "oppi-1" },
      cwd: "/tmp/oppi-mirror-test",
      capabilities: ["input_preflight:v1"],
      state: {
        piSessionId: "pi-1",
        sessionFile: "/tmp/oppi-mirror-test/session.jsonl",
      },
    });
    await Promise.resolve();

    expect(stoppedSessions).toEqual(["oppi-1"]);
    expect(finishStop).toBeDefined();
    expect(ws.sent.some((message) => message.type === "hello_ack")).toBe(false);
    expect(sessions.get("oppi-1")).toMatchObject({ runtime: "oppi", status: "busy" });

    finishStop?.();
    await ws.waitForSend();

    const ack = ws.sent.find((message) => message.type === "hello_ack");
    expect(ack).toMatchObject({ sessionId: "oppi-1" });
    expect(stoppedSessions).toEqual(["oppi-1"]);
    expect(sessions.get("oppi-1")?.runtime).toBe("pi-tui");
    expect(sessions.get("oppi-1")?.status).toBe("ready");
    expect(sessions.get("oppi-1")?.mirror?.status).toBe("connected");
  });

  it("starts and clears mirrored current turn timestamps from terminal idle state", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    expect(session.status).toBe("ready");
    expect(session.currentTurnStartedAt).toBeUndefined();

    ws.receive({ type: "state", state: { isIdle: false } });
    const busy = sessions.get(sessionId);
    expect(busy?.status).toBe("busy");
    expect(typeof busy?.currentTurnStartedAt).toBe("number");

    ws.receive({ type: "state", state: { isIdle: true } });
    const ready = sessions.get(sessionId);
    expect(ready?.status).toBe("ready");
    expect(ready?.currentTurnStartedAt).toBeUndefined();
  });

  it("marks the iOS mirror session stopped when the terminal session shuts down", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    session.status = "busy";
    session.currentTurnStartedAt = Date.now();

    ws.receive({
      type: "goodbye",
      reason: "session_shutdown",
      state: { isIdle: true },
    });

    const stopped = sessions.get(sessionId);
    expect(stopped?.status).toBe("stopped");
    expect(stopped?.currentTurnStartedAt).toBeUndefined();
    expect(stopped?.mirror?.status).toBe("disconnected");
    expect(ws.readyState).toBe(WebSocket.CLOSED);
    expect(ws.closeCode).toBe(1000);
  });

  it("sends stop to pi-tui and waits for the terminal to shut down", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    session.status = "busy";

    const stopPromise = runtime.stopSession(sessionId);
    const command = await waitForLatestCommand(ws);
    expect(command.command).toEqual({ type: "stop" });

    ws.receive({
      type: "goodbye",
      reason: "stopped",
      state: { isIdle: true },
    });

    await expect(stopPromise).resolves.toBeUndefined();
    expect(runtime.getActiveSession(sessionId)?.status).toBe("stopped");
    expect(ws.readyState).toBe(WebSocket.CLOSED);
  });

  it("rejects stop promptly when pi-tui reports a stop command failure", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    session.status = "busy";

    const stopPromise = runtime.stopSession(sessionId);
    const command = await waitForLatestCommand(ws);
    expect(command.command).toEqual({ type: "stop" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: false,
      error: "emptyQueue is not defined",
    });

    await expect(stopPromise).rejects.toThrow("emptyQueue is not defined");
    expect(ws.readyState).toBe(WebSocket.OPEN);
  });

  it("broadcasts the shared stop states around a terminate, and fails it if the bridge never shuts down", async () => {
    vi.useFakeTimers();
    try {
      const { runtime, sessions } = makeRuntime();
      const { ws, sessionId } = await connectBridge(runtime);
      const session = sessions.get(sessionId);
      if (!session) throw new Error("expected mirrored session");
      session.status = "busy";
      const received: ServerMessage[] = [];
      runtime.subscribe(sessionId, (message) => received.push(message));

      const stopPromise = runtime.stopSession(sessionId);
      await Promise.resolve();
      await Promise.resolve();

      expect(received.some((m) => m.type === "stop_requested")).toBe(true);
      expect(runtime.getActiveSession(sessionId)?.status).toBe("stopping");

      const rejection = expect(stopPromise).rejects.toThrow("did not shut down in time");
      await vi.advanceTimersByTimeAsync(15_000);
      await rejection;

      expect(received.some((m) => m.type === "stop_failed")).toBe(true);
      // Returns to its phase before the stop, not stuck "stopping".
      expect(runtime.getActiveSession(sessionId)?.status).toBe("busy");
    } finally {
      vi.useRealTimers();
    }
  });

  it("confirms a terminate's stop through the shared stop states once the bridge says goodbye", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    session.status = "busy";
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const stopPromise = runtime.stopSession(sessionId);
    await waitForLatestCommand(ws);
    expect(runtime.getActiveSession(sessionId)?.status).toBe("stopping");

    ws.receive({ type: "goodbye", reason: "stopped", state: { isIdle: true } });
    await stopPromise;

    const types = received.map((m) => m.type);
    expect(types).toContain("stop_requested");
    expect(types).toContain("stop_confirmed");
    expect(types.indexOf("stop_requested")).toBeLessThan(types.indexOf("stop_confirmed"));
    expect(runtime.getActiveSession(sessionId)?.status).toBe("stopped");
  });

  it("broadcasts the shared stop states around an abort, confirmed once the bridge reports idle", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    ws.receive({ type: "state", state: { isIdle: false } });
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const abortPromise = runtime.sendAbort(sessionId);
    expect(runtime.getActiveSession(sessionId)?.status).toBe("stopping");
    const command = await waitForLatestCommand(ws);
    ws.receive({ type: "command_result", id: command.id, success: true, data: { aborted: true } });
    await abortPromise;

    expect(received.some((m) => m.type === "stop_requested")).toBe(true);
    expect(received.some((m) => m.type === "stop_confirmed")).toBe(false);

    ws.receive({ type: "state", state: { isIdle: true } });

    expect(received.some((m) => m.type === "stop_confirmed")).toBe(true);
    expect(runtime.getActiveSession(sessionId)?.status).toBe("ready");
  });

  it("fails an abort the bridge never settles, so the row leaves stopping", async () => {
    vi.useFakeTimers();
    try {
      const { runtime } = makeRuntime();
      const { ws, sessionId } = await connectBridge(runtime);
      ws.receive({ type: "state", state: { isIdle: false } });
      const received: ServerMessage[] = [];
      runtime.subscribe(sessionId, (message) => received.push(message));

      const abortPromise = runtime.sendAbort(sessionId);
      const command = await waitForLatestCommand(ws);
      ws.receive({ type: "command_result", id: command.id, success: true, data: {} });
      await abortPromise;
      await vi.advanceTimersByTimeAsync(15_000);

      expect(received.filter((m) => m.type === "stop_failed")).toHaveLength(1);
      expect(runtime.getActiveSession(sessionId)?.status).toBe("busy");
    } finally {
      vi.useRealTimers();
    }
  });

  it("fails an abort the bridge rejects, or that its disconnect cuts short", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    ws.receive({ type: "state", state: { isIdle: false } });
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const abortPromise = runtime.sendAbort(sessionId);
    const command = await waitForLatestCommand(ws);
    ws.receive({ type: "command_result", id: command.id, success: false, error: "no abort" });
    await expect(abortPromise).rejects.toThrow("no abort");
    expect(runtime.getActiveSession(sessionId)?.status).toBe("busy");

    void runtime.sendAbort(sessionId).catch(() => {});
    expect(runtime.getActiveSession(sessionId)?.status).toBe("stopping");
    ws.emit("close");

    expect(received.filter((m) => m.type === "stop_failed")).toHaveLength(2);
    expect(runtime.getActiveSession(sessionId)?.status).toBe("ready");
  });

  it("promotes an abort to a terminate that the bridge's goodbye confirms", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    ws.receive({ type: "state", state: { isIdle: false } });
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const abortPromise = runtime.sendAbort(sessionId);
    const abort = await waitForLatestCommand(ws);
    ws.receive({ type: "command_result", id: abort.id, success: true, data: {} });
    await abortPromise;

    const stopPromise = runtime.stopSession(sessionId);
    await waitForNextCommand(ws, abort.id);
    ws.receive({ type: "goodbye", reason: "stopped", state: { isIdle: true } });
    await stopPromise;

    expect(received.filter((m) => m.type === "stop_requested")).toHaveLength(1);
    expect(received.filter((m) => m.type === "stop_confirmed")).toMatchObject([
      { source: "user", reason: "Session terminated" },
    ]);
    expect(runtime.getActiveSession(sessionId)?.status).toBe("stopped");
  });

  it("fails a terminate whose stop command cannot be sent", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    ws.receive({ type: "state", state: { isIdle: false } });
    ws.send = () => {
      throw new Error("socket gone");
    };

    await expect(runtime.stopSession(sessionId)).rejects.toThrow("socket gone");
    expect(runtime.getActiveSession(sessionId)?.status).toBe("busy");
  });

  it("backfills the first user message from the terminal session file", async () => {
    const root = makeTempDir("oppi-mirror-title-");
    const sessionFile = join(root, "session.jsonl");
    await writeFile(
      sessionFile,
      `${JSON.stringify({
        type: "message",
        message: { role: "user", content: "review mirror mode titles" },
      })}\n`,
    );
    const { runtime } = makeRuntime({ hostMount: root });

    const { sessionId } = await connectBridge(runtime, {
      cwd: root,
      sessionFile,
      sessionName: "Session LyOQX5NA",
    });

    const session = runtime.getActiveSession(sessionId);
    expect(session?.name).toBeUndefined();
    expect(session?.firstMessage).toBe("review mirror mode titles");
  });

  it("captures terminal-origin user messages as the first message", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    ws.receive({
      type: "event",
      event: {
        type: "message_end",
        message: { role: "user", content: "terminal asks from the TUI" },
      },
    });

    const session = runtime.getActiveSession(sessionId);
    expect(session?.firstMessage).toBe("terminal asks from the TUI");
    expect(session?.messageCount).toBe(1);
  });

  it("broadcasts terminal-origin user message_end events to live subscribers", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "event",
      event: {
        type: "message_end",
        message: { role: "user", content: "typed directly in the TUI" },
      },
    });

    expect(received).toContainEqual(
      expect.objectContaining({
        type: "message_end",
        role: "user",
        content: "typed directly in the TUI",
      }),
    );
  });

  it("broadcasts terminal-origin assistant message_end events to finalize thinking blocks", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "event",
      event: {
        type: "message_end",
        message: {
          role: "assistant",
          content: [
            { type: "thinking", thinking: "plan before tool" },
            { type: "text", text: "done" },
          ],
        },
      },
    });

    expect(received).toContainEqual(
      expect.objectContaining({
        type: "message_end",
        role: "assistant",
        content: "done",
      }),
    );
  });

  it("broadcasts terminal-origin compaction events", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "event",
      event: { type: "compaction_start", reason: "threshold" },
    });
    ws.receive({
      type: "event",
      event: {
        type: "compaction_end",
        reason: "threshold",
        result: { summary: "Summarized context", tokensBefore: 180000 },
        aborted: false,
        willRetry: false,
      },
    });

    expect(received).toContainEqual(
      expect.objectContaining({ type: "compaction_start", reason: "threshold" }),
    );
    expect(received).toContainEqual(
      expect.objectContaining({
        type: "compaction_end",
        aborted: false,
        willRetry: false,
        summary: "Summarized context",
        tokensBefore: 180000,
      }),
    );
    const catchUp = runtime.getCatchUp(sessionId, 0);
    expect(catchUp?.currentSeq).toBe(2);
    expect(catchUp?.events.map((event) => event.type)).toEqual([
      "compaction_start",
      "compaction_end",
    ]);
    expect(runtime.getActiveSession(sessionId)?.changeStats?.compactionCount).toBe(1);
  });

  it("hydrates get_queue from the terminal bridge", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    const queuePromise = runtime.getMessageQueue(sessionId);
    const command = latestCommand(ws);
    expect(command.command).toMatchObject({ type: "get_queue" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: {
        queue: {
          version: 4,
          steering: [{ id: "s1", message: "steer", createdAt: 1 }],
          followUp: [{ id: "f1", message: "follow", createdAt: 2 }],
        },
      },
    });

    await expect(queuePromise).resolves.toEqual({
      version: 4,
      steering: [{ id: "s1", message: "steer", createdAt: 1 }],
      followUp: [{ id: "f1", message: "follow", createdAt: 2 }],
    });
  });

  it("rejects get_queue bridge failures instead of returning stale cached queue", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    ws.receive({
      type: "queue_state",
      queue: {
        version: 9,
        steering: [{ id: "stale", message: "stale steer", createdAt: 1 }],
        followUp: [],
      },
    });

    const queuePromise = runtime.getMessageQueue(sessionId);
    const command = latestCommand(ws);
    expect(command.command).toMatchObject({ type: "get_queue" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: false,
      error: "bridge queue unavailable",
    });

    await expect(queuePromise).rejects.toThrow("bridge queue unavailable");
  });

  it("rejects malformed get_queue command results", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    const queuePromise = runtime.getMessageQueue(sessionId);
    const command = latestCommand(ws);

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { queue: { version: 1, steering: "bad", followUp: [] } },
    });

    await expect(queuePromise).rejects.toThrow("pi-tui did not return queue state");
  });

  it("bridges Remove and take while keeping withdrawn input out of queue state", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const remove = runtime.removeQueuedMessage(sessionId, "one");
    const removing = await waitForLatestCommand(ws);
    expect(removing.command).toEqual({ type: "remove_queued_message", itemId: "one" });
    ws.receive({
      type: "command_result",
      id: removing.id,
      success: true,
      data: { queue: { version: 1, steering: [], followUp: [] } },
    });
    expect(await remove).toMatchObject({ steering: [], followUp: [] });
    const take = runtime.takeMessageQueue(sessionId);
    const taking = await waitForLatestCommand(ws);
    expect(taking.command).toEqual({ type: "take_queue" });
    const withdrawn = {
      version: 2,
      steering: [{ id: "two", message: "edit", createdAt: 1 }],
      followUp: [],
    };
    ws.receive({
      type: "command_result",
      id: taking.id,
      success: true,
      data: { queue: { version: 2, steering: [], followUp: [] }, withdrawn },
    });
    expect(await take).toEqual(withdrawn);
  });

  it("preserves image attachment refs from a mirror take while discarding materialized base64", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const attachment = {
      type: "attachment",
      id: "photo",
      source: "upload",
      name: "photo.png",
      mimeType: "image/png",
      sizeBytes: 3,
      kind: "image",
      workspacePath: ".pi/attachments/photo.png",
    };
    const take = runtime.takeMessageQueue(sessionId);
    const taking = await waitForLatestCommand(ws);
    ws.receive({
      type: "command_result",
      id: taking.id,
      success: true,
      data: {
        queue: { version: 2, steering: [], followUp: [] },
        withdrawn: {
          version: 1,
          steering: [
            {
              id: "mirror_q_photo",
              message: "photo",
              createdAt: 1,
              images: [{ data: "aW1n", mimeType: "image/png" }],
              attachments: [attachment],
            },
          ],
          followUp: [],
        },
      },
    });
    expect(await take).toEqual({
      version: 1,
      steering: [
        {
          id: "mirror_q_photo",
          message: "photo",
          createdAt: 1,
          attachments: [attachment],
        },
      ],
      followUp: [],
    });
  });

  it("routes /reload prompts to the terminal reload command without starting a turn", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const reloadPromise = runtime.sendPrompt(sessionId, "/reload", {
      clientTurnId: "turn-reload",
      requestId: "req-reload",
      timestamp: Date.now(),
    });
    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "reload" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { reloading: true },
    });

    await expect(reloadPromise).resolves.toBeUndefined();
    expect(received.some((message) => message.type === "turn_ack")).toBe(false);
  });

  it.each([
    ["prompt", "ready"],
    ["steer", "busy"],
    ["follow_up", "busy"],
  ] as const)(
    "does not acknowledge rejected mirrored %s input and allows the same clientTurnId retry",
    async (kind, status) => {
      const { runtime } = makeRuntime();
      const { ws, sessionId } = await connectBridge(runtime);
      const session = runtime.getActiveSession(sessionId);
      if (!session) throw new Error("expected active mirror session");
      session.status = status;
      const received: ServerMessage[] = [];
      runtime.subscribe(sessionId, (message) => received.push(message));

      const opts = {
        clientTurnId: `turn-${kind}`,
        requestId: `req-${kind}-rejected`,
      };
      const rejected =
        kind === "prompt"
          ? runtime.sendPrompt(sessionId, `${kind} message`, { ...opts, timestamp: Date.now() })
          : kind === "steer"
            ? runtime.sendSteer(sessionId, `${kind} message`, opts)
            : runtime.sendFollowUp(sessionId, `${kind} message`, opts);
      const rejectedCommand = await waitForLatestCommand(ws);
      ws.receive({
        type: "command_result",
        id: rejectedCommand.id,
        success: false,
        error: `${kind} preflight rejected`,
      });

      await expect(rejected).rejects.toThrow(`${kind} preflight rejected`);
      expect(received.filter((message) => message.type === "turn_ack")).toHaveLength(0);
      expect(received.filter((message) => message.type === "queue_state")).toHaveLength(0);

      const retryOpts = {
        clientTurnId: `turn-${kind}`,
        requestId: `req-${kind}-retry`,
      };
      const retry =
        kind === "prompt"
          ? runtime.sendPrompt(sessionId, `${kind} message`, {
              ...retryOpts,
              timestamp: Date.now(),
            })
          : kind === "steer"
            ? runtime.sendSteer(sessionId, `${kind} message`, retryOpts)
            : runtime.sendFollowUp(sessionId, `${kind} message`, retryOpts);
      const retryCommand = await waitForNextCommand(ws, rejectedCommand.id);
      const queue =
        kind === "steer"
          ? {
              version: 1,
              steering: [{ id: "s-retry", message: `${kind} message`, createdAt: 1 }],
              followUp: [],
            }
          : kind === "follow_up"
            ? {
                version: 1,
                steering: [],
                followUp: [{ id: "f-retry", message: `${kind} message`, createdAt: 1 }],
              }
            : { version: 0, steering: [], followUp: [] };
      ws.receive({
        type: "command_result",
        id: retryCommand.id,
        success: true,
        data: { dispatched: true, queue },
      });

      await expect(retry).resolves.toBeUndefined();
      expect(received.filter((message) => message.type === "turn_ack")).toEqual([
        expect.objectContaining({
          requestId: `req-${kind}-retry`,
          clientTurnId: `turn-${kind}`,
          stage: "accepted",
        }),
        expect.objectContaining({
          requestId: `req-${kind}-retry`,
          clientTurnId: `turn-${kind}`,
          stage: "dispatched",
        }),
      ]);
    },
  );

  it("treats mirror command timeout as unknown and permits retrying the same ID", async () => {
    vi.useFakeTimers();
    try {
      const { runtime } = makeRuntime();
      const { ws, sessionId } = await connectBridge(runtime);
      const received: ServerMessage[] = [];
      runtime.subscribe(sessionId, (message) => received.push(message));

      const first = runtime.sendPrompt(sessionId, "timeout retry", {
        clientTurnId: "turn-timeout",
        requestId: "req-timeout",
        timestamp: Date.now(),
      });
      await Promise.resolve();
      await Promise.resolve();
      const firstCommand = latestCommand(ws);
      expect(firstCommand.command).toMatchObject({ type: "prompt" });

      const firstRejection = expect(first).rejects.toThrow("pi-tui command timed out: prompt");
      await vi.advanceTimersByTimeAsync(30_000);
      await firstRejection;
      expect(received.filter((message) => message.type === "turn_ack")).toHaveLength(0);

      const retry = runtime.sendPrompt(sessionId, "timeout retry", {
        clientTurnId: "turn-timeout",
        requestId: "req-timeout-retry",
        timestamp: Date.now(),
      });
      const retryCommand = await waitForNextCommand(ws, firstCommand.id);
      ws.receive({
        type: "command_result",
        id: retryCommand.id,
        success: true,
        data: { dispatched: true, queue: { version: 0, steering: [], followUp: [] } },
      });
      await expect(retry).resolves.toBeUndefined();
    } finally {
      vi.useRealTimers();
    }
  });

  it("treats disconnect as unknown and permits retrying the same ID after reconnect", async () => {
    const { runtime } = makeRuntime();
    const first = await connectBridge(runtime, { bridgeId: "bridge-disconnect-retry" });
    const received: ServerMessage[] = [];
    runtime.subscribe(first.sessionId, (message) => received.push(message));

    const pending = runtime.sendPrompt(first.sessionId, "disconnect retry", {
      clientTurnId: "turn-disconnect",
      requestId: "req-disconnect",
      timestamp: Date.now(),
    });
    await waitForLatestCommand(first.ws);
    first.ws.readyState = WebSocket.CLOSED;
    first.ws.emit("close", 1006, Buffer.from("network lost"));

    await expect(pending).rejects.toThrow("pi-tui disconnected");
    expect(received.filter((message) => message.type === "turn_ack")).toHaveLength(0);

    const second = await connectBridge(runtime, {
      bridgeId: "bridge-disconnect-retry",
      piSessionId: "pi-1",
      sessionFile: "/tmp/oppi-mirror-test/session.jsonl",
    });
    expect(second.sessionId).toBe(first.sessionId);

    const retry = runtime.sendPrompt(second.sessionId, "disconnect retry", {
      clientTurnId: "turn-disconnect",
      requestId: "req-disconnect-retry",
      timestamp: Date.now(),
    });
    const retryCommand = await waitForLatestCommand(second.ws);
    second.ws.receive({
      type: "command_result",
      id: retryCommand.id,
      success: true,
      data: { dispatched: true, queue: { version: 0, steering: [], followUp: [] } },
    });
    await expect(retry).resolves.toBeUndefined();
  });

  it("waits for the terminal user event before recording a mirrored prompt", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    const promptPromise = runtime.sendPrompt(sessionId, "hello from phone", {
      clientTurnId: "turn-phone",
      requestId: "req-phone",
      timestamp: Date.now(),
    });
    const command = await waitForLatestCommand(ws);
    expect(command.command).toEqual({
      type: "prompt",
      message: "hello from phone",
      requestId: "req-phone",
      clientTurnId: "turn-phone",
    });
    expect(runtime.getActiveSession(sessionId)?.messageCount).toBe(0);

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { queue: { version: 0, steering: [], followUp: [] } },
    });
    await expect(promptPromise).resolves.toBeUndefined();
    expect(runtime.getActiveSession(sessionId)?.messageCount).toBe(0);

    ws.receive({
      type: "event",
      event: {
        type: "message_end",
        message: { role: "user", content: "hello from phone" },
      },
    });
    expect(runtime.getActiveSession(sessionId)?.messageCount).toBe(1);
    expect(runtime.getActiveSession(sessionId)?.lastMessage).toBe("hello from phone");
  });

  it("does not route stale session commands after a bridge id is reused", async () => {
    const { runtime } = makeRuntime();
    const first = await connectBridge(runtime, {
      bridgeId: "bridge-reused",
      piSessionId: "pi-first",
      sessionFile: "/tmp/oppi-mirror-test/first.jsonl",
      sessionName: "First terminal session",
    });
    const second = await connectBridge(runtime, {
      bridgeId: "bridge-reused",
      piSessionId: "pi-second",
      sessionFile: "/tmp/oppi-mirror-test/second.jsonl",
      sessionName: "Second terminal session",
    });

    expect(second.sessionId).not.toBe(first.sessionId);
    expect(runtime.isSessionConnected(first.sessionId)).toBe(false);
    expect(runtime.isSessionConnected(second.sessionId)).toBe(true);

    await expect(
      runtime.sendPrompt(first.sessionId, "must not reach second terminal", {
        clientTurnId: "turn-stale",
        requestId: "req-stale",
        timestamp: Date.now(),
      }),
    ).rejects.toThrow("pi-tui is not connected");
    expect(
      second.ws.sent.some(
        (message) =>
          message.type === "command" &&
          (message.command as { message?: string } | undefined)?.message ===
            "must not reach second terminal",
      ),
    ).toBe(false);

    const promptPromise = runtime.sendPrompt(second.sessionId, "reach second terminal", {
      clientTurnId: "turn-second",
      requestId: "req-second",
      timestamp: Date.now(),
    });
    const command = await waitForLatestCommand(second.ws);
    expect(command.command).toMatchObject({
      type: "prompt",
      message: "reach second terminal",
      requestId: "req-second",
      clientTurnId: "turn-second",
    });

    second.ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { queue: { version: 0, steering: [], followUp: [] } },
    });
    await expect(promptPromise).resolves.toBeUndefined();
  });

  it("preserves returned queue state after remote abort", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "queue_state",
      queue: {
        version: 7,
        steering: [{ id: "s1", message: "do not lose this steer", createdAt: 1 }],
        followUp: [{ id: "f1", message: "do not lose this follow-up", createdAt: 2 }],
      },
    });

    const abortPromise = runtime.sendAbort(sessionId);
    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "abort" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: {
        aborted: true,
        queue: {
          version: 8,
          steering: [{ id: "s1", message: "do not lose this steer", createdAt: 1 }],
          followUp: [{ id: "f1", message: "do not lose this follow-up", createdAt: 2 }],
        },
      },
    });

    await expect(abortPromise).resolves.toBeUndefined();
    expect(received).toContainEqual({
      type: "queue_state",
      queue: {
        version: 8,
        steering: [{ id: "s1", message: "do not lose this steer", createdAt: 1 }],
        followUp: [{ id: "f1", message: "do not lose this follow-up", createdAt: 2 }],
      },
    });
  });

  it("broadcasts idle state returned by a mirrored abort command", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    ws.receive({ type: "state", state: { isIdle: false } });

    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const abortPromise = runtime.sendAbort(sessionId);
    const command = latestCommand(ws);
    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { aborted: true, queue: { version: 0, steering: [], followUp: [] } },
      state: { isIdle: true },
    });

    await expect(abortPromise).resolves.toBeUndefined();
    expect(runtime.getActiveSession(sessionId)?.status).toBe("ready");
    expect(received).toContainEqual(
      expect.objectContaining({
        type: "state",
        session: expect.objectContaining({ id: sessionId, status: "ready" }),
      }),
    );
  });

  it("settles an in-flight command once when the mirror disconnects", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const commandPromise = runtime.forwardClientCommand(
      sessionId,
      { type: "set_session_name", name: "Must not apply" },
      "req-disconnect",
    );
    const command = latestCommand(ws);

    ws.readyState = WebSocket.CLOSED;
    ws.emit("close", 1006, Buffer.from("network lost"));
    await expect(commandPromise).resolves.toBeUndefined();

    expect(runtime.isSessionConnected(sessionId)).toBe(false);
    expect(sessions.get(sessionId)).toMatchObject({
      runtime: "pi-tui",
      mirror: { status: "disconnected" },
    });
    expect(received.filter((message) => message.type === "command_result")).toEqual([
      {
        type: "command_result",
        command: "set_session_name",
        requestId: "req-disconnect",
        success: false,
        error: "pi-tui disconnected",
      },
    ]);

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { name: "Late terminal name" },
    });

    expect(sessions.get(sessionId)?.name).not.toBe("Late terminal name");
    expect(received.filter((message) => message.type === "command_result")).toHaveLength(1);
  });

  it("forwards session-only set_model without persist to pi-tui", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const commandPromise = runtime.forwardClientCommand(
      sessionId,
      {
        type: "set_model",
        provider: "anthropic",
        modelId: "claude-sonnet-4",
      },
      "req-session-model",
    );
    const command = latestCommand(ws);
    expect(command.command).toEqual({
      type: "set_model",
      provider: "anthropic",
      modelId: "claude-sonnet-4",
    });
    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { provider: "anthropic", id: "claude-sonnet-4" },
    });
    await expect(commandPromise).resolves.toBeUndefined();
  });

  it("returns the terminal's set_model rejection to an HTTP caller", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const handler = new WsMessageHandler({
      sessions: runtime as unknown as WsSessionCommands,
      ensureSessionContextWindow: (value) => value,
      getModelCatalog: () => [],
    });
    const replies: ServerMessage[] = [];

    const dispatch = handler.handleClientMessage(
      { id: sessionId, runtime: "pi-tui" } as Session,
      { type: "set_model", provider: "openai", modelId: "gpt-6.1-sol", requestId: "http-tui" },
      (message) => replies.push(message),
      { connId: "http-session-command", captureRuntimeResult: true },
    );
    await vi.waitFor(() => expect(latestCommand(ws).command).toMatchObject({ type: "set_model" }));
    ws.receive({
      type: "command_result",
      id: latestCommand(ws).id,
      success: false,
      error: "Model openai/gpt-6.1-sol not found",
    });
    await dispatch;

    expect(replies).toEqual([
      expect.objectContaining({
        type: "command_result",
        command: "set_model",
        requestId: "http-tui",
        success: false,
      }),
    ]);
  });

  it("rejects persist on set_model without forwarding it to pi-tui", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    await expect(
      runtime.forwardClientCommand(
        sessionId,
        {
          type: "set_model",
          provider: "anthropic",
          modelId: "claude-sonnet-4",
          persist: true,
        },
        "req-persist-model",
      ),
    ).resolves.toBeUndefined();

    expect(ws.sent.some((message) => message.type === "command")).toBe(false);
    expect(received).toContainEqual({
      type: "command_result",
      command: "set_model",
      requestId: "req-persist-model",
      success: false,
      error: "Mirrored Pi sessions cannot save a global default.",
    });
  });

  it("rejects persist on set_thinking_level without forwarding it to pi-tui", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    await expect(
      runtime.forwardClientCommand(
        sessionId,
        { type: "set_thinking_level", level: "high", persist: true },
        "req-persist-thinking",
      ),
    ).resolves.toBeUndefined();

    expect(ws.sent.some((message) => message.type === "command")).toBe(false);
    expect(received).toContainEqual({
      type: "command_result",
      command: "set_thinking_level",
      requestId: "req-persist-thinking",
      success: false,
      error: "Mirrored Pi sessions cannot save a global default.",
    });
  });

  it("applies forwarded metadata command results and broadcasts canonical command_result", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const commandPromise = runtime.forwardClientCommand(
      sessionId,
      { type: "set_session_name", name: "Requested Name" },
      "req-name",
    );
    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "set_session_name", name: "Requested Name" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { name: "Terminal Name" },
    });

    await expect(commandPromise).resolves.toBeUndefined();
    expect(runtime.getActiveSession(sessionId)?.name).toBe("Terminal Name");
    expect(received).toContainEqual({
      type: "command_result",
      command: "set_session_name",
      requestId: "req-name",
      success: true,
      data: { name: "Terminal Name" },
    });
    expect(received).toContainEqual(
      expect.objectContaining({
        type: "state",
        session: expect.objectContaining({ name: "Terminal Name" }),
      }),
    );
  });

  it("resets live cache comparison when mirror navigation creates a branch summary", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "event",
      event: {
        type: "message_end",
        message: {
          role: "assistant",
          provider: "anthropic",
          model: "claude-sonnet",
          timestamp: 1_000,
          stopReason: "stop",
          content: [{ type: "text", text: "cached" }],
          usage: {
            input: 1_000,
            output: 0,
            cacheRead: 69_000,
            cacheWrite: 0,
            totalTokens: 70_000,
            cost: { input: 0.012, output: 0, cacheRead: 0.069, cacheWrite: 0, total: 0.081 },
          },
        },
      },
    });

    const commandPromise = runtime.forwardClientCommand(
      sessionId,
      { type: "navigate_tree", targetId: "entry-1", summarize: true },
      "req-navigate-summary",
    );
    const command = latestCommand(ws);
    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { cancelled: false, summaryEntry: { id: "summary-1" } },
    });
    await expect(commandPromise).resolves.toBeUndefined();

    ws.receive({
      type: "event",
      event: {
        type: "message_end",
        message: {
          role: "assistant",
          provider: "anthropic",
          model: "claude-sonnet",
          timestamp: 310_700,
          stopReason: "stop",
          content: [{ type: "text", text: "new branch" }],
          usage: {
            input: 70_000,
            output: 0,
            cacheRead: 0,
            cacheWrite: 0,
            totalTokens: 70_000,
            cost: { input: 0.84, output: 0, cacheRead: 0, cacheWrite: 0, total: 0.84 },
          },
        },
      },
    });

    expect(received.some((message) => message.type === "cache_miss")).toBe(false);
  });

  it("resets live cache comparison after terminal-local summarized navigation", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    receiveCacheAssistantEvent(ws, 1_000, true);
    ws.receive({
      type: "event",
      event: { type: "session_tree", summaryEntry: { id: "summary-1" } },
    });
    receiveCacheAssistantEvent(ws, 310_700, false);

    expect(received.some((message) => message.type === "cache_miss")).toBe(false);
  });

  it("forwards supported terminal-control commands through the bridge", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const commandPromise = runtime.forwardClientCommand(
      sessionId,
      { type: "set_session_name", name: "Planning" },
      "req-rename",
    );
    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "set_session_name", name: "Planning" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { name: "Planning" },
    });

    await expect(commandPromise).resolves.toBeUndefined();
    expect(received).toContainEqual({
      type: "command_result",
      command: "set_session_name",
      requestId: "req-rename",
      success: true,
      data: { name: "Planning" },
    });
  });

  it("forwards session tree reads through the bridge", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    const commandPromise = runtime.forwardClientCommand(
      sessionId,
      { type: "get_session_tree", filterMode: "no-tools" },
      "req-tree",
    );
    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "get_session_tree", filterMode: "no-tools" });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: {
        leafId: "user-1",
        tree: [
          {
            entry: {
              id: "user-1",
              parentId: null,
              type: "message",
              timestamp: "2026-01-01T00:00:00.000Z",
              message: { role: "user", content: "Start here" },
            },
            children: [],
          },
        ],
      },
    });

    await expect(commandPromise).resolves.toBeUndefined();
    expect(received).toContainEqual({
      type: "command_result",
      command: "get_session_tree",
      requestId: "req-tree",
      success: true,
      data: {
        leafId: "user-1",
        nodes: [
          expect.objectContaining({
            id: "user-1",
            parentId: null,
            type: "message",
            depth: 0,
            isLeafPath: true,
            role: "user",
            textPreview: "Start here",
          }),
        ],
      },
    });
  });

  it("reports unsupported mirror commands through the runtime command_result contract", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    await expect(
      runtime.forwardClientCommand(sessionId, { type: "share_session" }, "req-share"),
    ).resolves.toBeUndefined();

    expect(ws.sent.filter((message) => message.type === "command")).toHaveLength(0);
    expect(received).toContainEqual({
      type: "command_result",
      command: "share_session",
      requestId: "req-share",
      success: false,
      error:
        "pi-tui runtime does not support command: share_session (sharing needs a server-owned AgentSession export path)",
    });
  });

  it("removes a queued message when the terminal starts that user message", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "queue_state",
      queue: {
        version: 2,
        steering: [{ id: "s1", message: "please steer", createdAt: 1 }],
        followUp: [],
      },
    });
    ws.receive({
      type: "event",
      event: {
        type: "message_start",
        message: { role: "user", content: "please steer" },
      },
    });

    expect(received).toContainEqual({
      type: "queue_item_started",
      kind: "steer",
      item: { id: "s1", message: "please steer", createdAt: 1 },
      queueVersion: 3,
    });
    expect(received).toContainEqual({
      type: "queue_state",
      queue: { version: 3, steering: [], followUp: [] },
    });
  });

  it("materializes workspace attachments before forwarding a prompt", async () => {
    const root = makeTempDir("oppi-mirror-attachments-");
    await writeFile(join(root, "note.txt"), "hello from attachment");
    const { runtime } = makeRuntime({ hostMount: root });
    const { ws, sessionId } = await connectBridge(runtime, {
      cwd: root,
      sessionFile: join(root, "session.jsonl"),
    });

    const promptPromise = runtime.sendPrompt(sessionId, "read this", {
      attachments: [
        {
          type: "attachment",
          id: "att-1",
          source: "workspace",
          name: "note.txt",
          mimeType: "text/plain",
          sizeBytes: 21,
          workspacePath: "note.txt",
        },
      ],
      clientTurnId: "turn-attachment",
      requestId: "req-attachment",
      timestamp: Date.now(),
    });

    const command = await waitForLatestCommand(ws);
    const forwarded = command.command as Record<string, unknown>;
    expect(forwarded).toEqual({
      type: "prompt",
      message: `read this\n\nAttached files:\n- note.txt: .pi/attachments/${sessionId}/turn-attachment/note.txt`,
      requestId: "req-attachment",
      clientTurnId: "turn-attachment",
      queueDisplay: {
        message: "read this",
        attachments: [
          {
            type: "attachment",
            id: "att-1",
            source: "workspace",
            name: "note.txt",
            mimeType: "text/plain",
            sizeBytes: 21,
            workspacePath: "note.txt",
          },
        ],
      },
    });
    await expect(
      readFile(join(root, ".pi", "attachments", sessionId, "turn-attachment", "note.txt"), "utf8"),
    ).resolves.toBe("hello from attachment");

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { queue: { version: 0, steering: [], followUp: [] } },
    });
    await expect(promptPromise).resolves.toBeUndefined();
  });

  it("materializes legacy voice audio details from mirrored tool events", async () => {
    const dataDir = makeTempDir("oppi-mirror-audio-");
    const { runtime } = makeRuntime({ dataDir });
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "event",
      event: {
        type: "tool_execution_end",
        toolCallId: "voice-tool-1",
        toolName: "voice_speak",
        result: {
          content: [{ type: "text", text: "Phone playback should work." }],
          details: {
            serverUrl: "http://127.0.0.1:7937",
            message: "Phone playback should work.",
            audio: {
              kind: "audio",
              mimeType: "audio/wav",
              base64: Buffer.from("RIFFtest-audio").toString("base64"),
              fileName: "reply.wav",
            },
          },
        },
        isError: false,
      },
    });

    const toolEnd = received.find((message) => message.type === "tool_end") as Extract<
      ServerMessage,
      { type: "tool_end" }
    >;
    expect(toolEnd?.details).toMatchObject({
      kind: "audio_presentation",
      text: "Phone playback should work.",
      message: "Phone playback should work.",
      audio: {
        kind: "audio",
        mimeType: "audio/wav",
        id: expect.stringContaining("att_voice-tool-1_"),
        storageKey: expect.stringContaining(`${sessionId}/`),
      },
    });
    expect(
      (toolEnd.details as { audio?: { base64?: string; path?: string } }).audio?.base64,
    ).toBeUndefined();
    expect(
      (toolEnd.details as { audio?: { base64?: string; path?: string } }).audio?.path,
    ).toBeUndefined();
  });

  it("forwards materialized image attachments with streaming input", async () => {
    const root = makeTempDir("oppi-mirror-image-");
    const imageBytes = Buffer.from("fake image bytes");
    await writeFile(join(root, "shot.png"), imageBytes);
    const { runtime } = makeRuntime({ hostMount: root });
    const { ws, sessionId } = await connectBridge(runtime, {
      cwd: root,
      sessionFile: join(root, "session.jsonl"),
    });
    const session = runtime.getActiveSession(sessionId);
    if (!session) throw new Error("expected active mirror session");
    session.status = "busy";

    const steerPromise = runtime.sendSteer(sessionId, "look at this", {
      attachments: [
        {
          type: "attachment",
          id: "att-image",
          source: "workspace",
          name: "shot.png",
          mimeType: "image/png",
          sizeBytes: imageBytes.length,
          workspacePath: "shot.png",
        },
      ],
      clientTurnId: "turn-image",
      requestId: "req-image",
    });

    const command = await waitForLatestCommand(ws);
    expect(command.command).toEqual({
      type: "steer",
      message: `look at this\n\nAttached files:\n- shot.png: .pi/attachments/${sessionId}/turn-image/shot.png`,
      requestId: "req-image",
      clientTurnId: "turn-image",
      images: [{ type: "image", data: imageBytes.toString("base64"), mimeType: "image/png" }],
      queueDisplay: {
        message: "look at this",
        attachments: [
          {
            type: "attachment",
            id: "att-image",
            source: "workspace",
            name: "shot.png",
            mimeType: "image/png",
            sizeBytes: imageBytes.length,
            workspacePath: "shot.png",
          },
        ],
      },
    });

    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { queue: { version: 0, steering: [], followUp: [] } },
    });
    await expect(steerPromise).resolves.toBeUndefined();
  });
});

describe("PiTuiMirrorRuntime bridge loss during a run", () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ["setInterval", "clearInterval", "Date"] });
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  /** A bridge mid-run with a phone watching, so the session's live state outlives the bridge. */
  async function runningBridge() {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime, { isIdle: false });
    const session = () => {
      const current = runtime.getActiveSession(sessionId);
      if (!current) throw new Error("expected mirrored session");
      return current;
    };
    runtime.subscribe(sessionId, () => {});
    ws.receive({ type: "event", event: { type: "agent_start" } });
    expect(session()).toMatchObject({ status: "busy", programStatus: { state: "working" } });
    return { runtime, sessions, ws, sessionId, session };
  }

  function expectInterrupted(session: Session, reason: string): void {
    expect(session).toMatchObject({
      status: "ready",
      programStatus: { state: "idle" },
      mirror: { status: "disconnected", terminal: { disconnectReason: reason } },
    });
    expect(session.currentTurnStartedAt).toBeUndefined();
  }

  it("closes a bridge that goes silent with its socket open, and settles its run", async () => {
    const { runtime, ws, sessionId, session } = await runningBridge();

    vi.advanceTimersByTime(45_000);
    expect(runtime.isSessionConnected(sessionId)).toBe(true);
    vi.advanceTimersByTime(15_000);

    expect(ws.closeCode).toBe(4000);
    expectInterrupted(session(), "silent");

    // What the old socket had buffered cannot bring the run back without a bridge behind it.
    ws.receive({ type: "heartbeat", state: { isIdle: false } });
    expectInterrupted(session(), "silent");
  });

  it("keeps a slow bridge that still sends something within 45 s", async () => {
    const { ws, session } = await runningBridge();
    const startedAt = session().currentTurnStartedAt;
    for (let beat = 0; beat < 5; beat += 1) {
      vi.advanceTimersByTime(44_000);
      ws.receive({ type: "heartbeat" });
    }
    expect(ws.readyState).toBe(WebSocket.OPEN);
    expect(session()).toMatchObject({ status: "busy", currentTurnStartedAt: startedAt });
  });

  it("keeps a living bridge after the Mac slept through its heartbeats", async () => {
    const { ws, session } = await runningBridge();
    vi.setSystemTime(Date.now() + 8 * 60 * 60_000);
    // On wake the server's overdue check runs before the bridge's next heartbeat arrives.
    vi.advanceTimersByTime(15_000);
    ws.receive({ type: "heartbeat", state: { isIdle: false } });
    vi.advanceTimersByTime(15_000);
    expect(ws.readyState).toBe(WebSocket.OPEN);
    expect(session().status).toBe("busy");
  });

  it.each([
    ["still running", false, "busy", "working"],
    ["finished meanwhile", true, "ready", "done"],
  ])(
    "settles a run whose bridge disconnects, until it returns %s",
    async (_label, isIdle, status, programState) => {
      const { runtime, ws, sessionId, session } = await runningBridge();
      ws.emit("close", 1006, Buffer.from("network lost"));
      expectInterrupted(session(), "closed");

      await connectBridge(runtime, { isIdle });
      expect(runtime.isSessionConnected(sessionId)).toBe(true);
      expect(session()).toMatchObject({ status, programStatus: { state: programState } });
      expect(session().mirror?.terminal).not.toHaveProperty("runInterrupted");
    },
  );

  it("does not leave a compaction working after its bridge disconnects", async () => {
    const { runtime, ws, session } = await runningBridge();
    ws.receive({ type: "event", event: { type: "agent_settled" }, state: { isIdle: true } });
    ws.receive({ type: "event", event: { type: "compaction_start", reason: "manual" } });
    expect(session().programStatus?.state).toBe("working");
    ws.emit("close");
    expectInterrupted(session(), "closed");

    await connectBridge(runtime, { isIdle: true });
    expect(session().programStatus?.state).toBe("idle");
  });

  it("keeps the run through a reload", async () => {
    const { ws, session } = await runningBridge();
    const startedAt = session().currentTurnStartedAt;
    ws.receive({ type: "goodbye", reason: "reload", state: { isIdle: false } });
    expect(session()).toMatchObject({ status: "busy", currentTurnStartedAt: startedAt });
  });

  it("never lets Oppi take over a session whose terminal may still run it", async () => {
    const cut = await runningBridge();
    cut.ws.emit("close");
    expect(canResumeStoppedMirrorAsOppi(cut.session(), false)).toBe(false);

    // A suspended terminal goes silent while idle, and still owns its session file.
    const idle = await runningBridge();
    idle.ws.receive({ type: "state", state: { isIdle: true } });
    vi.advanceTimersByTime(60_000);
    expect(idle.session().mirror?.status).toBe("disconnected");
    expect(canResumeStoppedMirrorAsOppi(idle.session(), false)).toBe(false);

    // A person's Stop hands either one over.
    expect(canResumeStoppedMirrorAsOppi({ ...cut.session(), status: "stopped" }, false)).toBe(true);
  });
});

describe("PiTuiMirrorRuntime extension UI bridge", () => {
  it("forwards mirrored callback widgets as extension UI notifications", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-1",
      method: "setWidget",
      widgetKey: "goal",
      widgetLines: ["Goal tick 0"],
      widgetPlacement: "belowEditor",
    });

    expect(received.at(-1)).toEqual({
      type: "extension_ui_notification",
      method: "setWidget",
      message: undefined,
      notifyType: undefined,
      statusKey: undefined,
      statusText: undefined,
      title: undefined,
      text: undefined,
      widgetKey: "goal",
      widgetLines: ["Goal tick 0"],
      widgetPlacement: "belowEditor",
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWidget",
        widgetKey: "goal",
        widgetLines: ["Goal tick 0"],
      }),
    ]);
  });

  it("forwards native surfaces from mirrored callback widgets", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-native-1",
      method: "setWidget",
      widgetKey: "subagents",
      widgetLines: ["● Agents", "  Running Review"],
      widgetPlacement: "aboveEditor",
      nativeSurface: {
        version: 1,
        id: "extension-chosen-id",
        source: "widget",
        presentation: { style: "surfacePanel", title: "Agents" },
        blocks: [
          {
            type: "activityList",
            id: "agents",
            rows: [{ id: "child-1", title: "Review", state: "running" }],
          },
        ],
      },
    });

    expect(received.at(-1)).toMatchObject({
      type: "extension_ui_notification",
      method: "setWidget",
      widgetKey: "subagents",
      widgetLines: ["● Agents", "  Running Review"],
      widgetPlacement: "aboveEditor",
      nativeSurface: {
        id: "widget:subagents",
        source: "widget",
      },
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWidget",
        widgetKey: "subagents",
        nativeSurface: expect.objectContaining({ id: "widget:subagents", source: "widget" }),
      }),
    ]);
  });

  it("drops invalid mirrored widget native surfaces while preserving line fallback", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-invalid-native",
      method: "setWidget",
      widgetKey: "subagents",
      widgetLines: ["● Agents", "  Running Review"],
      nativeSurface: {
        version: 1,
        id: "extension-chosen-id",
        source: "widget",
        presentation: { style: "inlineCard", title: "Agents" },
        blocks: [],
      },
    });

    expect(received.at(-1)).toEqual({
      type: "extension_ui_notification",
      method: "setWidget",
      message: undefined,
      notifyType: undefined,
      statusKey: undefined,
      statusText: undefined,
      title: undefined,
      text: undefined,
      widgetKey: "subagents",
      widgetLines: ["● Agents", "  Running Review"],
      widgetPlacement: undefined,
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWidget",
        widgetKey: "subagents",
        widgetLines: ["● Agents", "  Running Review"],
      }),
    ]);
    expect(runtime.getPendingUIRequestMessages(sessionId)[0]).not.toHaveProperty("nativeSurface");
  });

  it("promotes mirrored OSC-8 widget fallback links into native terminal surfaces", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-osc8-link",
      method: "setWidget",
      widgetKey: "links",
      widgetLines: ["Open \x1b]8;;oppi://session/child-1\x07child\x1b]8;;\x07 now"],
    });

    expect(received.at(-1)).toMatchObject({
      type: "extension_ui_notification",
      method: "setWidget",
      widgetKey: "links",
      widgetLines: ["Open child now"],
      nativeSurface: {
        id: "widget:links",
        source: "widget",
        blocks: [
          {
            type: "terminal",
            lines: [
              [
                { text: "Open " },
                { text: "child", link: "oppi://session/child-1" },
                { text: " now" },
              ],
            ],
          },
        ],
      },
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)[0]).toMatchObject({
      widgetLines: ["Open child now"],
      nativeSurface: expect.objectContaining({ id: "widget:links" }),
    });
  });

  it("forwards mirrored working-state requests as timeline notifications", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-working-message-1",
      method: "setWorkingMessage",
      message: "\u001b]0;title\u0007Tracing the logic · thinking\u001b[2K",
    });
    ws.receive({
      type: "extension_ui_request",
      id: "ui-working-indicator-1",
      method: "setWorkingIndicator",
      workingIndicator: { frames: ["\u001b[32m●\u001b[0m"], intervalMs: 120 },
    });

    expect(received).toContainEqual(
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWorkingMessage",
        message: "Tracing the logic · thinking",
      }),
    );
    expect(received).toContainEqual(
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWorkingIndicator",
        workingIndicator: { frames: ["●"], intervalMs: 120 },
      }),
    );
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWorkingMessage",
        message: "Tracing the logic · thinking",
      }),
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWorkingIndicator",
        workingIndicator: { frames: ["●"], intervalMs: 120 },
      }),
    ]);
  });

  it("replays mirrored clear notifications after explicit clears", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-1",
      method: "setWidget",
      widgetKey: "goal",
      widgetLines: ["Goal active"],
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toHaveLength(1);

    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-clear",
      method: "setWidget",
      widgetKey: "goal",
    });

    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWidget",
        widgetKey: "goal",
        widgetLines: undefined,
      }),
    ]);
  });

  it("clears persistent mirrored surfaces when the bridge disconnects", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-status-1",
      method: "setStatus",
      statusKey: "review",
      statusText: "running",
    });
    ws.receive({
      type: "extension_ui_request",
      id: "ui-widget-1",
      method: "setWidget",
      widgetKey: "goal",
      widgetLines: ["Goal active"],
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toHaveLength(2);

    ws.readyState = WebSocket.CLOSED;
    ws.emit("close");

    expect(received).toContainEqual(
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setStatus",
        statusKey: "review",
        statusText: undefined,
      }),
    );
    expect(received).toContainEqual(
      expect.objectContaining({
        type: "extension_ui_notification",
        method: "setWidget",
        widgetKey: "goal",
        widgetLines: undefined,
      }),
    );
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([]);
  });

  it("ingests bridge UI requests and replays pending dialogs", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-1",
      method: "select",
      title: "Choose",
      options: ["A", "B"],
      timeout: 5_000,
      timeoutAt: 123_000,
    });

    expect(received.at(-1)).toEqual({
      type: "extension_ui_request",
      id: "ui-1",
      sessionId,
      method: "select",
      title: "Choose",
      options: ["A", "B"],
      message: undefined,
      placeholder: undefined,
      prefill: undefined,
      timeout: 5_000,
      timeoutAt: 123_000,
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([received.at(-1)]);
  });

  it("routes phone UI responses back to the bridge with first-wins settlement", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-1",
      method: "input",
      title: "Name",
    });

    const handled = runtime.respondToUIRequest(sessionId, {
      type: "extension_ui_response",
      id: "ui-1",
      value: "Ada",
    });

    expect(handled).toBe(true);
    expect(ws.sent.at(-1)).toEqual({
      type: "extension_ui_response",
      id: "ui-1",
      value: "Ada",
      confirmed: undefined,
      cancelled: undefined,
    });
    expect(received.at(-1)).toEqual({
      type: "extension_ui_settled",
      id: "ui-1",
      sessionId,
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([]);
    expect(
      runtime.respondToUIRequest(sessionId, {
        type: "extension_ui_response",
        id: "ui-1",
        value: "Grace",
      }),
    ).toBe(false);
  });

  it("settles terminal-won bridge UI requests idempotently", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-1",
      method: "confirm",
      title: "Proceed?",
      message: "Terminal will answer this.",
    });
    ws.receive({ type: "extension_ui_request_settled", id: "ui-1" });
    ws.receive({ type: "extension_ui_request_settled", id: "ui-1" });

    expect(received.filter((message) => message.type === "extension_ui_settled")).toEqual([
      { type: "extension_ui_settled", id: "ui-1", sessionId },
    ]);
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([]);
    expect(
      runtime.respondToUIRequest(sessionId, {
        type: "extension_ui_response",
        id: "ui-1",
        confirmed: true,
      }),
    ).toBe(false);
  });

  it("settles pending bridge UI requests when the bridge disconnects", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ui-disconnect",
      method: "input",
      title: "Name",
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toHaveLength(1);

    ws.readyState = WebSocket.CLOSED;
    ws.emit("close");

    expect(received.filter((message) => message.type === "extension_ui_settled")).toEqual([
      { type: "extension_ui_settled", id: "ui-disconnect", sessionId },
    ]);
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([]);
    expect(
      runtime.respondToUIRequest(sessionId, {
        type: "extension_ui_response",
        id: "ui-disconnect",
        value: "Ada",
      }),
    ).toBe(false);
  });

  it("keeps ask replay separate from generic extension dialogs", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);

    ws.receive({
      type: "extension_ui_request",
      id: "ask-1",
      method: "ask",
      allowCustom: false,
      questions: [
        {
          id: "q1",
          question: "Pick one",
          options: [{ value: "a", label: "A" }],
        },
      ],
    });

    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([
      expect.objectContaining({
        type: "extension_ui_request",
        id: "ask-1",
        sessionId,
        method: "ask",
        allowCustom: false,
        questions: [expect.objectContaining({ id: "q1", question: "Pick one" })],
      }),
    ]);
  });

  it("cancels pending ask UI before mirrored abort", async () => {
    const { runtime } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ask-abort",
      method: "ask",
      questions: [
        {
          id: "q1",
          question: "Pick one",
          options: [{ value: "a", label: "A" }],
        },
      ],
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toHaveLength(1);

    const abortPromise = runtime.sendAbort(sessionId);

    expect(ws.sent).toContainEqual({
      type: "extension_ui_response",
      id: "ask-abort",
      cancelled: true,
    });
    expect(received).toContainEqual({
      type: "extension_ui_settled",
      id: "ask-abort",
      sessionId,
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([]);

    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "abort" });
    ws.receive({
      type: "command_result",
      id: command.id,
      success: true,
      data: { queue: { version: 0, steering: [], followUp: [] } },
    });

    await expect(abortPromise).resolves.toBeUndefined();
  });

  it("cancels pending ask UI before mirrored stop", async () => {
    const { runtime, sessions } = makeRuntime();
    const { ws, sessionId } = await connectBridge(runtime);
    const session = sessions.get(sessionId);
    if (!session) throw new Error("expected mirrored session");
    session.status = "busy";
    const received: ServerMessage[] = [];
    runtime.subscribe(sessionId, (message) => received.push(message));

    ws.receive({
      type: "extension_ui_request",
      id: "ask-stop",
      method: "ask",
      questions: [
        {
          id: "q1",
          question: "Pick one",
          options: [{ value: "a", label: "A" }],
        },
      ],
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toHaveLength(1);

    const stopPromise = runtime.stopSession(sessionId);

    expect(ws.sent).toContainEqual({
      type: "extension_ui_response",
      id: "ask-stop",
      cancelled: true,
    });
    expect(received).toContainEqual({
      type: "extension_ui_settled",
      id: "ask-stop",
      sessionId,
    });
    expect(runtime.getPendingUIRequestMessages(sessionId)).toEqual([]);

    const command = latestCommand(ws);
    expect(command.command).toEqual({ type: "stop" });
    ws.receive({
      type: "goodbye",
      reason: "stopped",
      state: { isIdle: true },
    });

    await expect(stopPromise).resolves.toBeUndefined();
  });
});
