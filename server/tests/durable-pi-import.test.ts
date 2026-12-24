/**
 * Durable import of a Pi session file: the mapping of each Pi entry type, and the whole path on a
 * real durable-only server, through the CLI, the session routes, and the focused session stream
 * the app reads, then a new turn on the faux provider.
 */
import {
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  truncateSync,
  writeFileSync,
} from "node:fs";
import { request as httpRequest } from "node:http";
import { createConnection } from "node:net";
import { join } from "node:path";
import { randomUUID } from "node:crypto";

import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { WebSocket, type RawData } from "ws";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { Context, Message } from "@earendil-works/pi-ai";
import { fauxAssistantMessage, fauxProvider } from "@earendil-works/pi-ai/providers/faux";

import { runCli } from "../src/cli/runner.js";
import {
  CONTEXT_EDIT_ENTRY_KIND,
  MAX_PI_IMPORT_FILE_BYTES,
  PiSessionFileError,
  readPiSessionHistory,
} from "../src/durable-pi-import.js";
import { durableStoreDir } from "../src/durable-store.js";
import { CONTEXT_NOTE_ENTRY_KIND } from "../src/shared/transcript-card.js";
import { getPiSessionsRoot } from "../src/local-sessions.js";
import { Server } from "../src/server.js";
import { Storage } from "../src/storage.js";
import type { ConversationEntryView, Session } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

const T = "2026-09-01T10:00:00.000Z";
const AT = Date.parse(T);
const IMAGE = Buffer.from("a-small-png-stand-in").toString("base64");
const usage = {
  input: 10,
  output: 5,
  cacheRead: 0,
  cacheWrite: 0,
  totalTokens: 15,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
};
/** An answer as Pi records it, from the model that wrote it. */
const answer = (content: unknown[], stopReason = "stop") => ({
  role: "assistant",
  content,
  api: "oppi-demo",
  provider: "oppi-demo",
  model: "scripted-demo",
  usage,
  stopReason,
  timestamp: AT,
});
const text = (value: string) => ({ type: "text", text: value });
const askQuestions = [
  { id: "scope", question: "Also fix the tests?", options: [{ label: "Yes" }, { label: "No" }] },
];

/**
 * A Pi session (format v3) with every entry type: the current branch runs from `info` to `edit`;
 * `x1`/`x2` are a branch the user left, summarized by `bs`. `hid` is context Pi does not show.
 */
