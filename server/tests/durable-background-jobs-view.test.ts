import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { Message } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseFactory,
} from "@earendil-works/pi-ai/providers/faux";
import type { ConversationId, Harness } from "@earendil-works/pi-durable";
import { SessionHost } from "../src/durable-harness.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import { announceViewListings, CHAT_INDEX_ID, serveViewSessions } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import type { ServerConfig, ServerMessage, Session } from "../src/types.js";
import { serveDeviceHostToPlugins } from "../src/invite.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { screensClient, type FakeScreensSocket } from "./harness/screens-client.js";

// The jobs view of a durable chat, driven as the app drives it: the chat's index for the pill,
// the view's page in the drawer, and its Stop and Clear Finished. The jobs are real processes on
// this machine, and so is a process the chat did not start.

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

type Row = Record<string, unknown> & {
  id: string;
  kind: string;
  title?: string;
  status?: { text: string; tone?: string };
  detail?: Row[];
  action?: { id: string };
  url?: string;
};
type Page = { sections: { id: string; collapsed?: boolean; rows: Row[] }[] };

/** The chat's pills as `title · status`. */
function pills(page: unknown): string[] {
  return ((page as Page | undefined)?.sections[0]?.rows ?? []).map((row) =>
    [row.title, row.status?.text].filter(Boolean).join(" · "),
  );
}

function section(page: unknown, id: string) {
  return (page as Page | undefined)?.sections.find((candidate) => candidate.id === id);
}

function row(page: unknown, id: string): Row | undefined {
  return (page as Page | undefined)?.sections.flatMap((s) => s.rows).find((r) => r.id === id);
}

function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("");
}

/** The model calls the tool a prompt names as JSON; anything else (a job's result) it notes. */
const callsPromptedTool: FauxResponseFactory = (transcript) => {
  const last = transcript.messages.findLast((message) => message.role !== "system")!;
  if (last.role === "toolResult") return fauxAssistantMessage("DONE");
  const text = textOf(last);
  if (!text.startsWith("{")) return fauxAssistantMessage("NOTED");
  const { tool, args } = JSON.parse(text) as { tool: string; args: object };
  return fauxAssistantMessage([fauxToolCall(tool, args)], { stopReason: "toolUse" });
};

/** A running process, as `ps` reads it: its pid, its parent's pid, and its whole command line. */
type LiveProcess = { pid: number; ppid: number; command: string };

/**
 * The processes under this test process now. A job is spawned detached, so it stays a descendant of
 * the test that started it; a job another run left behind was handed to `launchd`, and is nobody's
 * descendant here, so it is not one of these and says nothing about this run.
 */
function ownProcesses(): LiveProcess[] {
  // Parents only: two short numbers per process, so the whole machine stays a small read; whole
  // command lines on a busy host run past one buffer, and only this tree's are needed.
  const table = spawnSync("ps", ["-A", "-o", "pid=", "-o", "ppid="], { encoding: "utf8" });
  if (table.status !== 0) throw new Error(`ps -A failed: ${table.stderr}`);
  const parents = new Map<number, number>();
  for (const line of table.stdout.split("\n")) {
    const [, pid, ppid] = /^\s*(\d+)\s+(\d+)$/u.exec(line) ?? [];
    if (pid !== undefined) parents.set(Number(pid), Number(ppid));
  }
  const children = new Map<number, number[]>();
  for (const [pid, ppid] of parents) children.set(ppid, [...(children.get(ppid) ?? []), pid]);
  // Walked down from this test process: `own` grows as it is walked, each process's children join it.
  const own = [process.pid];
  for (const pid of own) own.push(...(children.get(pid) ?? []));
  // The scan itself is a child of this process and ended with it.
  const mine = own.slice(1).filter((pid) => pid !== table.pid);
  if (mine.length === 0) return [];
  // Only this tree's command lines; `ps -p` leaves out a pid that ended since the table above.
  const shown = spawnSync("ps", ["-ww", "-o", "pid=", "-o", "command=", "-p", mine.join(",")], {
    encoding: "utf8",
  });
  if (shown.status !== 0) return [];
  return shown.stdout.split("\n").flatMap((line) => {
    const [, pid, command] = /^\s*(\d+)\s+(.*)$/u.exec(line) ?? [];
    if (pid === undefined) return [];
    return [{ pid: Number(pid), ppid: parents.get(Number(pid))!, command: command! }];
  });
}

/** The pid of the one of this test's own processes whose whole command line matches, once it runs. */
async function pidOf(command: RegExp): Promise<number> {
  let pid = 0;
  await vi.waitFor(() => {
    const found = ownProcesses().filter((row) => command.test(row.command));
    expect(found.map((row) => row.pid)).toHaveLength(1);
    pid = found[0]!.pid;
  });
  return pid;
}

