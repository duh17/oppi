import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import type { JsonRpcMessage } from "@earendil-works/pi-mcp";
import {
  createInMemoryTransportPair,
  type InMemoryTransport,
} from "@earendil-works/pi-mcp/testing";
import { DurableMcp } from "../src/durable-mcp.js";
import { DurableUI } from "../src/durable-ui.js";
import { McpToolCache, mcpToolCachePath } from "../src/mcp-tool-cache.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage } from "../src/types.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

const DEMO_SERVER = fileURLToPath(
  new URL("./fixtures/mcp-elicitation-server.mjs", import.meta.url),
);

const managers: SessionManager[] = [];
let agentDir: string;
let previousAgentDir: string | undefined;

beforeEach(() => {
  agentDir = makeTempDir("oppi-mcp-elicit-agent-");
  previousAgentDir = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = agentDir;
});

afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
  rmSync(agentDir, { recursive: true, force: true });
});

async function waitFor(predicate: () => boolean, what: string, timeoutMs = 15_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
}

const read = (path: string): string => (existsSync(path) ? readFileSync(path, "utf8") : "");

/**
 * Pi's private `McpServerConnection` builds its client with no capabilities and no hook; Oppi
 * reaches it through the transport factory and the client the connection reports connected, on
 * every connect, a reconnect included. These fail when a Pi upgrade changes either: a server must
 * then hear no `elicitation`, or an `elicitation/create` must not reach Oppi.
 */
