import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { chmodSync, linkSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, describe, expect, it, vi } from "vitest";

import { materializeToolMediaContentBlocks } from "../src/session-attachments.js";
import {
  SessionTraceService,
  withMobileRenderSegments,
  type SessionTraceServiceDeps,
} from "../src/session-trace-service.js";
import type { LiveEntryRendererSet, TraceEvent } from "../src/trace.js";
import type { Session, Workspace } from "../src/types.js";

/**
 * One path answered with another hard-link name of its inode, as Bun's `realpath`
 * may answer for a file with a second link. Every other path resolves normally.
 */
const realpathOtherName = vi.hoisted(() => new Map<string, string>());

vi.mock("node:fs/promises", async (importOriginal) => {
  const actual = await importOriginal<typeof import("node:fs/promises")>();
  return {
    ...actual,
    realpath: (async (path: Parameters<typeof actual.realpath>[0], ...rest: unknown[]) =>
      realpathOtherName.get(String(path)) ??
      (actual.realpath as (...args: unknown[]) => Promise<string>)(
        path,
        ...rest,
      )) as typeof actual.realpath,
  };
});

function makeWorkspace(overrides: Partial<Workspace> = {}): Workspace {
  return {
    id: "ws-1",
    name: "Workspace",
    ...overrides,
  } as Workspace;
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

function writeJsonl(path: string, entries: Record<string, unknown>[]): void {
  writeFileSync(path, entries.map((entry) => JSON.stringify(entry)).join("\n") + "\n", "utf8");
}

function makeService(options: {
  dataDir: string;
  storedSession?: Session;
  liveState?: { sessionFile?: string; sessionId?: string; leafId?: string | null } | null;
  fullOutputPath?: string | null;
  workspace?: Workspace;
  workspaces?: Workspace[];
  entryRenderers?: LiveEntryRendererSet;
}): { service: SessionTraceService; deps: SessionTraceServiceDeps } {
  const deps: SessionTraceServiceDeps = {
    mobileRenderers: new MobileRendererRegistry(),
    storage: {
      getDataDir: vi.fn(() => options.dataDir),
      getSession: vi.fn(() => options.storedSession),
      getWorkspace: vi.fn(() => options.workspace),
      listWorkspaces: vi.fn(
        () => options.workspaces ?? (options.workspace ? [options.workspace] : []),
      ),
    },
    sessionRuntimes: {
      refreshSessionState: vi.fn(async () => options.liveState ?? null),
      getToolFullOutputPath: vi.fn(() => options.fullOutputPath ?? null),
      getToolPartialOutput: vi.fn(() => null),
      getEntryRenderers: vi.fn(() => options.entryRenderers),
    },
    ensureSessionContextWindow: vi.fn((session) => ({
      ...session,
      contextWindow: session.contextWindow ?? 200_000,
    })),
  };

  return { service: new SessionTraceService(deps), deps };
}

describe("SessionTraceService", () => {
  let tempDirs: string[] = [];

  afterEach(() => {
    for (const dir of tempDirs) {
      rmSync(dir, { recursive: true, force: true });
    }
    tempDirs = [];
  });

  function tempDir(prefix: string): string {
    const dir = mkdtempSync(join(tmpdir(), prefix));
    tempDirs.push(dir);
    return dir;
  }

  it.each(["ask", "choose_next"])(
    "reloads %s with current interactive facts and recorded nested calls",
    async (name) => {
      const dataDir = tempDir("oppi-interactive-history-");
      const tracePath = join(dataDir, "trace.jsonl");
      const nestedCalls = {
        calls: [
          {
            id: "child",
            name: "mcp__alpha__lookup",
            arguments: { query: "notes" },
            status: "ok",
            durationMs: 15,
          },
        ],
        complete: true,
      };
      writeJsonl(tracePath, [
        { type: "session", id: "pi-1", cwd: dataDir },
        {
          type: "message",
          id: "call",
          parentId: null,
          message: {
            role: "assistant",
            content: [
              {
                type: "toolCall",
                id: "q",
                name,
                arguments: { questions: [{ id: "q", question: "Continue?" }] },
              },
            ],
          },
        },
        {
          type: "message",
          id: "result",
          parentId: "call",
          message: {
            role: "toolResult",
            toolCallId: "q",
            toolName: name,
            content: [{ type: "text", text: "yes" }],
            details: { answers: { q: "yes" } },
            nestedCalls,
            isError: false,
          },
        },
      ]);
      const { service, deps } = makeService({
        dataDir,
        storedSession: makeSession({ piSessionFile: tracePath }),
      });
      deps.mobileRenderers.register("choose_next", {
        outputPresentation: { kind: "interactive" },
        renderCall: () => [],
        renderResult: () => [],
      });
      const loaded = await service.getSessionWithTrace({
        session: makeSession({ piSessionFile: tracePath }),
      });
      expect(
        loaded.trace
          .filter((e) => e.type === "toolCall" || e.type === "toolResult")
          .map((e) => e.outputPresentation),
      ).toEqual([{ kind: "interactive" }, { kind: "interactive" }]);
      expect(loaded.trace.filter((e) => e.type === "toolCall")).toHaveLength(1);
      expect(loaded.trace.find((e) => e.type === "toolResult")?.nestedCalls).toMatchObject(
        nestedCalls,
      );
    },
  );

  it("keeps each script call's own display and adds only the icon Oppi names none for", () => {
    const renderers = new MobileRendererRegistry();
    renderers.register("mcp__coros__activity", {
      icon: "figure.run",
      renderCall: () => [],
      renderResult: () => [],
    });
    const phone = { title: "calendar_events", group: "phone" };
    const calls = [
      { id: "s/c1", name: "mcp__phone__calendar_events", status: "error" },
      { id: "s/c2", name: "mcp__phone__calendar_events", status: "ok" },
      { id: "s/c3", name: "mcp__coros__activity", status: "ok" },
      { id: "s/c4", name: "notebook__todo", status: "ok" },
      // Its details were too large to keep: the title read from them stays, and only the
      // configured server spelling of the group is restored.
      { id: "s/c5", name: "mcp__my_srv__get_activity", status: "ok" },
    ];
    const trace: TraceEvent[] = [
      // A top-level call to the same tool that failed offline names no script call's icon.
      {
        id: "top",
        type: "toolResult",
        timestamp: "t",
        toolCallId: "top",
        toolName: "mcp__phone__calendar_events",
        details: { errorCode: "phone_offline" },
      },
      {
        id: "script",
        type: "toolResult",
        timestamp: "t",
        toolCallId: "s",
        toolName: "codemode",
        nestedCalls: {
          complete: true,
          calls: [
            { ...calls[0], display: { ...phone, icon: "iphone.slash" } },
            { ...calls[1], display: { ...phone, icon: "calendar" } },
            { ...calls[2], display: { title: "activity", group: "coros" } },
            calls[3],
            { ...calls[4], display: { title: "get-activity", group: "my_srv" } },
          ],
        },
      },
    ];
    const projected = withMobileRenderSegments(trace, renderers, false, ["my-srv"]);
    expect(projected[1]?.nestedCalls?.calls.map((call) => call.display)).toEqual([
      { ...phone, icon: "iphone.slash" },
      { ...phone, icon: "calendar" },
      { title: "activity", group: "coros", icon: "figure.run" },
      undefined,
      { title: "get-activity", group: "my-srv", icon: "puzzlepiece" },
    ]);
  });

  it.each(["read", "write", "edit", "put_file"])(
    "reloads %s with the same file facts as live projection",
    async (name) => {
      const dataDir = tempDir("oppi-file-facts-history-");
      const tracePath = join(dataDir, "trace.jsonl");
      writeJsonl(tracePath, [
        { type: "session", id: "pi-1", cwd: dataDir },
        {
          type: "message",
          id: "call",
          parentId: null,
          message: {
            role: "assistant",
            content: [
              {
                type: "toolCall",
                id: "file-1",
                name,
                arguments: {
                  path: "main.ts",
                  content: "requested",
                  edits: [{ oldText: "a", newText: "b" }],
                },
              },
            ],
          },
        },
        {
          type: "message",
          id: "result",
          parentId: "call",
          message: {
            role: "toolResult",
            toolCallId: "file-1",
            toolName: name,
            content: [{ type: "text", text: "actual" }],
            details: { diff: "-42 old\n+42 actual" },
            isError: false,
          },
        },
      ]);
      const { service, deps } = makeService({
        dataDir,
        storedSession: makeSession({ piSessionFile: tracePath }),
      });
      deps.mobileRenderers.register("put_file", {
        inputPresentation: deps.mobileRenderers.inputPresentation("write"),
        outputPresentation: deps.mobileRenderers.outputPresentation("write"),
        renderCall: () => [],
        renderResult: () => [],
      });
      const loaded = await service.getSessionWithTrace({
        session: makeSession({ piSessionFile: tracePath }),
      });
      expect(loaded.trace.find((event) => event.type === "toolCall")).toMatchObject({
        inputPresentation: deps.mobileRenderers.inputPresentation(name),
        outputPresentation: deps.mobileRenderers.outputPresentation(name),
      });
      const result = loaded.trace.find((entry) => entry.type === "toolResult");
      expect(result).toMatchObject({
        outputPresentation: deps.mobileRenderers.outputPresentation(name),
        outputAvailability: { complete: true },
      });
    },
  );

  it("loads a workspace trace after refreshing live session state", async () => {
    const dataDir = tempDir("oppi-session-trace-service-");
    const traceDir = join(dataDir, "ws-1", "sessions", "sess-1", "agent", "sessions", "--work--");
    mkdirSync(traceDir, { recursive: true });
    writeJsonl(join(traceDir, "2026-05-03T000000Z_pi-1.jsonl"), [
      { type: "session", id: "pi-1", cwd: dataDir },
      {
        type: "message",
        id: "u1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: { role: "user", content: [{ type: "text", text: "hello from stored trace" }] },
      },
    ]);
    const latestSession = makeSession({ id: "sess-1", workspaceId: "ws-1", name: "Latest" });
    const { service, deps } = makeService({ dataDir, storedSession: latestSession });

    const result = await service.getSessionWithTrace({ session: makeSession({ id: "sess-1" }) });

    expect(deps.sessionRuntimes.refreshSessionState).toHaveBeenCalledWith("sess-1");
    expect(result.session).toMatchObject({ id: "sess-1", name: "Latest", contextWindow: 200_000 });
    expect(result.trace.map((event) => [event.type, event.text])).toEqual([
      ["user", "hello from stored trace"],
    ]);
  });

  it("merges a multi-file imported session in chronological order", async () => {
    const dataDir = tempDir("oppi-session-trace-multi-");
    const first = join(dataDir, "2026-05-03T000000Z_a.jsonl");
    const second = join(dataDir, "2026-05-04T000000Z_b.jsonl");
    writeJsonl(first, [
      {
        type: "message",
        id: "u1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: { role: "user", content: [{ type: "text", text: "first file" }] },
      },
    ]);
    writeJsonl(second, [
      {
        type: "message",
        id: "u2",
        parentId: "u1",
        timestamp: "2026-05-04T00:00:01.000Z",
        message: { role: "user", content: [{ type: "text", text: "second file" }] },
      },
    ]);
    const session = makeSession({ piSessionFiles: [second, first], piSessionFile: second });
    const { service } = makeService({ dataDir, storedSession: session });

    const result = await service.getSessionWithTrace({ session });

    expect(result.trace.map((event) => event.text)).toEqual(["first file", "second file"]);
  });

  it("falls back to the live runtime trace file when stored traces are absent", async () => {
    const dataDir = tempDir("oppi-session-trace-live-");
    const liveTrace = join(dataDir, "live.jsonl");
    writeJsonl(liveTrace, [
      { type: "session", id: "pi-live", cwd: dataDir },
      {
        type: "message",
        id: "u1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: { role: "user", content: [{ type: "text", text: "hello live" }] },
      },
      {
        type: "message",
        id: "a1",
        parentId: "u1",
        timestamp: "2026-05-03T00:00:02.000Z",
        message: { role: "assistant", content: [{ type: "text", text: "hello back" }] },
      },
    ]);
    const { service } = makeService({
      dataDir,
      storedSession: makeSession({ id: "sess-1", workspaceId: "ws-1" }),
      liveState: { sessionFile: liveTrace, sessionId: "pi-live", leafId: null },
    });

    const result = await service.getSessionWithTrace({ session: makeSession({ id: "sess-1" }) });

    expect(result.trace.map((event) => [event.type, event.text])).toEqual([
      ["user", "hello live"],
      ["assistant", "hello back"],
    ]);
  });

  it("marks a live leaf stale when no trace source is available", async () => {
    const dataDir = tempDir("oppi-session-trace-missing-live-");
    const session = makeSession({ id: "sess-1", workspaceId: "ws-1" });
    const { service } = makeService({
      dataDir,
      storedSession: session,
      liveState: { sessionFile: join(dataDir, "missing.jsonl"), leafId: "live-leaf" },
    });

    const result = await service.getSessionTracePage({ session });

    expect(result?.trace).toEqual([]);
    expect(result?.page.staleCursor).toBe(true);
  });

  it("reconstructs semantic tool segments for durable trace replay", async () => {
    const dataDir = tempDir("oppi-session-trace-mobile-segments-");
    const tracePath = join(dataDir, "trace.jsonl");
    writeJsonl(tracePath, [
      {
        type: "message",
        id: "assistant-1",
        parentId: null,
        timestamp: "2026-05-03T00:00:01.000Z",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-oppi",
              name: "oppi",
              arguments: {
                args: ["session", "search", "regression", "--all"],
              },
            },
          ],
        },
      },
      {
        type: "message",
        id: "result-1",
        parentId: "assistant-1",
        timestamp: "2026-05-03T00:00:02.000Z",
        message: {
          role: "toolResult",
          toolCallId: "tc-oppi",
          toolName: "oppi",
          content: [{ type: "text", text: "inspection result" }],
          details: {
            args: ["session", "search", "regression", "--all"],
            data: { total_results: 2, results: [{}, {}] },
          },
        },
      },
    ]);
    const session = makeSession({ piSessionFile: tracePath });
    const { service } = makeService({ dataDir, storedSession: session });

    const rawResult = await service.getSessionWithTrace({ session });
    expect(rawResult.trace.every((event) => !event.callSegments && !event.resultSegments)).toBe(
      true,
    );

    const result = await service.getSessionWithTrace({
      session,
      includePresentationSegments: true,
    });
    const call = result.trace.find((event) => event.type === "toolCall");
    const toolResult = result.trace.find((event) => event.type === "toolResult");

    expect(call?.callSegments?.map((segment) => segment.text).join("")).toBe("oppi session search");
    expect(toolResult?.resultSegments?.map((segment) => segment.text).join("")).toBe("2 results");
  });

  it("shows a failed Pi bash run's exit code from the session file", async () => {
    const dataDir = tempDir("oppi-session-trace-bash-exit-");
    const tracePath = join(dataDir, "trace.jsonl");
    // What Pi's bash stores for a failed run: the code only in the text's status line.
    writeJsonl(tracePath, [
      {
        type: "message",
        id: "assistant-1",
        parentId: null,
        timestamp: "2026-05-03T00:00:01.000Z",
        message: {
          role: "assistant",
          content: [
            { type: "toolCall", id: "tc-bash", name: "bash", arguments: { command: "npm test" } },
          ],
        },
      },
      {
        type: "message",
        id: "result-1",
        parentId: "assistant-1",
        timestamp: "2026-05-03T00:00:02.000Z",
        message: {
          role: "toolResult",
          toolCallId: "tc-bash",
          toolName: "bash",
          content: [{ type: "text", text: "1 failing\n\nCommand exited with code 2" }],
          isError: true,
        },
      },
    ]);
    const session = makeSession({ piSessionFile: tracePath });
    const { service } = makeService({ dataDir, storedSession: session });

    const result = await service.getSessionWithTrace({
      session,
      includePresentationSegments: true,
    });
    const toolResult = result.trace.find((event) => event.type === "toolResult");

    expect(toolResult?.resultSegments).toEqual([{ text: "exit 2", style: "error" }]);
  });

  it("returns stored image metadata instead of truncated inline image bytes in trace pages", async () => {
    const dataDir = tempDir("oppi-session-trace-page-image-");
    const traceDir = join(dataDir, "ws-1", "sessions", "sess-1", "agent", "sessions", "--work--");
    mkdirSync(traceDir, { recursive: true });
    const imageBytes = Buffer.alloc(8_192, 0x5a);
    const imageBlock = {
      type: "image",
      data: imageBytes.toString("base64"),
      mimeType: "image/png",
    };
    materializeToolMediaContentBlocks({
      dataDir,
      sessionId: "sess-1",
      toolCallId: "tc-image",
      contents: [imageBlock],
      fallbackFileName: "screenshot.png",
    });
    writeJsonl(join(traceDir, "2026-05-03T000000Z_pi-1.jsonl"), [
      {
        type: "message",
        id: "u1",
        parentId: null,
        timestamp: "2026-05-03T00:00:00.000Z",
        message: { role: "user", content: "show me a screenshot" },
      },
      {
        type: "message",
        id: "a1",
        parentId: "u1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-image",
              name: "read",
              arguments: { path: "/tmp/screenshot.png" },
            },
          ],
        },
      },
      {
        type: "message",
        id: "r1",
        parentId: "a1",
        timestamp: "2026-05-03T00:00:02.000Z",
        message: {
          role: "toolResult",
          toolCallId: "tc-image",
          toolName: "read",
          content: [{ type: "text", text: "Read image file [image/png]" }, imageBlock],
        },
      },
    ]);
    const session = makeSession({ id: "sess-1", workspaceId: "ws-1" });
    const { service } = makeService({ dataDir, storedSession: session });

    const result = await service.getSessionTracePage({
      session,
      targetEvents: 10,
      previewBytes: 64,
    });
    const toolResult = result?.trace.find((event) => event.type === "toolResult");
    const details = toolResult?.details as
      { media?: Array<{ id?: string; kind?: string; mimeType?: string }> } | undefined;

    expect(toolResult?.output).toBe("Read image file [image/png]");
    expect(toolResult?.output).not.toContain("data:image/");
    expect(toolResult?.outputTruncated).toBeUndefined();
    expect(details?.media).toEqual([
      expect.objectContaining({
        id: expect.stringMatching(/^att_/),
        kind: "image",
        mimeType: "image/png",
      }),
    ]);
    // Opening the row fetches the text history shows, never the listed picture again.
    const traceFile = join(traceDir, "2026-05-03T000000Z_pi-1.jsonl");
    const fetched = await service.getToolOutput(
      { ...session, piSessionFile: traceFile },
      "tc-image",
    );
    expect(fetched?.output).toBe(toolResult?.output);
  });

  it("finds JSONL tool output across existing session trace files", async () => {
    const dataDir = tempDir("oppi-session-tool-output-");
    const olderTrace = join(dataDir, "older.jsonl");
    const newerTrace = join(dataDir, "newer.jsonl");
    writeJsonl(olderTrace, [
      {
        type: "message",
        id: "result-other",
        message: {
          role: "toolResult",
          toolCallId: "tc-other",
          content: [{ type: "text", text: "wrong output" }],
        },
      },
    ]);
    writeJsonl(newerTrace, [
      {
        type: "message",
        id: "result-1",
        message: {
          role: "toolResult",
          toolCallId: "tc-1",
          content: [{ type: "text", text: "complete output" }],
          isError: true,
        },
      },
    ]);
    const { service } = makeService({ dataDir });

    const result = await service.getToolOutput(
      makeSession({
        piSessionFiles: [join(dataDir, "missing.jsonl"), olderTrace],
        piSessionFile: newerTrace,
      }),
      "tc-1",
    );

    expect(result).toEqual({ toolCallId: "tc-1", output: "complete output", isError: true });
  });

  it("reads full tool output from the owning runtime path", async () => {
    const dataDir = tempDir("oppi-session-full-tool-output-");
    const outputPath = join(dataDir, "tc-1.full.txt");
    writeFileSync(outputPath, "full output text", "utf8");
    const { service, deps } = makeService({ dataDir, fullOutputPath: outputPath });

    await expect(service.getFullToolOutput("sess-1", "tc-1")).resolves.toEqual({
      toolCallId: "tc-1",
      output: "full output text",
    });
    expect(deps.sessionRuntimes.getToolFullOutputPath).toHaveBeenCalledWith("sess-1", "tc-1");
  });

  it("does not substitute truncated trace text when no Pi full-output file is available", async () => {
    const dataDir = tempDir("oppi-session-missing-full-output-");
    const tracePath = join(dataDir, "trace.jsonl");
    writeJsonl(tracePath, [
      {
        type: "message",
        id: "result",
        message: {
          role: "toolResult",
          toolCallId: "tc-1",
          content: [{ type: "text", text: "Pi preview" }],
          details: {
            truncation: { truncated: true, totalBytes: 100_000 },
            fullOutputPath: "/private/gone.log",
          },
        },
      },
    ]);
    const { service } = makeService({
      dataDir,
      storedSession: makeSession({ piSessionFile: tracePath }),
    });
    expect(await service.getFullToolOutput("sess-1", "tc-1")).toBeNull();
  });

  it("stats full tool output length without reading sidecar bytes", async () => {
    const dataDir = tempDir("oppi-session-stat-tool-output-");
    const outputPath = join(dataDir, "tc-1.full.txt");
    const sidecar = "full output text";
    writeFileSync(outputPath, sidecar, "utf8");
    const { service, deps } = makeService({ dataDir, fullOutputPath: outputPath });

    await expect(service.statFullToolOutput("sess-1", "tc-1")).resolves.toEqual({
      path: outputPath,
      size: Buffer.byteLength(sidecar, "utf8"),
    });
    expect(deps.sessionRuntimes.getToolFullOutputPath).toHaveBeenCalledWith("sess-1", "tc-1");
  });

  it("builds an overall diff from trace mutations and the current workspace file", async () => {
    const dataDir = tempDir("oppi-session-overall-diff-");
    const workspaceRoot = tempDir("oppi-session-overall-diff-workspace-");
    const tracePath = join(dataDir, "trace.jsonl");
    writeFileSync(join(workspaceRoot, "file.txt"), "hello\nnew\nbye", "utf8");
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: workspaceRoot },
      {
        type: "message",
        id: "assistant-1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-edit",
              name: "edit",
              arguments: { path: "file.txt", oldText: "old", newText: "new" },
            },
          ],
        },
      },
    ]);
    const session = makeSession({ piSessionFile: tracePath });
    const { service } = makeService({
      dataDir,
      workspace: makeWorkspace({ hostMount: workspaceRoot }),
    });

    const result = await service.getSessionOverallDiff({ session, path: "file.txt" });

    expect(result).toMatchObject({
      kind: "ok",
      diff: {
        workspaceId: "ws-1",
        path: "file.txt",
        baselineText: "",
        currentText: "hello\nnew\nbye",
        addedLines: 1,
        removedLines: 1,
        revisionCount: 1,
        cacheKey: "sess-1:file.txt:tc-edit",
      },
    });
    expect(result.kind === "ok" ? result.diff.hunks.length : 0).toBeGreaterThan(0);
    expect(
      result.kind === "ok" ? result.diff.hunks[0]?.lines.map((line) => [line.kind, line.text]) : [],
    ).toEqual(
      expect.arrayContaining([
        ["removed", "old"],
        ["added", "new"],
      ]),
    );
  });

  it("does not read home files for an empty-folder sandbox overall diff", async () => {
    const dataDir = tempDir("oppi-session-sandbox-diff-data-");
    const home = tempDir("oppi-session-sandbox-diff-home-");
    const tracePath = join(dataDir, "trace.jsonl");
    const workspace = makeWorkspace({
      name: "Sandbox Diff",
      runtime: "sandbox",
      hostMount: "~/sandbox/sandbox-diff",
    });
    const session = makeSession({ piSessionFile: tracePath, worktreeId: "main" });
    writeFileSync(join(home, "parent-only.txt"), "home bytes", "utf8");
    const mount = join(home, "sandbox", "sandbox-diff");
    mkdirSync(mount, { recursive: true });
    writeFileSync(join(mount, "inside.txt"), "mount bytes", "utf8");
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: "/workspace/sandbox-diff" },
      {
        type: "message",
        id: "assistant-1",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-edit",
              name: "edit",
              arguments: { path: "parent-only.txt", oldText: "old", newText: "home bytes" },
            },
            {
              type: "toolCall",
              id: "tc-inside",
              name: "edit",
              arguments: { path: "inside.txt", oldText: "old", newText: "mount bytes" },
            },
          ],
        },
      },
    ]);
    const { service } = makeService({ dataDir, workspace });
    const previousHome = process.env.HOME;
    try {
      process.env.HOME = home;
      const result = await service.getSessionOverallDiff({ session, path: "parent-only.txt" });
      expect(result).toEqual({ kind: "current-file-not-found" });
      expect(JSON.stringify(result)).not.toContain("home bytes");
      const inside = await service.getSessionOverallDiff({ session, path: "inside.txt" });
      expect(inside).toMatchObject({ kind: "ok", diff: { currentText: "mount bytes" } });
    } finally {
      if (previousHome === undefined) delete process.env.HOME;
      else process.env.HOME = previousHome;
    }
  });

  it("reads a hard-linked workspace file by the name the diff asked for", async () => {
    const dataDir = tempDir("oppi-session-overall-diff-hardlink-");
    const workspaceRoot = tempDir("oppi-session-overall-diff-hardlink-workspace-");
    const outsideRoot = tempDir("oppi-session-overall-diff-hardlink-outside-");
    const filePath = join(workspaceRoot, "file.txt");
    const outsideName = join(outsideRoot, "other-name.txt");
    const tracePath = join(dataDir, "trace.jsonl");
    writeFileSync(filePath, "new", "utf8");
    linkSync(filePath, outsideName);
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: workspaceRoot },
      {
        type: "message",
        id: "assistant-1",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-edit",
              name: "edit",
              arguments: { path: "file.txt", oldText: "old", newText: "new" },
            },
          ],
        },
      },
    ]);
    const { service } = makeService({
      dataDir,
      workspace: makeWorkspace({ hostMount: workspaceRoot }),
    });
    // `realpath(file.txt)` may answer with the inode's name outside the workspace.
    realpathOtherName.set(filePath, outsideName);
    try {
      const result = await service.getSessionOverallDiff({
        session: makeSession({ piSessionFile: tracePath }),
        path: "file.txt",
      });
      expect(result).toMatchObject({ kind: "ok", diff: { currentText: "new" } });
    } finally {
      realpathOtherName.delete(filePath);
    }
  });

  it("reports typed overall-diff misses for current files outside the workspace", async () => {
    const dataDir = tempDir("oppi-session-overall-diff-outside-");
    const workspaceRoot = tempDir("oppi-session-overall-diff-outside-workspace-");
    const outsideRoot = tempDir("oppi-session-overall-diff-outside-root-");
    const outsidePath = join(outsideRoot, "outside.txt");
    const tracePath = join(dataDir, "trace.jsonl");
    writeFileSync(outsidePath, "new", "utf8");
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: workspaceRoot },
      {
        type: "message",
        id: "assistant-1",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-edit",
              name: "edit",
              arguments: { path: outsidePath, oldText: "old", newText: "new" },
            },
          ],
        },
      },
    ]);
    const { service } = makeService({
      dataDir,
      workspace: makeWorkspace({ hostMount: workspaceRoot }),
    });

    await expect(
      service.getSessionOverallDiff({
        session: makeSession({ piSessionFile: tracePath }),
        path: outsidePath,
      }),
    ).resolves.toEqual({ kind: "current-file-outside-workspace" });
  });

  it("reports typed overall-diff misses for current files above the preview limit", async () => {
    const dataDir = tempDir("oppi-session-overall-diff-large-");
    const workspaceRoot = tempDir("oppi-session-overall-diff-large-workspace-");
    const tracePath = join(dataDir, "trace.jsonl");
    writeFileSync(join(workspaceRoot, "big.txt"), Buffer.alloc(10 * 1024 * 1024 + 1));
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: workspaceRoot },
      {
        type: "message",
        id: "assistant-1",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-edit",
              name: "edit",
              arguments: { path: "big.txt", oldText: "old", newText: "new" },
            },
          ],
        },
      },
    ]);
    const { service } = makeService({
      dataDir,
      workspace: makeWorkspace({ hostMount: workspaceRoot }),
    });

    await expect(
      service.getSessionOverallDiff({
        session: makeSession({ piSessionFile: tracePath }),
        path: "big.txt",
      }),
    ).resolves.toEqual({ kind: "current-file-too-large", maxSizeMegabytes: 10 });
  });

  it("reports unreadable current files separately from missing files", async () => {
    const dataDir = tempDir("oppi-session-overall-diff-unreadable-");
    const workspaceRoot = tempDir("oppi-session-overall-diff-unreadable-workspace-");
    const lockedDir = join(workspaceRoot, "locked");
    const tracePath = join(dataDir, "trace.jsonl");
    mkdirSync(lockedDir);
    writeFileSync(join(lockedDir, "secret.txt"), "new", "utf8");
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: workspaceRoot },
      {
        type: "message",
        id: "assistant-1",
        message: {
          role: "assistant",
          content: [
            {
              type: "toolCall",
              id: "tc-edit",
              name: "edit",
              arguments: { path: "locked/secret.txt", oldText: "old", newText: "new" },
            },
          ],
        },
      },
    ]);
    const { service } = makeService({
      dataDir,
      workspace: makeWorkspace({ hostMount: workspaceRoot }),
    });

    try {
      chmodSync(lockedDir, 0o000);
      await expect(
        service.getSessionOverallDiff({
          session: makeSession({ piSessionFile: tracePath }),
          path: "locked/secret.txt",
        }),
      ).resolves.toEqual({ kind: "current-file-unreadable" });
    } finally {
      chmodSync(lockedDir, 0o700);
    }
  });

  it("reports typed overall-diff misses for absent traces and files without mutations", async () => {
    const dataDir = tempDir("oppi-session-overall-diff-misses-");
    const tracePath = join(dataDir, "trace.jsonl");
    writeJsonl(tracePath, [
      { type: "session", id: "pi-1", cwd: dataDir },
      {
        type: "message",
        id: "u1",
        message: { role: "user", content: [{ type: "text", text: "hello" }] },
      },
    ]);
    const { service } = makeService({ dataDir });

    await expect(
      service.getSessionOverallDiff({ session: makeSession(), path: "file.txt" }),
    ).resolves.toEqual({ kind: "trace-not-found" });
    await expect(
      service.getSessionOverallDiff({
        session: makeSession({ piSessionFile: tracePath }),
        path: "file.txt",
      }),
    ).resolves.toEqual({ kind: "mutations-not-found" });
  });

  it("summarizes session changed files", async () => {
    const dataDir = tempDir("oppi-session-changes-");
    const { service } = makeService({ dataDir });

    expect(
      service.listSessionChanges(
        makeSession({
          changeStats: {
            mutatingToolCalls: 2,
            filesChanged: 2,
            changedFiles: ["src/App.swift", "README.md"],
            changedFilesOverflow: 1,
          },
        }),
      ),
    ).toEqual({
      workspaceId: "ws-1",
      sessionId: "sess-1",
      files: [{ path: "src/App.swift" }, { path: "README.md" }],
      changedFileCount: 2,
      changedFilesOverflow: 1,
    });
  });

  it("hides custom entries on the file-only path when no live renderer exists", async () => {
    const dataDir = tempDir("oppi-session-trace-custom-hidden-");
    const liveTrace = join(dataDir, "live.jsonl");
    const sentinel = "SECRET_SENTINEL_DO_NOT_LEAK_service";
    writeJsonl(liveTrace, [
      { type: "session", id: "pi-live", cwd: dataDir },
      {
        type: "message",
        id: "u1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: { role: "user", content: "hello" },
      },
      {
        type: "custom",
        id: "c1",
        parentId: "u1",
        timestamp: "2026-05-03T00:00:02.000Z",
        customType: "demo:card",
        data: { secret: sentinel },
      },
    ]);
    const { service, deps } = makeService({
      dataDir,
      storedSession: makeSession({ id: "sess-1", workspaceId: "ws-1" }),
      liveState: { sessionFile: liveTrace, sessionId: "pi-live" },
    });

    const result = await service.getSessionWithTrace({ session: makeSession({ id: "sess-1" }) });

    expect(deps.sessionRuntimes.getEntryRenderers).toHaveBeenCalledWith("sess-1");
    expect(result.trace.map((event) => event.id)).toEqual(["u1"]);
    expect(JSON.stringify(result)).not.toContain(sentinel);
  });

  it("projects a live registerEntryRenderer onto HTTP full, page, and outline", async () => {
    const dataDir = tempDir("oppi-session-trace-custom-live-");
    const liveTrace = join(dataDir, "live.jsonl");
    const sentinel = "SECRET_SENTINEL_DO_NOT_LEAK_service";
    writeJsonl(liveTrace, [
      { type: "session", id: "pi-live", cwd: dataDir },
      {
        type: "message",
        id: "u1",
        timestamp: "2026-05-03T00:00:01.000Z",
        message: { role: "user", content: "hello" },
      },
      {
        type: "custom",
        id: "c1",
        parentId: "u1",
        timestamp: "2026-05-03T00:00:02.000Z",
        customType: "demo:card",
        data: { secret: sentinel },
      },
    ]);
    const entryRenderers: LiveEntryRendererSet = {
      get: (customType) =>
        customType === "demo:card"
          ? () => ({ render: () => ["Live title", "Live body"] })
          : undefined,
      version: "demo:card",
    };
    const { service } = makeService({
      dataDir,
      storedSession: makeSession({ id: "sess-1", workspaceId: "ws-1" }),
      liveState: { sessionFile: liveTrace, sessionId: "pi-live" },
      entryRenderers,
    });

    const full = await service.getSessionWithTrace({ session: makeSession({ id: "sess-1" }) });
    const page = await service.getSessionTracePage({
      session: makeSession({ id: "sess-1" }),
      targetEvents: 10,
    });
    const outline = await service.getSessionTraceOutline({
      session: makeSession({ id: "sess-1" }),
    });

    expect(full.trace.find((event) => event.id === "c1")).toMatchObject({
      type: "system",
      presentation: { kind: "custom", title: "Live title", body: "Live body" },
    });
    expect(page?.trace.find((event) => event.id === "c1")?.presentation).toEqual({
      kind: "custom",
      title: "Live title",
      body: "Live body",
    });
    expect(outline.outline.entries.find((entry) => entry.id === "c1")).toMatchObject({
      kind: "custom",
      summary: "Live title",
    });
    expect(page?.page.traceVersion).toContain("demo:card");
    expect(outline.outline.traceVersion).toContain("demo:card");
    expect(JSON.stringify({ full, page, outline })).not.toContain(sentinel);
  });
});
