/**
 * This iPhone's session socket against a server's: the device runtime (clients/apple/PiDeviceKit/js/session-stream.ts,
 * the server's own conversation stream, classic events and session protocol in JavaScriptCore) and the server's whole
 * stack (SessionManager, DurableBackend, the session socket's filter) run the same scripted turns, and a client that
 * applies each one's frames ends with the same conversation and hears the same run boundaries and errors.
 *
 * Left out, because the device host's Swift side owns them and sends them itself: `state` and `session_summary`
 * (the session record), `stop_*` (the stop command's feedback), and `extension_ui_*` (no plugin runs on the device).
 * A server's broadcaster numbers the frames it keeps for `/events` catch-up (`seq`); the device host keeps none.
 */
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { createModels } from "@earendil-works/pi-ai/models";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxThinking,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import { CodemodeSandbox } from "@earendil-works/pi-codemode";
import { createRegistry, Harness, LiveDoc } from "@earendil-works/pi-durable";
import { createCodemodeExtension } from "@earendil-works/pi-durable/codemode";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import {
  DeviceSessionStream,
  type DeviceRunState,
} from "../../clients/apple/PiDeviceKit/js/session-stream.ts";
import { restatedByConversationStream } from "../src/session-protocol.js";
import type { ConversationStreamServerMessage, ServerMessage } from "../src/types.js";
import {
  conversationOf,
  fixture,
  installDurableSessionsHooks,
  observe,
  until,
} from "./helpers/durable-sessions-harness.js";
import { makeTempDir } from "./harness/temp-dir.js";

installDurableSessionsHooks();

/** What a client holds after applying a conversation stream's frames, as the app's replica does. */
class Replica {
  readonly entries = new Map<number, Record<string, unknown>>();
  docs: Record<string, unknown> = {};
  frames: ConversationStreamServerMessage[] = [];

  apply(frame: ConversationStreamServerMessage): void {
    this.frames.push(frame);
    if (frame.type === "older") return;
    if (frame.type === "snapshot") {
      this.entries.clear();
      this.docs = { ...frame.docs };
    } else
      for (const [kind, ops] of Object.entries(frame.docs ?? {})) {
        if (ops === null) delete this.docs[kind];
        else this.docs[kind] = applyImmutable(this.docs[kind] as never, ops as Op[]);
      }
    for (const entry of frame.entries ?? [])
      this.entries.set(entry.id, entry as unknown as Record<string, unknown>);
  }

  get idle(): boolean {
    return (this.docs["pi.live"] as { run?: unknown } | undefined)?.run === undefined;
  }

  /** Resolves once the run is over here too: idle, and no frame for longer than the stream's pacing. */
  async settled(): Promise<void> {
    let seen = -1;
    await until(async () => {
      const quiet = this.idle && seen === this.frames.length;
      seen = this.frames.length;
      if (!quiet) await new Promise((resolve) => setTimeout(resolve, 150));
      return quiet;
    }, "the conversation stream goes quiet");
  }
}

/**
 * Drops what differs by run, not by code path: times and durations (a script's wall time too), the store's entry,
 * task and submission ids, which a server's extra records shift, and the catch-up sequence numbers only a server's
 * broadcaster adds.
 */
function normalized(value: unknown): unknown {
  const dropped = new Set([
    "timestamp",
    "createdAt",
    "at",
    "durationMs",
    "id",
    "taskId",
    "first",
    "inputs",
    "seq",
  ]);
  return JSON.parse(
    JSON.stringify(value, (key, field: unknown) =>
      dropped.has(key)
        ? undefined
        : typeof field === "string"
          ? field.replace(/Wall time [\d.]+ seconds/g, "Wall time")
          : field,
    ),
  );
}

/**
 * The conversation a client shows: its entries in order without the system prompt entries (each host's own
 * prompt), and the documents both hosts write the same way (the queue and the live run; `pi.agent` and `pi.usage`
 * name each host's own extensions and prompt size).
 */
function shown(replica: Replica) {
  const entries = [...replica.entries.values()]
    .sort((left, right) => (left.id as number) - (right.id as number))
    .filter((entry) => entry.kind !== "pi.system");
  return normalized({
    entries,
    live: replica.docs["pi.live"],
    inbox: replica.docs["pi.inbox"],
  });
}

