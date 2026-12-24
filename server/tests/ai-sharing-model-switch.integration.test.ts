/**
 * Which provider gets a person's words when the session's model is switched around their send, on
 * both engines of a running server. Two stub providers record what reaches them; `gate`s hold a
 * switch or an answer, so every order here is chosen, not raced.
 *
 * A send is checked against the model of its moment, and what waits or runs goes on with whatever
 * model the session has then. So the switch itself is checked: an app's carries `sharing`, and one
 * to a provider the device has not allowed is refused. A switch without it is not checked.
 */
import { generateKeyPairSync } from "node:crypto";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server as HttpServer, type ServerResponse } from "node:http";
import { request as httpsRequest } from "node:https";
import type { AddressInfo } from "node:net";
import { join } from "node:path";

import { AgentSession } from "@earendil-works/pi-coding-agent";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { DurableBackend } from "../src/durable-backend.js";
import { DurableModels } from "../src/durable-models.js";
import { SdkBackend } from "../src/sdk-backend.js";
import { Server } from "../src/server.js";
import type { AiSharing, ServerMessage } from "../src/shared/types/protocol.js";
import { Storage } from "../src/storage.js";
import { featuresOn } from "./harness/durable-features.js";
import { makeTempDir } from "./harness/temp-dir.js";

type Json = Record<string, unknown>;
type Provider = "a" | "b";
type Reply = string | { tools: { name: string; args: Json }[] };
type Engine = "durable" | "classic";

const only = (id: Provider): AiSharing => ({ providers: [{ id, hosts: ["localhost"] }] });
const WAIT = { timeout: 15_000, interval: 20 };

let dataDir: string;
let agentDir: string;
let storage: Storage;
let server: Server;
let providers: HttpServer[];
let requests: { provider: Provider; body: string }[];
/** What a provider answers; default "ok". May wait on a gate. */
let reply: (body: string, provider: Provider) => Reply | Promise<Reply>;
let token: string;
let workspaceId: string;
let openGates: (() => void)[];

/** Something held until `open()`; opened at the end of the test in any case. */
function gate(): { opened: Promise<void>; open: () => void } {
  let open!: () => void;
  const opened = new Promise<void>((resolve) => (open = resolve));
  openGates.push(open);
  return { opened, open };
}

function stream(res: ServerResponse, answer: Reply): void {
  const chunk = (delta: Json, finish: string | null = null) =>
    res.write(
      `data: ${JSON.stringify({
        id: "r",
        object: "chat.completion.chunk",
        created: 1,
        model: "m",
        choices: [{ index: 0, delta, finish_reason: finish }],
      })}\n\n`,
    );
  res.writeHead(200, { "Content-Type": "text/event-stream" });
  if (typeof answer === "string") {
    chunk({ role: "assistant", content: answer });
    chunk({}, "stop");
  } else {
    chunk({
      role: "assistant",
      tool_calls: answer.tools.map((tool, index) => ({
        index,
        id: `call_${requests.length}_${index}`,
        type: "function",
        function: { name: tool.name, arguments: JSON.stringify(tool.args) },
      })),
    });
    chunk({}, "tool_calls");
  }
  res.end("data: [DONE]\n\n");
}

async function startProvider(provider: Provider): Promise<string> {
  const http = createServer((req, res) => {
    let body = "";
    req.on("data", (part: Buffer) => (body += part.toString("utf8")));
    req.on("end", () => {
      requests.push({ provider, body });
      void Promise.resolve(reply(body, provider)).then((answer) => stream(res, answer));
    });
  });
  providers.push(http);
  await new Promise<void>((resolve) => http.listen(0, "127.0.0.1", resolve));
  return `http://127.0.0.1:${(http.address() as AddressInfo).port}/v1`;
}

function enroll(): string {
  const jwk = generateKeyPairSync("ec", { namedCurve: "P-256" }).publicKey.export({
    format: "jwk",
  }) as { x: string; y: string };
  const enrolled = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    name: "Model switch test device",
  });
  if (!enrolled) throw new Error("enrollment failed");
  return enrolled.accessToken;
}