/**
 * A process whose command line is `command`'s, which no run owns any more: what a run killed before
 * its cleanup leaves behind, and never this run's to find, stop, or wait for. Its shell ends at once
 * and `launchd` takes the process, so it is no descendant of this test.
 */
async function strayProcess(command: string): Promise<number> {
  // The redirect keeps the stray from holding the pipe open past its shell, which would leave the
  // pid unread.
  const shell = spawn("/bin/sh", ["-c", `${command} >/dev/null 2>&1 & echo $!`], {
    stdio: ["ignore", "pipe", "ignore"],
  });
  let said = "";
  shell.stdout.on("data", (chunk: Buffer) => (said += chunk.toString()));
  // The shell ends at once and `launchd` takes the process as it does, so by its end the stray is
  // nobody's child.
  await new Promise((resolve) => shell.once("close", resolve));
  const pid = Number(/^(\d+)\n/u.exec(said)?.[1] ?? Number.NaN);
  strays.push(pid);
  expect(pid).toBeGreaterThan(0);
  return pid;
}

/** Ends `pid`: a process that is gone already is nothing to do. */
function end(pid: number): void {
  try {
    process.kill(pid, "SIGKILL");
  } catch {
    // It ended first.
  }
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function freePort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address() as { port: number };
  await new Promise((resolve) => server.close(resolve));
  return port;
}

const managers: SessionManager[] = [];
const sockets: FakeScreensSocket[] = [];
const children: ChildProcess[] = [];
/** The strays these tests made: not this process's own, so they are ended by pid. */
const strays: number[] = [];
const previous = { agentDir: process.env.PI_CODING_AGENT_DIR, path: process.env.PATH };
/** Each `ps` the server runs, one line of arguments each: a shim ahead of the real one. */
let psLog: string;