describe("Pi's MCP connection seam for elicitation", () => {
  async function connect(oppi: Record<string, unknown> | undefined) {
    /** The capabilities of each connect's `initialize`, and the server end of the newest one. */
    const initialized: Record<string, unknown>[] = [];
    let peer: InMemoryTransport | undefined;
    const answers = new Map<string | number, (message: JsonRpcMessage) => void>();
    const createTransport = () => {
      const { client, server } = createInMemoryTransportPair();
      peer = server;
      void server.start();
      server.onMessage((message) => {
        if (!("id" in message)) return;
        if (!("method" in message)) {
          answers.get(message.id)?.(message);
          return;
        }
        const params = message.params as { capabilities?: Record<string, unknown> } | undefined;
        if (message.method === "initialize") initialized.push(params?.capabilities ?? {});
        void server.send({
          jsonrpc: "2.0",
          id: message.id,
          result:
            message.method === "initialize"
              ? {
                  protocolVersion: "2025-11-25",
                  capabilities: { tools: {} },
                  serverInfo: { name: "fake", version: "1.0.0" },
                }
              : message.method === "tools/list"
                ? { tools: [] }
                : {},
        });
      });
      return client;
    };
    const entry = {
      name: "fake",
      source: join(agentDir, "mcp.json"),
      scope: "global" as const,
      config: { command: "unused", exposure: "direct" as const, ...(oppi ? { oppi } : {}) },
    };
    const ui = { requests: {}, notifications: {} };
    const conversation = {
      id: "c1",
      commit: async (run: (tx: unknown) => Promise<unknown>) =>
        run({ doc: async (token: unknown) => (token === DurableUI ? ui : { tools: [] }) }),
      agent: async () => ({ tools: [] }),
    };
    const mcp = await DurableMcp.open({
      sessionId: "s1",
      cwd: agentDir,
      agentDir,
      projectTrusted: false,
      piTools: new Set(),
      providerToken: async () => undefined,
      toolCache: new McpToolCache(mcpToolCachePath(agentDir), "host"),
      install: () => {},
      uninstall: () => {},
      // The production injection point for transports (a sandbox's); here an in-memory peer.
      sandbox: {
        loadConfig: () => ({ servers: [entry], errors: [] }),
        createTransport,
        logPath: join(agentDir, "mcp.log"),
      },
    });
    mcp!.attach(conversation as never);
    await mcp!.waitForStartup();
    let next = 0;
    const ask = (params: Record<string, unknown>) =>
      new Promise<JsonRpcMessage>((resolve) => {
        const id = `ask-${++next}`;
        answers.set(id, resolve);
        void peer!.send({ jsonrpc: "2.0", id, method: "elicitation/create", params });
      });
    // Pi's own connection to the server, as `DurableMcp` holds it.
    const connection = (
      mcp as unknown as { connectionOf(server: string): { reconnect(): Promise<void> } }
    ).connectionOf("fake");
    return { mcp: mcp!, initialized, ask, connection, peer: () => peer! };
  }

  const NO_FIELDS = { message: "Hi?", requestedSchema: { type: "object", properties: {} } };

  const LINK = {
    mode: "url",
    message: "Open this page",
    url: "https://bank.example/connect",
    elicitationId: "el-1",
  };

  it("declares form elicitation to a server whose switch is on, and its questions reach Oppi", async () => {
    const { mcp, initialized, ask } = await connect({ elicitation: "form" });
    try {
      expect(initialized).toEqual([expect.objectContaining({ elicitation: { form: {} } })]);
      // No tool call is open to show it from, so Oppi itself answers cancel.
      expect(await ask(NO_FIELDS)).toMatchObject({ result: { action: "cancel" } });
      // Only form mode is declared: a URL question is refused with invalid params.
      expect(await ask(LINK)).toMatchObject({ error: { code: -32602 } });
    } finally {
      await mcp.close();
    }
  });

  it("declares URL mode too for form-and-links, and takes its questions", async () => {
    const { mcp, initialized, ask } = await connect({ elicitation: "form-and-links" });
    try {
      expect(initialized).toEqual([
        expect.objectContaining({ elicitation: { form: {}, url: {} } }),
      ]);
      // Neither mode can be answered without an open tool call to show the card under.
      expect(await ask(NO_FIELDS)).toMatchObject({ result: { action: "cancel" } });
      expect(await ask(LINK)).toMatchObject({ result: { action: "cancel" } });
    } finally {
      await mcp.close();
    }
  });

  it("declares it again and keeps serving questions after the server drops and Pi reconnects", async () => {
    const { mcp, initialized, ask, connection, peer } = await connect({ elicitation: "form" });
    try {
      const first = peer();
      await first.close();
      await connection.reconnect();
      expect(peer()).not.toBe(first);
      expect(initialized).toEqual([
        expect.objectContaining({ elicitation: { form: {} } }),
        expect.objectContaining({ elicitation: { form: {} } }),
      ]);
      expect(await ask(NO_FIELDS)).toMatchObject({ result: { action: "cancel" } });
    } finally {
      await mcp.close();
    }
  });

  it.each([[undefined], [{ elicitation: "off" }], [{ elicitation: true }]])(
    "tells a server with the switch %j nothing, and never serves its questions",
    async (oppi) => {
      const { mcp, initialized, ask } = await connect(oppi);
      try {
        expect(initialized).toHaveLength(1);
        expect(initialized[0]).not.toHaveProperty("elicitation");
        expect(await ask(NO_FIELDS)).toMatchObject({ error: { code: -32601 } });
      } finally {
        await mcp.close();
      }
    },
  );
});

function demoServer(marker: string, extra: Record<string, unknown> = {}) {
  const { env, ...rest } = extra as { env?: Record<string, string> };
  return {
    command: process.execPath,
    args: [DEMO_SERVER],
    env: { MCP_ELICIT_MARKER: marker, ...env },
    exposure: "direct",
    ...rest,
  };
}

function writeMcpJson(servers: Record<string, unknown>): void {
  mkdirSync(agentDir, { recursive: true });
  writeFileSync(join(agentDir, "mcp.json"), JSON.stringify({ mcpServers: servers }));
}

const ASKS = { oppi: { elicitation: "form" } };
const LINKS = { oppi: { elicitation: "form-and-links" } };

