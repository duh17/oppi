/**
 * Phone tools on a real server: paired devices over TLS, each a fake phone that serves MCP over
 * its app-event socket, and durable sessions with a faux model whose codemode scripts call
 * `mcp__phone__*`. Proves the tool list served from the cache while no phone is open, routing to
 * the active phone, the caller each call names, structured results and typed failures for
 * scripts, and the fast failures when no phone is open or a phone goes away mid-call. A local MCP
 * client reaches the same tools over the owner's local socket (`POST /phone-tools/mcp`) only.
 */
import { generateKeyPairSync } from "node:crypto";
import { existsSync, readFileSync, rmSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { request as httpsRequest } from "node:https";
import { join } from "node:path";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { WebSocket, type RawData } from "ws";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxProviderHandle,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";

import { localApiSocketPath } from "../src/local-api-socket.js";
import { PhoneTools, phoneToolsStorePath } from "../src/phone-tools.js";
import { Server } from "../src/server.js";
import type { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage, Workspace } from "../src/types.js";
import { durableNestedCalls } from "../src/shared/tool-nested-calls.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { PHONE_EVENTS_RESULT, PHONE_PROVIDER_FRAME, PHONE_TOOLS } from "./phone-tools-fixtures.js";

type Message = Record<string, unknown> & { id?: number | string; method?: string };

const NOT_APPROVED = {
  content: [{ type: "text", text: "The owner did not approve this request." }],
  structuredContent: {
    error: { code: "not_approved", message: "The owner did not approve this request." },
  },
  isError: true,
};
const WEEK = { from: "2026-12-18T00:00:00Z", to: "2026-12-25T00:00:00Z" };

let dataDir: string;
let storage: Storage;
let server: Server;
let sessions: SessionManager;
let workspace: Workspace;
let baseUrl: string;
let ownerToken: string;
let faux: FauxProviderHandle;
let previousTls: string | undefined;
let previousAgentDir: string | undefined;
const phones: FakePhone[] = [];
/** Every forwarded call the hub settled, with when it settled. */
const settled: { result: unknown; at: number; startedAt: number }[] = [];

/** A phone: its app-event socket, serving the fixture's tools as an MCP server. */
class FakePhone {
  readonly frames: Record<string, unknown>[] = [];
  readonly calls: Message[] = [];
  readonly cancelled: unknown[] = [];
  /** What a `tools/call` is answered with; undefined holds it. */
  answer: (call: Message) => unknown = () => PHONE_EVENTS_RESULT;
  readonly ws: WebSocket;
  readonly opened: Promise<void>;

  constructor(token: string) {
    this.ws = new WebSocket(`${baseUrl.replace(/^https:/, "wss:")}/app/events/stream`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    phones.push(this);
    this.opened = new Promise((resolve, reject) => {
      this.ws.once("open", () => resolve());
      this.ws.once("error", reject);
    });
    this.ws.on("message", (data: RawData) => {
      const frame = JSON.parse(String(data)) as Record<string, unknown>;
      this.frames.push(frame);
      if (frame.type === "phone_mcp") this.serve(frame.message as Message);
    });
  }

  private serve(message: Message): void {
    switch (message.method) {
      case "initialize":
        this.reply(message.id, {
          protocolVersion: (message.params as { protocolVersion: string }).protocolVersion,
          capabilities: { tools: { listChanged: true } },
          serverInfo: { name: "fake-phone", version: "1" },
        });
        return;
      case "tools/list":
        this.reply(message.id, { tools: PHONE_TOOLS });
        return;
      case "tools/call": {
        this.calls.push(message);
        const result = this.answer(message);
        if (result !== undefined) this.reply(message.id, result);
        return;
      }
      case "notifications/cancelled":
        this.cancelled.push((message.params as { requestId: unknown }).requestId);
    }
  }

  reply(id: unknown, result: unknown): void {
    this.ws.send(JSON.stringify({ type: "phone_mcp", message: { jsonrpc: "2.0", id, result } }));
  }

  /** Say `phone_tools_provider`, and wait until the server read it: `auth_renew` answers in order. */
  async provide(
    enabled: boolean,
    phase: "active" | "inactive" | "background",
    localClients = true,
  ): Promise<void> {
    await this.opened;
    this.ws.send(JSON.stringify({ ...PHONE_PROVIDER_FRAME, enabled, phase, localClients }));
    const answered = this.frames.length;
    this.ws.send(JSON.stringify({ type: "auth_renew", token: "at_not_a_token" }));
    await until(
      () => this.frames.slice(answered).some((frame) => frame.type === "auth_renew_result"),
      "auth_renew_result",
    );
  }
}

async function until(predicate: () => boolean, what: string, timeoutMs = 15_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

/** A `DELETE` as the owner, on the local socket only the owner's processes reach. */
async function ownerDelete(path: string): Promise<number> {
  return (await ownerRequest("DELETE", path)).status;
}

/**
 * A request as the owner on the local socket, or over the network listener with `network` (as
 * `token`, a paired device's, since the listener refuses the owner token).
 */
function ownerRequest(
  method: string,
  path: string,
  body?: unknown,
  options: { network?: boolean; token?: string; signal?: AbortSignal } = {},
): Promise<{ status: number; body: string }> {
  const payload = body === undefined ? undefined : JSON.stringify(body);
  const headers = {
    Authorization: `Bearer ${options.token ?? ownerToken}`,
    ...(payload ? { "Content-Type": "application/json" } : {}),
  };
  return new Promise((resolve, reject) => {
    const answered = (res: import("node:http").IncomingMessage): void => {
      let text = "";
      res.setEncoding("utf8");
      res.on("data", (chunk: string) => (text += chunk));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body: text }));
    };
    const req = options.network
      ? httpsRequest(`${baseUrl}${path}`, { method, headers, signal: options.signal }, answered)
      : httpRequest(
          {
            socketPath: localApiSocketPath(dataDir),
            path,
            method,
            headers: { ...headers, Host: "localhost" },
            signal: options.signal,
          },
          answered,
        );
    req.on("error", reject);
    req.end(payload);
  });
}