function piSessionLines(id: string, cwd: string): object[] {
  const entry = (type: string, entryId: string, parentId: string | null, fields: object) => ({
    type,
    id: entryId,
    parentId,
    timestamp: T,
    ...fields,
  });
  const message = (entryId: string, parentId: string, body: object) =>
    entry("message", entryId, parentId, { message: body });
  return [
    { type: "session", version: 3, id, timestamp: T, cwd },
    entry("session_info", "info", null, { name: "Fix the greeting" }),
    entry("model_change", "mc", "info", { provider: "oppi-demo", modelId: "scripted-demo" }),
    message("sys", "mc", {
      role: "system",
      content: "",
      sections: { preamble: "You are Pi in a terminal." },
      timestamp: AT,
    }),
    entry("thinking_level_change", "tl", "sys", { thinkingLevel: "high" }),
    message("u1", "tl", {
      role: "user",
      content: [text("Fix the greeting"), { type: "image", data: IMAGE, mimeType: "image/png" }],
      timestamp: AT,
    }),
    message(
      "a1",
      "u1",
      answer(
        [
          { type: "thinking", thinking: "The file says helo." },
          text("Editing hello.txt."),
          {
            type: "toolCall",
            id: "call-edit",
            name: "edit",
            arguments: { path: "hello.txt", oldText: "helo", newText: "hello" },
          },
        ],
        "toolUse",
      ),
    ),
    message("r1", "a1", {
      role: "toolResult",
      toolCallId: "call-edit",
      toolName: "edit",
      content: [text("Successfully replaced text in hello.txt.")],
      details: { diff: "-1 helo\n+1 hello", firstChangedLine: 1 },
      isError: false,
      timestamp: AT,
    }),
    message(
      "a2",
      "r1",
      answer(
        [{ type: "toolCall", id: "call-ask", name: "ask", arguments: { questions: askQuestions } }],
        "toolUse",
      ),
    ),
    message("r2", "a2", {
      role: "toolResult",
      toolCallId: "call-ask",
      toolName: "ask",
      content: [text('User answered: {"scope":"Yes"}')],
      details: { questions: askQuestions, answers: { scope: "Yes" }, allIgnored: false },
      isError: false,
      timestamp: AT,
    }),
    entry("custom", "cust", "r2", { customType: "my-extension", data: { count: 1 } }),
    entry("label", "lab", "cust", { targetId: "u1", label: "start" }),
    message("a3", "lab", answer([text("Done: the greeting says hello.")])),
    message("x1", "a3", { role: "user", content: "Try a rewrite instead", timestamp: AT }),
    message("x2", "x1", answer([text("Rewriting everything.")])),
    entry("branch_summary", "bs", "a3", { fromId: "x2", summary: "Tried a rewrite; dropped it." }),
    entry("custom_message", "cm", "bs", {
      customType: "style-note",
      content: "Remember the style guide",
      display: true,
    }),
    entry("custom_message", "hid", "cm", {
      customType: "my-extension",
      content: "Hidden context for the model",
      display: false,
    }),
    message("bash", "hid", {
      role: "bashExecution",
      command: "ls",
      output: "hello.txt",
      exitCode: 0,
      cancelled: false,
      truncated: false,
      timestamp: AT,
    }),
    entry("compaction", "comp", "bash", {
      summary: "Fixed the greeting in hello.txt.",
      firstKeptEntryId: "a3",
      tokensBefore: 1234,
      systemMessage: { role: "system", content: "You are Pi in a terminal.", timestamp: AT },
    }),
    message("u2", "comp", { role: "user", content: "Thanks!", timestamp: AT }),
    message("a4", "u2", answer([text("You're welcome.")])),
    entry("context_edit", "edit", "a4", {
      targetId: "cm",
      replacement: { content: "Style guide: short names" },
    }),
  ];
}

const jsonl = (lines: object[]) => `${lines.map((line) => JSON.stringify(line)).join("\n")}\n`;

function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((block) => (block.type === "text" ? [block.text] : [])).join("");
}