beforeEach(async () => {
  requests = [];
  providers = [];
  openGates = [];
  reply = () => "ok";
  dataDir = makeTempDir("oppi-ai-switch-");
  agentDir = join(dataDir, "pi-agent");
  mkdirSync(join(agentDir, "extensions"), { recursive: true });
  vi.stubEnv("PI_CODING_AGENT_DIR", agentDir);
  const model = (baseUrl: string, ...ids: string[]) => ({
    baseUrl,
    api: "openai-completions",
    apiKey: "k",
    models: ids.map((id) => ({ id })),
  });
  writeFileSync(
    join(agentDir, "models.json"),
    JSON.stringify({
      providers: {
        a: model(await startProvider("a"), "m", "gone"),
        // As a router lists another provider's model.
        b: model(await startProvider("b"), "m", "a/gone"),
      },
    }),
  );
  writeFileSync(
    join(agentDir, "settings.json"),
    JSON.stringify({
      defaultProvider: "a",
      defaultModel: "m",
      retry: { enabled: false },
      compaction: { enabled: false, keepRecentTokens: 1, reserveTokens: 1000 },
    }),
  );
  // Classic's question; durable sessions have the `ask` plugin for it. `holdRun` holds a run that
  // has started and has not made its request.
  writeFileSync(
    join(agentDir, "extensions", "question.ts"),
    `export default function (pi) {
  pi.on("agent_start", () => globalThis.holdRun?.());
  pi.registerTool({
    name: "question",
    label: "Question",
    description: "Ask the person",
    parameters: { type: "object", properties: {} },
    execute: async (_id, _params, _signal, _update, ctx) => ({
      content: [{ type: "text", text: String(await ctx.ui.input("Which one?")) }],
      details: {},
    }),
  });
}
`,
  );
  storage = new Storage(dataDir);
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    experimental: { serverDurable: true, durableExtensions: featuresOn() },
  }));
  storage.ensurePaired();
  token = enroll();
  workspaceId = storage.createWorkspace({ name: "Lab", hostMount: dataDir }).id;
  server = new Server(storage);
  await server.start();
}, 30_000);

afterEach(async () => {
  for (const open of openGates) open();
  await server.stop().catch(() => {});
  await Promise.all(
    providers.map((http) => {
      http.closeAllConnections();
      return new Promise((resolve) => http.close(resolve));
    }),
  );
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  rmSync(dataDir, { recursive: true, force: true });
}, 45_000);