const LEFT_TO_SWIFT = new Set([
  "state",
  "session_summary",
  "stop_requested",
  "stop_confirmed",
  "stop_failed",
]);

/** The classic frames a client compares: the ones the session socket sends a durable session's client. */
function classic(frames: readonly ServerMessage[]) {
  return normalized(
    frames.filter(
      (frame) =>
        !restatedByConversationStream(frame) &&
        !LEFT_TO_SWIFT.has(frame.type) &&
        !frame.type.startsWith("extension_ui"),
    ),
  );
}

type Drive = {
  /** Prompts and waits until the run settles and the stream goes quiet. */
  prompt(text: string): Promise<void>;
  /** Queues `text` as a follow-up behind the running run, without waiting for it. */
  followUp(text: string): Promise<void>;
  abort(): Promise<void>;
  running(): Promise<boolean>;
};

type Scenario = {
  steps: () => FauxResponseStep[];
  drive(run: Drive): Promise<void>;
  /** The server's Pi settings, over the fixture's. */
  settings?: Record<string, unknown>;
};

async function onServer(scenario: Scenario) {
  const f = await fixture(
    scenario.steps(),
    scenario.settings ? { settings: scenario.settings } : undefined,
  );
  await f.manager.startSession(f.parent.id, f.workspace);
  const observed = observe(f.manager, f.parent.id);
  const replica = new Replica();
  const session = f.storage.getSession(f.parent.id)!;
  const attach = { type: "attach" } as const;
  const stop = await f.manager.durableAccess.attachConversationStream(
    session,
    await f.manager.durableAccess.conversationStreamTarget(session, attach),
    attach,
    (frame) => replica.apply(frame),
  );
  const settled = () =>
    observed.messages.filter((message) => message.type === "agent_settled").length;
  await scenario.drive({
    prompt: async (text) => {
      const before = settled();
      await f.manager.sendPrompt(f.parent.id, text);
      await until(() => settled() > before, "the server's run settles");
      await replica.settled();
    },
    followUp: async (text) => {
      await f.manager.sendPrompt(f.parent.id, text, { streamingBehavior: "followUp" });
    },
    abort: () => f.manager.sendAbort(f.parent.id),
    running: async () =>
      (await (await f.harness()).snapshot(LiveDoc, conversationOf(f.storage, f.parent), context))
        ?.run !== undefined,
  });
  stop();
  observed.unsubscribe();
  return { replica, frames: observed.messages };
}

/** A device runtime's Harness and root conversation over a fresh store, answering with `steps`. */
async function deviceHarness(steps: FauxResponseStep[]) {
  const dir = makeTempDir("oppi-device-parity-");
  const cwd = join(dir, "workspace");
  mkdirSync(cwd);
  const faux = fauxProvider({ models: [{ id: "faux-1" }] });
  faux.setResponses(steps);
  const models = createModels();
  models.setProvider(faux.provider);
  const registry = createRegistry();
  registry.install(CodingTools);
  registry.install(createCodemodeExtension({ sandbox: new CodemodeSandbox(), models: false }));
  const harness = await Harness.open(
    await openNodeSqliteStorage(join(dir, "session.sqlite")),
    {
      models,
      registry,
      env: () => new NodeExecutionEnv({ cwd }),
      settings: { retry: { enabled: true, maxRetries: 3, baseDelayMs: 10 } },
    },
    context,
  );
  const conversation = await harness.root(context, {
    agent: { model: { provider: "faux", modelId: "faux-1" }, cwd },
  });
  return { harness, conversation, models };
}

async function onDevice(scenario: Scenario) {
  const { harness, conversation, models } = await deviceHarness(scenario.steps());
  const frames: ServerMessage[] = [];
  const runs: DeviceRunState[] = [];
  const replica = new Replica();
  const stream = await DeviceSessionStream.open({
    harness,
    conversation,
    sessionId: "device-parity",
    context,
    maxRetries: 3,
    contextWindow: (provider, modelId) => models.getModel(provider, modelId)?.contextWindow,
    host: {
      frames: (sent) => frames.push(...sent),
      conversation: (_socket, _generation, frame) => replica.apply(frame),
      run: (state) => runs.push(state),
      facts: () => {},
    },
  });
  replica.apply(await stream.attach("socket", 1, { type: "attach" }));
  const settled = () => runs.filter((run) => run.state === "settled").length;
  try {
    await scenario.drive({
      prompt: async (text) => {
        const before = settled();
        await conversation.submit(
          { type: "input", content: text, requestId: crypto.randomUUID() },
          context,
        );
        await until(() => settled() > before, "the device's run settles");
        await replica.settled();
      },
      followUp: async (text) => {
        await conversation.submit(
          { type: "input", content: text, requestId: crypto.randomUUID(), whenBusy: "followUp" },
          context,
        );
      },
      abort: () => conversation.abort(context, { background: true }),
      running: async () =>
        (await harness.snapshot(LiveDoc, conversation.id, context))?.run !== undefined,
    });
  } finally {
    await stream.close();
    await harness.close(context);
  }
  return { replica, frames, runs };
}

