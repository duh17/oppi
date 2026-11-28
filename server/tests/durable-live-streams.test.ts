import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { LiveStreams } from "../src/live-streams/live-streams.js";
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
  'import { Extensions, defineExtension, defineFacet, defineTool, oppiHost } from "oppi/v1";',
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
  "export default defineFacet((_host, self) => self.contribute(Extensions, extension));",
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

async function fixture() {
  const root = join(agentDir, "plugins", "stream-probe");
  mkdirSync(root, { recursive: true });
  writeFileSync(join(root, "package.json"), JSON.stringify({ name: "stream-probe" }));
  writeFileSync(join(root, "server.ts"), STREAM_PLUGIN);
  const dir = makeTempDir("oppi-durable-live-streams-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses([
    fauxAssistantMessage([fauxToolCall("stream_probe", {})], { stopReason: "toolUse" }),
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

  const liveStreams = new LiveStreams({ dataDir: dir, enabled: () => true, rtmpPort: () => 0 });
  streams.push(liveStreams);
  const manager = new SessionManager(storage);
  managers.push(manager);
  manager.liveStreams = liveStreams;
  await manager.resumeDurableSessions();
  return { liveStreams, manager, session, workspace };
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
    await f.liveStreams.create("probe");
    const viewer = new Viewer();
    f.liveStreams.relay.watch("probe", viewer);

    await f.manager.sendPrompt(f.session.id, "Stream the clip");
    await ended;

    expect(viewer.frames()).toEqual(["config", "K", "P", "P", "P", "P", "K", "P", "P", "P", "P"]);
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
