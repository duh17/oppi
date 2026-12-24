import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { applyImmutable, type Op } from "@earendil-works/chord/delta";
import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import type { NoticeSource } from "../src/notices.js";

/** Every notice on: the paths under test derive cache misses and their siblings from history. */
const NOTICES_ON = (): NoticeSource => ({
  settings: { cacheMisses: true, cacheWarming: true, compactionCosts: true, reasoningDrops: true },
});
import { obj } from "@earendil-works/pi-schema";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxThinking,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import {
  Harness,
  LiveDoc,
  createRegistry,
  defineExtension,
  defineTask,
  defineTool,
  type CommitObserver,
  type CommitPublication,
  type Conversation,
  type EntryId,
  type Extension,
} from "@earendil-works/pi-durable";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { createCodemodeExtension } from "@earendil-works/pi-durable/codemode";
import { CodemodeSandbox } from "@earendil-works/pi-codemode";
import { DurableInputCards, DurableUI, DurableUIClientDoc } from "../src/durable-ui.js";
import {
  CONVERSATION_SNAPSHOT_LIMIT,
  attachConversationStream,
  readOlderConversationEntries,
  type ConversationStreamSubscription,
} from "../src/durable-conversation-stream.js";
import { readDurableToolOutput, readDurableTrace } from "../src/durable-history.js";
import { getSessionAttachment } from "../src/session-attachments.js";
import { messageMediaStore } from "../src/durable-message-media.js";
import {
  previewToolOutput,
  type MessageMediaStoreScope,
} from "../src/shared/durable-conversation-view.js";
import { parseConversationStreamAttach } from "../src/shared/conversation-stream-parse.js";
import { utf8Prefix } from "../src/shared/utf8.js";
import { withNestedCallDetails } from "../src/durable-nested-call-details.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import type { ConversationEntryView, ConversationStreamServerMessage } from "../src/types.js";
import {
  conversationReference,
  shownEntries,
  upsertEntries,
} from "./harness/conversation-stream-reference.js";
import { makeTempDir } from "./harness/temp-dir.js";

const harnesses = new Set<Harness>();
const subscriptions = new Set<ConversationStreamSubscription>();
afterEach(async () => {
  for (const subscription of subscriptions) subscription.dispose();
  subscriptions.clear();
  await Promise.all([...harnesses].map((harness) => harness.close(context)));
  harnesses.clear();
});

const LONG_ANSWER = Array.from({ length: 40 }, (_, index) => `word${index}`).join(" ");

async function fixture(
  responses: FauxResponseStep[],
  options?: {
    slow?: boolean;
    extensions?: Extension[];
    /** Extensions whose tools the agent is offered too. */
    toolExtensions?: Extension[];
    /** Overrides the faux provider's streaming (default: instant). */
    provider?: Parameters<typeof fauxProvider>[0];
  },
) {
  const dir = makeTempDir("oppi-conversation-stream-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider(
    options?.provider ??
      (options?.slow ? { tokensPerSecond: 60, tokenSize: { min: 3, max: 3 } } : {}),
  );
  faux.setResponses(responses);
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  const registry = createRegistry();
  registry.install(CodingTools);
  for (const extension of [...(options?.extensions ?? []), ...(options?.toolExtensions ?? [])])
    registry.install(extension);
  const open = async () => {
    const opened = await Harness.open(
      await openNodeSqliteStorage(join(dir, "stream.sqlite")),
      {
        models,
        registry,
        env: () => new NodeExecutionEnv({ cwd: dir }),
        settings: { compaction: { enabled: false } },
      },
      context,
    );
    harnesses.add(opened);
    return opened;
  };
  const harness = await open();
  const conversation = await harness.createConversation(
    {
      ownership: { kind: "ownerless" },
      agent: {
        model: { provider: "faux", modelId: "faux-1" },
        tools: [
          ...(CodingTools.tools ?? []),
          ...(options?.toolExtensions ?? []).flatMap((extension) => extension.tools ?? []),
        ],
        cwd: dir,
      },
    },
    context,
  );
  return { harness, conversation, faux, open };
}

type Frame = ConversationStreamServerMessage & { receivedAt: number };

/** A client: wire-roundtripped frames applied to a replica the way the iOS step will. */
class Client {
  readonly frames: Frame[] = [];
  entries: ConversationEntryView[] = [];
  docs: Record<string, unknown> = {};
  head = 0;
  subscription!: ConversationStreamSubscription;

  apply(frame: ConversationStreamServerMessage): void {
    if (frame.type === "snapshot") {
      this.entries = [...frame.entries];
      this.docs = { ...frame.docs };
      this.head = frame.head;
      return;
    }
    if (frame.type === "older") {
      this.entries = [...frame.entries, ...this.entries];
      return;
    }
    this.entries = upsertEntries(this.entries, this.head, frame.entries ?? []);
    for (const [kind, ops] of Object.entries(frame.docs ?? {})) {
      if (ops === null) delete this.docs[kind];
      else this.docs[kind] = applyImmutable(this.docs[kind], ops as Op[]);
    }
  }

  get tip(): number {
    return Math.max(0, ...this.entries.map((entry) => entry.id));
  }

  live(): Record<string, unknown> | undefined {
    return this.docs["pi.live"] as Record<string, unknown> | undefined;
  }
}

async function attach(
  f: { harness: Harness; conversation: Conversation },
  afterEntryId?: number,
  client = new Client(),
  mode?: "live",
  notices?: () => NoticeSource,
  media?: MessageMediaStoreScope,
  previewBytes?: number,
): Promise<Client> {
  client.subscription = await attachConversationStream({
    harness: f.harness,
    conversationId: f.conversation.id,
    renderers: new MobileRendererRegistry(),
    ...(notices ? { notices } : {}),
    ...(media ? { media: messageMediaStore(media) } : {}),
    ...(mode ? { mode } : {}),
    ...(afterEntryId !== undefined ? { afterEntryId } : {}),
    ...(previewBytes !== undefined ? { previewBytes } : {}),
    send: (frame) => {
      const wire = JSON.parse(JSON.stringify(frame)) as ConversationStreamServerMessage;
      client.frames.push({ ...wire, receivedAt: Date.now() });
      client.apply(wire);
    },
  });
  subscriptions.add(client.subscription);
  return client;
}

async function prompt(conversation: Conversation, content: string): Promise<void> {
  const submission = await conversation.submit({ type: "input", content }, context);
  expect((await submission.wait(context)).status).toBe("done");
  await conversation.waitForIdle(context);
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 300));

/** Every replica must converge to the conversation as the Harness reads it, without a room. */
async function expectConverged(
  f: { harness: Harness; conversation: Conversation },
  client: Client,
): Promise<void> {
  const reference = await conversationReference(
    f.harness,
    f.conversation.id,
    new MobileRendererRegistry(),
  );
  expect(shownEntries(client.entries)).toEqual(reference.entries);
  expect(client.docs).toEqual(reference.docs);
  expect(client.head).toBe(reference.head);
}

/** Entry ids the trace shows as cards, and every entry id it shows. */
async function traceCards(f: { harness: Harness; conversation: Conversation }) {
  const trace = await readDurableTrace(f.harness, f.conversation.id, "full");
  return {
    cards: trace.filter((event) => event.presentation).map((event) => Number(event.id)),
    ids: new Set(trace.map((event) => Number(/^(?:result-)?(\d+)/.exec(event.id)?.[1]))),
  };
}

function wire(frame: ConversationStreamServerMessage): ConversationStreamServerMessage {
  return JSON.parse(JSON.stringify(frame)) as ConversationStreamServerMessage;
}

function liveTextOps(frame: Frame): Op[] {
  if (frame.type !== "update") return [];
  const ops = (frame.docs?.["pi.live"] ?? []) as Op[];
  return ops.filter((op) => op.length >= 2 && Array.isArray(op[1]) && op[1].at(-1) === "text");
}