async function expectSameSocket(scenario: Scenario) {
  const server = await onServer(scenario);
  const device = await onDevice(scenario);
  expect(device.replica.frames[0]?.type).toBe("snapshot");
  // The prompt and what answered it reached the device's client.
  expect([...device.replica.entries.values()].map((entry) => entry.kind)).toContain("pi.user");
  expect(shown(device.replica)).toEqual(shown(server.replica));
  expect(classic(device.frames)).toEqual(classic(server.frames));
  return { server, device };
}

const prompted = (text: string) => async (run: Drive) => run.prompt(text);

describe("This iPhone's session socket sends a server's frames", () => {
  it("for a text answer", async () => {
    const { device } = await expectSameSocket({
      steps: () => [fauxAssistantMessage("Hello from the faux model.")],
      drive: prompted("Say hello"),
    });
    expect(classic(device.frames)).toEqual([
      { type: "agent_start" },
      { type: "agent_end" },
      { type: "agent_settled" },
    ]);
    expect(device.runs).toEqual([{ state: "started" }, { state: "settled", answered: true }]);
  });

  it("for thinking before the answer", async () => {
    const { device } = await expectSameSocket({
      steps: () => [fauxAssistantMessage([fauxThinking("Weighing it."), fauxText("Decided.")])],
      drive: prompted("Think first"),
    });
    const answer = [...device.replica.entries.values()].find(
      (entry) => entry.kind === "pi.assistant",
    );
    expect(JSON.stringify(answer)).toContain("Weighing it.");
  });

  it("for a tool call and its result", async () => {
    const { device } = await expectSameSocket({
      steps: () => [
        fauxAssistantMessage(
          fauxToolCall("write", { path: "note.txt", content: "parity\n" }, { id: "call_write" }),
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("Wrote it."),
      ],
      drive: prompted("Write a note"),
    });
    const call = [...device.replica.entries.values()].find(
      (entry) => (entry.toolCalls as Record<string, unknown> | undefined)?.call_write,
    );
    // The server's renderer for `write` drew the call row.
    expect(JSON.stringify(call?.toolCalls)).toContain("note.txt");
  });

  it("for a codemode script's nested calls", async () => {
    const { device } = await expectSameSocket({
      steps: () => [
        fauxAssistantMessage(
          fauxToolCall(
            "codemode",
            {
              code: [
                'await tools.write({ path: "a.txt", content: "one" });',
                'const read = await tools.read({ path: "a.txt" });',
                "return read;",
              ].join("\n"),
            },
            { id: "call_codemode" },
          ),
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("Script done."),
      ],
      drive: prompted("Run a script"),
      // The Pi Tools setting offers codemode on the server; the device offers it whenever its limits allow.
      settings: { defaultTools: ["read", "bash", "edit", "write", "codemode"] },
    });
    const result = [...device.replica.entries.values()].find(
      (entry) => entry.kind === "pi.tool-result",
    ) as { toolResult?: { nestedCalls?: { calls: Array<{ name?: string }> } } } | undefined;
    expect(result?.toolResult?.nestedCalls?.calls.map((call) => call.name)).toEqual([
      "write",
      "read",
    ]);
  });

  it("for a failed answer with the provider's error code", async () => {
    const usageLimit =
      'API error (400): {"error":{"message":"You have reached your usage limit.","code":"subscription_sharing_usage_limit_exceeded"}}';
    const { device } = await expectSameSocket({
      steps: () => [fauxAssistantMessage("", { stopReason: "error", errorMessage: usageLimit })],
      drive: prompted("Fail please"),
    });
    expect(classic(device.frames)).toContainEqual({
      type: "error",
      error: "You have reached your usage limit.",
      code: "subscription_sharing_usage_limit_exceeded",
    });
    expect(device.runs.at(-1)).toEqual({ state: "settled", answered: false });
  });

  it("for a stopped run", async () => {
    // A request that waits until the stop aborts it.
    const steps = (): FauxResponseStep[] => [
      (_context, options) =>
        new Promise((resolve) =>
          options?.signal?.addEventListener(
            "abort",
            () => resolve(fauxAssistantMessage("", { stopReason: "aborted" })),
            { once: true },
          ),
        ),
    ];
    const { device } = await expectSameSocket({
      steps,
      drive: async (run) => {
        const prompt = run.prompt("Hang until stopped");
        await until(() => run.running(), "the run starts");
        await run.abort();
        await prompt;
      },
    });
    expect(classic(device.frames).at(-1)).toEqual({ type: "agent_settled" });
    expect(device.runs.at(-1)).toEqual({ state: "settled", answered: false });
  });

  it("for a failed run, then the input queued behind it", async () => {
    // The first request fails once the follow-up waits behind it; the follow-up then runs.
    let fail = () => {};
    const steps = (): FauxResponseStep[] => {
      const queued = new Promise<void>((resolve) => (fail = resolve));
      return [
        async () => {
          await queued;
          return fauxAssistantMessage("", {
            stopReason: "error",
            errorMessage: "The model refused.",
          });
        },
        fauxAssistantMessage("Answered the follow-up."),
      ];
    };
    const { device } = await expectSameSocket({
      steps,
      drive: async (run) => {
        const prompt = run.prompt("Fail first");
        await until(() => run.running(), "the run starts");
        await run.followUp("Then answer this");
        fail();
        await prompt;
      },
    });
    const kinds = [...device.replica.entries.values()]
      .filter((entry) => entry.kind !== "pi.system")
      .map((entry) => entry.kind);
    // The failure's card sits before the follow-up, which got its answer.
    expect(kinds.indexOf("oppi.failure")).toBeGreaterThan(-1);
    expect(kinds.lastIndexOf("pi.user")).toBeGreaterThan(kinds.indexOf("oppi.failure"));
    expect(JSON.stringify([...device.replica.entries.values()].at(-1))).toContain(
      "Answered the follow-up.",
    );
    expect(classic(device.frames)).toContainEqual({ type: "error", error: "The model refused." });
    expect(device.runs.at(-1)).toEqual({ state: "settled", answered: true });
  });
});

describe("This iPhone's REST transcript", () => {
  it("holds every entry of a conversation longer than a snapshot", async () => {
    const turns = 60;
    const { harness, conversation, models } = await deviceHarness(
      Array.from({ length: turns }, (_, turn) => fauxAssistantMessage(`Answer ${turn}.`)),
    );
    const stream = await DeviceSessionStream.open({
      harness,
      conversation,
      sessionId: "device-transcript",
      context,
      maxRetries: 3,
      contextWindow: (provider, modelId) => models.getModel(provider, modelId)?.contextWindow,
      host: { frames: () => {}, conversation: () => {}, run: () => {}, facts: () => {} },
    });
    try {
      for (let turn = 0; turn < turns; turn += 1) {
        const submission = await conversation.submit(
          { type: "input", content: `Question ${turn}`, requestId: crypto.randomUUID() },
          context,
        );
        await submission.wait(context);
      }
      const snapshot = await stream.snapshot();
      const entries = await stream.entries();
      expect(snapshot.type === "snapshot" && snapshot.hasOlder).toBe(true);
      expect(entries.length).toBeGreaterThan(
        snapshot.type === "snapshot" ? snapshot.entries.length : 0,
      );
      expect(entries.filter((entry) => entry.kind === "pi.user")).toHaveLength(turns);
      const ids = entries.map((entry) => entry.id);
      expect(ids).toEqual([...ids].sort((left, right) => left - right));
      expect(new Set(ids).size).toBe(ids.length);
      expect(JSON.stringify(entries.find((entry) => entry.kind === "pi.user"))).toContain(
        "Question 0",
      );
      expect(JSON.stringify(entries.at(-1))).toContain(`Answer ${turns - 1}.`);
    } finally {
      await stream.close();
      await harness.close(context);
    }
  });
});