/** One JSON-RPC message of a local MCP client named Pi Roam. */
function localMcp(
  message: Record<string, unknown>,
  options?: { network?: boolean; token?: string; signal?: AbortSignal },
): Promise<{ status: number; body: string }> {
  return ownerRequest(
    "POST",
    "/phone-tools/mcp?client=Pi%20Roam",
    { jsonrpc: "2.0", ...message },
    options,
  );
}

function localPhoneMcp(on: boolean): void {
  storage.mutateConfig((config) => ({
    ...config,
    experimental: { ...config.experimental, localPhoneMcp: on },
  }));
}

function enroll(name: string): string {
  const { publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" }) as { x: string; y: string };
  const result = storage.enrollViaPairing(storage.issuePairingToken(60_000), {
    publicKey: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y },
    name,
  });
  if (!result) throw new Error("enrollment failed");
  return result.accessToken;
}

/** The cached tool lists, by device. */
function records(): Record<string, { tools: unknown[] }> {
  const path = phoneToolsStorePath(dataDir);
  if (!existsSync(path)) return {};
  return (JSON.parse(readFileSync(path, "utf8")) as { devices: Record<string, { tools: [] }> })
    .devices;
}

/** A phone with the switch on whose tool list the server has cached. */
async function enabledPhone(
  name: string,
  phase: "active" | "background" = "active",
): Promise<FakePhone> {
  const before = Object.keys(records()).length;
  const phone = new FakePhone(enroll(name));
  await phone.provide(true, phase);
  await until(() => Object.keys(records()).length > before, `${name}'s tool list`);
  return phone;
}