function call(
  method: string,
  path: string,
  body?: unknown,
): Promise<{ status: number; json: Json }> {
  return new Promise((resolve, reject) => {
    const req = httpsRequest(
      `https://127.0.0.1:${server.port}${path}`,
      {
        method,
        rejectUnauthorized: false,
        headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
      },
      (res) => {
        let data = "";
        res.on("data", (chunk: Buffer) => (data += chunk.toString("utf8")));
        res.on("end", () =>
          resolve({ status: res.statusCode ?? 0, json: JSON.parse(data || "{}") as Json }),
        );
      },
    );
    req.on("error", reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}

const sessionPath = (id: string) => `/workspaces/${workspaceId}/sessions/${id}`;
let nextId = 0;

async function command(id: string, body: Json): Promise<Json> {
  const requestId = `r${++nextId}`;
  const { json } = await call("POST", `${sessionPath(id)}/command`, { requestId, ...body });
  return (
    (json.messages as Json[] | undefined)?.find((message) => message.type === "command_result") ??
    json
  );
}

async function startSession(engine: Engine): Promise<string> {
  const { json } = await call("POST", `/workspaces/${workspaceId}/sessions`, { engine });
  const { id } = json.session as { id: string };
  await call("POST", `${sessionPath(id)}/resume`, {});
  return id;
}

const send = (id: string, message: string, allowed: Provider, extra: Json = {}): Promise<Json> =>
  command(id, {
    type: "prompt",
    message,
    clientTurnId: `turn-${++nextId}`,
    sharing: only(allowed),
    ...extra,
  });

/** A switch by an app whose device allowed `sharing`, or by something that sends none. */
const setModel = (id: string, provider: Provider, sharing?: AiSharing): Promise<Json> =>
  command(id, { type: "set_model", provider, modelId: "m", ...(sharing ? { sharing } : {}) });

const switchTo = async (id: string, provider: Provider, sharing?: AiSharing): Promise<void> => {
  expect(await setModel(id, provider, sharing)).toMatchObject({ success: true });
};

/** Who a request of the session goes to now, as its runtime says. */
const modelInUse = (id: string) => server["sessions"].modelRecipient(id);

/** An app's switch to B with only A allowed: refused, and the model stays. */
async function refusedSwitch(id: string): Promise<void> {
  expect(await setModel(id, "b", only("a"))).toMatchObject({
    success: false,
    code: "ai_sharing_required",
    sharingRequired: { provider: "b", host: "localhost" },
  });
  expect(await modelInUse(id)).toMatchObject({ provider: "a" });
}

/** The providers `text` reached, each once. */
const reached = (text: string): Provider[] => [
  ...new Set(requests.filter((r) => r.body.includes(text)).map((r) => r.provider)),
];

/** `text` reached someone; who. */
async function whoGot(text: string): Promise<Provider[]> {
  await vi.waitFor(() => expect(reached(text)).not.toEqual([]), WAIT);
  return reached(text);
}

/** The app-facing status of the session. */
const idle = (id: string) =>
  vi.waitFor(() => expect(storage.getSession(id)?.status).toBe("ready"), WAIT);

/** A turn that waits at provider A until the returned gate opens. */
async function runningTurn(id: string, answer: Reply = "ok"): Promise<{ open: () => void }> {
  const hold = gate();
  reply = async (body) => {
    if (requests.filter((r) => r.body.includes("FIRST")).length > 1) return "ok";
    if (body.includes("FIRST")) await hold.opened;
    return answer;
  };
  expect(await send(id, "FIRST", "a")).toMatchObject({ success: true });
  await whoGot("FIRST");
  return hold;
}

/** Hold every switch until the gate opens; they then apply in the order they were made. */
function holdSwitches(): { open: () => void; waiting: () => number } {
  const hold = gate();
  let waiting = 0;
  const select = DurableModels.prototype.select;
  vi.spyOn(DurableModels.prototype, "select").mockImplementation(async function (
    this: DurableModels,
    ...args
  ) {
    waiting += 1;
    await hold.opened;
    return select.apply(this, args);
  });
  const setModel = AgentSession.prototype.setModel;
  vi.spyOn(AgentSession.prototype, "setModel").mockImplementation(async function (
    this: AgentSession,
    ...args
  ) {
    waiting += 1;
    await hold.opened;
    return setModel.apply(this, args);
  });
  return { open: hold.open, waiting: () => waiting };
}

describe.each<Engine>(["durable", "classic"])("a %s session", { timeout: 60_000 }, (engine) => {
  it("never gives the old model a message sent while a switch is on its way", async () => {
    const id = await startSession(engine);
    const switches = holdSwitches();
    const switching = switchTo(id, "b", only("b"));
    await vi.waitFor(() => expect(switches.waiting()).toBe(1), WAIT);

    const early = await send(id, "EARLY", "b");
    // Durable names the model it still has; classic takes no message while a switch waits.
    expect(early).toMatchObject(
      engine === "durable"
        ? { success: false, code: "ai_sharing_required", sharingRequired: { provider: "a" } }
        : { success: false },
    );
    switches.open();
    await switching;

    expect(await send(id, "LATER", "b")).toMatchObject({ success: true });
    expect(await whoGot("LATER")).toEqual(["b"]);
    await idle(id);
    expect(reached("EARLY")).toEqual([]);
  });

  it("gives B nothing when the model goes to B and back to A", async () => {
    const id = await startSession(engine);
    const switches = holdSwitches();
    const there = switchTo(id, "b", only("b"));
    await vi.waitFor(() => expect(switches.waiting()).toBe(1), WAIT);
    const back = switchTo(id, "a", only("a"));
    const first = send(id, "DURING", "a");
    // Durable takes it at once, for A; classic refuses it until the switches are through.
    expect(await first).toMatchObject({ success: engine === "durable" });
    if (engine === "durable") expect(await whoGot("DURING")).toEqual(["a"]);
    switches.open();
    await Promise.all([there, back]);
    await idle(id);
    expect(await send(id, "AFTER", "a")).toMatchObject({ success: true });
    expect(await whoGot("AFTER")).toEqual(["a"]);
    await idle(id);
    expect(requests.map((r) => r.provider)).not.toContain("b");
  });

  describe("refuses an app's switch to B, which then gets nothing of", () => {
    it.each([
      ["a follow-up", "followUp"],
      ["a steer", "steer"],
    ])("%s", async (_what, streamingBehavior) => {
      const id = await startSession(engine);
      const first = await runningTurn(id);
      expect(await send(id, "WAITING", "a", { streamingBehavior })).toMatchObject({
        success: true,
      });
      await refusedSwitch(id);
      first.open();
      expect(await whoGot("WAITING")).toEqual(["a"]);
    });

    it("the rest of a running turn", async () => {
      const id = await startSession(engine);
      const first = await runningTurn(id, { tools: [{ name: "bash", args: { command: "true" } }] });
      await refusedSwitch(id);
      first.open();
      await vi.waitFor(() => expect(requests.length).toBeGreaterThan(1), WAIT);
      expect(reached("FIRST")).toEqual(["a"]);
    });

    it("a message switched between its check and its request", async () => {
      const id = await startSession(engine);
      if (engine === "durable") {
        // Checked, and in the backend's hands.
        const original = DurableBackend.prototype.prompt;
        vi.spyOn(DurableBackend.prototype, "prompt").mockImplementationOnce(async function (
          this: DurableBackend,
          ...args
        ) {
          await refusedSwitch(id);
          return original.apply(this, args);
        });
        expect(await send(id, "BETWEEN", "a")).toMatchObject({ success: true });
      } else {
        // Classic holds a switch until the message is accepted, not until its request.
        const run = gate();
        const holdRun = vi.fn(() => run.opened);
        vi.stubGlobal("holdRun", holdRun);
        expect(await send(id, "BETWEEN", "a")).toMatchObject({ success: true });
        await vi.waitFor(() => expect(holdRun).toHaveBeenCalled(), WAIT);
        await refusedSwitch(id);
        run.open();
      }
      expect(await whoGot("BETWEEN")).toEqual(["a"]);
    });

    it("a compaction that waited for the turn", async () => {
      const id = await startSession(engine);
      const first = await runningTurn(id);
      void command(id, {
        type: "compact",
        customInstructions: "KEEP_THIS",
        sharing: only("a"),
      });
      await new Promise((resolve) => setTimeout(resolve, 300));
      await refusedSwitch(id);
      first.open();
      expect(await whoGot("KEEP_THIS")).toEqual(["a"]);
    });

    it("an answer to a question", async () => {
      const id = await startSession(engine);
      const done = join(dataDir, "done");
      const question =
        engine === "durable"
          ? {
              name: "ask",
              args: {
                questions: [
                  { id: "q", question: "Which one?", options: [{ value: "x", label: "X" }] },
                ],
              },
            }
          : { name: "question", args: {} };
      const first = await runningTurn(id, {
        tools: [
          question,
          { name: "bash", args: { command: `while [ ! -f '${done}' ]; do sleep 0.05; done` } },
        ],
      });
      first.open();
      const pending = () =>
        server["sessions"]
          .getPendingUIRequestMessages(id)
          .find(
            (message): message is Extract<ServerMessage, { type: "extension_ui_request" }> =>
              message.type === "extension_ui_request",
          );
      await vi.waitFor(() => expect(pending()).toBeDefined(), WAIT);
      await command(id, {
        type: "extension_ui_response",
        id: pending()!.id,
        value: engine === "durable" ? JSON.stringify({ q: "MY_ANSWER" }) : "MY_ANSWER",
        sharing: only("a"),
      });
      await vi.waitFor(() => expect(pending()).toBeUndefined(), WAIT);
      // The other call of the same turn still runs, so the answer waits with it.
      await refusedSwitch(id);
      writeFileSync(done, "");
      expect(await whoGot("MY_ANSWER")).toEqual(["a"]);
    });

    it("what Run Now sends to a busy session", async () => {
      const id = await startSession(engine);
      const first = await runningTurn(id);
      const created = await call("POST", "/schedules", {
        name: "Nightly",
        trigger: { type: "every", intervalMs: 3_600_000, timeZone: "UTC" },
        action: { type: "existing_session", workspaceId, sessionId: id, prompt: "RUN_NOW" },
      });
      const { id: scheduleId } = created.json.schedule as { id: string };
      const run = await call("POST", `/schedules/${scheduleId}/run`, {
        requestId: "r1",
        sharing: only("a"),
      });
      expect(run.json).toMatchObject({ run: { status: "completed" } });
      await refusedSwitch(id);
      first.open();
      expect(await whoGot("RUN_NOW")).toEqual(["a"]);
    });

    it("a message held over a server restart", async () => {
      const id = await startSession(engine);
      expect(await send(id, "FIRST", "a")).toMatchObject({ success: true });
      await whoGot("FIRST");
      await idle(id);
      server["sessions"].restartHold.drain = { isDraining: true };
      expect(await send(id, "HELD", "a")).toMatchObject({
        success: true,
        data: { held: "server_restart" },
      });
      await refusedSwitch(id);
      await server.stop();
      server = new Server(storage);
      await server.start();
      expect(await whoGot("HELD")).toEqual(["a"]);
    });
  });

  it("never switches to another provider's near match of the model the person picked", async () => {
    // A's list has only `m` left.
    const settings = join(agentDir, "settings.json");
    writeFileSync(
      settings,
      JSON.stringify({ ...JSON.parse(readFileSync(settings, "utf8")), enabledModels: ["a/m"] }),
    );
    const id = await startSession(engine);
    const pick = (sharing?: AiSharing) =>
      command(id, {
        type: "set_model",
        provider: "a",
        modelId: "gone",
        ...(sharing ? { sharing } : {}),
      });
    const refused = await pick(only("a"));
    expect(refused).toMatchObject({ success: false, error: expect.stringContaining("a/gone") });
    expect(refused).not.toHaveProperty("code");
    expect(await modelInUse(id)).toMatchObject({ provider: "a" });
    expect(storage.getSession(id)?.model).toBe("a/m");
    // What sends no permissions gets the near match, as before.
    expect(await pick()).toMatchObject({ success: true, data: { provider: "b", id: "a/gone" } });
  });

  it("refuses an app's switch of a stopped session", async () => {
    const id = await startSession(engine);
    await call("POST", `${sessionPath(id)}/stop`, {});
    await vi.waitFor(() => expect(server["sessions"].isActive(id)).toBe(false), WAIT);
    const before = storage.getSession(id)?.model;
    expect(await setModel(id, "b", only("a"))).toMatchObject({
      success: false,
      code: "ai_sharing_required",
      sharingRequired: { provider: "b" },
    });
    expect(storage.getSession(id)?.model).toBe(before);
    await switchTo(id, "b", only("b"));
    expect(storage.getSession(id)?.model).toBe("b/m");
  });

  // docs/privacy.md says so: an agent, the command line or an older app asks nobody.
  it("lets a switch without permissions take the running turn and what waits to B", async () => {
    const id = await startSession(engine);
    const first = await runningTurn(id, { tools: [{ name: "bash", args: { command: "true" } }] });
    expect(await send(id, "WAITING", "a", { streamingBehavior: "followUp" })).toMatchObject({
      success: true,
    });
    await switchTo(id, "b");
    first.open();
    expect(await whoGot("WAITING")).toEqual(["b"]);
    expect(reached("FIRST")).toEqual(["a", "b"]);
  });
});

describe("a classic session", { timeout: 60_000 }, () => {
  it("refuses an app's switch to B, which then gets nothing of a branch summary switched between its check and its run", async () => {
    const id = await startSession("classic");
    for (const text of ["FIRST", "SECOND"]) {
      expect(await send(id, text, "a")).toMatchObject({ success: true });
      await whoGot(text);
      await idle(id);
    }
    const tree = await command(id, { type: "get_session_tree" });
    const target = /"id":"([^"]+)"/.exec(JSON.stringify(tree.data))![1];
    const original = SdkBackend.prototype.navigateTree;
    vi.spyOn(SdkBackend.prototype, "navigateTree").mockImplementation(async function (
      this: SdkBackend,
      ...args
    ) {
      await refusedSwitch(id);
      return original.apply(this, args);
    });
    void command(id, {
      type: "navigate_tree",
      targetId: target,
      summarize: true,
      customInstructions: "SUMMARY_OF_BRANCH",
      sharing: only("a"),
    });
    expect(await whoGot("SUMMARY_OF_BRANCH")).toEqual(["a"]);
  });
});