describe("readPiSessionHistory", () => {
  it("maps the current branch's entries to durable entries and drops the rest", () => {
    const history = readPiSessionHistory(jsonl(piSessionLines("pi-mapping", "/work")));
    const { sessionId, steps } = history;
    expect(sessionId).toBe("pi-mapping");
    expect(steps.map((step) => step.kind)).toEqual([
      "pi.user",
      "pi.assistant",
      "pi.tool-result",
      "pi.assistant",
      "pi.tool-result",
      "pi.assistant",
      CONTEXT_NOTE_ENTRY_KIND,
      CONTEXT_NOTE_ENTRY_KIND,
      CONTEXT_NOTE_ENTRY_KIND,
      CONTEXT_NOTE_ENTRY_KIND,
      "pi.compaction",
      "pi.user",
      "pi.assistant",
      CONTEXT_EDIT_ENTRY_KIND,
    ]);
    const message = (index: number) => steps[index]!.model![0]!;
    // Recorded as Pi stored it: the image, the answering model, the edit's diff, the ask answers.
    expect(message(0)).toMatchObject({
      role: "user",
      content: [text("Fix the greeting"), { type: "image", data: IMAGE, mimeType: "image/png" }],
    });
    expect(message(1)).toMatchObject({ provider: "oppi-demo", model: "scripted-demo" });
    expect(message(2)).toMatchObject({
      toolCallId: "call-edit",
      details: { diff: "-1 helo\n+1 hello" },
    });
    expect(steps[2]!.data).toEqual({ diagnostics: [] });
    expect(message(4)).toMatchObject({ toolName: "ask", details: { answers: { scope: "Yes" } } });
    // Context-only Pi messages are the text Pi sends the model, shown as classic shows them: a
    // branch summary and a visible custom message as notices, the rest not at all.
    expect(textOf(message(6))).toContain("<summary>\nTried a rewrite; dropped it.</summary>");
    expect(steps[6]!.data).toEqual({
      card: { title: "Branch context", body: "Tried a rewrite; dropped it.", at: AT },
    });
    expect(textOf(message(7))).toBe("Remember the style guide");
    expect(steps[7]!.data).toEqual({
      card: { title: "Remember the style guide", accent: "info", at: AT },
    });
    expect(textOf(message(8))).toBe("Hidden context for the model");
    expect(steps[8]!.data).toEqual({ display: false });
    expect(textOf(message(9))).toBe("Ran `ls`\n```\nhello.txt\n```");
    expect(steps[9]!.data).toEqual({ display: false });
    // The compaction keeps context from a3, the sixth step, as Pi's firstKeptEntryId says.
    expect(steps[10]).toMatchObject({ head: 5, data: { reason: "threshold" } });
    expect(textOf(message(10))).toContain(
      "<summary>\nFixed the greeting in hello.txt.\n</summary>",
    );
    // The branch's last model, which Pi would resume on.
    expect(history.model).toBe("oppi-demo/scripted-demo");
    expect(steps[13]!.edit).toEqual({
      step: 7,
      messages: [{ role: "user", content: [text("Style guide: short names")], timestamp: AT }],
    });
    // Nothing of the abandoned branch, the system prompt, or Pi's own state.
    const all = JSON.stringify(steps);
    for (const dropped of [
      "Try a rewrite instead",
      "Rewriting everything",
      "You are Pi",
      "my-extension",
    ])
      expect(all).not.toContain(dropped);
  });

  it("keeps no context before a compaction that keeps none, and reads a version 1 file in order", () => {
    const history = readPiSessionHistory(
      jsonl([
        { type: "session", id: "pi-v1", timestamp: T, cwd: "/work" },
        { type: "message", timestamp: T, message: { role: "user", content: "One", timestamp: AT } },
        { type: "message", timestamp: T, message: answer([text("Two")]) },
        { type: "compaction", timestamp: T, summary: "One and two.", firstKeptEntryIndex: 99 },
        { type: "message", timestamp: T, message: { role: "user", content: "Three" } },
      ]),
    );
    expect(history.steps.map((step) => [step.kind, step.head])).toEqual([
      ["pi.user", undefined],
      ["pi.assistant", undefined],
      ["pi.compaction", "self"],
      ["pi.user", undefined],
    ]);
    // A message without a timestamp takes its entry's.
    expect(history.steps[3]!.model![0]!.timestamp).toBe(AT);
  });

  it("skips a line that is not JSON, as Pi does, such as a last line cut short", () => {
    const lines = piSessionLines("pi-cut", "/work").slice(0, 7);
    const content = `${jsonl(lines)}{oops\n${JSON.stringify({
      type: "message",
      id: "late",
      parentId: "a1",
      timestamp: T,
      message: answer([text("Cut sh")]),
    }).slice(0, 40)}`;
    const history = readPiSessionHistory(content);
    expect(history.steps.map((step) => step.kind)).toEqual(["pi.user", "pi.assistant"]);
    expect(JSON.stringify(history.steps)).not.toContain("Cut sh");
  });

  it.each([
    {
      what: "a file without a session header",
      lines: ['{"type":"message","id":"m","message":{"role":"user","content":"hi"}}'],
      says: "not a Pi session header",
    },
    {
      what: "a message entry without a message",
      lines: [
        '{"type":"session","id":"a","cwd":"/w"}',
        '{"type":"message","id":"m","parentId":null,"message":"hi"}',
      ],
      says: "line 2: a message entry without a message",
    },
    {
      what: "a tool result without a call id",
      lines: [
        '{"type":"session","id":"a","cwd":"/w"}',
        '{"type":"message","id":"m","parentId":null,"message":{"role":"toolResult","content":[]}}',
      ],
      says: "line 2: a tool result without a call id",
    },
  ])("refuses $what", ({ lines, says }) => {
    const read = () => readPiSessionHistory(`${lines.join("\n")}\n`);
    expect(read).toThrow(PiSessionFileError);
    expect(read).toThrow(says);
  });
});

