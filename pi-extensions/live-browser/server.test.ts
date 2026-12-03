import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it, vi } from "vitest";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import {
  LiveStreams,
  type SessionStreamOrigin,
} from "../../server/src/live-streams/live-streams.ts";
import { SessionManager } from "../../server/src/sessions.ts";
import { Storage } from "../../server/src/storage.ts";
import type { ServerMessage } from "../../server/src/types.ts";
import { TestBrowser } from "./test-browser.ts";

// The plugin as the server loads it, in two durable Sessions of a throwaway server, watching a
// throwaway headless Chromium.

const cleanups: (() => Promise<unknown> | unknown)[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

function tempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

interface Gates {
  /** Lets `drive_browser` go on to navigate. */
  drive(): void;
  /** Lets `plain_work` end. */
  finish(): void;
}

/**
 * Test data: `drive_browser` is browser work by the configuration; it opens a tab, then waits
 * for the test before it navigates there. `plain_work` is any other call: it waits for the test.
 */
const PROBE_PLUGIN = (socketUrl: string) => `
import { obj } from "oppi/v1/schema";
import { defineExtension, definePlugin, defineTool } from "oppi/v1";
let drive, finish;
const driving = new Promise((resolve) => (drive = resolve));
const finished = new Promise((resolve) => (finish = resolve));
globalThis.__liveBrowserGates = { drive: () => drive(), finish: () => finish() };
async function cdp() {
  const ws = new WebSocket(${JSON.stringify(socketUrl)});
  await new Promise((resolve, reject) => {
    ws.addEventListener("open", resolve);
    ws.addEventListener("error", reject);
  });
  let id = 0;
  const pending = new Map();
  ws.addEventListener("message", (event) => {
    const message = JSON.parse(String(event.data));
    pending.get(message.id)?.(message.result);
  });
  const send = (method, params = {}, sessionId) =>
    new Promise((resolve) => {
      pending.set(++id, resolve);
      ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    });
  return { send, close: () => ws.close() };
}
const page = (text) => "data:text/html," + encodeURIComponent("<h1>" + text + "</h1>");
const extension = defineExtension({
  name: "live-browser-probe",
  runtimes: ["host"],
  tools: [
    defineTool({
      name: "drive_browser",
      description: "Work in the browser.",
      parameters: obj({}),
      async execute() {
        const browser = await cdp();
        const { targetId } = await browser.send("Target.createTarget", { url: page("start") });
        await driving;
        const { sessionId } = await browser.send("Target.attachToTarget", { targetId, flatten: true });
        for (const step of ["one", "two"]) {
          await browser.send("Page.navigate", { url: page(step) }, sessionId);
          await new Promise((resolve) => setTimeout(resolve, 300));
        }
        browser.close();
        return { output: [{ type: "text", text: "drove" }] };
      },
    }),
    defineTool({
      name: "plain_work",
      description: "Work that is not in the browser.",
      parameters: obj({}),
      async execute() {
        await finished;
        return { output: [{ type: "text", text: "worked" }] };
      },
    }),
  ],
});
export default definePlugin({ extension });
`;

it("shows the browser only in the Session that works in it, though every Session's conversation id is the same", async () => {
  const browser = await TestBrowser.launch();
  cleanups.push(() => browser.close());
  const agentDir = tempDir("live-browser-agent-");
  process.env.PI_CODING_AGENT_DIR = agentDir;
  const probe = join(agentDir, "plugins", "live-browser-probe");
  mkdirSync(probe, { recursive: true });
  writeFileSync(join(probe, "package.json"), JSON.stringify({ name: "live-browser-probe" }));
  writeFileSync(join(probe, "server.ts"), PROBE_PLUGIN(browser.socketUrl));
  symlinkSync(import.meta.dirname, join(agentDir, "plugins", "live-browser"));
  writeFileSync(
    join(agentDir, "live-browser.json"),
    JSON.stringify({
      endpoints: [browser.endpoint],
      tools: ["drive_browser"],
      commands: [],
      agentBrowser: false,
    }),
  );

  const dir = tempDir("live-browser-server-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  // Each Session's model: its one tool call, then its answer.
  const reply = (context: { messages: { role: string; content?: unknown }[] }) => {
    const prompt = JSON.stringify(context.messages.find((message) => message.role === "user"));
    const answered = context.messages.some((message) => message.role === "toolResult");
    if (answered) return fauxAssistantMessage("done");
    const tool = prompt.includes("browser") ? "drive_browser" : "plain_work";
    return fauxAssistantMessage([fauxToolCall(tool, {})], { stopReason: "toolUse" });
  };
  faux.setResponses(Array.from({ length: 4 }, () => reply as never));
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
  const storage = new Storage(dir);
  storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
  const workspace = storage.createWorkspace({ name: "Live browser", hostMount: dir });
  const newSession = (name: string) => {
    const session = storage.createSession(name, "faux/faux-1");
    // A store of its own, as every top-level Session has: both conversations get the same id.
    session.serverDurable = { storeId: session.id };
    session.workspaceId = workspace.id;
    storage.saveSession(session);
    return session;
  };
  const browsing = newSession("Browsing");
  const plain = newSession("Plain");
  const started: [string, SessionStreamOrigin][] = [];
  const liveStreams = new LiveStreams({
    dataDir: dir,
    enabled: () => true,
    rtmpPort: () => 0,
    publishStarted: (stream, origin) => started.push([stream, origin]),
  });
  cleanups.push(() => liveStreams.stop());
  const manager = new SessionManager(storage);
  cleanups.push(() => manager.close());
  manager.liveStreams = liveStreams;
  await manager.resumeDurableSessions();
  await manager.startSession(browsing.id, workspace);
  await manager.startSession(plain.id, workspace);

  const ends = new Map<string, ServerMessage & { type: "tool_end" }>();
  const on = (id: string, type: ServerMessage["type"]) =>
    new Promise<void>((resolve) =>
      manager.subscribe(id, (message) => {
        if (message.type === "tool_end") ends.set(message.tool, message);
        if (message.type === type) resolve();
      }),
    );
  const gates = () => (globalThis as { __liveBrowserGates?: Gates }).__liveBrowserGates!;
  const chatSnapshot = async (id: string): Promise<string> => {
    const session = storage.getSession(id)!;
    const attach = { type: "attach" } as const;
    const frames: string[] = [];
    const stop = await manager.durableAccess.attachConversationStream(
      session,
      await manager.durableAccess.conversationStreamTarget(session, attach),
      attach,
      (frame) => frames.push(JSON.stringify(frame)),
    );
    stop();
    return frames[0] ?? "";
  };

  // The browsing Session's call runs, then the plain one's starts: the newest call is not in
  // the browser.
  const browsingStarted = on(browsing.id, "tool_start");
  const browsingEnded = on(browsing.id, "agent_end");
  await manager.sendPrompt(browsing.id, "Work in the browser");
  await browsingStarted;
  const plainStarted = on(plain.id, "tool_start");
  const plainEnded = on(plain.id, "agent_end");
  await manager.sendPrompt(plain.id, "Count the files");
  await plainStarted;

  gates().drive();
  await browsingEnded;
  // What a device that opens the plain chat now gets: no stream on its running row.
  expect(await chatSnapshot(plain.id)).not.toContain('"liveStream"');
  gates().finish();
  await plainEnded;

  const stream = { name: "browser", label: "Browser" };
  expect(ends.get("plain_work")).toMatchObject({ tool: "plain_work" });
  expect(ends.get("plain_work")).not.toHaveProperty("details.liveStream");
  expect(ends.get("drive_browser")?.details).toMatchObject({ liveStream: stream });
  expect(started).toEqual([["browser", { kind: "plugin", sessionId: browsing.id }]]);
});