beforeEach(() => {
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-jobs-view-agent-");
  const bin = makeTempDir("oppi-jobs-view-bin-");
  psLog = join(bin, "ps.log");
  writeFileSync(join(bin, "ps"), `#!/bin/sh\necho "$*" >> '${psLog}'\nexec /bin/ps "$@"\n`);
  chmodSync(join(bin, "ps"), 0o755);
  process.env.PATH = `${bin}:${previous.path}`;
});
afterEach(async () => {
  for (const ws of sockets.splice(0)) ws.terminate();
  for (const child of children.splice(0)) child.kill("SIGKILL");
  for (const pid of strays.splice(0)) end(pid);
  serveViewSessions(undefined);
  serveDeviceHostToPlugins(undefined);
  announceViewListings(undefined);
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  process.env.PATH = previous.path;
  if (previous.agentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previous.agentDir;
});

/** The process samples the server took: `ps` calls that read start times. */
function samples(): number {
  if (!existsSync(psLog)) return 0;
  return readFileSync(psLog, "utf8")
    .split("\n")
    .filter((line) => line.includes("lstart=")).length;
}

async function fixture() {
  const dir = makeTempDir("oppi-jobs-view-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses(Array.from({ length: 40 }, () => callsPromptedTool));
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
  const opening = vi.spyOn(SessionHost.prototype, "open");
  const storage = new Storage(dir);
  storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
  const workspace = storage.createWorkspace({ name: "Jobs", hostMount: dir });
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  serveViewSessions(manager.viewSessions());
  const screens = new ScreensStreamMux({
    views: () => manager.pluginViews(),
    features: () => SERVER_FEATURE_DEFAULTS,
    workspaceExists: () => true,
  });
  announceViewListings(() => screens.featuresChanged());
  await manager.setPluginEnabled("background-jobs", true);

  /** A durable chat in the workspace, started: its own session and its own store. */
  const chat = async (name: string) => {
    const session = storage.createSession(name, "faux/faux-1");
    session.serverDurable = { storeId: session.id };
    session.workspaceId = workspace.id;
    storage.saveSession(session);
    await manager.startSession(session.id, workspace);
    const harness = async (): Promise<Harness> => {
      const index = opening.mock.contexts.findLastIndex((host) => host.storeId === session.id);
      return (await opening.mock.results[index]!.value).harness;
    };
    const conversation = async () =>
      (await (
        await harness()
      ).conversation(
        storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId,
        context,
      ))!;
    return {
      session,
      /** One turn whose model calls `tool` with `args`. */
      async call(tool: string, args: object): Promise<void> {
        const ended = new Promise<void>((resolve) => {
          const unsubscribe = manager.subscribe(session.id, (message: ServerMessage) => {
            if (message.type !== "agent_end") return;
            unsubscribe();
            resolve();
          });
        });
        await manager.sendPrompt(session.id, JSON.stringify({ tool, args }));
        await ended;
      },
      /** What the model has read so far: prompts, tool results and job reports. */
      async transcript(): Promise<string> {
        const page = await (await conversation()).entries({}, 500, undefined, context);
        return page.items
          .flatMap((entry) => entry.model ?? [])
          .map((message) => textOf(message as Message))
          .join("\n");
      },
    };
  };
  return {
    ...(await chat("Jobs")),
    chat,
    app() {
      const client = screensClient(screens);
      sockets.push(client.ws);
      return client;
    },
  };
}

function watch(
  app: ReturnType<ReturnType<Awaited<ReturnType<typeof fixture>>["app"]>>,
  id: string,
  entry: string,
  session: Session,
) {
  app.send({ type: "watch", watch: id, entry, scope: `session:${session.id}`, page: "list", v: 1 });
}

describe("the jobs view", () => {
  it("shows each job as one row with its processes' usage and ports, stops it, and clears what finished", async () => {
    const f = await fixture();
    // This server's devices reach it at the host its invite names.
    serveDeviceHostToPlugins(() => ({ publicUrl: "https://jobs.example.test" }) as ServerConfig);
    // The server listens on one port for this machine alone, and on one for every device.
    const local = await freePort();
    const wide = await freePort();
    const ports = [local, wide].sort((a, b) => a - b);
    // A process on this machine the chat did not start.
    const outsider = spawn("sleep", ["300"], { stdio: "ignore" });
    children.push(outsider);
    // A command line only this run can match: a copy of this test running beside it carries another.
    const sleeperCommand = `sleep 301.${process.pid}`;

    await f.call("background_job", { action: "start", command: sleeperCommand });
    await f.call("background_job", {
      action: "start",
      command: `node -e "const h = require('http'); h.createServer((q, s) => s.end('ok')).listen(${local}, '127.0.0.1'); h.createServer((q, s) => s.end('ok')).listen(${wide}, '0.0.0.0')"`,
    });
    await f.call("background_job", { action: "start", command: "echo boom; exit 1" });

    const app = f.app();
    watch(app, "i1", CHAT_INDEX_ID, f.session);
    // Two jobs run, and one failed that nobody has looked at yet.
    await vi.waitFor(
      () => expect(pills(app.replica("i1"))).toEqual(["Jobs · 2 running · 1 failed"]),
      {
        timeout: 15_000,
      },
    );
    expect(row(app.replica("i1"), "background-jobs")?.status?.tone).toBe("danger");

    // The pill alone samples no processes.
    await new Promise((resolve) => setTimeout(resolve, 2_500));
    expect(samples()).toBe(0);

    watch(app, "w1", "background-jobs", f.session);
    // On screen, each running job shows its folder, CPU, memory and, for the server, its port.
    await vi.waitFor(
      () => {
        const page = app.replica("w1");
        expect(row(page, "bash-1")?.status?.text).toMatch(
          /^Running · \S+ · \d+\.\d% · [\d.]+ [KMG]B$/u,
        );
        expect(row(page, "bash-2")?.status?.text).toMatch(
          new RegExp(`· :${ports[0]} :${ports[1]}$`, "u"),
        );
      },
      { timeout: 15_000 },
    );
    expect(samples()).toBeGreaterThan(0);
    const page = app.replica("w1");
    const server = row(page, "bash-2")!;
    // A job is one row, its whole command: its detail is its output, its ports and its full
    // output, never a row per process.
    expect(row(page, "bash-1")!.detail!.map((detail) => detail.id)).toEqual([
      "bash-1.tail",
      "bash-1.output",
    ]);
    expect(server.detail!.map((detail) => detail.id)).toEqual([
      "bash-2.tail",
      `bash-2.port${ports[0]}`,
      `bash-2.port${ports[1]}`,
      "bash-2.output",
    ]);
    // The port every device reaches opens at this server's host, never the device's localhost;
    // the one bound to loopback says so, with nothing to open.
    expect(server.detail!.filter((detail) => detail.id.includes(".port"))).toEqual(
      expect.arrayContaining([
        {
          kind: "button",
          id: `bash-2.port${wide}`,
          title: `Open jobs.example.test:${wide}`,
          url: `http://jobs.example.test:${wide}`,
        },
        {
          kind: "text",
          id: `bash-2.port${local}`,
          text: `Port ${local} \u00b7 localhost only`,
          style: "footnote",
        },
      ]),
    );
    expect(JSON.stringify(page)).not.toContain("localhost:");
    expect(server.detail!.find((detail) => detail.title === "Full output")).toMatchObject({
      link: `oppi://read?session=${f.session.id}&url=proc%3A%2F%2Fbash-2`,
    });
    // What failed is on screen now: the pill stops counting it.
    expect(section(page, "finished")).toMatchObject({ collapsed: true });
    expect(row(page, "bash-3")?.status).toMatchObject({
      text: expect.stringMatching(/^exit 1 · \d+s$/u),
      tone: "danger",
    });
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual(["Jobs · 2 running"]));

    // Stop: SIGTERM to the sleep, which ends; the model hears the job was cancelled.
    const sleeper = await pidOf(new RegExp(`^${sleeperCommand}$`, "u"));
    expect(alive(sleeper)).toBe(true);
    let seen = app.ws.sent.length;
    app.send({ type: "act", watch: "w1", call: "c1", action: "stop", row: "bash-1" });
    expect(await app.frame("result", seen)).toEqual({ type: "result", call: "c1", ok: true });
    await vi.waitFor(() => expect(alive(sleeper)).toBe(false));
    await vi.waitFor(
      () => expect(row(app.replica("w1"), "bash-1")?.status?.text).toMatch(/^stopped · /u),
      {
        timeout: 10_000,
      },
    );
    await vi.waitFor(
      async () => expect(await f.transcript()).toContain("Background job bash-1 was cancelled."),
      {
        timeout: 10_000,
      },
    );

    // Stop on the server: its whole tree ends, the server's listening process with it.
    const serverPid = await pidOf(new RegExp(`^node -e .*listen\\(${wide}.*`, "u"));
    seen = app.ws.sent.length;
    app.send({ type: "act", watch: "w1", call: "c2", action: "stop", row: "bash-2" });
    expect(await app.frame("result", seen)).toEqual({ type: "result", call: "c2", ok: true });
    await vi.waitFor(() => expect(alive(serverPid)).toBe(false));
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual(["Jobs · 3 finished"]), {
      timeout: 10_000,
    });
    expect(section(app.replica("w1"), "running")).toBeUndefined();
    expect(alive(outsider.pid!)).toBe(true);

    // Off screen, the sampling stops.
    app.send({ type: "unwatch", watch: "w1" });
    await new Promise((resolve) => setTimeout(resolve, 500));
    const after = samples();
    await new Promise((resolve) => setTimeout(resolve, 2_500));
    expect(samples()).toBe(after);

    // Clear Finished: nothing is left to show, so the pill goes.
    watch(app, "w2", "background-jobs", f.session);
    await vi.waitFor(() =>
      expect(section(app.replica("w2"), "finished")?.rows.at(-1)).toMatchObject({
        kind: "button",
        action: "clear",
      }),
    );
    seen = app.ws.sent.length;
    app.send({ type: "act", watch: "w2", call: "c3", action: "clear" });
    expect(await app.frame("result", seen)).toEqual({ type: "result", call: "c3", ok: true });
    await vi.waitFor(() => expect(pills(app.replica("i1"))).toEqual([]));
  }, 60_000);

  it("keeps two chats' jobs apart: each stops only its own process, though their tasks share ids", async () => {
    const a = await fixture();
    const b = await a.chat("Other jobs");
    // Command lines only this run can match: another run's leftover, and a copy of this test running
    // beside it, carry other numbers.
    const commandA = `sleep 311.${process.pid}`;
    const commandB = `sleep 312.${process.pid}`;
    // A process another run left behind, with the same command line as A's job: it is neither this
    // run's to find, to stop, nor to wait for.
    const stray = await strayProcess(commandA);
    // Each chat's store numbers its own tasks: the two jobs' runners share a task id.
    await Promise.all([
      a.call("background_job", { action: "start", command: commandA }),
      b.call("background_job", { action: "start", command: commandB }),
    ]);
    const app = a.app();
    watch(app, "wa", "background-jobs", a.session);
    watch(app, "wb", "background-jobs", b.session);
    // Each page has sampled its own job, which Stop checks against.
    await vi.waitFor(
      () => {
        for (const id of ["wa", "wb"])
          expect(row(app.replica(id), "bash-1")?.status?.text).toMatch(/ · \d+\.\d% · /u);
      },
      { timeout: 15_000 },
    );
    const pidA = await pidOf(new RegExp(`^${commandA}$`, "u"));
    const pidB = await pidOf(new RegExp(`^${commandB}$`, "u"));
    expect(alive(pidA) && alive(pidB)).toBe(true);

    // Stop in chat A ends A's process and leaves B's running.
    const seen = app.ws.sent.length;
    app.send({ type: "act", watch: "wa", call: "c1", action: "stop", row: "bash-1" });
    expect(await app.frame("result", seen)).toEqual({ type: "result", call: "c1", ok: true });
    await vi.waitFor(() => expect(alive(pidA)).toBe(false));
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    expect(alive(pidB)).toBe(true);
    expect(row(app.replica("wb"), "bash-1")?.status?.text).toMatch(/^Running/u);
    // Neither Stop touched the leftover, whatever its command line says.
    expect(alive(stray)).toBe(true);
    process.kill(pidB, "SIGKILL");
  }, 60_000);
});