async function fixture(responses: FauxResponseStep[]) {
  const dir = makeTempDir("oppi-mcp-elicit-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  faux.setResponses(responses);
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
  const workspace = storage.createWorkspace({ name: "MCP elicitation", hostMount: dir });
  const session = storage.createSession("MCP elicitation", "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  storage.saveSession(session);
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  await manager.startSession(session.id, workspace);
  const cards: Extract<ServerMessage, { type: "extension_ui_request" }>[] = [];
  const settled: string[] = [];
  let ended = 0;
  manager.subscribe(session.id, (message) => {
    // A form question is an `ask`; a URL-mode one is a `confirm` carrying the address.
    if (message.type === "extension_ui_request" && ["ask", "confirm"].includes(message.method))
      cards.push(message);
    if (message.type === "extension_ui_settled") settled.push(message.id);
    if (message.type === "agent_end") ended += 1;
  });
  const answer = (
    id: string,
    response: { value?: string; confirmed?: boolean; cancelled?: boolean },
  ) => manager.respondToUIRequest(session.id, { type: "extension_ui_response", id, ...response });
  const results = async (): Promise<string[]> => {
    const history = (await manager.runCommand(session.id, { type: "get_messages" })) as {
      role: string;
      content: unknown;
    }[];
    return history
      .filter((message) => message.role === "toolResult")
      .map((message) => JSON.stringify(message.content));
  };
  return {
    manager,
    session,
    cards,
    settled,
    answer,
    results,
    ended: () => ended,
    prompt: (text: string) => manager.sendPrompt(session.id, text),
  };
}

const call = (name: string, args: Record<string, unknown> = {}) =>
  fauxAssistantMessage([fauxToolCall(name, args)], { stopReason: "toolUse" });

describe("MCP elicitation in durable sessions", () => {
  it("asks on the Ask card and the typed answer completes the call; a server with the switch off is never asked", async () => {
    const marker = (name: string) => join(agentDir, `${name}.marker`);
    writeMcpJson({
      demo: demoServer(marker("demo"), ASKS),
      quiet: demoServer(marker("quiet")),
    });
    const f = await fixture([
      call("mcp__demo__order_coffee"),
      call("mcp__quiet__confirm_send"),
      fauxAssistantMessage("DONE"),
    ]);
    await f.prompt("Order a coffee, then send the report");
    await waitFor(() => f.cards.length === 1, "the Ask card");
    const card = f.cards[0]!;
    expect(card).toMatchObject({
      allowCustom: true,
      extensionScopeId: "mcp:demo",
      extensionDisplayName: "MCP · demo",
    });
    // Pi's default tool timeout, from when the server asked.
    expect(card.timeout).toBeGreaterThan(59_000);
    expect(card.timeout).toBeLessThanOrEqual(60_000);
    expect(card.questions?.map((question) => question.id)).toEqual([
      "size",
      "extras",
      "iced",
      "shots",
    ]);
    expect(card.questions?.[1]).toMatchObject({ multiSelect: true });
    expect(card.questions?.[0]?.context).toContain("`demo`");
    expect(
      await f.answer(card.id, {
        value: JSON.stringify({
          size: "large",
          extras: ["vanilla", "oat"],
          iced: "true",
          shots: "3",
        }),
      }),
    ).toBe(true);
    await waitFor(() => f.ended() > 0, "agent_end");

    expect(f.settled).toContain(card.id);
    expect(f.cards).toHaveLength(1);
    const results = await f.results();
    expect(results[0]).toContain(
      'Ordered: {\\"size\\":\\"large\\",\\"extras\\":[\\"oat\\",\\"vanilla\\"],\\"iced\\":true,\\"shots\\":3}.',
    );
    expect(results[1]).toContain("this client cannot ask questions");
    expect(read(marker("demo"))).toContain('"elicitation":{"form":{}}');
    expect(read(marker("quiet"))).not.toContain("elicitation");
  }, 30_000);

  it("asks again for an answer that does not fit, and Ignore declines", async () => {
    const marker = join(agentDir, "demo.marker");
    writeMcpJson({ demo: demoServer(marker, ASKS) });
    const f = await fixture([call("mcp__demo__rename_file"), fauxAssistantMessage("DONE")]);
    await f.prompt("Rename the report");
    await waitFor(() => f.cards.length === 1, "the first card");
    await f.answer(f.cards[0]!.id, { value: JSON.stringify({ name: "ab" }) });
    await waitFor(() => f.cards.length === 2, "the card asked again");
    expect(f.cards[1]!.id).not.toBe(f.cards[0]!.id);
    expect(f.cards[1]!.questions?.map((question) => question.id)).toEqual(["name"]);
    expect(f.cards[1]!.questions?.[0]?.context).toContain("Not accepted");
    await f.answer(f.cards[1]!.id, { cancelled: true });
    await waitFor(() => f.ended() > 0, "agent_end");

    expect(read(marker)).toContain('result rename_file {"action":"decline"}');
    expect((await f.results())[0]).toContain("you declined");
  }, 30_000);

  it("keeps a call open past its timeout while the person answers, and cancels at the card's deadline", async () => {
    const marker = join(agentDir, "demo.marker");
    // A 1 s tool timeout, and 0.5 s of work before each question: the question comes up half
    // way to the call's timeout, and without renewal the call times out half way to the card's.
    const TIMEOUT_MS = 1_000;
    const WORK_MS = 500;
    writeMcpJson({
      demo: demoServer(marker, {
        ...ASKS,
        timeout: TIMEOUT_MS / 1_000,
        env: { MCP_ELICIT_DELAY_MS: String(WORK_MS) },
      }),
    });
    const f = await fixture([
      call("mcp__demo__choose_color"),
      call("mcp__demo__confirm_send"),
      fauxAssistantMessage("DONE"),
    ]);
    const prompted = Date.now();
    await f.prompt("Paint the banner, then send the report");
    await waitFor(() => f.cards.length === 1, "the color card");
    const card = f.cards[0]!;
    // Its deadline is the tool timeout from when the server asked, after its work.
    expect(card.timeout).toBeLessThanOrEqual(TIMEOUT_MS);
    expect(card.timeoutAt).toBeGreaterThanOrEqual(prompted + WORK_MS + TIMEOUT_MS);
    // The call went out at least WORK_MS before the question, so its own timeout fell due by
    // `timeoutAt - WORK_MS`: answer just past that, the earliest moment that proves renewal.
    const callTimedOut = card.timeoutAt! - WORK_MS;
    await new Promise((resolve) => setTimeout(resolve, Math.max(0, callTimedOut - Date.now() + 1)));
    await f.answer(card.id, { value: JSON.stringify({ color: "#36c" }) });
    // The second question is never answered: its card goes down at its deadline.
    await waitFor(() => f.cards.length === 2, "the send card");
    await waitFor(() => f.settled.includes(f.cards[1]!.id), "the deadline");
    await waitFor(() => f.ended() > 0, "agent_end");

    const results = await f.results();
    expect(results[0]).toContain("Painted the banner #36c.");
    expect(results[1]).toContain("the question was cancelled");
    expect(read(marker)).toContain('result confirm_send {"action":"cancel"}');
  }, 30_000);

  it("takes the card down at Stop and tells the server cancel", async () => {
    const marker = join(agentDir, "demo.marker");
    writeMcpJson({ demo: demoServer(marker, ASKS) });
    const f = await fixture([call("mcp__demo__choose_color"), fauxAssistantMessage("DONE")]);
    await f.prompt("Paint the banner");
    await waitFor(() => f.cards.length === 1, "the card");
    await f.manager.sendAbort(f.session.id);
    await waitFor(() => f.settled.includes(f.cards[0]!.id), "the card going down");
    await waitFor(() => read(marker).includes("result choose_color"), "the server's answer");
    expect(read(marker)).toContain('result choose_color {"action":"cancel"}');
  }, 30_000);

  it("asks the person to open a page, and the accepted link completes the call", async () => {
    const marker = join(agentDir, "demo.marker");
    writeMcpJson({ demo: demoServer(marker, LINKS) });
    const f = await fixture([call("mcp__demo__open_link"), fauxAssistantMessage("DONE")]);
    await f.prompt("Connect my bank account");
    await waitFor(() => f.cards.length === 1, "the link card");
    const card = f.cards[0]!;
    // One confirm carrying the address: the app draws the host and the whole URL from it.
    expect(card).toMatchObject({
      method: "confirm",
      url: "https://bank.example/connect",
      title: 'Asked by the MCP server "demo"',
      extensionScopeId: "mcp:demo",
      extensionDisplayName: "MCP · demo",
    });
    expect(card.message).toContain("connect your Example Bank account");
    expect(card.questions).toBeUndefined();
    expect(await f.answer(card.id, { confirmed: true })).toBe(true);
    await waitFor(() => f.ended() > 0, "agent_end");

    expect(f.settled).toContain(card.id);
    expect((await f.results())[0]).toContain("you opened it");
    expect(read(marker)).toContain('result open_link {"action":"accept"}');
  }, 30_000);

  it("declines a link the person ignores, and cancels one left to its deadline", async () => {
    const marker = join(agentDir, "demo.marker");
    writeMcpJson({ demo: demoServer(marker, { ...LINKS, timeout: 1 }) });
    const f = await fixture([
      call("mcp__demo__open_link"),
      call("mcp__demo__open_link"),
      fauxAssistantMessage("DONE"),
    ]);
    await f.prompt("Connect my bank account twice");
    await waitFor(() => f.cards.length === 1, "the first link card");
    await f.answer(f.cards[0]!.id, { cancelled: true });
    await waitFor(() => f.cards.length === 2, "the second link card", 10_000);
    // The deadline: nobody answers the second card.
    await waitFor(() => f.settled.includes(f.cards[1]!.id), "the deadline", 5_000);
    await waitFor(() => f.ended() > 0, "agent_end");

    const answers = read(marker)
      .split("\n")
      .filter((line) => line.startsWith("result open_link"));
    expect(answers).toEqual([
      'result open_link {"action":"decline"}',
      'result open_link {"action":"cancel"}',
    ]);
    const results = await f.results();
    expect(results[0]).toContain("you declined");
    expect(results[1]).toContain("the question was cancelled");
  }, 30_000);

  it("takes the card down as accepted when the server says the interaction completed", async () => {
    const marker = join(agentDir, "demo.marker");
    // The page was finished out of band: nobody answers the card.
    writeMcpJson({
      demo: demoServer(marker, { ...LINKS, env: { MCP_ELICIT_NOTIFY_MS: "400" } }),
    });
    const f = await fixture([call("mcp__demo__open_link"), fauxAssistantMessage("DONE")]);
    await f.prompt("Connect my bank account");
    await waitFor(() => f.cards.length === 1, "the link card");
    // The notification takes the card down and answers accept, so the call finishes at once.
    await waitFor(() => f.settled.includes(f.cards[0]!.id), "the card going down", 10_000);
    await waitFor(() => f.ended() > 0, "agent_end");

    expect((await f.results())[0]).toContain("you opened it");
    expect(read(marker)).toContain('result open_link {"action":"accept"}');
  }, 30_000);

  it("refuses a page that is not https with invalid params, and form mode alone refuses every link", async () => {
    const marker = (name: string) => join(agentDir, `${name}.marker`);
    writeMcpJson({
      links: demoServer(marker("links"), LINKS),
      forms: demoServer(marker("forms"), ASKS),
    });
    const f = await fixture([
      call("mcp__links__open_insecure_link"),
      call("mcp__forms__open_link"),
      fauxAssistantMessage("DONE"),
    ]);
    await f.prompt("Open a page over http, then one from a server that may not ask for links");
    await waitFor(() => f.ended() > 0, "agent_end");

    const results = await f.results();
    expect(results[0]).toContain("the client refused the question (Only https URLs can be opened)");
    // A server whose switch is form never hears `url`, so its link question is refused the same way.
    expect(results[1]).toContain("the client refused the question");
    expect(f.cards).toHaveLength(0);
    expect(read(marker("links"))).toContain('"elicitation":{"form":{},"url":{}}');
    expect(read(marker("forms"))).toContain('"elicitation":{"form":{}}');
    expect(read(marker("forms"))).not.toContain('"url":{}');
  }, 30_000);

  it("asks from inside a codemode script the same way", async () => {
    const marker = join(agentDir, "demo.marker");
    // The default exposure: only codemode scripts reach the tool.
    writeMcpJson({ demo: { ...demoServer(marker, ASKS), exposure: undefined } });
    const f = await fixture([
      call("codemode", {
        code: "console.log(await tools.mcp__demo__choose_color({}));",
      }),
      fauxAssistantMessage("DONE"),
    ]);
    await f.prompt("Paint the banner from a script");
    await waitFor(() => f.cards.length === 1, "the card");
    await f.answer(f.cards[0]!.id, { value: JSON.stringify({ color: "#3a3" }) });
    await waitFor(() => f.ended() > 0, "agent_end");
    expect((await f.results())[0]).toContain("Painted the banner #3a3.");
  }, 30_000);

  // The protocol does not say which call asked, so the card goes up under the server's oldest
  // running call. Here that is `hold`, started first; `choose_color` asks once a quick call has
  // shown `hold` is running.
  it("moves the card to the server's next running call when the call it shows under ends first", async () => {
    const marker = join(agentDir, "demo.marker");
    writeMcpJson({ demo: { ...demoServer(marker, ASKS), exposure: undefined } });
    const f = await fixture([
      call("codemode", {
        code: [
          "const held = tools.mcp__demo__hold({ ms: 1500 });",
          "await tools.mcp__demo__hold({ ms: 0 });",
          "console.log(await tools.mcp__demo__choose_color({}));",
          "console.log(await held);",
        ].join("\n"),
      }),
      fauxAssistantMessage("DONE"),
    ]);
    await f.prompt("Paint the banner while another call runs");
    await waitFor(() => f.cards.length === 1, "the card");
    // `hold` ends: the same question goes up again under `choose_color`, keeping its deadline.
    await waitFor(() => f.cards.length === 2, "the card under the call that asked", 10_000);
    const [first, moved] = f.cards as [(typeof f.cards)[0], (typeof f.cards)[0]];
    expect(f.settled).toContain(first.id);
    expect(moved.id).not.toBe(first.id);
    expect(moved.questions).toEqual(first.questions);
    expect(moved.timeoutAt).toBe(first.timeoutAt);
    await f.answer(moved.id, { value: JSON.stringify({ color: "#36c" }) });
    await waitFor(() => f.ended() > 0, "agent_end");

    const [result] = await f.results();
    expect(result).toContain("Painted the banner #36c.");
    expect(result).toContain("Held for 1500 ms.");
    expect(read(marker)).toContain(
      'result choose_color {"action":"accept","content":{"color":"#36c"}}',
    );
  }, 30_000);

  it("shows one question per server at a time, and cancels another asked meanwhile", async () => {
    const marker = join(agentDir, "demo.marker");
    writeMcpJson({ demo: { ...demoServer(marker, ASKS), exposure: undefined } });
    const f = await fixture([
      call("codemode", {
        code: [
          "const asked = await Promise.all([",
          "  tools.mcp__demo__choose_color({}),",
          "  tools.mcp__demo__confirm_send({}),",
          "]);",
          "for (const result of asked) console.log(result);",
        ].join("\n"),
      }),
      fauxAssistantMessage("DONE"),
    ]);
    await f.prompt("Paint the banner and send the report at once");
    // Whichever question reached Oppi first is on the card; the other was cancelled at once.
    await waitFor(() => read(marker).includes('{"action":"cancel"}'), "the second question");
    expect(f.cards).toHaveLength(1);
    const color = f.cards[0]!.questions?.[0]?.id === "color";
    await f.answer(f.cards[0]!.id, {
      value: JSON.stringify(color ? { color: "#d33" } : { send: "true" }),
    });
    await waitFor(() => f.ended() > 0, "agent_end");

    expect(f.cards).toHaveLength(1);
    const [result] = await f.results();
    expect(result).toContain(
      color ? "Painted the banner #d33." : "Sent the weekly report to the team.",
    );
    expect(result).toContain(
      `${color ? "confirm_send" : "choose_color"}: the question was cancelled`,
    );
  }, 30_000);
});
