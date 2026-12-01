import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
} from "@earendil-works/pi-ai/providers/faux";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import { makeTempDir } from "./harness/temp-dir.js";

/** The server's whole stop bound: the terminate grace plus Pi's runtime lifecycle timeout. */
const STOP_DEADLINE_MS = 6_000;
/** What a stop past its deadline may still take: the settle waits after it ends the calls. */
const STOP_MARGIN_MS = 2_500;

/** What the plugin and the test share: the call's command, and the gates the test holds. */
interface HangProbe {
  started: () => void;
  released: Promise<void>;
  release: () => void;
  finished: (late: { details: "saved" | "refused" }) => void;
  pgid?: number;
}

const managers: SessionManager[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
let agentDir: string;
let probe: HangProbe | undefined;

beforeEach(() => {
  agentDir = makeTempDir("oppi-durable-stop-deadline-agent-");
  process.env.PI_CODING_AGENT_DIR = agentDir;
});
afterEach(async () => {
  // A call this test left running must not outlive it: no `sleep 600`, and no call holding the
  // store's close.
  if (probe?.pgid) killGroup(probe.pgid);
  probe?.release();
  delete (globalThis as { __hangProbe?: HangProbe }).__hangProbe;
  probe = undefined;
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
}, 20_000);

/**
 * An owner plugin whose tool ignores Stop, as an image generator that waited on its own CLI did:
 * it runs `sleep 600` through its environment without passing its AbortSignal on, then waits for
 * something only the test ends. Once let go, it still tries to act: it saves running details and
 * returns a result. Test data, never shipped.
 */
const HANG_PLUGIN = [
  'import { obj } from "oppi/v1/schema";',
  'import { defineExtension, definePlugin, defineTool, oppiHost } from "oppi/v1";',
  "const extension = defineExtension({",
  '  name: "hang-probe",',
  '  runtimes: ["host"],',
  "  tools: [",
  "    defineTool({",
  '      name: "hang_probe",',
  '      description: "Runs a long command and ignores Stop.",',
  "      parameters: obj({}),",
  "      async execute(_args, api, context) {",
  "        const probe = globalThis.__hangProbe;",
  '        void api.env.exec("sleep 600", {}, {});',
  "        while (!oppiHost().execPids(api.env).length) await new Promise((r) => setTimeout(r, 5));",
  "        probe.pgid = oppiHost().execPids(api.env)[0];",
  "        probe.started();",
  "        await probe.released;",
  "        let details = 'saved';",
  "        try {",
  "          await api.details({ late: true }, context);",
  "        } catch {",
  "          details = 'refused';",
  "        }",
  "        probe.finished({ details });",
  '        return { output: [{ type: "text", text: "LATE_RESULT" }] };',
  "      },",
  "    }),",
  "  ],",
  "});",
  "export default definePlugin({ extension });",
  "",
].join("\n");

function groupAlive(pgid: number): boolean {
  try {
    process.kill(-pgid, 0);
    return true;
  } catch {
    return false;
  }
}

function killGroup(pgid: number): void {
  try {
    process.kill(-pgid, "SIGKILL");
  } catch {
    // Already gone.
  }
}

async function fixture() {
  const root = join(agentDir, "plugins", "hang-probe");
  mkdirSync(root, { recursive: true });
  writeFileSync(join(root, "package.json"), JSON.stringify({ name: "hang-probe" }));
  writeFileSync(join(root, "server.ts"), HANG_PLUGIN);
  const dir = makeTempDir("oppi-durable-stop-deadline-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses([
    fauxAssistantMessage([fauxToolCall("hang_probe", {})], { stopReason: "toolUse" }),
    fauxAssistantMessage("AFTER_STOP"),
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
  const workspace = storage.createWorkspace({ name: "Stop deadline", hostMount: dir });
  const session = storage.createSession("Stop deadline", "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  storage.saveSession(session);

  let started!: () => void;
  const running = new Promise<void>((resolve) => (started = resolve));
  let release!: () => void;
  const released = new Promise<void>((resolve) => (release = resolve));
  let finished!: (late: { details: "saved" | "refused" }) => void;
  const late = new Promise<{ details: "saved" | "refused" }>((resolve) => (finished = resolve));
  probe = { started, released, release, finished };
  (globalThis as { __hangProbe?: HangProbe }).__hangProbe = probe;

  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  await manager.startSession(session.id, workspace);
  await manager.sendPrompt(session.id, "Run the probe");
  await running;
  return { faux, storage, workspace, session, manager, release, late, probe };
}

// One test: each Stop here waits out the real 6 s deadline.
describe("a durable Stop whose tool ignores its abort", () => {
  it("stops by the deadline, kills the call's command, drops its late work, and runs again", async () => {
    const f = await fixture();
    const pgid = f.probe.pgid!;
    expect(groupAlive(pgid)).toBe(true);

    const started = Date.now();
    const stopping = f.manager.stopSession(f.session.id);
    await vi.waitFor(() => expect(f.storage.getSession(f.session.id)?.status).toBe("stopped"), {
      timeout: STOP_DEADLINE_MS + STOP_MARGIN_MS,
      interval: 50,
    });
    const elapsed = Date.now() - started;
    await stopping;
    expect(f.manager.isActive(f.session.id)).toBe(false);

    // A tool that honors its abort would have stopped long before: only the deadline ends it.
    expect(elapsed).toBeGreaterThanOrEqual(STOP_DEADLINE_MS - 100);
    expect(elapsed).toBeLessThan(STOP_DEADLINE_MS + STOP_MARGIN_MS);
    await vi.waitFor(() => expect(groupAlive(pgid)).toBe(false), { timeout: 2_000 });

    // Let go, the call saves details and returns a result: neither reaches the session.
    f.release();
    expect(await f.late).toEqual({ details: "refused" });

    // Its run ended at the stop, so the session starts idle and answers the next message.
    await f.manager.startSession(f.session.id, f.workspace);
    expect(f.manager.getActiveSession(f.session.id)?.status).toBe("ready");
    const settled = new Promise<void>((resolve) =>
      f.manager.subscribe(f.session.id, (message) => {
        if (message.type === "agent_settled") resolve();
      }),
    );
    await f.manager.sendPrompt(f.session.id, "Anything new?");
    await settled;
    const history = JSON.stringify(
      await f.manager.runCommand(f.session.id, { type: "get_messages" }),
    );
    expect(history).not.toContain("LATE_RESULT");
    expect(history).toContain("Tool hang_probe was aborted");
    expect(history).toContain("AFTER_STOP");
  }, 20_000);
});
