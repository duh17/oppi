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
import { LiveStreams } from "../../server/src/live-streams/live-streams.ts";
import { SessionManager } from "../../server/src/sessions.ts";
import { Storage } from "../../server/src/storage.ts";
import type { ServerMessage } from "../../server/src/types.ts";
import { TestBlender } from "./test-blender.ts";

// The plugin as the server loads it, in two durable Sessions of a throwaway server, each with a
// stand-in Blender of its own.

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

/** Test data: a tool that is Blender work by the configuration, and names its session's port. */
const PROBE_PLUGIN = `
import { int, obj } from "oppi/v1/schema";
import { defineExtension, definePlugin, defineTool } from "oppi/v1";
const extension = defineExtension({
  name: "live-blender-probe",
  runtimes: ["host"],
  tools: [
    defineTool({
      name: "work_in_blender",
      description: "Work in Blender.",
      parameters: obj({ port: int() }),
      structuredOutputSchema: obj({ port: int() }),
      async execute({ port }) {
        // Long enough for the stream to start and be named on the row.
        await new Promise((resolve) => setTimeout(resolve, 1_000));
        return { output: [{ type: "text", text: "worked" }], structuredOutput: { port } };
      },
    }),
  ],
});
export default definePlugin({ extension });
`;

it("shows each Session its own Blender, though every Session's conversation id is the same", async () => {
  const launch = async () => {
    const blender = await TestBlender.launch();
    cleanups.push(() => blender.close());
    return blender;
  };
  const [configured, first, second] = [await launch(), await launch(), await launch()];
  const agentDir = tempDir("live-blender-agent-");
  process.env.PI_CODING_AGENT_DIR = agentDir;
  const probe = join(agentDir, "plugins", "live-blender-probe");
  mkdirSync(probe, { recursive: true });
  writeFileSync(join(probe, "package.json"), JSON.stringify({ name: "live-blender-probe" }));
  writeFileSync(join(probe, "server.ts"), PROBE_PLUGIN);
  symlinkSync(import.meta.dirname, join(agentDir, "plugins", "live-blender"));
  writeFileSync(
    join(agentDir, "live-blender.json"),
    JSON.stringify({ port: configured.port, tools: ["work_in_blender"] }),
  );

  const dir = tempDir("live-blender-server-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  // Each turn: one tool call with the port its prompt names, then the answer.
  const reply = (context: { messages: { role: string; content?: unknown }[] }) => {
    const last = context.messages.at(-1);
    if (last?.role === "toolResult") return fauxAssistantMessage("done");
    const port = Number(/port (\d+)/.exec(JSON.stringify(last))?.[1]);
    return fauxAssistantMessage([fauxToolCall("work_in_blender", { port })], {
      stopReason: "toolUse",
    });
  };
  faux.setResponses(Array.from({ length: 8 }, () => reply as never));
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
  const workspace = storage.createWorkspace({ name: "Live Blender", hostMount: dir });
  const newSession = (name: string) => {
    const session = storage.createSession(name, "faux/faux-1");
    // A store of its own, as every top-level Session has: both conversations get the same id.
    session.serverDurable = { storeId: session.id };
    session.workspaceId = workspace.id;
    storage.saveSession(session);
    return session;
  };
  const one = newSession("One");
  const two = newSession("Two");
  const liveStreams = new LiveStreams({ dataDir: dir, enabled: () => true, rtmpPort: () => 0 });
  cleanups.push(() => liveStreams.stop());
  const manager = new SessionManager(storage);
  cleanups.push(() => manager.close());
  manager.liveStreams = liveStreams;
  await manager.resumeDurableSessions();
  await manager.startSession(one.id, workspace);
  await manager.startSession(two.id, workspace);

  /** Runs one turn, and resolves with the stream its call's stored result keeps. */
  const turn = async (id: string, blender: TestBlender): Promise<unknown> => {
    let details: unknown;
    let stop = (): void => {};
    const ended = new Promise<void>((resolve) => {
      stop = manager.subscribe(id, (message: ServerMessage) => {
        if (message.type === "tool_end") details = message.details;
        if (message.type === "agent_end") resolve();
      });
    });
    await manager.sendPrompt(id, `Work in Blender on port ${blender.port}`);
    await ended;
    stop();
    return (details as { liveStream?: { name: string } } | undefined)?.liveStream?.name;
  };

  // Each session's first call names its port; from the next on it shows that Blender.
  expect(await turn(one.id, first)).toBeUndefined();
  expect(await turn(two.id, second)).toBeUndefined();
  expect(first.commands).toEqual([]);
  expect(await turn(one.id, first)).toBe(`blender-${first.port}`);
  expect(await turn(two.id, second)).toBe(`blender-${second.port}`);
});
