import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { LiveStreams, type SessionStreamOrigin } from "../src/live-streams/live-streams.js";
import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import type { ViewerSocket } from "../src/live-streams/relay.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

const FIXTURE = join(import.meta.dirname, "fixtures", "live-streams", "ffmpeg-h264-aac.flv");

const managers: SessionManager[] = [];
const streams: LiveStreams[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
let agentDir: string;

beforeEach(() => {
  agentDir = makeTempDir("oppi-durable-live-streams-agent-");
  process.env.PI_CODING_AGENT_DIR = agentDir;
});
afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  await Promise.all(streams.splice(0).map((liveStreams) => liveStreams.stop()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

/**
 * A plugin in the owner's plugin root that streams through `oppiHost().liveStreams(env)` as a
 * computer-use extension would: it publishes, says so in its running details, writes a recorded
 * FLV stream, ends the publish, and names the stream in its result. Test data, never shipped.
 */
const STREAM_PLUGIN = [
  'import { readFileSync } from "node:fs";',
  'import { obj } from "oppi/v1/schema";',
  'import { defineExtension, definePlugin, defineTool, oppiHost } from "oppi/v1";',
  "const extension = defineExtension({",
  '  name: "stream-probe",',
  '  runtimes: ["host"],',
  "  tools: [",
  "    defineTool({",
  '      name: "stream_probe",',
  '      description: "Stream a recorded clip.",',
  "      parameters: obj({}),",
  "      async execute(_args, api, context) {",
  "        const live = oppiHost().liveStreams(api.env);",
  '        if (!live) return { output: [{ type: "text", text: "no live streams" }], isError: true };',
  '        const publish = await live.publish("probe");',
  '        const details = { liveStream: { name: publish.name, label: "Probe" } };',
  "        await api.details(details, context);",
  `        publish.write(readFileSync(${JSON.stringify(FIXTURE)}));`,
  "        publish.end();",
  "        const end = await publish.ended;",
  '        return { output: [{ type: "text", text: `streamed ${publish.name}: ${end.reason}` }], details };',
  "      },",
  "    }),",
  "  ],",
  "});",
  "export default definePlugin({ extension });",
  "",
].join("\n");

class Viewer implements ViewerSocket {
  readyState = 1;
  bufferedAmount = 0;
  readonly sent: (Buffer | string)[] = [];
  send(data: Buffer | string): void {
    this.sent.push(data);
  }
  close(): void {
    this.readyState = 3;
  }
  frames(): string[] {
    return this.sent.flatMap((item) => {
      if (typeof item === "string") return [];
      const header = readMediaFrameHeader(item);
      return [header.config ? "config" : header.keyframe ? "K" : "P"];
    });
  }
}

/** A `pi.live` tool slot, as far as the app's row reads it. */
interface LiveSlot {
  callId: string;
  status: string;
  details?: { liveStream?: unknown };
}

/** What the watch plugin shares with the test: the calls it named, and the gate its tool waits on. */
interface WatchProbe {
  shown: string[];
  seen(): void;
}

/**
 * A plugin that watches other tools' work instead of doing its own, as a browser live view does:
 * a hook sees a call start and, from outside any tool, names a stream on whatever call runs then.
 * Its `slow_work` tool, the call being watched, runs until the test's client has seen the stream
 * on its row (`globalThis.__watchProbe.seen()`). Test data.
 */
const WATCH_PLUGIN = [
  'import { obj } from "oppi/v1/schema";',
  'import { ToolTask, defineExtension, definePlugin, defineTool, hook, oppiHost } from "oppi/v1";',
  "let seen;",
  "const watched = new Promise((resolve) => (seen = resolve));",
  "const probe = (globalThis.__watchProbe = { shown: [], seen: () => seen() });",
  "const extension = defineExtension({",
  '  name: "watch-probe",',
  '  runtimes: ["host"],',
  "  tools: [",
  "    defineTool({",
  '      name: "slow_work",',
  '      description: "Work someone watches.",',
  "      parameters: obj({}),",
  "      async execute() {",
  "        await watched;",
  '        return { output: [{ type: "text", text: "worked" }] };',
  "      },",
  "    }),",
  "  ],",
  "  hooks: [",
  "    hook(ToolTask, {",
  "      beforeTool(_call, api, context) {",
  "        void (async () => {",
  "          const streams = await oppiHost().sessionLiveStreams(api, context);",
  "          for (let tries = 0; tries < 200; tries++) {",
  '            const id = streams?.showOnRunningCall({ name: "watched", label: "Watched" });',
  "            if (id) {",
  "              probe.shown.push(id);",
  "              return;",
  "            }",
  "            await new Promise((resolve) => setTimeout(resolve, 10));",
  "          }",
  "        })();",
  "        return undefined;",
  "      },",
  "    }),",
  "  ],",
  "});",
  "export default definePlugin({ extension });",
  "",
].join("\n");

async function fixture(
  plugin = { name: "stream-probe", source: STREAM_PLUGIN, tool: "stream_probe" },
) {
  const root = join(agentDir, "plugins", plugin.name);
  mkdirSync(root, { recursive: true });
  writeFileSync(join(root, "package.json"), JSON.stringify({ name: plugin.name }));
  writeFileSync(join(root, "server.ts"), plugin.source);
  const dir = makeTempDir("oppi-durable-live-streams-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses([
    fauxAssistantMessage([fauxToolCall(plugin.tool, {})], { stopReason: "toolUse" }),
    fauxAssistantMessage("STREAMED"),
  ]);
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
  const workspace = storage.createWorkspace({ name: "Live streams", hostMount: dir });
  const session = storage.createSession("Live streams", "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  storage.saveSession(session);

  const started: [string, SessionStreamOrigin][] = [];
  const liveStreams = new LiveStreams({
    dataDir: dir,
    enabled: () => true,
    rtmpPort: () => 0,
    publishStarted: (stream, origin) => started.push([stream, origin]),
  });
  streams.push(liveStreams);
  const manager = new SessionManager(storage);
  managers.push(manager);
  manager.liveStreams = liveStreams;
  await manager.resumeDurableSessions();
  return { liveStreams, manager, session, started, storage, workspace };
}

describe("oppiHost().liveStreams(env)", () => {
  it("lets a plugin's tool publish into a stream it adds and name it on its tool row", async () => {
    const f = await fixture();
    await f.manager.startSession(f.session.id, f.workspace);
    const messages: ServerMessage[] = [];
    const ended = new Promise<void>((resolve) =>
      f.manager.subscribe(f.session.id, (message) => {
        messages.push(message);
        if (message.type === "tool_end") resolve();
      }),
    );
    // A device already watching the stream the tool will add, as a reopened chat would be.
    await f.liveStreams.create("probe", { kind: "owner" });
    const viewer = new Viewer();
    f.liveStreams.relay.watch("probe", viewer);

    await f.manager.sendPrompt(f.session.id, "Stream the clip");
    await ended;

    expect(viewer.frames()).toEqual(["config", "K", "P", "P", "P", "P", "K", "P", "P", "P", "P"]);
    // The owner's stream, published by the plugin from this session's call: the session started it.
    expect(f.started).toEqual([["probe", { kind: "plugin", sessionId: f.session.id }]]);
    const liveStream = { name: "probe", label: "Probe" };
    // While it runs, its row already names the stream, so the app can show it as it plays.
    expect(messages).toContainEqual(
      expect.objectContaining({ type: "tool_output", details: { liveStream } }),
    );
    const end = messages.find((message) => message.type === "tool_end");
    expect(end).toMatchObject({ tool: "stream_probe", details: { liveStream } });
    expect(end).not.toHaveProperty("isError", true);
    const history = await f.manager.runCommand(f.session.id, { type: "get_messages" });
    expect(JSON.stringify(history)).toContain("streamed probe: ended");
  });
});

describe("oppiHost().sessionLiveStreams(api, context)", () => {
  it("names a stream on the row of another tool's running call, from outside that tool", async () => {
    const f = await fixture({ name: "watch-probe", source: WATCH_PLUGIN, tool: "slow_work" });
    await f.manager.startSession(f.session.id, f.workspace);
    const messages: ServerMessage[] = [];
    const ended = new Promise<void>((resolve) =>
      f.manager.subscribe(f.session.id, (message) => {
        messages.push(message);
        if (message.type === "tool_end") resolve();
      }),
    );
    // The app's view of the conversation: its `pi.live` replica, with frames applied as the app
    // applies them (an update sends document ops, so a row's stream can come as a path op alone),
    // and what it saw, in order.
    const probe = () => (globalThis as { __watchProbe?: WatchProbe }).__watchProbe;
    let live: { tools?: LiveSlot[] } | undefined;
    const seen: string[] = [];
    let resulted!: () => void;
    const result = new Promise<void>((resolve) => (resulted = resolve));
    const session = f.storage.getSession(f.session.id)!;
    const attach = { type: "attach" } as const;
    const stop = await f.manager.durableAccess.attachConversationStream(
      session,
      await f.manager.durableAccess.conversationStreamTarget(session, attach),
      attach,
      (frame) => {
        if (frame.type === "older") return;
        const ops = frame.docs?.["pi.live"];
        if (frame.type === "snapshot") live = ops as typeof live;
        else if (ops === null) live = undefined;
        else if (ops) live = applyImmutable(live, ops as Op[]);
        const row = live?.tools?.find((slot) => slot.details?.liveStream);
        if (row && !seen.length) {
          seen.push(`${row.callId} ${row.status}: ${JSON.stringify(row.details?.liveStream)}`);
          // The app showed the stream under the running call; the call may now finish.
          probe()?.seen();
        }
        if (JSON.stringify(frame.entries ?? []).includes('"worked"')) {
          seen.push("result");
          resulted();
        }
      },
    );

    await f.manager.sendPrompt(f.session.id, "Work while I watch");
    await Promise.all([ended, result]);
    stop();

    // It names the call that was running.
    const start = messages.find((message) => message.type === "tool_start");
    expect(start).toMatchObject({ tool: "slow_work" });
    const callId = (start as { toolCallId?: string }).toolCallId!;
    expect(probe()?.shown).toEqual([callId]);
    // While the call runs, its `pi.live` slot carries the stream; its result follows.
    expect(seen).toEqual([`${callId} running: {"name":"watched","label":"Watched"}`, "result"]);
  });
});

/** A plugin whose one tool runs until the test opens `globalThis.__gate`: a long bash, say. */
const GATE_PLUGIN = [
  'import { obj } from "oppi/v1/schema";',
  'import { defineExtension, definePlugin, defineTool } from "oppi/v1";',
  "let open;",
  "globalThis.__gate = new Promise((resolve) => (open = resolve));",
  "globalThis.__open = () => open();",
  "const extension = defineExtension({",
  '  name: "gate-probe",',
  '  runtimes: ["host"],',
  "  tools: [",
  "    defineTool({",
  '      name: "long_work",',
  '      description: "Work that takes a while.",',
  "      parameters: obj({}),",
  "      async execute() {",
  "        await globalThis.__gate;",
  '        return { output: [{ type: "text", text: "done" }] };',
  "      },",
  "    }),",
  "  ],",
  "});",
  "export default definePlugin({ extension });",
  "",
].join("\n");

describe("DurableSessionAccess.durableToolRows (oppi stream show|hide)", () => {
  it("shows a stream under the running call's row until it is hidden or the call ends", async () => {
    const f = await fixture({ name: "gate-probe", source: GATE_PLUGIN, tool: "long_work" });
    await f.manager.startSession(f.session.id, f.workspace);
    const ended = new Promise<void>((resolve) =>
      f.manager.subscribe(f.session.id, (message) => {
        if (message.type === "tool_end") resolve();
      }),
    );
    const session = f.storage.getSession(f.session.id)!;
    // What a device that opens the chat now gets: the conversation's snapshot frame.
    const snapshot = async (): Promise<string> => {
      const frames: string[] = [];
      const attach = { type: "attach" } as const;
      const stop = await f.manager.durableAccess.attachConversationStream(
        session,
        await f.manager.durableAccess.conversationStreamTarget(session, attach),
        attach,
        (frame) => frames.push(JSON.stringify(frame)),
      );
      stop();
      return frames[0] ?? "";
    };
    const rows = await f.manager.durableAccess.durableToolRows(f.session.id);
    const vm = { name: "vm", label: "VM" };
    // Nothing runs yet: no row to show it under.
    expect(rows.showLiveStream(vm)).toBeUndefined();

    await f.manager.sendPrompt(f.session.id, "Work a while");
    let callId: string | undefined;
    const deadline = Date.now() + 5_000;
    while (!callId && Date.now() < deadline) {
      callId = rows.showLiveStream(vm);
      if (!callId) await new Promise((resolve) => setTimeout(resolve, 20));
    }
    expect(callId).toBeDefined();
    const shown = '"liveStream":{"name":"vm","label":"VM"}';
    expect(await snapshot()).toContain(shown);

    expect(rows.hideLiveStream("vm")).toBe(1);
    expect(await snapshot()).not.toContain(shown);
    expect(rows.hideLiveStream("vm")).toBe(0);

    // Shown again, it goes with the call: the call's end takes it off.
    expect(rows.showLiveStream(vm)).toBe(callId);
    (globalThis as { __open?: () => void }).__open?.();
    await ended;
    expect(rows.hideLiveStream("vm")).toBe(0);
    expect(rows.showLiveStream(vm)).toBeUndefined();
  });

  it("refuses a session that is not running", async () => {
    const f = await fixture({ name: "gate-probe", source: GATE_PLUGIN, tool: "long_work" });
    await expect(f.manager.durableAccess.durableToolRows(f.session.id)).rejects.toMatchObject({
      status: 409,
      message: `Session ${f.session.id} is not a running durable session`,
    });
    await expect(f.manager.durableAccess.durableToolRows("missing")).rejects.toMatchObject({
      status: 404,
    });
  });
});