describe("durable import on a durable-only server", () => {
  const piSessionId = "11111111-2222-4333-8444-555555555555";
  let dataDir: string;
  let workspaceRoot: string;
  let fixtureDir: string;
  let fixturePath: string;
  let storage: Storage;
  let server: Server;
  let token: string;
  let workspaceId: string;
  let previousAgentDir: string | undefined;
  /** The messages of each model request the faux provider answered. */
  const requests: Message[][] = [];

  beforeAll(async () => {
    dataDir = makeTempDir("oppi-durable-pi-import-");
    workspaceRoot = realpathSync(makeTempDir("oppi-durable-pi-import-ws-"));
    previousAgentDir = process.env.PI_CODING_AGENT_DIR;
    process.env.PI_CODING_AGENT_DIR = join(dataDir, "agent");
    const models = await ModelRuntime.create({
      authPath: join(dataDir, "auth.json"),
      modelsPath: null,
      modelsStorePath: join(dataDir, "models-cache.json"),
      refreshOnCreate: false,
    });
    const faux = fauxProvider({ models: [{ id: "faux-1" }, { id: "faux-2" }] });
    faux.setResponses(
      Array.from({ length: 4 }, () => (context: Context) => {
        requests.push(context.messages);
        return fauxAssistantMessage("CONTINUED on faux");
      }),
    );
    models.registerNativeProvider(faux.provider);
    await models.setRuntimeApiKey("faux", "test-only-faux-credential");
    await models.refresh({ allowNetwork: false });
    vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
    vi.spyOn(SettingsManager, "create").mockImplementation(() =>
      SettingsManager.inMemory({
        defaultProvider: "faux",
        defaultModel: "faux-1",
        defaultThinkingLevel: "off",
        compaction: { enabled: false },
      }),
    );

    storage = new Storage(dataDir);
    token = storage.ensurePaired();
    storage.mutateConfig(() => ({
      host: "127.0.0.1",
      port: 0,
      tls: { mode: "tailscale" },
      profile: "durable-only",
      experimental: { serverDurable: false },
    }));
    workspaceId = storage.createWorkspace({ name: "Import WS", hostMount: workspaceRoot }).id;
    fixtureDir = join(getPiSessionsRoot(), "durable-pi-import");
    fixturePath = join(fixtureDir, `${piSessionId}.jsonl`);
    mkdirSync(fixtureDir, { recursive: true });
    writeFileSync(fixturePath, jsonl(piSessionLines(piSessionId, workspaceRoot)));

    const originalPath = process.env.PATH;
    process.env.PATH = dataDir;
    server = new Server(storage);
    try {
      await server.start();
    } finally {
      process.env.PATH = originalPath;
    }
  }, 60_000);

  afterAll(async () => {
    await server?.stop().catch(() => {});
    vi.restoreAllMocks();
    if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
    rmSync(fixtureDir, { recursive: true, force: true });
  }, 60_000);

  async function api<T = Record<string, unknown>>(
    method: "GET" | "POST",
    path: string,
    body?: unknown,
  ): Promise<{ status: number; body: T }> {
    const payload = body === undefined ? undefined : JSON.stringify(body);
    return new Promise((resolve, reject) => {
      const req = httpRequest(
        {
          socketPath: server.socketPath,
          method,
          path,
          headers: {
            Authorization: `Bearer ${token}`,
            ...(payload ? { "Content-Type": "application/json" } : {}),
          },
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on("data", (chunk: Buffer) => chunks.push(chunk));
          res.on("end", () =>
            resolve({
              status: res.statusCode ?? 0,
              body: JSON.parse(Buffer.concat(chunks).toString("utf8")) as T,
            }),
          );
        },
      );
      req.on("error", reject);
      req.end(payload);
    });
  }

  /** The app's focused session stream over the owner socket. */
  async function openStream(sessionId: string) {
    const frames: Array<Record<string, unknown>> = [];
    const ws = new WebSocket(
      `ws://localhost/workspaces/${workspaceId}/sessions/${sessionId}/stream`,
      {
        headers: { Authorization: `Bearer ${token}` },
        createConnection: () => createConnection(server.socketPath),
      },
    );
    ws.on("message", (data: RawData) =>
      frames.push(JSON.parse(Buffer.from(data as Buffer).toString("utf8"))),
    );
    await new Promise<void>((resolve, reject) => {
      ws.once("open", () => resolve());
      ws.once("error", reject);
    });
    const next = async (predicate: (frame: Record<string, unknown>) => boolean, from = 0) => {
      for (let tries = 0; tries < 1000; tries += 1) {
        const found = frames.slice(from).find(predicate);
        if (found) return found;
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
      throw new Error(`no frame; saw ${frames.map((frame) => frame.type).join(",")}`);
    };
    await next((frame) => frame.type === "state");
    return {
      frames,
      next,
      send: (message: object) => ws.send(JSON.stringify(message)),
      close: () => new Promise<void>((resolve) => (ws.once("close", () => resolve()), ws.close())),
    };
  }

  it("imports through the CLI as a durable copy the app reads like any durable session", async () => {
    const before = readFileSync(fixturePath);
    const imported = await runCli(
      ["session", "import", fixturePath, "--workspace", "Import WS", "--json"],
      { dataDir, captureHuman: true, cwd: workspaceRoot },
    );
    expect(imported.json).toMatchObject({ ok: true, data: { session_id: piSessionId } });
    expect(readFileSync(fixturePath).equals(before)).toBe(true);
    const session = storage.getSession(piSessionId)!;
    expect(session).toMatchObject({ name: "Fix the greeting", runtime: "oppi", status: "stopped" });
    expect(session.serverDurable).toMatchObject({ storeId: piSessionId });
    expect(session.serverDurable?.conversationId).toBeTypeOf("number");
    expect(session.piSessionFile).toBeUndefined();

    const list = await api<{ stopped?: Array<{ id: string; engine?: string }> }>(
      "GET",
      `/workspaces/${workspaceId}/sessions?status=stopped&sinceMs=0&untilMs=${Date.now() + 1}`,
    );
    expect(list.status).toBe(200);
    expect(list.body.stopped?.find((row) => row.id === piSessionId)).toMatchObject({
      engine: "durable",
    });

    // History: the trace route the app's committed timeline matches.
    const page = await api<{ trace: Array<Record<string, unknown>> }>(
      "GET",
      `/workspaces/${workspaceId}/sessions/${piSessionId}/trace-page`,
    );
    expect(page.status).toBe(200);
    const trace = page.body.trace;
    expect(trace.map((event) => event.type)).toEqual([
      "user",
      "thinking",
      "assistant",
      "toolCall",
      "toolResult",
      "toolCall",
      "toolResult",
      "assistant",
      "system",
      "system",
      "compaction",
      "user",
      "assistant",
    ]);
    expect(trace[0]).toMatchObject({ text: "Fix the greeting", media: [{ kind: "image" }] });
    expect(trace[3]).toMatchObject({ tool: "edit", args: { path: "hello.txt" } });
    expect(trace[4]).toMatchObject({
      toolCallId: "call-edit",
      details: { diff: "-1 helo\n+1 hello" },
    });
    expect(trace[6]).toMatchObject({ toolName: "ask", details: { answers: { scope: "Yes" } } });
    // The branch summary and the visible custom message are notices, as classic shows them; the
    // hidden custom message and the `!` command show nothing.
    expect(trace[8]).toMatchObject({
      presentation: { title: "Branch context", body: "Tried a rewrite; dropped it." },
    });
    expect(trace[9]).toMatchObject({ presentation: { title: "Remember the style guide" } });
    expect(JSON.stringify(trace)).not.toContain("Hidden context");

    // The conversation stream the app attaches to: the same entries, tool rows included.
    const stream = await openStream(piSessionId);
    try {
      stream.send({ type: "attach", requestId: randomUUID() });
      const snapshot = await stream.next((frame) => frame.type === "snapshot");
      // As for any compacted durable chat, the snapshot opens at the context the model sees and
      // the client pages in what the compaction summarized.
      const opened = snapshot.entries as ConversationEntryView[];
      expect(snapshot.hasOlder).toBe(true);
      stream.send({
        type: "older",
        requestId: randomUUID(),
        beforeEntryId: Math.min(...opened.map((entry) => entry.id)),
      });
      const older = await stream.next((frame) => frame.type === "older");
      const entries = [...(older.entries as ConversationEntryView[]), ...opened].sort(
        (a, b) => a.id - b.id,
      );
      expect(entries.map((entry) => entry.kind)).toEqual([
        "pi.user",
        "pi.assistant",
        "pi.tool-result",
        "pi.assistant",
        "pi.tool-result",
        "pi.assistant",
        CONTEXT_NOTE_ENTRY_KIND,
        CONTEXT_NOTE_ENTRY_KIND,
        CONTEXT_NOTE_ENTRY_KIND,
        CONTEXT_NOTE_ENTRY_KIND,
        "pi.compaction",
        "pi.user",
        "pi.assistant",
        CONTEXT_EDIT_ENTRY_KIND,
      ]);
      expect(entries[1]!.toolCalls?.["call-edit"]).toBeDefined();
      expect(entries[2]!.model?.[0]).toMatchObject({
        toolCallId: "call-edit",
        details: { diff: "-1 helo\n+1 hello" },
      });
      expect(entries[2]!.toolResult).toBeDefined();
      // Notices as cards instead of the user-role text; what Pi hides, hidden.
      expect(entries[6]).toMatchObject({ card: { title: "Branch context" } });
      expect(entries[7]).toMatchObject({ card: { title: "Remember the style guide" } });
      expect(entries[6]!.model).toBeUndefined();
      expect(entries[8]).toEqual({
        id: entries[8]!.id,
        kind: CONTEXT_NOTE_ENTRY_KIND,
        hidden: true,
      });
      expect(entries[9]).toEqual({
        id: entries[9]!.id,
        kind: CONTEXT_NOTE_ENTRY_KIND,
        hidden: true,
      });
    } finally {
      await stream.close();
    }
  }, 60_000);

  it("returns the same session for a second import and writes nothing again", async () => {
    const entriesBefore = (
      await api<{ trace: unknown[] }>(
        "GET",
        `/workspaces/${workspaceId}/sessions/${piSessionId}/trace-page`,
      )
    ).body.trace.length;
    const again = await api<{ session: Session }>("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: fixturePath,
    });
    expect(again.status).toBe(200);
    expect(again.body.session.id).toBe(piSessionId);
    const byId = await runCli(
      ["session", "import", piSessionId, "--workspace", workspaceId, "--json"],
      { dataDir, captureHuman: true, cwd: workspaceRoot },
    );
    expect(byId.json).toMatchObject({ ok: true, data: { session_id: piSessionId } });
    const after = await api<{ trace: unknown[] }>(
      "GET",
      `/workspaces/${workspaceId}/sessions/${piSessionId}/trace-page`,
    );
    expect(after.body.trace).toHaveLength(entriesBefore);
    expect(storage.listSessions().filter((row) => row.id === piSessionId)).toHaveLength(1);
  }, 30_000);

  it("resumes and continues on the session's model with the imported context", async () => {
    const resumed = await api("POST", `/workspaces/${workspaceId}/sessions/${piSessionId}/resume`);
    expect(resumed.status).toBe(200);
    const stream = await openStream(piSessionId);
    try {
      const from = stream.frames.length;
      stream.send({
        type: "prompt",
        message: "What did we change?",
        clientTurnId: randomUUID(),
        requestId: randomUUID(),
      });
      await stream.next((frame) => frame.type === "agent_end", from);
    } finally {
      await stream.close();
    }
    const seen = requests.at(-1)!;
    const said = seen.filter((message) => message.role !== "system").map(textOf);
    // From the compaction on, as Pi would send it: the summary, the kept answer, the notes with
    // the context edit applied, then the new message.
    expect(said[0]).toContain("Fixed the greeting in hello.txt.");
    expect(said).toContain("Done: the greeting says hello.");
    expect(said).toContain("Style guide: short names");
    expect(said).toContain("Hidden context for the model");
    expect(said).not.toContain("Remember the style guide");
    expect(said).not.toContain("Fix the greeting");
    expect(said.at(-1)).toBe("What did we change?");

    const trace = (
      await api<{ trace: Array<Record<string, unknown>> }>(
        "GET",
        `/workspaces/${workspaceId}/sessions/${piSessionId}/trace-page`,
      )
    ).body.trace;
    expect(trace.at(-1)).toMatchObject({ type: "assistant", text: "CONTINUED on faux" });
    expect(storage.getSession(piSessionId)?.model).toBe("faux/faux-1");
  }, 60_000);

  it("refuses a malformed file before creating a session", async () => {
    const badPath = join(fixtureDir, "bad.jsonl");
    writeFileSync(
      badPath,
      jsonl([
        { type: "session", version: 3, id: "bad-import", timestamp: T, cwd: workspaceRoot },
        {
          type: "message",
          id: "m",
          parentId: null,
          timestamp: T,
          message: { role: "toolResult", content: [] },
        },
      ]),
    );
    const before = storage.listSessions().length;
    const refused = await api<{ error: string }>("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: badPath,
    });
    expect(refused.status).toBe(400);
    expect(refused.body.error).toBe(
      "Invalid session file: line 2: a tool result without a call id or content blocks",
    );
    expect(storage.listSessions()).toHaveLength(before);

    const classic = await api<{ error: string }>("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: fixturePath,
      engine: "classic",
    });
    expect(classic.status).toBe(409);
    expect(classic.body.error).toContain("classic engine is off");
  }, 30_000);
  /** A short Pi session whose answer came from `provider/model`, written as `<id>.jsonl`. */
  function writeShortSession(id: string, provider = "oppi-demo", model = "scripted-demo"): string {
    const path = join(fixtureDir, `${id}.jsonl`);
    writeFileSync(
      path,
      jsonl([
        { type: "session", version: 3, id, timestamp: T, cwd: workspaceRoot },
        {
          type: "message",
          id: "u",
          parentId: null,
          timestamp: T,
          message: { role: "user", content: "Say hello", timestamp: AT },
        },
        {
          type: "message",
          id: "a",
          parentId: "u",
          timestamp: T,
          message: { ...answer([text("Hello")]), provider, model },
        },
      ]),
    );
    return path;
  }

  it("keeps the branch's last model while its provider is signed in, else the default", async () => {
    const signedIn = randomUUID();
    await api("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: writeShortSession(signedIn, "faux", "faux-2"),
    });
    expect(storage.getSession(signedIn)?.model).toBe("faux/faux-2");

    const signedOut = randomUUID();
    await api("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: writeShortSession(signedOut),
    });
    expect(storage.getSession(signedOut)?.model).toBe("faux/faux-1");
  }, 30_000);

  it("deletes the session and its store when the import fails", async () => {
    const id = randomUUID();
    const failed = await api<{ error: string }>("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: writeShortSession(id),
      // Required, and its provider is not signed in: the durable start refuses it.
      model: "oppi-demo/scripted-demo",
    });
    expect(failed.status).toBe(409);
    expect(storage.getSession(id)).toBeUndefined();
    expect(existsSync(durableStoreDir(dataDir, id))).toBe(false);
  }, 30_000);

  it("refuses a file over the size limit before creating a session", async () => {
    const id = randomUUID();
    const path = writeShortSession(id);
    truncateSync(path, MAX_PI_IMPORT_FILE_BYTES + 1);
    const refused = await api<{ error: string }>("POST", `/workspaces/${workspaceId}/sessions`, {
      piSessionFile: path,
    });
    expect(refused.status).toBe(413);
    expect(refused.body.error).toContain("up to 64 MB");
    expect(storage.getSession(id)).toBeUndefined();
  }, 30_000);
});