describe("durable conversation stream", { timeout: 30_000 }, () => {
  it("streams grown text as append ops and lands the answer with the live clear in one frame", async () => {
    const f = await fixture([fauxAssistantMessage(LONG_ANSWER)], { slow: true });
    const client = await attach(f);
    expect(client.frames[0]).toMatchObject({ type: "snapshot", head: 0, hasOlder: false });
    // Pi's private provider state never reaches clients.
    expect(Object.keys(client.docs).sort()).toEqual([
      "pi.agent",
      "pi.inbox",
      "pi.live",
      "pi.usage",
    ]);

    await prompt(f.conversation, "stream please");
    await settle();

    const appends = client.frames.flatMap(liveTextOps).filter((op) => op[0] === "a");
    expect(appends.length).toBeGreaterThanOrEqual(2);
    // Once the text exists, growth never resends it whole.
    const textSets = client.frames.flatMap(liveTextOps).filter((op) => op[0] === "s");
    expect(textSets).toEqual([]);

    // Replay frame by frame: the answer entry appears in exactly the frame that clears
    // the streaming partial, so there is never a gap or a duplicate.
    const replay = new Client();
    let landed = 0;
    for (const frame of client.frames) {
      const hadPartial = Boolean(replay.live()?.generation);
      const hadAnswer = replay.entries.some((entry) => entry.kind === "pi.assistant");
      replay.apply(frame);
      const hasPartial = Boolean(replay.live()?.generation);
      const hasAnswer = replay.entries.some((entry) => entry.kind === "pi.assistant");
      if (hadPartial && !hasPartial) {
        expect(hasAnswer && !hadAnswer).toBe(true);
        landed += 1;
      }
      if (hasAnswer && !hadAnswer) expect(hadPartial && !hasPartial).toBe(true);
    }
    expect(landed).toBe(1);
    const answer = client.entries.find((entry) => entry.kind === "pi.assistant");
    expect(JSON.stringify(answer?.model)).toContain("word39");

    // Coalesced: updates are at least one frame interval apart.
    const updates = client.frames.filter((frame) => frame.type === "update");
    for (let index = 1; index < updates.length; index += 1)
      expect(updates[index]!.receivedAt - updates[index - 1]!.receivedAt).toBeGreaterThanOrEqual(
        95,
      );
    await expectConverged(f, client);
  });

  it("decorates committed and live tool calls with renderer segments", async () => {
    const f = await fixture([
      // Slow enough that the running round reaches a frame.
      fauxAssistantMessage(
        [fauxToolCall("bash", { command: "sleep 0.4; echo streamed" }, { id: "call-1" })],
        {
          stopReason: "toolUse",
        },
      ),
      fauxAssistantMessage("done"),
    ]);
    const client = await attach(f);
    await prompt(f.conversation, "run it");
    await settle();

    const call = client.entries.find((entry) => entry.toolCalls?.["call-1"]);
    expect(call?.kind).toBe("pi.assistant");
    expect(JSON.stringify(call?.toolCalls?.["call-1"]?.callSegments)).toContain("echo streamed");
    const result = client.entries.find((entry) => entry.kind === "pi.tool-result");
    expect(result?.toolResult?.outputAvailability).toBeDefined();
    expect(result).not.toHaveProperty("conversationId");
    expect(result).not.toHaveProperty("byTaskId");
    // The running round named the call with the same presentation as the committed entry.
    const replay = new Client();
    const liveCalls = [];
    for (const frame of client.frames) {
      replay.apply(frame);
      const toolCalls = replay.live()?.toolCalls as Record<string, unknown> | undefined;
      if (toolCalls?.["call-1"]) liveCalls.push(toolCalls["call-1"]);
    }
    expect(liveCalls[0]).toEqual(call?.toolCalls?.["call-1"]);
    await expectConverged(f, client);
  });

  it("ships the live answer projected, with each tool call's arguments resolved once", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage(
          [
            fauxThinking("Plan the call."),
            { type: "text", text: "Running it now." },
            fauxToolCall("bash", { command: "echo streamed" }, { id: "call-1" }),
          ],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("done"),
      ],
      // One character per tick: the tool call stays in the committed partials long enough
      // that a client holds it before the answer lands.
      { provider: { tokensPerSecond: 20, tokenSize: { min: 1, max: 1 } } },
    );
    const client = await attach(f);
    await prompt(f.conversation, "run it");
    await settle();

    // Replay frame by frame: every `pi.live` a client can hold is projected like an entry.
    const replay = new Client();
    const messages: Array<Record<string, unknown>> = [];
    const callBlocks: Array<Record<string, unknown>> = [];
    for (const frame of client.frames) {
      replay.apply(frame);
      const generation = replay.live()?.generation as
        { message?: Record<string, unknown> } | undefined;
      const message = generation?.message;
      if (!message) continue;
      messages.push(message);
      for (const block of (message.content as Array<Record<string, unknown>>) ?? [])
        if (block.type === "toolCall") callBlocks.push(block);
    }
    expect(messages.length).toBeGreaterThan(0);
    // The provider's own object never leaves the server: no api, provider, model, or usage.
    for (const message of messages)
      expect(Object.keys(message)).toEqual(["role", "content", "timestamp", "stopReason"]);
    expect(callBlocks.length).toBeGreaterThan(0);
    for (const block of callBlocks) {
      expect(block).not.toHaveProperty("partialJson");
      expect(typeof block.arguments).toBe("object");
    }
    expect(JSON.stringify(client.frames)).not.toContain("partialJson");
    expect(JSON.stringify(client.frames)).not.toContain('"signature"');

    // Projection keeps the sharing the room diffs: a growing text block is still an append.
    const textOps = client.frames.flatMap(liveTextOps);
    expect(textOps.filter((op) => op[0] === "a").length).toBeGreaterThan(0);
    expect(textOps.filter((op) => op[0] !== "a")).toEqual([]);
    await expectConverged(f, client);
  });

  // Classic stores a tool's voice clip as the event arrives; a durable session commits the
  // result without that step, so its card played a transcript the app had no bytes for.
  it("stores a tool's voice clip so the durable card plays from the session attachment route", async () => {
    const audioRoot = makeTempDir("oppi-stream-voice-");
    const dataDir = makeTempDir("oppi-stream-attachments-");
    const wav = Buffer.from("RIFF\u0000\u0000\u0000\u0000WAVEfmt ", "latin1");
    const sourcePath = join(audioRoot, "reply.wav");
    writeFileSync(sourcePath, wav);
    const speak = defineExtension({
      name: "oppi.test-speak",
      tools: [
        defineTool({
          name: "speak",
          description: "Answer with a recorded voice clip.",
          parameters: obj({}),
          async execute() {
            return {
              output: [{ type: "text", text: "Voice message" }],
              details: {
                kind: "audio_presentation",
                text: "Here is the recorded answer.",
                playbackBehavior: "playNow",
                audio: { kind: "audio", mimeType: "audio/wav", path: sourcePath },
              },
            };
          },
        }),
      ],
    });
    const f = await fixture(
      [
        fauxAssistantMessage([fauxToolCall("speak", {}, { id: "call-voice" })], {
          stopReason: "toolUse",
        }),
        fauxAssistantMessage("done"),
      ],
      { toolExtensions: [speak] },
    );
    const client = await attach(f, undefined, undefined, undefined, undefined, {
      dataDir,
      sessionId: "s-audio",
      trustedSourceRoots: [audioRoot],
    });
    await prompt(f.conversation, "say it");
    await settle();

    const result = client.entries.find((entry) => entry.kind === "pi.tool-result");
    const details = (result?.model?.[0] as { details?: Record<string, unknown> } | undefined)
      ?.details as
      | {
          kind?: string;
          text?: string;
          audio?: { id?: string; path?: string; storageKey?: string };
        }
      | undefined;
    expect(details?.kind).toBe("audio_presentation");
    expect(details?.text).toBe("Here is the recorded answer.");
    expect(details?.audio?.id).toMatch(/^att_call-voice_/);
    expect(details?.audio).not.toHaveProperty("path");
    expect(JSON.stringify(client.frames)).not.toContain(audioRoot);

    // The attachment route the app fetches plays it.
    const stored = await getSessionAttachment(dataDir, "s-audio", String(details?.audio?.id));
    expect(stored?.record).toMatchObject({ kind: "audio", mimeType: "audio/wav" });
    expect(stored ? readFileSync(stored.path) : null).toEqual(wav);
  });

  it("lists a code mode script's calls live while it runs and on its result, with the same ids", async () => {
    const codemode = createCodemodeExtension({ sandbox: new CodemodeSandbox(), models: false });
    const long = "x".repeat(300);
    const f = await fixture(
      [
        fauxAssistantMessage(
          [
            fauxToolCall(
              "codemode",
              {
                code: [
                  'await tools.bash({ command: "sleep 0.4; echo one" });',
                  'await tools.bash({ command: "exit 3" });',
                  `await tools.bash({ command: "echo ${long}" });`,
                  'return "done";',
                ].join("\n"),
              },
              { id: "call-1" },
            ),
          ],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("done"),
      ],
      { toolExtensions: [codemode] },
    );
    const client = await attach(f);
    await prompt(f.conversation, "script it");
    await settle();

    const result = client.entries.find((entry) => entry.kind === "pi.tool-result");
    const committed = result?.toolResult?.nestedCalls;
    expect(committed).toEqual({
      calls: [
        {
          id: "call-1/c1",
          name: "bash",
          status: "ok",
          arguments: { command: "sleep 0.4; echo one" },
          durationMs: expect.any(Number),
        },
        {
          id: "call-1/c2",
          name: "bash",
          status: "error",
          arguments: { command: "exit 3" },
          durationMs: expect.any(Number),
          error: expect.any(String),
        },
        // Arguments cut for display are no longer JSON: only their size is known.
        {
          id: "call-1/c3",
          name: "bash",
          status: "ok",
          argumentsBytes: 200,
          durationMs: expect.any(Number),
        },
      ],
      complete: true,
    });

    // While it ran, the call's calls showed live under the same ids, and the raw slots
    // (arguments, details, usage) never left the server.
    const replay = new Client();
    const live: Array<{ calls: Array<{ id: string; status: string }> }> = [];
    for (const frame of client.frames) {
      replay.apply(frame);
      const calls = (
        replay.live()?.nestedCalls as Record<string, (typeof live)[number]> | undefined
      )?.["call-1"];
      if (calls) live.push(calls);
    }
    expect(live.some((calls) => calls.calls[0]?.status === "running")).toBe(true);
    const ids = new Set(committed?.calls.map((call) => call.id));
    for (const calls of live) for (const call of calls.calls) expect(ids.has(call.id)).toBe(true);
    expect(replay.live()).not.toHaveProperty("nestedCalls");
    expect(JSON.stringify(client.frames)).not.toContain("nestedTools");

    // Trace history lists the same calls.
    const trace = await readDurableTrace(f.harness, f.conversation.id, "full");
    expect(trace.find((event) => event.type === "toolResult")?.nestedCalls).toEqual(committed);
    await expectConverged(f, client);
  });

  it("shows a script call's details live and on its result, and when a running call started", async () => {
    // A call that names a child conversation, as a spawn does, then runs a while.
    const probe = defineExtension({
      name: "oppi.test-probe",
      tools: [
        defineTool({
          name: "probe",
          description: "Start a child.",
          parameters: obj({}),
          async execute(_args, api, context) {
            await api.details({ conversationId: 7, sessionId: "s-child" }, context);
            await new Promise((resolve) => setTimeout(resolve, 600));
            return {
              output: [{ type: "text" as const, text: "started" }],
              // Private to the server: never sent to clients.
              details: { conversationId: 7, sessionId: "s-child", fullOutputPath: "/private/out" },
            };
          },
        }),
      ],
    });
    const codemode = withNestedCallDetails(
      createCodemodeExtension({ sandbox: new CodemodeSandbox(), models: false }),
    );
    const f = await fixture(
      [
        fauxAssistantMessage(
          [
            fauxToolCall(
              "codemode",
              { code: 'await tools.probe({});\nawait tools.bash({ command: "true" });' },
              { id: "call-1" },
            ),
          ],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("done"),
      ],
      { toolExtensions: [codemode, probe] },
    );
    const client = await attach(f);
    const before = Date.now();
    await prompt(f.conversation, "script it");
    await settle();

    type Call = { id: string; status: string; details?: unknown; startedAt?: number };
    const replay = new Client();
    const running: Call[] = [];
    for (const frame of client.frames) {
      replay.apply(frame);
      const calls = (
        replay.live()?.nestedCalls as Record<string, { calls: Call[] }> | undefined
      )?.["call-1"]?.calls;
      const first = calls?.[0];
      if (first?.status === "running") running.push(first);
    }
    const live = running.findLast((call) => call.startedAt !== undefined);
    expect(live).toMatchObject({
      id: "call-1/c1",
      details: { conversationId: 7, sessionId: "s-child" },
    });
    expect(live?.startedAt).toBeGreaterThanOrEqual(before);
    expect(live?.startedAt).toBeLessThanOrEqual(Date.now());

    // The result keeps each call's own details, so a reload finds the child too.
    const result = client.entries.find((entry) => entry.kind === "pi.tool-result");
    const committed = result?.toolResult?.nestedCalls?.calls;
    expect(committed?.[0]).toMatchObject({
      id: "call-1/c1",
      status: "ok",
      details: { conversationId: 7, sessionId: "s-child" },
    });
    expect(committed?.[0]).not.toHaveProperty("startedAt");
    expect(JSON.stringify(client.frames)).not.toContain("/private/out");
    const trace = await readDurableTrace(f.harness, f.conversation.id, "full");
    expect(trace.find((event) => event.type === "toolResult")?.nestedCalls?.calls[0]).toEqual(
      committed?.[0],
    );
    await expectConverged(f, client);
  });

  it("resumes after a disconnect mid-turn with the missing entries and no snapshot", async () => {
    const f = await fixture(
      [fauxAssistantMessage("first answer"), fauxAssistantMessage(LONG_ANSWER)],
      { slow: true },
    );
    const first = await attach(f);
    await prompt(f.conversation, "one");
    await settle();
    const cursor = first.tip;
    expect(cursor).toBeGreaterThan(0);

    // Disconnect after the second turn starts streaming.
    const streamed = first.frames.length;
    const running = prompt(f.conversation, "two");
    await expect
      .poll(() => first.frames.slice(streamed).some((frame) => liveTextOps(frame).length > 0), {
        timeout: 15_000,
      })
      .toBe(true);
    first.subscription.dispose();
    const before = first.frames.length;
    const heldTip = first.tip;
    expect(heldTip).toBeGreaterThan(cursor);
    await running;
    await settle();
    expect(first.frames).toHaveLength(before);

    const resumed = await attach(f, heldTip, first);
    expect(resumed.frames).toHaveLength(before + 1);
    const frame = resumed.frames[before];
    expect(frame?.type).toBe("update");
    // The prompt's user entry arrived before the disconnect; only the answer is missing.
    const missing = frame?.type === "update" ? (frame.entries ?? []) : [];
    expect(missing.map((entry) => entry.kind)).toEqual(["pi.assistant"]);
    expect(missing.every((entry) => entry.id > heldTip)).toBe(true);
    // Documents are resent whole because the client's copies are unknown.
    expect(frame?.type === "update" && frame.docs?.["pi.live"]?.[0]?.[0]).toBe("r");
    await expectConverged(f, resumed);
  });

  it("sends a snapshot when the head moves and for cursors before the head or unknown", async () => {
    const f = await fixture([fauxAssistantMessage("one"), fauxAssistantMessage("two")]);
    const client = await attach(f);
    await prompt(f.conversation, "first");
    await settle();
    const stale = client.tip;
    expect(stale).toBeGreaterThan(0);
    await prompt(f.conversation, "second");
    await settle();
    const kept = client.entries.find((entry) => entry.id > stale)!.id;

    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(f.conversation.id, {
        kind: "pi.compaction",
        head: kept as EntryId,
        model: [{ role: "user", content: "<summary>first</summary>", timestamp: 1 }],
      });
    }, context);
    await settle();
    const snapshot = client.frames.at(-1)!;
    expect(snapshot.type).toBe("snapshot");
    if (snapshot.type !== "snapshot") return;
    expect(snapshot.entries[0]?.kind).toBe("pi.compaction");
    expect(snapshot.head).toBe(snapshot.entries[0]?.id);
    expect(snapshot.hasOlder).toBe(true);
    expect(snapshot.entries.slice(1).every((entry) => entry.id >= kept)).toBe(true);

    expect((await attach(f, stale)).frames[0]?.type).toBe("snapshot");
    expect((await attach(f, 999_999)).frames[0]?.type).toBe("snapshot");
    const current = await attach(f, client.tip);
    expect(current.frames[0]).toMatchObject({ type: "update", entries: [] });
    await expectConverged(f, client);
  });

  it("streams only the live documents in live mode, through turns and head moves", async () => {
    const f = await fixture([fauxAssistantMessage(LONG_ANSWER)], { slow: true });
    const full = await attach(f);
    const live = await attach(f, undefined, new Client(), "live");
    expect(live.frames[0]).toMatchObject({
      type: "snapshot",
      head: 0,
      hasOlder: false,
      entries: [],
    });

    await prompt(f.conversation, "first");
    await settle();
    const tip = full.tip;
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(f.conversation.id, {
        kind: "pi.compaction",
        head: tip as EntryId,
        model: [{ role: "user", content: "<summary>first</summary>", timestamp: 1 }],
      });
    }, context);
    await settle();

    // The full replica got the answer and a snapshot for the head move; the live one only
    // the answer streaming in `pi.live`, and never an entry.
    expect(full.frames.filter((frame) => frame.type === "snapshot")).toHaveLength(2);
    expect(live.frames.filter((frame) => frame.type === "snapshot")).toHaveLength(1);
    expect(live.frames.flatMap(liveTextOps).length).toBeGreaterThanOrEqual(2);
    for (const frame of live.frames) {
      if (frame.type === "snapshot") expect(frame.entries).toEqual([]);
      else expect(frame).not.toHaveProperty("entries");
      const kinds = Object.keys((frame as { docs?: object }).docs ?? {});
      expect(kinds.every((kind) => kind === "pi.live" || kind === "pi.inbox")).toBe(true);
    }
    expect(live.entries).toEqual([]);
    expect(live.docs["pi.live"]).toEqual(full.docs["pi.live"]);
    expect(live.docs["pi.inbox"]).toEqual(full.docs["pi.inbox"]);
  });

  it("loads a closed room's successor with the head marker and the entries it keeps", async () => {
    const f = await fixture([fauxAssistantMessage("one"), fauxAssistantMessage("two")]);
    const live = await attach(f);
    await prompt(f.conversation, "first");
    await prompt(f.conversation, "second");
    await settle();
    // Compaction keeps the second turn, whose ids are below the compaction entry's.
    const kept = live.entries.filter((entry) => entry.kind === "pi.user").at(-1)!.id;
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(f.conversation.id, {
        kind: "pi.compaction",
        head: kept as EntryId,
        model: [{ role: "user", content: "<summary>first</summary>", timestamp: 1 }],
      });
    }, context);
    await settle();
    const ids = live.entries.map((entry) => entry.id);
    expect(ids.length).toBeGreaterThan(2);
    expect(ids.slice(1).every((id) => id >= kept && id < live.head)).toBe(true);

    // The last subscriber leaving closes the room; the next attach loads a new one.
    live.subscription.dispose();
    const cold = await attach(f);
    expect(cold.frames[0]).toMatchObject({ type: "snapshot", head: live.head, hasOlder: true });
    expect(cold.entries.map((entry) => entry.id)).toEqual(ids);
    await expectConverged(f, cold);

    // A reset keeps nothing before it; the entries after it are kept.
    const reset = await f.conversation.commit(async (tx) => {
      const marker = await tx.appendEntry(f.conversation.id, {
        kind: "pi.reset",
        head: "self",
        model: [{ role: "user", content: "fresh start", timestamp: 2 }],
      });
      await tx.appendEntry(f.conversation.id, {
        kind: "pi.user",
        model: [{ role: "user", content: "after reset", timestamp: 3 }],
      });
      return marker.id;
    }, context);
    cold.subscription.dispose();
    const afterReset = await attach(f);
    expect(afterReset.head).toBe(reset);
    expect(afterReset.entries.map((entry) => entry.kind)).toEqual(["pi.reset", "pi.user"]);
    await expectConverged(f, afterReset);
  });

  describe("cache-miss notices", () => {
    // A warm answer, then one that re-billed 100k tokens after 7 idle minutes.
    const answer = (text: string, timestamp: number, input: number, cacheRead: number) => ({
      kind: "pi.assistant",
      model: [
        {
          ...fauxAssistantMessage(text),
          timestamp,
          usage: {
            input,
            output: 0,
            cacheRead,
            cacheWrite: 0,
            totalTokens: input + cacheRead,
            cost: { input: input * 1e-5, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
          },
        },
      ],
    });
    const warm = answer("warm", 1_000, 0, 100_000);
    const rebilled = answer("rebilled", 1_000 + 7 * 60_000, 100_000, 0);
    const notices = (client: Client) =>
      client.entries.flatMap((entry) => (entry.cacheMiss ? [[entry.id, entry.cacheMiss]] : []));

    it("sends the notice with the answer that paid on attach, and again after a reload", async () => {
      const f = await fixture([]);
      const ids = await f.conversation.commit(async (tx) => {
        const first = await tx.appendEntry(f.conversation.id, warm);
        const second = await tx.appendEntry(f.conversation.id, rebilled);
        return [first.id, second.id];
      }, context);
      const expected = [
        [
          ids[1],
          {
            id: `cache-miss:${1_000 + 7 * 60_000}:faux/faux-1`,
            message: "Cache miss after 7m idle: 100k tokens re-billed (~$1.00)",
          },
        ],
      ];

      const first = await attach(f, undefined, new Client(), undefined, NOTICES_ON);
      expect(notices(first)).toEqual(expected);
      first.subscription.dispose();
      // A full reload attaches without a cursor to a new room: the same single notice.
      const reloaded = await attach(f, undefined, new Client(), undefined, NOTICES_ON);
      expect(notices(reloaded)).toEqual(expected);
    });

    it("sends the notice in the frame that lands a live answer", async () => {
      const f = await fixture([]);
      await f.conversation.commit(async (tx) => {
        await tx.appendEntry(f.conversation.id, warm);
      }, context);
      const client = await attach(f, undefined, new Client(), undefined, NOTICES_ON);
      expect(notices(client)).toEqual([]);

      const landed = await f.conversation.commit(
        async (tx) => (await tx.appendEntry(f.conversation.id, rebilled)).id,
        context,
      );
      await settle();
      expect(notices(client).map(([id]) => id)).toEqual([landed]);
    });

    it("sends the notice on a paged-in older answer, compared with answers before the page", async () => {
      const f = await fixture([]);
      const ids = await f.conversation.commit(async (tx) => {
        const entries = [warm, rebilled, warm].map((entry) =>
          tx.appendEntry(f.conversation.id, entry),
        );
        return (await Promise.all(entries)).map((entry) => entry.id);
      }, context);
      const read = (notices?: NoticeSource) =>
        readOlderConversationEntries({
          harness: f.harness,
          conversationId: f.conversation.id,
          renderers: new MobileRendererRegistry(),
          beforeEntryId: ids[2]!,
          limit: 1,
          ...(notices ? { notices } : {}),
        });

      // The page holds only the answer that paid; the one it was compared with is before it.
      const withNotices = await read(NOTICES_ON);
      expect(withNotices.entries.map((entry) => [entry.id, entry.cacheMiss?.message])).toEqual([
        [ids[1], "Cache miss after 7m idle: 100k tokens re-billed (~$1.00)"],
      ]);
      expect((await read()).entries[0]?.cacheMiss).toBeUndefined();
    });

    it("sends none while the setting is off", async () => {
      const f = await fixture([]);
      await f.conversation.commit(async (tx) => {
        await tx.appendEntry(f.conversation.id, warm);
        await tx.appendEntry(f.conversation.id, rebilled);
      }, context);

      expect(notices(await attach(f))).toEqual([]);
    });

    it("sends none for an answer after a compaction, though the entries it kept display after it", async () => {
      const f = await fixture([]);
      await f.conversation.commit(async (tx) => {
        const kept = await tx.appendEntry(f.conversation.id, warm);
        await tx.appendEntry(f.conversation.id, {
          kind: "pi.compaction",
          head: kept.id,
          model: [{ role: "user", content: "<summary>s</summary>", timestamp: 2 }],
        });
        await tx.appendEntry(f.conversation.id, rebilled);
      }, context);

      const client = await attach(f, undefined, new Client(), undefined, NOTICES_ON);
      expect(client.entries.map((entry) => entry.kind)).toEqual([
        "pi.compaction",
        "pi.assistant",
        "pi.assistant",
      ]);
      expect(notices(client)).toEqual([]);
    });

    it("keeps the notice of an answer a compaction kept, live and after a reload", async () => {
      const f = await fixture([]);
      const paid = await f.conversation.commit(async (tx) => {
        await tx.appendEntry(f.conversation.id, warm);
        return (await tx.appendEntry(f.conversation.id, rebilled)).id;
      }, context);
      const live = await attach(f, undefined, new Client(), undefined, NOTICES_ON);
      await f.conversation.commit(async (tx) => {
        await tx.appendEntry(f.conversation.id, {
          kind: "pi.compaction",
          head: paid,
          model: [{ role: "user", content: "<summary>s</summary>", timestamp: 2 }],
        });
      }, context);
      await settle();

      // The kept answer was compared with the one before it, which the compaction dropped.
      expect(notices(live).map(([id]) => id)).toEqual([paid]);
      live.subscription.dispose();
      const reloaded = await attach(f, undefined, new Client(), undefined, NOTICES_ON);
      expect(notices(reloaded).map(([id]) => id)).toEqual([paid]);
    });
  });

  it("fails an attach whose room closes while it loads, without retrying it", async () => {
    const f = await fixture([]);
    let reached!: () => void;
    const atGate = new Promise<void>((resolve) => (reached = resolve));
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    // Holds the room's last load read (the extension UI document) until the Harness closed.
    const gated = new Proxy(f.harness, {
      get(target, property) {
        if (property === "snapshot")
          return async (...args: Parameters<Harness["snapshot"]>) => {
            const value = await target.snapshot(...args);
            if (args[0] === DurableUIClientDoc.doc) {
              reached();
              await gate;
            }
            return value;
          };
        const value: unknown = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const attaching = attach({ harness: gated, conversation: f.conversation });
    await atGate;
    const closing = f.harness.close(context);
    release();
    await expect(attaching).rejects.toThrow("closed while it loaded");
    await closing;
  });

  it("replicates only client-visible documents, projected for clients", async () => {
    const f = await fixture([]);
    const client = await attach(f);
    await f.conversation.commit(async (tx) => {
      const ui = await tx.doc(DurableUI, f.conversation.id);
      ui.requests.open = {
        taskId: 7 as never,
        request: { id: "open", method: "confirm", title: "Proceed?" },
      };
      ui.notifications.status = {
        id: "status",
        method: "setStatus",
        statusKey: "k",
        statusText: "busy",
      };
      const cards = await tx.doc(DurableInputCards, f.conversation.id);
      cards.requests.secret = { title: "private", at: 1 } as never;
    }, context);
    await settle();
    expect(Object.keys(client.docs).sort()).toEqual([
      "oppi.extension-ui",
      "pi.agent",
      "pi.inbox",
      "pi.live",
      "pi.usage",
    ]);
    expect(client.docs["oppi.extension-ui"]).toEqual({
      requests: { open: { id: "open", method: "confirm", title: "Proceed?" } },
      notifications: {
        status: { id: "status", method: "setStatus", statusKey: "k", statusText: "busy" },
      },
    });
    await expectConverged(f, client);
  });

  it("shows the busy run and its queued inputs as the queue does, without generated inputs", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage(LONG_ANSWER),
        fauxAssistantMessage("steered"),
        fauxAssistantMessage("followed"),
        fauxAssistantMessage("job"),
      ],
      { slow: true },
    );
    const id = f.conversation.id;
    const client = await attach(f);
    expect(client.docs["pi.inbox"]).toEqual({ steering: [], followUp: [] });
    // A background job's input: card metadata names its request.
    await f.conversation.commit(async (tx) => {
      const cards = await tx.doc(DurableInputCards, id);
      cards.requests["job-1"] = { title: "Background job 1", at: 1 };
    }, context);
    await f.conversation.submit({ type: "input", content: "go" }, context);
    await vi.waitFor(() => expect(client.live()?.run).toBeDefined());

    const steer = await f.conversation.submit(
      {
        type: "input",
        content: [
          { type: "text", text: "look " },
          { type: "text", text: "here" },
        ],
        whenBusy: "steer",
      },
      context,
    );
    const followUp = await f.conversation.submit(
      { type: "input", content: "then this", whenBusy: "followUp" },
      context,
    );
    await f.conversation.submit(
      { type: "input", content: "raw job output", whenBusy: "followUp", requestId: "job-1" },
      context,
    );
    // Queue items, not inbox items: no model content, and the job's input is not the user's.
    await vi.waitFor(() =>
      expect(client.docs["pi.inbox"]).toEqual({
        steering: [{ id: String(steer.id), message: "look here", createdAt: 0 }],
        followUp: [{ id: String(followUp.id), message: "then this", createdAt: 0 }],
      }),
    );
    expect(client.live()?.run).toBeDefined();

    await f.conversation.waitForIdle(context);
    await settle();
    expect(client.docs["pi.inbox"]).toEqual({ steering: [], followUp: [] });
    expect(client.live()?.run).toBeUndefined();
    // Queued or placed, the job's raw input never reached the client.
    expect(JSON.stringify(client.frames)).not.toContain("raw job output");
    await expectConverged(f, client);
  });

  it("ends the room instead of sending undecided presentation when a pass fails", async () => {
    const f = await fixture([fauxAssistantMessage("ack")]);
    const id = f.conversation.id;
    let lost = 0;
    const client = new Client();
    client.subscription = await attachConversationStream({
      harness: f.harness,
      conversationId: id,
      renderers: new MobileRendererRegistry(),
      send: (frame) => client.apply(wire(frame)),
      onLost: () => (lost += 1),
    });
    subscriptions.add(client.subscription);
    await f.conversation.commit(async (tx) => {
      const cards = await tx.doc(DurableInputCards, id);
      cards.requests["job-1"] = { title: "Background job 1", at: 1 };
    }, context);
    await settle();
    // The input-card read of the next pass fails, as a store error would.
    const snapshot = f.harness.snapshot.bind(f.harness);
    let failed = false;
    vi.spyOn(f.harness, "snapshot").mockImplementation(((doc, conversationId, ctx) => {
      if (doc === DurableInputCards && !failed) {
        failed = true;
        return Promise.reject(new Error("store busy"));
      }
      return snapshot(doc, conversationId, ctx);
    }) as typeof f.harness.snapshot);
    const submission = await f.conversation.submit(
      { type: "input", content: "raw job output", requestId: "job-1" },
      context,
    );
    await submission.wait(context);
    await f.conversation.waitForIdle(context);
    await settle();

    expect(failed).toBe(true);
    expect(lost).toBe(1);
    // The raw extension input never reached the client.
    expect(JSON.stringify(client.entries)).not.toContain("raw job output");
    // Re-attaching from the cursor, as SessionHost does, shows it as its card.
    const resumed = await attach(f, client.tip, client);
    expect(resumed.entries.find((entry) => entry.inputCard)?.card?.title).toBe("Background job 1");
    await expectConverged(f, resumed);
  });

  it("shows a run that ended while the room loaded as ended", async () => {
    const f = await fixture([fauxAssistantMessage("one")]);
    const id = f.conversation.id;
    // A user entry, so the load's presentation pass reads input cards: that read is held.
    await prompt(f.conversation, "first");
    await f.conversation.commit(async (tx) => {
      (await tx.doc(LiveDoc, id)).run = { taskId: 999 as never, inputs: [998 as never], turns: 0 };
    }, context);
    let entered!: () => void;
    let release!: () => void;
    const loading = new Promise<void>((resolve) => (entered = resolve));
    const held = new Promise<void>((resolve) => (release = resolve));
    let gated = false;
    const harness = new Proxy(f.harness, {
      get(target, key) {
        if (key === "snapshot")
          return async (...args: unknown[]) => {
            if (args[0] === DurableInputCards && !gated) {
              gated = true;
              entered();
              await held;
            }
            return (target.snapshot as (...a: unknown[]) => unknown).apply(target, args);
          };
        const value: unknown = Reflect.get(target, key, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const client = new Client();
    const attaching = attach({ harness, conversation: f.conversation }, undefined, client);
    await loading;
    // The run ends after the load read `pi.live` and before it finished.
    await f.conversation.commit(async (tx) => {
      delete (await tx.doc(LiveDoc, id)).run;
    }, context);
    release();
    await attaching;
    await settle();
    expect(client.live()?.run).toBeUndefined();
  });

  it("ends the room when a commit cannot be applied, and a re-attach gets a fresh room", async () => {
    const f = await fixture([fauxAssistantMessage("ack")]);
    const id = f.conversation.id;
    let lost = 0;
    // The room's commit observer, so a test can hand it a publication pi-durable would refuse
    // to adopt itself.
    let publish!: (publication: CommitPublication) => void;
    const harness = new Proxy(f.harness, {
      get(target, key) {
        if (key === "observeCommits")
          return (observer: CommitObserver) => {
            publish = (publication) => observer.advance(publication, context);
            return target.observeCommits(observer);
          };
        const value: unknown = Reflect.get(target, key, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const client = new Client();
    client.subscription = await attachConversationStream({
      harness,
      conversationId: id,
      renderers: new MobileRendererRegistry(),
      send: (frame) => {
        client.frames.push({ ...wire(frame), receivedAt: Date.now() });
        client.apply(wire(frame));
      },
      onLost: () => (lost += 1),
    });
    subscriptions.add(client.subscription);
    await prompt(f.conversation, "one");
    await settle();
    const before = client.frames.length;

    // A published entry whose `model` is not a list: the room cannot apply it, so its
    // state no longer matches the store. (pi-durable now refuses such an entry itself, so it
    // reaches the room only as a publication.)
    publish({
      seq: 0,
      changes: [
        {
          type: "entry",
          value: { id: 1_000_000, conversationId: id, kind: "oppi.notice", model: "malformed" },
        },
      ],
    } as unknown as CommitPublication);
    await settle();

    // The room ended and told its owner, instead of staying open with stale state.
    expect(lost).toBe(1);
    // The dead room sends its client nothing more, such as the reset.
    // The store moves on: a reset leaves the malformed entry out of the active context.
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(id, {
        kind: "pi.reset",
        head: "self",
        model: [{ role: "user", content: "fresh start", timestamp: 2 }],
      });
    }, context);
    await settle();
    expect(client.frames.length).toBeGreaterThan(0);
    expect(client.frames.length).toBe(before);
    expect(client.entries.some((entry) => entry.kind === "pi.reset")).toBe(false);

    // Re-attaching from the cursor, as SessionHost does, opens a fresh room that has the store's state.
    const resumed = await attach(f, client.tip, client);
    expect(resumed.entries.map((entry) => entry.kind)).toEqual(["pi.reset"]);
    await expectConverged(f, resumed);
  });

  it("leaves no subscription behind when an attach fails to start", async () => {
    const f = await fixture([]);
    const id = f.conversation.id;
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(id, { kind: "oppi.notice", model: "malformed" as never });
    }, context);
    const frames: ConversationStreamServerMessage[] = [];
    // The snapshot cannot project the malformed entry, so the attach fails.
    await expect(
      attachConversationStream({
        harness: f.harness,
        conversationId: id,
        renderers: new MobileRendererRegistry(),
        send: (frame) => frames.push(frame),
      }),
    ).rejects.toThrow();
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(id, { kind: "oppi.notice", data: { card: { title: "later" } } });
    }, context);
    await settle();
    // The failed attach is not owned by anyone: it must not keep receiving frames.
    expect(frames).toEqual([]);
  });

  it("shows input and display cards like trace history, including card metadata that lands late", async () => {
    const f = await fixture([fauxAssistantMessage("ack one"), fauxAssistantMessage("ack two")]);
    const client = await attach(f);
    const id = f.conversation.id;
    const at = 1_791_650_000_000;
    const display = await f.conversation.commit(async (tx) => {
      const entry = await tx.appendEntry(id, {
        kind: "oppi.notice",
        data: { card: { title: "  Job done ", body: "ok", accent: "success", at }, extra: 1 },
      });
      // Not a card: the trace shows nothing for it, and the stream adds no card.
      await tx.appendEntry(id, { kind: "oppi.notice", data: { card: { title: "" } } });
      return entry.id;
    }, context);
    // Extension-generated input: metadata first, as producers publish it.
    await f.conversation.commit(async (tx) => {
      const cards = await tx.doc(DurableInputCards, id);
      cards.requests["job-1"] = {
        title: "Background job 1",
        output: { kind: "terminal", offset: 0, length: 5, command: "make" },
        at,
      };
    }, context);
    const first = await f.conversation.submit(
      { type: "input", content: "hello from the job", requestId: "job-1" },
      context,
    );
    await first.wait(context);
    await f.conversation.waitForIdle(context);
    // A late card still applies to the input it names.
    const second = await f.conversation.submit(
      { type: "input", content: "second job output", requestId: "job-2" },
      context,
    );
    await second.wait(context);
    await f.conversation.waitForIdle(context);
    await settle();
    const plain = client.entries.find(
      (entry) =>
        entry.kind === "pi.user" && (JSON.stringify(entry.model) ?? "").includes("second job"),
    )!;
    expect(plain.card).toBeUndefined();
    const sent = client.frames.length;
    await f.conversation.commit(async (tx) => {
      const cards = await tx.doc(DurableInputCards, id);
      cards.requests["job-2"] = { title: "Background job 2", at: at + 1 };
    }, context);
    await settle();

    // Only the sanitized card leaves the server, never the entry's raw data.
    expect(client.entries.find((entry) => entry.id === display)).toEqual({
      id: display,
      kind: "oppi.notice",
      card: { kind: "custom", title: "Job done", body: "ok", accent: "success", at },
    });
    const inputs = client.entries.filter((entry) => entry.inputCard);
    expect(inputs).toEqual([
      {
        id: expect.any(Number),
        kind: "pi.user",
        card: {
          kind: "custom",
          title: "Background job 1",
          output: { kind: "terminal", offset: 0, length: 5, command: "make" },
          at,
        },
        inputCard: true,
      },
      {
        id: plain.id,
        kind: "pi.user",
        card: { kind: "custom", title: "Background job 2", at: at + 1 },
        inputCard: true,
      },
    ]);
    // The late card arrived as an upsert of the entry the client already held.
    const restated = client.frames
      .slice(sent)
      .flatMap((frame) => (frame.type === "update" ? (frame.entries ?? []) : []));
    expect(restated.map((entry) => entry.id)).toEqual([plain.id]);
    // The trace shows exactly these entries as cards.
    const { cards } = await traceCards(f);
    expect(cards.sort()).toEqual(
      client.entries
        .filter((entry) => entry.card)
        .map((entry) => entry.id)
        .sort(),
    );
    await expectConverged(f, client);

    // A resumed client gets the input cards it may hold as plain inputs.
    const resumed = await attach(f, client.tip);
    const frame = resumed.frames[0];
    expect(frame?.type === "update" && frame.entries?.map((entry) => entry.id)).toEqual(
      inputs.map((entry) => entry.id),
    );
  });

  it("never sends a partial answer that a restarted generation retried", async () => {
    const f = await fixture([fauxAssistantMessage(LONG_ANSWER)], { slow: true });
    const client = await attach(f);
    const submission = await f.conversation.submit(
      { type: "input", content: "interrupted" },
      context,
    );
    await expect
      .poll(() => client.frames.some((frame) => liveTextOps(frame).length > 0), {
        timeout: 15_000,
      })
      .toBe(true);
    void submission.wait(context).catch(() => undefined);
    // A restart mid-stream: the room closes with the Harness.
    await f.harness.close(context);
    harnesses.delete(f.harness);
    const cursor = client.tip;
    f.faux.setResponses([fauxAssistantMessage("fresh complete")]);
    const harness = await f.open();
    const conversation = (await harness.conversation(f.conversation.id, context))!;
    const reopened = { harness, conversation };
    const resumed = await attach(reopened, cursor, client);
    harness.resume();
    await conversation.waitForIdle(context);
    await settle();

    const assistants = await (async () => {
      const page = await conversation.entries({}, 50, undefined, context);
      return page.items.filter((entry) => entry.kind === "pi.assistant");
    })();
    const partial = assistants.find(
      (entry) => entry.model?.[0]?.role === "assistant" && entry.model[0].stopReason === "aborted",
    )!;
    expect(partial).toBeDefined();
    const sentIds = resumed.frames.flatMap((frame) =>
      frame.type === "snapshot" || frame.type === "update"
        ? (frame.entries ?? []).map((entry) => entry.id)
        : [],
    );
    expect(sentIds).not.toContain(partial.id);
    expect(JSON.stringify(shownEntries(resumed.entries))).toContain("fresh complete");
    expect((await traceCards(reopened)).ids.has(partial.id)).toBe(false);
    await expectConverged(reopened, resumed);
    // A cold snapshot omits it too.
    expect((await attach(reopened)).entries.map((entry) => entry.id)).not.toContain(partial.id);
  });

  it("upserts an attempt the client holds as hidden once its task retries", async () => {
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    const message = (text: string, stopReason: "aborted" | "stop") => ({
      role: "assistant" as const,
      content: [{ type: "text" as const, text }],
      api: "faux",
      provider: "faux",
      model: "faux-1",
      usage: {
        input: 0,
        output: 0,
        cacheRead: 0,
        cacheWrite: 0,
        totalTokens: 0,
        cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
      },
      stopReason,
      timestamp: 1,
    });
    // Attributed attempts without a Pi generation: only the later answer of the same task
    // hides the first, exactly the rule the trace applies.
    const Retry = defineTask<null, { phase: "first" } | { phase: "second" }, null>({
      name: "oppi.test-retry",
      version: 1,
      initial: () => ({ phase: "first" }),
      phases: {
        first: (_task, runtime, callContext) =>
          runtime.commit(async (tx) => {
            await tx.appendEntry(runtime.conversationId, {
              kind: "pi.assistant",
              model: [message("first attempt", "aborted")],
            });
            return { status: "running", checkpoint: { phase: "second" } };
          }, callContext),
        second: async (_task, runtime, callContext) => {
          await gate;
          await runtime.commit(async (tx) => {
            await tx.appendEntry(runtime.conversationId, {
              kind: "pi.assistant",
              model: [message("second attempt", "stop")],
            });
            return { status: "terminal", outcome: { status: "completed", result: null } };
          }, callContext);
        },
      },
      abort: (_task, runtime, callContext) =>
        runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), callContext),
    });
    const f = await fixture([], {
      extensions: [defineExtension({ name: "oppi.test-retry", tasks: [Retry] })],
    });
    const client = await attach(f);
    const task = await f.conversation.commit(
      (tx) => tx.createTask(Retry, null, { ownership: { kind: "conversation" } }),
      context,
    );
    f.harness.resume();
    await expect
      .poll(() => JSON.stringify(client.entries).includes("first attempt"), { timeout: 5_000 })
      .toBe(true);
    const attempt = client.entries.find((entry) =>
      JSON.stringify(entry).includes("first attempt"),
    )!;
    const sent = client.frames.length;
    release();
    await f.harness.waitForTask(task, context);
    await settle();

    const restated = client.frames
      .slice(sent)
      .flatMap((frame) => (frame.type === "update" ? (frame.entries ?? []) : []));
    expect(restated).toContainEqual({ id: attempt.id, kind: "pi.assistant", hidden: true });
    expect(client.entries.find((entry) => entry.id === attempt.id)).toEqual({
      id: attempt.id,
      kind: "pi.assistant",
      hidden: true,
    });
    expect((await traceCards(f)).ids.has(attempt.id)).toBe(false);
    await expectConverged(f, client);
    // A fresh snapshot omits it.
    expect((await attach(f)).entries.map((entry) => entry.id)).not.toContain(attempt.id);
  });

  it("pages older entries before the replica, oldest first, with the same presentation", async () => {
    const f = await fixture([
      fauxAssistantMessage("one"),
      fauxAssistantMessage("two"),
      fauxAssistantMessage("three"),
    ]);
    await prompt(f.conversation, "first");
    await prompt(f.conversation, "second");
    const id = f.conversation.id;
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(id, {
        kind: "oppi.notice",
        data: { card: { title: "Old card", at: 1 } },
      });
    }, context);
    await prompt(f.conversation, "third");
    const all = (await f.conversation.entries({}, 100, undefined, context)).items.reverse();
    const kept = all.filter((entry) => entry.kind === "pi.user").at(-1)!.id;
    await f.conversation.commit(async (tx) => {
      await tx.appendEntry(id, {
        kind: "pi.compaction",
        head: kept as EntryId,
        model: [{ role: "user", content: "<summary>earlier</summary>", timestamp: 1 }],
      });
    }, context);
    const client = await attach(f);
    expect(client.frames[0]).toMatchObject({ type: "snapshot", hasOlder: true });
    const oldest = Math.min(...client.entries.map((entry) => entry.id));
    expect(oldest).toBe(kept);

    const renderers = new MobileRendererRegistry();
    const page = (beforeEntryId: number, limit?: number) =>
      readOlderConversationEntries({
        harness: f.harness,
        conversationId: id,
        renderers,
        beforeEntryId,
        ...(limit !== undefined ? { limit } : {}),
      }).then(wire);
    const first = await page(oldest, 2);
    expect(first).toMatchObject({ type: "older", conversationId: id, hasOlder: true });
    const firstIds = first.type === "older" ? first.entries.map((entry) => entry.id) : [];
    expect(firstIds).toEqual(
      all
        .filter((entry) => entry.id < oldest)
        .map((entry) => entry.id)
        .slice(-2),
    );
    const rest = await page(firstIds[0]!);
    expect(rest).toMatchObject({ type: "older", hasOlder: false });
    if (rest.type !== "older" || first.type !== "older") return;
    const paged = [...rest.entries, ...first.entries];
    expect(paged.map((entry) => entry.id)).toEqual(
      all.filter((entry) => entry.id < oldest).map((entry) => entry.id),
    );
    // Same decorations as the stream gives entries: the card, and tool presentation.
    expect(paged.find((entry) => entry.kind === "oppi.notice")?.card).toMatchObject({
      title: "Old card",
    });
    expect(await page(1)).toEqual({
      type: "older",
      conversationId: id,
      entries: [],
      hasOlder: false,
    });
  });

  it("cuts a long snapshot to its window and pages the rest back to the whole context", async () => {
    const f = await fixture([fauxAssistantMessage("one"), fauxAssistantMessage("two")]);
    const id = f.conversation.id;
    await prompt(f.conversation, "first");
    await f.conversation.commit(async (tx) => {
      for (let index = 0; index < CONVERSATION_SNAPSHOT_LIMIT + 20; index += 1)
        await tx.appendEntry(id, {
          kind: "oppi.notice",
          data: { card: { title: `Card ${index}`, at: index } },
        });
    }, context);
    const client = await attach(f);
    expect(client.frames[0]).toMatchObject({ type: "snapshot", hasOlder: true });
    expect(client.entries).toHaveLength(CONVERSATION_SNAPSHOT_LIMIT);
    const sentIds = client.entries.map((entry) => entry.id);

    // A new entry still appends after the window.
    await prompt(f.conversation, "second");
    await settle();
    expect(client.entries.slice(0, CONVERSATION_SNAPSHOT_LIMIT).map((entry) => entry.id)).toEqual(
      sentIds,
    );

    const renderers = new MobileRendererRegistry();
    let more = true;
    while (more) {
      const page = wire(
        await readOlderConversationEntries({
          harness: f.harness,
          conversationId: id,
          renderers,
          beforeEntryId: Math.min(...client.entries.map((entry) => entry.id)),
        }),
      );
      client.apply(page);
      more = page.type === "older" && page.hasOlder;
    }
    await expectConverged(f, client);
  });
});