async function contextTools(sessionId: string): Promise<string[]> {
  const stats = (await sessions.runCommand(sessionId, { type: "get_session_stats" })) as {
    contextComposition: { tools: { name: string }[] };
  };
  return stats.contextComposition.tools.map((tool) => tool.name);
}

/** A started durable session with `responses` queued; once `phoneTools`, after its phone tools registered. */
async function startSession(responses: FauxResponseStep[], phoneTools = true): Promise<string> {
  faux.setResponses(responses);
  const session = storage.createSession("Plan the week", "faux/faux-1");
  session.workspaceId = workspace.id;
  session.serverDurable = { storeId: session.id };
  storage.saveSession(session);
  await sessions.startSession(session.id, workspace);
  if (phoneTools) {
    const deadline = Date.now() + 15_000;
    while (!(await contextTools(session.id)).includes("mcp__phone__calendar_events")) {
      if (Date.now() > deadline) throw new Error("phone tools never registered");
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
  }
  return session.id;
}

async function prompt(sessionId: string, text: string): Promise<void> {
  const messages: ServerMessage[] = [];
  const unsubscribe = sessions.subscribe(sessionId, (message) => messages.push(message));
  await sessions.sendPrompt(sessionId, text);
  await until(() => messages.some((message) => message.type === "agent_end"), "agent_end", 30_000);
  unsubscribe();
}

async function toolResults(sessionId: string): Promise<{ text: string; isError: boolean }[]> {
  const history = (await sessions.runCommand(sessionId, { type: "get_messages" })) as {
    role: string;
    content: unknown;
    isError?: boolean;
  }[];
  return history
    .filter((message) => message.role === "toolResult")
    .map((message) => ({
      text: JSON.stringify(message.content),
      isError: message.isError === true,
    }));
}

/** A codemode script, then a closing answer. */
function script(code: string): FauxResponseStep[] {
  return [
    fauxAssistantMessage([fauxToolCall("codemode", { code })], { stopReason: "toolUse" }),
    fauxAssistantMessage("DONE"),
  ];
}

/** Pi's settings for new sessions; `defaultTools` is the Pi Tools setting. */
function piSettings(defaultTools?: string[]): void {
  vi.spyOn(SettingsManager, "create").mockImplementation(() =>
    SettingsManager.inMemory({
      defaultProvider: "faux",
      defaultModel: "faux-1",
      defaultThinkingLevel: "off",
      compaction: { enabled: false },
      ...(defaultTools ? { defaultTools } : {}),
    }),
  );
}

beforeAll(async () => {
  await bootDurablePlugins();
  previousTls = process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  process.env.NODE_TLS_REJECT_UNAUTHORIZED = "0";
  dataDir = makeTempDir("oppi-phone-tools-");
  previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = join(dataDir, "agent");
  const models = await ModelRuntime.create({
    authPath: join(dataDir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dataDir, "models-cache.json"),
    refreshOnCreate: false,
  });
  faux = fauxProvider();
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
  piSettings();
  const call = PhoneTools.prototype.call;
  vi.spyOn(PhoneTools.prototype, "call").mockImplementation(async function (
    this: PhoneTools,
    ...args: Parameters<PhoneTools["call"]>
  ) {
    const startedAt = performance.now();
    const result = await call.apply(this, args);
    settled.push({ result, at: performance.now(), startedAt });
    return result;
  });

  storage = new Storage(dataDir);
  storage.mutateConfig(() => ({
    port: 0,
    host: "127.0.0.1",
    tls: { mode: "self-signed" },
    experimental: { serverDurable: true },
  }));
  ownerToken = storage.ensurePaired();
  workspace = storage.createWorkspace({ name: "kiwi", hostMount: dataDir });
  server = new Server(storage);
  await server.start();
  baseUrl = `https://127.0.0.1:${server.port}`;
  sessions = (server as unknown as { sessions: SessionManager }).sessions;
}, DURABLE_BOOT_TIMEOUT_MS + 60_000);

afterEach(async () => {
  // The switch off: each phone's record goes with it.
  for (const phone of phones.splice(0)) {
    if (phone.ws.readyState === WebSocket.OPEN) await phone.provide(false, "active");
    phone.ws.terminate();
  }
  // A phone that closed with the switch on keeps its record until it is unpaired; the next read
  // drops it.
  for (const deviceId of Object.keys(records()))
    expect(await ownerDelete(`/auth/devices/${deviceId}`)).toBe(200);
  sessions.phoneTools?.available();
  settled.length = 0;
  expect(records()).toEqual({});
});

afterAll(async () => {
  await server?.stop().catch(() => {});
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
  if (previousTls === undefined) delete process.env.NODE_TLS_REJECT_UNAUTHORIZED;
  else process.env.NODE_TLS_REJECT_UNAUTHORIZED = previousTls;
  if (dataDir) rmSync(dataDir, { recursive: true, force: true });
}, 60_000);

describe("phone tools on a real server", { timeout: 60_000 }, () => {
  it("advertises the capability, and sessions see no phone tools until a phone turns them on", async () => {
    const info = (await (
      await fetch(`${baseUrl}/server/info`, {
        headers: { Authorization: `Bearer ${enroll("Sam's iPhone")}` },
      })
    ).json()) as { capabilities: Record<string, unknown> };
    expect(info.capabilities.phoneTools).toEqual({ version: 1 });

    const sessionId = await startSession([fauxAssistantMessage("HI")], false);
    expect(
      (await contextTools(sessionId)).filter((name) => name.startsWith("mcp__phone__")),
    ).toEqual([]);
  });

  it("lists the cached tools with no phone open, untouched, and a call fails at once with phone_offline", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    // The cache keeps the phone's tools as listed: schemas and annotations included.
    expect(Object.values(records())[0]?.tools).toEqual(PHONE_TOOLS);
    phone.ws.terminate();
    await until(() => phone.ws.readyState === WebSocket.CLOSED, "close");

    const sessionId = await startSession(
      script(
        [
          `const r = await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)});`,
          "console.log(JSON.stringify(r));",
        ].join("\n"),
      ),
    );
    await prompt(sessionId, "What is on my calendar?");

    const [result] = await toolResults(sessionId);
    expect(result?.text).toContain('\\"code\\":\\"phone_offline\\"');
    expect(result?.text).toContain("No iPhone with phone tools is open.");
    expect(settled).toHaveLength(1);
    expect(settled[0]!.at - settled[0]!.startedAt).toBeLessThan(200);
    expect(settled[0]!.result).toEqual({
      content: [
        {
          type: "text",
          text: "No iPhone with phone tools is open. Open Oppi on the iPhone and try again.",
        },
      ],
      structuredContent: {
        error: {
          code: "phone_offline",
          message: "No iPhone with phone tools is open. Open Oppi on the iPhone and try again.",
        },
      },
      isError: true,
    });

    // Unpairing the phone drops its record: new sessions get no phone server.
    const [deviceId] = Object.keys(records());
    expect(await ownerDelete(`/auth/devices/${deviceId}`)).toBe(200);
    const after = await startSession([fauxAssistantMessage("HI")], false);
    expect((await contextTools(after)).filter((name) => name.startsWith("mcp__phone__"))).toEqual(
      [],
    );
    expect(records()).toEqual({});
  });

  it("calls the active phone of two, names the caller, and a script filters the result and branches on not_approved", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    // The other phone became active later, then went to the background: it is not asked.
    const other = await enabledPhone("Sam's other iPhone");
    await other.provide(true, "background");
    phone.answer = (call) =>
      (call.params as { name: string }).name === "calendar_create_event"
        ? NOT_APPROVED
        : PHONE_EVENTS_RESULT;

    const sessionId = await startSession(
      script(
        [
          `const week = await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)});`,
          'const runs = week.events.filter((event) => event.title === "Long run").map((event) => event.id);',
          "const made = await tools.mcp__phone__calendar_create_event({",
          '  title: "Long run", start: "2026-12-27T08:00:00Z", end: "2026-12-27T10:00:00Z",',
          '  idempotencyKey: "plan-week-1",',
          "});",
          'const outcome = made.error?.code === "not_approved" ? "declined" : "added";',
          "console.log(JSON.stringify({ runs, outcome }));",
        ].join("\n"),
      ),
    );
    await prompt(sessionId, "Add another long run");

    const [result] = await toolResults(sessionId);
    expect(result?.text).toContain('{\\"runs\\":[\\"E1\\"],\\"outcome\\":\\"declined\\"}');
    expect(other.calls).toEqual([]);
    expect(phone.calls.map((call) => call.params)).toEqual([
      {
        name: "calendar_events",
        arguments: WEEK,
        _meta: { "oppi/caller": expect.any(Object) },
      },
      {
        name: "calendar_create_event",
        // Forwarded untouched: the phone dedupes on the key.
        arguments: {
          title: "Long run",
          start: "2026-12-27T08:00:00Z",
          end: "2026-12-27T10:00:00Z",
          idempotencyKey: "plan-week-1",
        },
        _meta: { "oppi/caller": expect.any(Object) },
      },
    ]);
    const caller = (phone.calls[0]!.params as { _meta: Record<string, unknown> })._meta[
      "oppi/caller"
    ];
    expect(caller).toEqual({
      sessionId,
      sessionName: "Plan the week",
      workspaceId: workspace.id,
      workspaceName: "kiwi",
      model: { provider: "faux", id: "faux-1" },
    });
  });

  it("is script-only: api() declares the structured result, and a script waits parked for the phone's answer", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    // The owner takes a while on the approval sheet.
    phone.answer = (call) => {
      setTimeout(
        () =>
          phone.ws.send(
            JSON.stringify({
              type: "phone_mcp",
              message: { jsonrpc: "2.0", id: call.id, result: PHONE_EVENTS_RESULT },
            }),
          ),
        1_500,
      );
      return undefined;
    };
    const sessionId = await startSession(
      script(
        [
          'const declared = await api("mcp__phone__calendar_events");',
          `const week = await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)});`,
          "console.log(JSON.stringify({ declared, titles: week.events.map((event) => event.title) }));",
        ].join("\n"),
      ),
    );
    // Never offered to the model: only scripts reach it.
    const offered = (await sessions.runCommand(sessionId, { type: "get_session_stats" })) as {
      contextComposition: { tools: { name: string; inContext: boolean }[] };
    };
    expect(
      offered.contextComposition.tools.filter(
        (tool) => tool.name.startsWith("mcp__phone__") && tool.inContext,
      ),
    ).toEqual([]);
    await prompt(sessionId, "What is on my calendar?");

    const [result] = await toolResults(sessionId);
    expect(result?.isError).toBe(false);
    expect(result?.text).toContain('\\"titles\\":[\\"Long run\\",\\"Planning\\"]');
    // The declaration names the object's fields and the error shape a script branches on.
    expect(result?.text).toMatch(/events[\s\S]*error/);
    expect(settled[0]!.at - settled[0]!.startedAt).toBeGreaterThanOrEqual(1_400);
  });

  it("fails a call at once when the phone's socket closes mid-call", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    phone.answer = () => undefined;
    const sessionId = await startSession(
      script(
        `console.log(JSON.stringify(await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)})));`,
      ),
    );
    const done = prompt(sessionId, "What is on my calendar?");
    await until(() => phone.calls.length === 1, "the forwarded call");
    const closedAt = performance.now();
    phone.ws.terminate();
    await done;

    expect(settled).toHaveLength(1);
    expect(settled[0]!.at - closedAt).toBeLessThan(500);
    expect(settled[0]!.result).toMatchObject({
      isError: true,
      structuredContent: { error: { code: "phone_offline" } },
    });
    expect((await toolResults(sessionId))[0]?.text).toContain("disconnected before it answered");
    // The script's call shows as an offline phone, from its failure's code.
    const history = (await sessions.runCommand(sessionId, { type: "get_messages" })) as {
      role: string;
      toolCallId?: string;
      details?: unknown;
    }[];
    const scriptResult = history.find((message) => message.role === "toolResult");
    const nested = durableNestedCalls(scriptResult?.toolCallId ?? "", scriptResult?.details);
    expect(nested?.calls[0]?.display?.icon).toBe("iphone.slash");
  });

  it("fails a call at once and cancels it on the phone when the phone leaves the foreground", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    phone.answer = () => undefined;
    const sessionId = await startSession(
      script(
        `console.log(JSON.stringify(await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)})));`,
      ),
    );
    const done = prompt(sessionId, "What is on my calendar?");
    await until(() => phone.calls.length === 1, "the forwarded call");
    const leftAt = performance.now();
    await phone.provide(true, "background");
    await done;

    expect(settled[0]!.at - leftAt).toBeLessThan(500);
    expect(settled[0]!.result).toMatchObject({
      isError: true,
      structuredContent: { error: { code: "phone_offline" } },
    });
    await until(() => phone.cancelled.length === 1, "notifications/cancelled");
    expect(phone.cancelled).toEqual([phone.calls[0]!.id]);
  });

  it("keeps a call running while the phone is only inactive, as under its own calendar permission alert", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    phone.answer = () => undefined;
    const sessionId = await startSession(
      script(
        `console.log(JSON.stringify(await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)})));`,
      ),
    );
    const done = prompt(sessionId, "What is on my calendar?");
    await until(() => phone.calls.length === 1, "the forwarded call");
    await phone.provide(true, "inactive");
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(settled).toEqual([]);
    phone.reply(phone.calls[0]!.id, PHONE_EVENTS_RESULT);
    await done;

    expect(settled[0]!.result).toEqual(PHONE_EVENTS_RESULT);
    expect(phone.cancelled).toEqual([]);
    expect((await toolResults(sessionId))[0]?.text).toContain("Long run");
  });

  it("fails a call with phone_error when the phone's answer is over 256 KiB", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    phone.answer = (call) => {
      const text = "x".repeat(300 * 1024);
      phone.reply(call.id, { content: [{ type: "text", text }], structuredContent: { text } });
      return undefined;
    };
    const sessionId = await startSession(
      script(
        `console.log(JSON.stringify(await tools.mcp__phone__calendar_events(${JSON.stringify(WEEK)})));`,
      ),
    );
    await prompt(sessionId, "What is on my calendar?");

    expect(settled[0]!.result).toEqual({
      content: [{ type: "text", text: "The iPhone's answer is larger than 256 KiB." }],
      structuredContent: {
        error: { code: "phone_error", message: "The iPhone's answer is larger than 256 KiB." },
      },
      isError: true,
    });
    expect((await toolResults(sessionId))[0]?.text).toContain('\\"code\\":\\"phone_error\\"');
  });

  it("never offers the model a way to load a phone tool, even with tool_search turned on", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    // The Pi Tools setting turns tool_search on; beside codemode a durable session has none.
    piSettings(["+tool_search"]);
    let sessionId: string;
    try {
      sessionId = await startSession([fauxAssistantMessage("DONE")]);
    } finally {
      piSettings();
    }
    const offered = (await sessions.runCommand(sessionId, { type: "get_session_stats" })) as {
      contextComposition: { tools: { name: string; inContext: boolean }[] };
    };
    expect(
      offered.contextComposition.tools.filter(
        (tool) =>
          (tool.name === "tool_search" || tool.name.startsWith("mcp__phone__")) && tool.inContext,
      ),
    ).toEqual([]);
    expect(phone.calls).toEqual([]);
  });

  it("serves a local MCP client on the owner's local socket only, and only while experimental.localPhoneMcp is on", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    const call = {
      id: 1,
      method: "tools/call",
      params: { name: "calendar_events", arguments: WEEK },
    };

    const off = await localMcp(call);
    expect(off.status).toBe(404);
    expect(JSON.parse(off.body)).toEqual({
      error: expect.stringContaining("experimental.localPhoneMcp"),
    });

    localPhoneMcp(true);
    try {
      // The network listener never serves it: not to the owner token, nor to a paired device.
      expect((await localMcp(call, { network: true })).status).toBe(401);
      expect(await localMcp(call, { network: true, token: enroll("Sam's iPad") })).toEqual({
        status: 404,
        body: JSON.stringify({ error: "Not found" }),
      });
      expect(phone.calls).toEqual([]);

      const initialize = await localMcp({
        id: 0,
        method: "initialize",
        params: {
          protocolVersion: "2025-06-18",
          capabilities: {},
          clientInfo: { name: "roam", version: "1" },
        },
      });
      expect(JSON.parse(initialize.body)).toMatchObject({
        id: 0,
        result: {
          protocolVersion: "2025-06-18",
          capabilities: { tools: { listChanged: false } },
          serverInfo: { name: "oppi-phone" },
        },
      });
      expect(await localMcp({ method: "notifications/initialized" })).toEqual({
        status: 204,
        body: "",
      });
      expect(JSON.parse((await localMcp({ id: "list", method: "tools/list" })).body)).toEqual({
        jsonrpc: "2.0",
        id: "list",
        result: { tools: PHONE_TOOLS },
      });

      const answered = await localMcp(call);
      expect(JSON.parse(answered.body)).toEqual({
        jsonrpc: "2.0",
        id: 1,
        result: PHONE_EVENTS_RESULT,
      });
      // The phone hears who calls: a local MCP client and the label it gave, never a session.
      expect(phone.calls.map((forwarded) => forwarded.params)).toEqual([
        {
          name: "calendar_events",
          arguments: WEEK,
          _meta: { "oppi/caller": { kind: "local_client", client: "Pi Roam" } },
        },
      ]);
    } finally {
      localPhoneMcp(false);
    }
  });

  it("cancels a local MCP client's call on the phone when the client hangs up", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    phone.answer = () => undefined;
    localPhoneMcp(true);
    try {
      const hangUp = new AbortController();
      const request = localMcp(
        { id: 7, method: "tools/call", params: { name: "calendar_list", arguments: {} } },
        { signal: hangUp.signal },
      ).catch(() => undefined);
      await until(() => phone.calls.length === 1, "the forwarded call");
      hangUp.abort();
      await request;
      await until(() => phone.cancelled.length === 1, "notifications/cancelled");
      expect(phone.cancelled).toEqual([phone.calls[0]!.id]);
    } finally {
      localPhoneMcp(false);
    }
  });

  it("sends no local MCP client's call to a phone that would take it for a session's", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    await phone.provide(true, "active", false);
    localPhoneMcp(true);
    try {
      const refused = await localMcp({
        id: 2,
        method: "tools/call",
        params: { name: "calendar_list", arguments: {} },
      });
      expect(JSON.parse(refused.body)).toMatchObject({
        id: 2,
        result: { isError: true, structuredContent: { error: { code: "phone_error" } } },
      });
      expect(phone.calls).toEqual([]);
    } finally {
      localPhoneMcp(false);
    }
  });

  it("turning phone tools off removes the phone server from new sessions", async () => {
    const phone = await enabledPhone("Sam's iPhone");
    await phone.provide(false, "active");
    expect(records()).toEqual({});
    const sessionId = await startSession([fauxAssistantMessage("HI")], false);
    expect(
      (await contextTools(sessionId)).filter((name) => name.startsWith("mcp__phone__")),
    ).toEqual([]);
  });
});
