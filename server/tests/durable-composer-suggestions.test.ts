import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { AssistantMessage, Message, TranscriptContext } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  type FauxResponseFactory,
} from "@earendil-works/pi-ai/providers/faux";
import type {
  ConversationId,
  EntryId,
  EntryRecord,
  Harness,
  RunSummary,
} from "@earendil-works/pi-durable";
import { SessionHost } from "../src/durable-harness.js";
import { oppiHost } from "../src/durable-extension-api.js";
import { DurableUI, DurableUIClientDoc } from "../src/durable-ui.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage, Session } from "../src/types.js";
import {
  MAX_REPLY_CHARS,
  MAX_USER_CHARS,
  parseSuggestions,
  readTurn,
  suggestionPrompt,
} from "../plugins/composer-suggestions/core.js";
import { SUGGESTION_INSTRUCTIONS } from "../plugins/composer-suggestions/contract.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

const managers: SessionManager[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
beforeEach(() => {
  // No owner plugins and no composer-suggestions.json: only Oppi's built-ins, default model.
  process.env.PI_CODING_AGENT_DIR = makeTempDir("oppi-composer-suggestions-agent-");
});
afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

function textOf(message: Message | undefined): string {
  if (!message) return "";
  if (typeof message.content === "string") return message.content;
  return message.content.flatMap((part) => (part.type === "text" ? [part.text] : [])).join("");
}

/**
 * A server with one durable session on a scripted model: a chat request is answered
 * `Reply to: <prompt>`; the plugin's side call (its instructions as the system prompt) is
 * recorded and answered with `sideReply`.
 */
async function fixture(options: { plugin: boolean; child?: boolean }) {
  const dir = makeTempDir("oppi-composer-suggestions-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const sideCalls: TranscriptContext[] = [];
  const f = { sideReply: "Run the tests\nShow me the diff", sideCalls };
  const respond: FauxResponseFactory = (transcript) => {
    const system = transcript.messages.find((message) => message.role === "system");
    if (textOf(system) === SUGGESTION_INSTRUCTIONS) {
      sideCalls.push(transcript);
      return fauxAssistantMessage(f.sideReply);
    }
    return fauxAssistantMessage(`Reply to: ${textOf(transcript.messages.at(-1))}`);
  };
  const faux = fauxProvider();
  faux.setResponses(Array.from({ length: 40 }, () => respond));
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
  const workspace = storage.createWorkspace({ name: "Suggestions", hostMount: dir });
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  if (options.plugin) await manager.setPluginEnabled("composer-suggestions", true);

  const session: Session = storage.createSession("Chat", "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  if (options.child) {
    const parent = storage.createSession("Parent", "faux/faux-1");
    session.launch = { source: "agent", parentSessionId: parent.id };
  }
  storage.saveSession(session);
  await manager.startSession(session.id, workspace);

  const harness = async (): Promise<Harness> => {
    const index = opening.mock.contexts.findLastIndex((host) => host.storeId === session.id);
    return (await opening.mock.results[index]!.value).harness;
  };
  const conversationId = (): ConversationId =>
    storage.getSession(session.id)!.serverDurable!.conversationId as ConversationId;
  return Object.assign(f, {
    manager,
    sessionId: session.id,
    /** One turn, resolved once it has ended. */
    async turn(prompt: string): Promise<void> {
      const ended = new Promise<void>((resolve) => {
        const unsubscribe = manager.subscribe(session.id, (message: ServerMessage) => {
          if (message.type !== "agent_end") return;
          unsubscribe();
          resolve();
        });
      });
      await manager.sendPrompt(session.id, prompt);
      await ended;
    },
    async latestEntry(): Promise<EntryId> {
      const conversation = await (await harness()).conversation(conversationId(), context);
      return (await conversation!.entries({}, 1, undefined, context)).items[0]!.id;
    },
    /** What the app is sent of the chat's suggestions (`oppi.extension-ui` on its stream). */
    async shown(): Promise<string[] | undefined> {
      const ui = await (await harness()).snapshot(DurableUI, conversationId(), context);
      return ui ? DurableUIClientDoc.view(ui).suggestions?.map(({ text }) => text) : undefined;
    },
    /** The chat's suggestions, as a hook or task of its conversation reaches them. */
    async suggestions() {
      const h = await harness();
      const api = {
        conversationId: conversationId(),
        snapshot: h.snapshot.bind(h),
      } as unknown as Parameters<ReturnType<typeof oppiHost>["composerSuggestions"]>[0];
      return (await oppiHost().composerSuggestions(api, context))!;
    },
  });
}

describe("composer suggestions slot", () => {
  it("shows a set for the newest turn, refuses one for an older turn, and the next message takes it down", async () => {
    const f = await fixture({ plugin: false });
    await f.turn("Plan the release");
    const first = await f.latestEntry();
    const slot = await f.suggestions();

    expect(await slot.set([{ text: "Write the notes" }], { after: (first - 1) as EntryId })).toBe(
      false,
    );
    expect(await f.shown()).toBeUndefined();
    expect(
      await slot.set([{ text: "Write the notes" }, { text: "Tag the build" }], { after: first }),
    ).toBe(true);
    expect(await f.shown()).toEqual(["Write the notes", "Tag the build"]);

    await f.turn("Tag it");
    await vi.waitFor(async () => expect(await f.shown()).toBeUndefined());
    // A slow plugin answering the first turn after the person wrote again shows nothing.
    expect(await slot.set([{ text: "Write the notes" }], { after: first })).toBe(false);
    expect(await f.shown()).toBeUndefined();
    // An empty set clears the newest turn's suggestions.
    const second = await f.latestEntry();
    expect(await slot.set([{ text: "Ship it" }], { after: second })).toBe(true);
    expect(await slot.set([], { after: second })).toBe(true);
    expect(await f.shown()).toBeUndefined();
  });

  it("refuses more than three, an empty, padded, multi-line, too long, or repeated text", async () => {
    const f = await fixture({ plugin: false });
    await f.turn("Hello");
    const after = await f.latestEntry();
    const slot = await f.suggestions();
    const refused: unknown[] = [
      [{ text: "one a" }, { text: "two b" }, { text: "three c" }, { text: "four d" }],
      [{ text: "" }],
      [{ text: " padded text" }],
      [{ text: "two\nlines" }],
      [{ text: "x".repeat(101) }],
      [{ text: "Same text" }, { text: "Same text" }],
      [{ text: 3 }],
      "not a list",
    ];
    for (const items of refused)
      await expect(
        slot.set(items as Parameters<typeof slot.set>[0], { after }),
        JSON.stringify(items),
      ).rejects.toThrow(/composer suggestion/i);
    expect(await slot.set([{ text: "x".repeat(100) }], { after })).toBe(true);
    expect(await f.shown()).toEqual(["x".repeat(100)]);
  });

  it("has no slot in a subagent's chat, whose person types in the parent's", async () => {
    const f = await fixture({ plugin: false, child: true });
    await f.turn("Check the logs");
    expect(await f.suggestions()).toBeUndefined();
  });
});

describe("composer-suggestions plugin", () => {
  it("suggests after a reply from one side call over the turn, and shows none when the model has none", async () => {
    const f = await fixture({ plugin: true });
    await f.turn("Fix the flaky login test");
    await vi.waitFor(async () =>
      expect(await f.shown()).toEqual(["Run the tests", "Show me the diff"]),
    );
    expect(f.sideCalls).toHaveLength(1);
    const prompt = textOf(f.sideCalls[0]!.messages.find((message) => message.role === "user"));
    expect(prompt).toBe(
      suggestionPrompt({
        user: "Fix the flaky login test",
        reply: "Reply to: Fix the flaky login test",
      }),
    );

    f.sideReply = "NONE";
    await f.turn("Thanks");
    await vi.waitFor(() => expect(f.sideCalls).toHaveLength(2));
    // The message took the first turn's suggestions down, and `NONE` set none.
    expect(await f.shown()).toBeUndefined();
  });

  it("stops suggesting in an open chat once turned off and the chat reloads, and starts again once on", async () => {
    const f = await fixture({ plugin: true });
    await f.turn("Fix the flaky login test");
    await vi.waitFor(() => expect(f.sideCalls).toHaveLength(1));

    await f.manager.setPluginEnabled("composer-suggestions", false);
    await f.manager.runCommand(f.sessionId, { type: "reload" });
    await f.turn("Thanks");

    await f.manager.setPluginEnabled("composer-suggestions", true);
    await f.manager.runCommand(f.sessionId, { type: "reload" });
    await f.turn("Ship it");
    await vi.waitFor(async () =>
      expect(await f.shown()).toEqual(["Run the tests", "Show me the diff"]),
    );
    // One side call per turn while on; none for the turn while off.
    const asked = f.sideCalls.map((call) =>
      textOf(call.messages.find((message) => message.role === "user")),
    );
    expect(asked).toEqual([
      suggestionPrompt({
        user: "Fix the flaky login test",
        reply: "Reply to: Fix the flaky login test",
      }),
      suggestionPrompt({ user: "Ship it", reply: "Reply to: Ship it" }),
    ]);
  });
});

describe("which turns get suggestions", () => {
  const user = (id: number, text: string): EntryRecord =>
    ({
      id,
      kind: "pi.user",
      model: [{ role: "user", content: text, timestamp: 0 }],
    }) as unknown as EntryRecord;
  const assistant = (
    id: number,
    content: AssistantMessage["content"],
    stopReason: AssistantMessage["stopReason"] = "stop",
  ): EntryRecord =>
    ({
      id,
      kind: "pi.assistant",
      model: [{ role: "assistant", content, stopReason } as AssistantMessage],
    }) as unknown as EntryRecord;
  const toolResult = (id: number): EntryRecord =>
    ({
      id,
      kind: "pi.tool-result",
      model: [{ role: "toolResult", toolCallId: "c", toolName: "x", content: [], isError: false }],
    }) as unknown as EntryRecord;
  const call = (name: string) => ({ type: "toolCall" as const, id: "c", name, arguments: {} });
  const text = (value: string) => ({ type: "text" as const, text: value });

  /** `readTurn` over a run of `entries`, oldest first, ending with its answer. */
  function read(entries: EntryRecord[], reason: RunSummary["reason"] = "answer") {
    const answer = entries.at(-1)!.id as EntryId;
    const run = { reason, first: entries[0]!.id, answer, last: answer } as RunSummary;
    const byId = new Map(entries.map((entry) => [entry.id, entry]));
    return readTurn(
      {
        entries: async () => ({ items: [...entries].reverse() }),
        entry: async (id: EntryId) => byId.get(id),
      } as never,
      run,
      context,
    );
  }

  it("reads the person's last message and the reply's text, without the comments block", async () => {
    expect(
      await read([
        user(1, "Fix the bug"),
        assistant(2, [call("bash")]),
        toolResult(3),
        user(4, "also update the docs"),
        assistant(5, [text("Fixed it and updated the docs.")]),
      ]),
    ).toEqual({ user: "also update the docs", reply: "Fixed it and updated the docs." });
  });

  it("skips a reply that failed, was aborted, has no text, or ended a terminate round", async () => {
    expect(await read([user(1, "Go"), assistant(2, [text("Partial")], "error")])).toBeUndefined();
    expect(await read([user(1, "Go"), assistant(2, [text("Partial")], "aborted")])).toBeUndefined();
    expect(await read([user(1, "Go"), assistant(2, [call("bash")])])).toBeUndefined();
    expect(await read([user(1, "Go"), assistant(2, [text("Done")])], "terminate")).toBeUndefined();
  });

  it("skips a reply whose tool round right before it asked the person through ask", async () => {
    expect(
      await read([
        user(1, "Set it up"),
        assistant(2, [call("ask")]),
        toolResult(3),
        assistant(4, [text("Using Postgres.")]),
      ]),
    ).toBeUndefined();
    // An ask earlier in the turn, before more work, does not count.
    expect(
      await read([
        user(1, "Set it up"),
        assistant(2, [call("ask")]),
        toolResult(3),
        assistant(4, [call("bash")]),
        toolResult(5),
        assistant(6, [text("Set up with Postgres.")]),
      ]),
    ).toEqual({ user: "Set it up", reply: "Set up with Postgres." });
  });
});

describe("the side call's prompt and reply", () => {
  it("keeps the end of a long message and reply, marked as cut", () => {
    const prompt = suggestionPrompt({
      user: `${"u".repeat(MAX_USER_CHARS)}USER-END`,
      reply: `${"r".repeat(MAX_REPLY_CHARS)}REPLY-END`,
    });
    expect(prompt).toContain(`…${"u".repeat(MAX_USER_CHARS - 8)}USER-END\n</last_user_message>`);
    expect(prompt).toContain(`…${"r".repeat(MAX_REPLY_CHARS - 9)}REPLY-END\n</assistant_reply>`);
    expect(prompt).not.toContain("u".repeat(MAX_USER_CHARS + 1));
  });

  it("takes one suggestion per line, without list marks, quotes, repeats, or lines out of bounds", () => {
    expect(
      parseSuggestions(
        [
          "1. Run the tests",
          '- "Show me the diff"',
          "• run the tests",
          "Yes",
          "one two three four five six seven eight nine ten eleven twelve thirteen",
          // Twelve words, over the core's 100 characters.
          `${"abcdefghij ".repeat(11)}abcdefghij`,
          "",
          "Commit the change",
          "Open a pull request",
        ].join("\n"),
      ),
    ).toEqual([
      { text: "Run the tests" },
      { text: "Show me the diff" },
      { text: "Commit the change" },
    ]);
    expect(parseSuggestions("NONE")).toEqual([]);
    // Words in a script without spaces count too.
    expect(parseSuggestions("运行所有测试\n提交")).toEqual([{ text: "运行所有测试" }]);
  });
});