describe("tool output previews (attach previewBytes)", { timeout: 30_000 }, () => {
  const PREVIEW = 4096;
  /** Deterministic output of `bytes` ASCII bytes, line by line. */
  const output = (seed: number, bytes: number) =>
    Array.from({ length: Math.ceil(bytes / 32) }, (_, line) => `${seed}:${line} `.padEnd(31, "x"))
      .join("\n")
      .slice(0, bytes);

  /** `turns` finished bash rounds, the even ones with a 20 KB result, the odd ones small. */
  async function seeded(turns: number) {
    const f = await fixture([fauxAssistantMessage("ok")]);
    const id = f.conversation.id;
    await f.conversation.commit(async (tx) => {
      for (let turn = 0; turn < turns; turn += 1) {
        const callId = `call-${turn}`;
        await tx.appendEntry(id, {
          kind: "pi.user",
          model: [{ role: "user", content: `turn ${turn}`, timestamp: turn }],
        });
        await tx.appendEntry(id, {
          kind: "pi.assistant",
          model: [
            {
              role: "assistant",
              content: [
                { type: "toolCall", id: callId, name: "bash", arguments: { command: "ls" } },
              ],
              api: "faux",
              provider: "faux",
              model: "faux-1",
              usage: {
                input: 0,
                output: 0,
                cacheRead: 0,
                cacheWrite: 0,
                totalTokens: 0,
                cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 },
              },
              stopReason: "toolUse",
              timestamp: turn,
            },
          ],
        });
        // Two text blocks: the whole text joins them with a newline, as clients do.
        const text = turn % 2 === 0 ? output(turn, 20_000) : `small ${turn}`;
        await tx.appendEntry(id, {
          kind: "pi.tool-result",
          model: [
            {
              role: "toolResult",
              toolCallId: callId,
              toolName: "bash",
              content: [
                { type: "text", text },
                { type: "text", text: "exit 0" },
              ],
              isError: turn % 4 === 2,
              timestamp: turn,
            },
          ],
        });
      }
    }, context);
    return f;
  }

  const results = (entries: ConversationEntryView[]) =>
    entries.filter((entry) => entry.kind === "pi.tool-result");
  const text = (entry: ConversationEntryView) =>
    (entry.model?.[0]?.content as Array<{ text: string }>).map((block) => block.text).join("\n");

  it("previews finished output for a client that asks and keeps the frame whole otherwise", async () => {
    const f = await seeded(30);
    const plain = await attach(f);
    const lean = await attach(f, undefined, new Client(), undefined, undefined, undefined, PREVIEW);
    const [plainFrame, leanFrame] = [plain.frames[0]!, lean.frames[0]!];
    expect(plainFrame.type).toBe("snapshot");
    expect(leanFrame.type).toBe("snapshot");

    // Without previewBytes nothing changes: every result whole and unmarked.
    expect(JSON.stringify(plainFrame)).not.toContain("outputTruncated");
    await expectConverged(f, plain);

    const whole = results(plain.entries);
    const cut = results(lean.entries);
    expect(cut.map((entry) => entry.id)).toEqual(whole.map((entry) => entry.id));
    let trimmed = 0;
    for (const [index, entry] of cut.entries()) {
      const full = whole[index]!;
      const fullText = text(full);
      const totalBytes = Buffer.byteLength(fullText);
      if (totalBytes <= PREVIEW) {
        expect(entry).toEqual(full);
        continue;
      }
      trimmed += 1;
      // The collapsed row's inputs stay: segments, availability, error state, details.
      const { outputTruncated, outputTotalBytes, ...presentation } = entry.toolResult!;
      expect(presentation).toEqual(full.toolResult);
      expect({ outputTruncated, outputTotalBytes }).toEqual({
        outputTruncated: true,
        outputTotalBytes: totalBytes,
      });
      const { content, ...message } = entry.model![0]!;
      const { content: _whole, ...fullMessage } = full.model![0]!;
      expect(message).toEqual(fullMessage);
      expect(content).toEqual([{ type: "text", text: fullText.slice(0, PREVIEW) }]);
      // Expanding fetches the whole text the plain frame carried.
      const toolCallId = message.toolCallId as string;
      expect(await readDurableToolOutput(f.harness, f.conversation.id, toolCallId)).toEqual({
        text: fullText,
        isError: full.model![0]!.isError === true,
      });
    }
    expect(trimmed).toBe(15);
    const [plainBytes, leanBytes] = [plainFrame, leanFrame].map(({ receivedAt: _at, ...frame }) =>
      Buffer.byteLength(JSON.stringify(frame)),
    );
    expect(leanBytes).toBeLessThan(plainBytes / 3);
  });

  it("previews a resume update and older pages, and lands new results whole", async () => {
    const f = await seeded(45);
    const first = await attach(
      f,
      undefined,
      new Client(),
      undefined,
      undefined,
      undefined,
      PREVIEW,
    );
    expect(first.frames[0]).toMatchObject({ type: "snapshot", hasOlder: true });
    const oldest = Math.min(...first.entries.map((entry) => entry.id));
    const cursor = results(first.entries).at(-4)!.id;
    first.subscription.dispose();

    const resumed = await attach(f, cursor, new Client(), undefined, undefined, undefined, PREVIEW);
    const update = resumed.frames[0]!;
    expect(update.type).toBe("update");
    const resumedResults = results(update.type === "update" ? (update.entries ?? []) : []);
    expect(resumedResults.length).toBeGreaterThan(0);
    for (const entry of resumedResults)
      expect(entry.toolResult?.outputTruncated === true).toBe(text(entry).length >= PREVIEW);
    expect(resumedResults.some((entry) => entry.toolResult?.outputTruncated)).toBe(true);

    const page = (previewBytes?: number) =>
      readOlderConversationEntries({
        harness: f.harness,
        conversationId: f.conversation.id,
        renderers: new MobileRendererRegistry(),
        beforeEntryId: oldest,
        ...(previewBytes !== undefined ? { previewBytes } : {}),
      }).then(wire);
    const [plainPage, leanPage] = [await page(), await page(PREVIEW)];
    if (plainPage.type !== "older" || leanPage.type !== "older") throw new Error("not a page");
    expect(JSON.stringify(plainPage)).not.toContain("outputTruncated");
    const cut = results(leanPage.entries).filter((entry) => entry.toolResult?.outputTruncated);
    expect(cut.length).toBeGreaterThan(0);
    expect(leanPage.entries.map((entry) => entry.id)).toEqual(
      plainPage.entries.map((entry) => entry.id),
    );

    // A result that lands while attached arrives whole: the client held its running output.
    f.faux.setResponses([
      fauxAssistantMessage(
        [fauxToolCall("bash", { command: "head -c 9000 /dev/zero | tr '\\0' x" })],
        {
          stopReason: "toolUse",
        },
      ),
      fauxAssistantMessage("done"),
    ]);
    await prompt(f.conversation, "run");
    await settle();
    const landed = results(resumed.entries).at(-1)!;
    expect(landed.toolResult?.outputTruncated).toBeUndefined();
    expect(text(landed).length).toBeGreaterThanOrEqual(9000);
  });

  it("cuts UTF-8 multibyte and surrogate-pair output on codepoint boundaries", () => {
    const assertValidCut = (source: string, limit: number, expected: string) => {
      const cut = utf8Prefix(source, limit);
      expect(cut).toBe(expected);
      expect(Buffer.byteLength(cut, "utf8")).toBeLessThanOrEqual(Math.max(0, limit));
      expect(cut.includes("\uFFFD")).toBe(false);
      // Lone surrogates turn into U+FFFD on UTF-8 round-trip.
      expect(Buffer.from(cut, "utf8").toString("utf8")).toBe(cut);
      expect(source.startsWith(cut)).toBe(true);
    };

    // 2-byte UTF-8 ("é": C3 A9), 3-byte ("中": E4 B8 AD), 4-byte surrogate pair ("😀": F0 9F 98 80).
    assertValidCut("aé", 0, "");
    assertValidCut("aé", 1, "a");
    assertValidCut("aé", 2, "a");
    assertValidCut("aé", 3, "aé");
    assertValidCut("a中", 2, "a");
    assertValidCut("a中", 3, "a");
    assertValidCut("a中", 4, "a中");
    // Limit=2 slices UTF-16 right between the high/low surrogate of "😀".
    assertValidCut("a😀b", 1, "a");
    assertValidCut("a😀b", 2, "a");
    assertValidCut("a😀b", 3, "a");
    assertValidCut("a😀b", 4, "a");
    assertValidCut("a😀b", 5, "a😀");
    assertValidCut("a😀b", 6, "a😀b");
    assertValidCut("😀😀", 3, "");
    assertValidCut("😀😀", 4, "😀");
    assertValidCut("😀😀", 7, "😀");
    assertValidCut("😀😀", 8, "😀😀");

    const baseView: ConversationEntryView = {
      id: 7,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "call-utf8",
          toolName: "bash",
          content: [
            { type: "text", text: "a😀" },
            { type: "text", text: "中é" },
          ],
          isError: false,
          timestamp: 1,
        },
      ],
      toolResult: { outputAvailability: { complete: true } },
    };
    // Joined text is "a😀\n中é": 1 + 4 + 1 + 3 + 2 = 11 UTF-8 bytes.
    const joined = "a😀\n中é";
    const totalBytes = Buffer.byteLength(joined, "utf8");
    expect(totalBytes).toBe(11);

    for (const [limit, expected] of [
      [0, ""],
      [1, "a"],
      [2, "a"],
      [4, "a"],
      [5, "a😀"],
      [6, "a😀\n"],
      [8, "a😀\n"],
      [9, "a😀\n中"],
      [10, "a😀\n中"],
    ] as const) {
      const cut = previewToolOutput(baseView, limit);
      expect(cut.toolResult).toEqual({
        outputAvailability: { complete: true },
        outputTruncated: true,
        outputTotalBytes: totalBytes,
      });
      expect(cut.model?.[0]?.content).toEqual([{ type: "text", text: expected }]);
      expect(Buffer.from(expected, "utf8").toString("utf8")).toBe(expected);
    }
    expect(previewToolOutput(baseView, totalBytes)).toBe(baseView);
  });

  it("leaves non-text tool results uncut", () => {
    const imageAndText: ConversationEntryView = {
      id: 8,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "call-img",
          toolName: "read",
          content: [
            { type: "text", text: "x".repeat(8192) },
            { type: "image", mimeType: "image/png", attachment: { id: "att-1" } },
          ],
          isError: false,
          timestamp: 1,
        },
      ],
      toolResult: { outputAvailability: { complete: true } },
    };
    const imageOnly: ConversationEntryView = {
      id: 9,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "call-img-only",
          toolName: "read",
          content: [{ type: "image", mimeType: "image/png", data: "AAAA" }],
          isError: false,
          timestamp: 2,
        },
      ],
      toolResult: { outputAvailability: { complete: true } },
    };

    expect(previewToolOutput(imageAndText, 128)).toBe(imageAndText);
    expect(imageAndText.toolResult?.outputTruncated).toBeUndefined();
    expect(previewToolOutput(imageOnly, 128)).toBe(imageOnly);
    expect(imageOnly.toolResult?.outputTruncated).toBeUndefined();
  });

  it("rejects invalid previewBytes in parseConversationStreamAttach", () => {
    expect(parseConversationStreamAttach({ type: "attach" })).toEqual({
      ok: true,
      message: { type: "attach" },
    });
    expect(parseConversationStreamAttach({ type: "attach", previewBytes: 0 })).toEqual({
      ok: true,
      message: { type: "attach", previewBytes: 0 },
    });
    expect(parseConversationStreamAttach({ type: "attach", previewBytes: 4096 })).toEqual({
      ok: true,
      message: { type: "attach", previewBytes: 4096 },
    });

    for (const bad of [
      -1,
      1.5,
      Number.NaN,
      Number.POSITIVE_INFINITY,
      "4096",
      null,
      true,
      Number.MAX_SAFE_INTEGER + 1,
    ]) {
      const parsed = parseConversationStreamAttach({
        type: "attach",
        previewBytes: bad,
        requestId: "req-preview",
      });
      expect(parsed).toMatchObject({ ok: false, requestId: "req-preview" });
      if (!parsed.ok) expect(parsed.error).toContain("previewBytes");
    }
  });
});
