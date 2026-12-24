import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { AssistantMessage, Message, TranscriptContext } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseFactory,
} from "@earendil-works/pi-ai/providers/faux";
import type {
  ConversationId,
  EntryId,
  EntryRecord,
  Harness,
  RunSummary,
  TaskId,
} from "@earendil-works/pi-durable";
import { SessionHost } from "../src/durable-harness.js";
import { oppiHost } from "../src/durable-extension-api.js";
import {
  cancelAllUI,
  clearUIRequest,
  DurableUI,
  DurableUIClientDoc,
  dropStaleComposerSuggestions,
  type ComposerSuggestion,
  type UIRequest,
} from "../src/durable-ui.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { AiSharing } from "../src/shared/types/protocol.js";
import type { ServerMessage, Session } from "../src/types.js";
import {
  askSuggestionPrompt,
  MAX_OPTIONS_CHARS,
  MAX_REPLY_CHARS,
  MAX_USER_CHARS,
  parseSuggestions,
  readAskContext,
  readTurn,
  suggest,
  suggestAsk,
  suggestionPrompt,
} from "../plugins/composer-suggestions/core.js";
import {
  ASK_SUGGESTION_INSTRUCTIONS,
  SUGGESTION_INSTRUCTIONS,
} from "../plugins/composer-suggestions/contract.js";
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
async function fixture(options: { plugin: boolean; askPlugin?: boolean; child?: boolean }) {
  const dir = makeTempDir("oppi-composer-suggestions-test-");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const sideCalls: TranscriptContext[] = [];
  /** The provider each side call went to. */
  const sideProviders: string[] = [];
  const askSideCalls: TranscriptContext[] = [];
  const f = {
    sideReply: "Run the tests\nShow me the diff",
    askSideReply: "Use SQLite for local dev\nKeep the current setup",
    sideCalls,
    sideProviders,
    askSideCalls,
  };
  const respond: FauxResponseFactory = (transcript, _options, _state, model) => {
    const system = transcript.messages.find((message) => message.role === "system");
    if (textOf(system) === SUGGESTION_INSTRUCTIONS) {
      sideCalls.push(transcript);
      sideProviders.push(model.provider);
      return fauxAssistantMessage(f.sideReply);
    }
    if (textOf(system) === ASK_SUGGESTION_INSTRUCTIONS) {
      askSideCalls.push(transcript);
      return fauxAssistantMessage(f.askSideReply);
    }
    const last = transcript.messages.at(-1);
    const lastText = last?.role === "user" ? textOf(last) : "";
    if (lastText.startsWith("ASK:")) {
      const allowCustom = !lastText.startsWith("ASK:fixed:");
      const multi = lastText.startsWith("ASK:multi:");
      const question = lastText.replace(/^ASK:(?:fixed:|multi:)?/, "").trim();
      const questions = multi
        ? [
            {
              id: "db",
              question,
              options: [
                { value: "pg", label: "Use PostgreSQL" },
                { value: "mysql", label: "Use MySQL" },
              ],
            },
            {
              id: "cache",
              question: "Which cache should we use?",
              options: [{ value: "redis", label: "Use Redis" }],
            },
          ]
        : [
            {
              id: "db",
              question,
              options: [
                { value: "pg", label: "Use PostgreSQL" },
                { value: "mysql", label: "Use MySQL" },
              ],
            },
          ];
      return fauxAssistantMessage(
        [
          { type: "text", text: "I checked the config before asking." },
          fauxToolCall("ask", { questions, allowCustom }),
        ],
        { stopReason: "toolUse" },
      );
    }
    return fauxAssistantMessage(`Reply to: ${lastText}`);
  };
  const faux = fauxProvider();
  faux.setResponses(Array.from({ length: 40 }, () => respond));
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  // Another provider, for a suggestions model of its own.
  const tiny = fauxProvider({ provider: "tiny", api: "tiny" });
  tiny.setResponses(Array.from({ length: 10 }, () => respond));
  models.registerNativeProvider(tiny.provider);
  await models.setRuntimeApiKey("tiny", "test-only-faux-credential");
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
  if (options.askPlugin) await manager.setPluginEnabled("ask", true);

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
    harness,
    conversationId,
    /** One turn, resolved once it has ended. */
    async turn(prompt: string, sharing?: AiSharing): Promise<void> {
      const ended = new Promise<void>((resolve) => {
        const unsubscribe = manager.subscribe(session.id, (message: ServerMessage) => {
          if (message.type !== "agent_end") return;
          unsubscribe();
          resolve();
        });
      });
      await manager.sendPrompt(session.id, prompt, { sharing });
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
    /** Wire view of `suggestions` and optional sibling `suggestionsRequest`. */
    async shownView(): Promise<
      { suggestions: ComposerSuggestion[]; suggestionsRequest?: string } | undefined
    > {
      const ui = await (await harness()).snapshot(DurableUI, conversationId(), context);
      if (!ui) return undefined;
      const view = DurableUIClientDoc.view(ui);
      if (!view.suggestions) return undefined;
      return view.suggestionsRequest !== undefined
        ? { suggestions: view.suggestions, suggestionsRequest: view.suggestionsRequest }
        : { suggestions: view.suggestions };
    },
    /** Publish a synthetic pending dialog request directly in `DurableUI`. */
    async putRequest(request: UIRequest): Promise<void> {
      const conversation = await (await harness()).conversation(conversationId(), context);
      await conversation!.commit(async (tx) => {
        const ui = await tx.doc(DurableUI, conversationId());
        ui.requests[request.id] = { taskId: 999 as TaskId, request };
      }, context);
    },
    /** Remove a synthetic pending dialog request (simulating expiry/withdraw). */
    async clearRequest(id: string): Promise<void> {
      const conversation = await (await harness()).conversation(conversationId(), context);
      await conversation!.commit(async (tx) => {
        clearUIRequest(await tx.doc(DurableUI, conversationId()), id);
      }, context);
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

  it("accepts request-scoped suggestions only for pending typed-answer requests and clears on settle/cancel", async () => {
    const f = await fixture({ plugin: false });
    await f.turn("Hello");
    const slot = await f.suggestions();

    // Unknown request and nullish options are refused.
    expect(await slot.set([{ text: "Custom answer" }], { request: "missing" })).toBe(false);
    expect(await slot.set([{ text: "Custom answer" }], null as never)).toBe(false);

    // confirm, select, editor, fixed-option ask, and multi-question ask are all refused.
    await f.putRequest({ id: "req-confirm", method: "confirm", title: "Deploy?" });
    await f.putRequest({ id: "req-select", method: "select", title: "Pick", options: ["A", "B"] });
    await f.putRequest({ id: "req-editor", method: "editor", title: "Edit notes" });
    await f.putRequest({
      id: "req-ask-fixed",
      method: "ask",
      allowCustom: false,
      questions: [{ id: "q", question: "Pick one", options: [{ value: "a", label: "A" }] }],
    });
    await f.putRequest({
      id: "req-ask-multi",
      method: "ask",
      allowCustom: true,
      questions: [
        { id: "q1", question: "Pick DB", options: [{ value: "pg", label: "Use PG" }] },
        { id: "q2", question: "Pick cache", options: [{ value: "r", label: "Use Redis" }] },
      ],
    });
    expect(await slot.set([{ text: "Custom answer" }], { request: "req-confirm" })).toBe(false);
    expect(await slot.set([{ text: "Custom answer" }], { request: "req-select" })).toBe(false);
    expect(await slot.set([{ text: "Custom answer" }], { request: "req-editor" })).toBe(false);
    expect(await slot.set([{ text: "Custom answer" }], { request: "req-ask-fixed" })).toBe(false);
    expect(await slot.set([{ text: "Custom answer" }], { request: "req-ask-multi" })).toBe(false);
    expect(await f.shownView()).toBeUndefined();

    // Turn-scoped `{ after }` is refused while any dialog request is pending.
    const latest = await f.latestEntry();
    expect(await slot.set([{ text: "Late turn suggestion" }], { after: latest })).toBe(false);

    // Pending `input` and single-question `ask` (allowCustom true / omitted) are accepted.
    await f.putRequest({ id: "req-input", method: "input", title: "Branch name?" });
    expect(await slot.set([{ text: "Use feat/ask-drafts" }], { request: "req-input" })).toBe(true);
    expect(await f.shownView()).toEqual({
      suggestionsRequest: "req-input",
      suggestions: [{ text: "Use feat/ask-drafts" }],
    });

    // Late turn-scoped `{ after }` cannot overwrite active request-scoped suggestions either.
    expect(await slot.set([{ text: "Late turn suggestion" }], { after: latest })).toBe(false);
    expect(await f.shownView()).toEqual({
      suggestionsRequest: "req-input",
      suggestions: [{ text: "Use feat/ask-drafts" }],
    });

    // Clearing via empty list works while request is pending.
    expect(await slot.set([], { request: "req-input" })).toBe(true);
    expect(await f.shownView()).toBeUndefined();

    // Pending single-question `ask` with custom answers allowed.
    await f.putRequest({
      id: "req-ask",
      method: "ask",
      allowCustom: true,
      questions: [{ id: "q", question: "Which DB?", options: [{ value: "pg", label: "PG" }] }],
    });
    expect(await slot.set([{ text: "Use SQLite locally" }], { request: "req-ask" })).toBe(true);
    expect(await f.shownView()).toEqual({
      suggestionsRequest: "req-ask",
      suggestions: [{ text: "Use SQLite locally" }],
    });

    // `dropStaleComposerSuggestions` keeps request-scoped suggestions while the request is pending.
    const conversation = await (await f.harness()).conversation(f.conversationId(), context);
    await dropStaleComposerSuggestions(conversation!);
    expect(await f.shownView()).toEqual({
      suggestionsRequest: "req-ask",
      suggestions: [{ text: "Use SQLite locally" }],
    });

    // Taking the request down (expiry / withdraw) takes its suggestions down.
    await f.clearRequest("req-ask");
    expect(await f.shownView()).toBeUndefined();
    // Settled request is refused afterwards.
    expect(await slot.set([{ text: "Too late" }], { request: "req-ask" })).toBe(false);

    // `cancelAllUI` takes request-scoped suggestions down too.
    expect(await slot.set([{ text: "Use main branch" }], { request: "req-input" })).toBe(true);
    await conversation!.commit((tx) => cancelAllUI(tx, f.conversationId()), context);
    expect(await f.shownView()).toBeUndefined();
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

  it.each<[string, AiSharing | undefined, string]>([
    ["an app that allows it", { providers: [{ id: "faux" }, { id: "tiny" }] }, "tiny"],
    ["an app that does not: the chat's own provider", { providers: [{ id: "faux" }] }, "faux"],
    ["a schedule, an agent or the CLI", undefined, "tiny"],
  ])("gives the turn to its own set model for %s", async (_who, sharing, provider) => {
    writeFileSync(
      join(process.env.PI_CODING_AGENT_DIR!, "composer-suggestions.json"),
      JSON.stringify({ model: "tiny/faux-1" }),
    );
    const f = await fixture({ plugin: true });
    await f.turn("Fix the flaky login test", sharing);
    await vi.waitFor(async () =>
      expect(await f.shown()).toEqual(["Run the tests", "Show me the diff"]),
    );
    expect(f.sideProviders).toEqual([provider]);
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

  it("drafts request-scoped replies when a pending ask accepts a typed answer and clears them on answer", async () => {
    const f = await fixture({ plugin: true, askPlugin: true });
    const askShown = new Promise<string>((resolve) => {
      const unsubscribe = f.manager.subscribe(f.sessionId, (message: ServerMessage) => {
        if (message.type === "extension_ui_request" && message.method === "ask") {
          unsubscribe();
          resolve(message.id);
        }
      });
    });
    const turnEnded = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(f.sessionId, (message: ServerMessage) => {
        if (message.type === "agent_end") {
          unsubscribe();
          resolve();
        }
      });
    });

    // Duplicate a multi-word option label with punctuation/case so MIN_WORDS does not mask dedup.
    f.askSideReply = "use postgresql!\nUse SQLite for local dev\nKeep the current setup";
    await f.manager.sendPrompt(f.sessionId, "ASK: Which database should we use?");
    const requestId = await askShown;

    await vi.waitFor(async () =>
      expect(await f.shownView()).toEqual({
        suggestionsRequest: requestId,
        suggestions: [{ text: "Use SQLite for local dev" }, { text: "Keep the current setup" }],
      }),
    );
    expect(f.askSideCalls).toHaveLength(1);
    const askPrompt = textOf(
      f.askSideCalls[0]!.messages.find((message) => message.role === "user"),
    );
    expect(askPrompt).toContain("<question>\nWhich database should we use?\n</question>");
    expect(askPrompt).toContain("<shown_options>\n- Use PostgreSQL\n- Use MySQL\n</shown_options>");
    expect(askPrompt).toContain("<assistant_reply>\nI checked the config before asking.\n</assistant_reply>");

    // Answering the ask takes down the request-scoped suggestions.
    await f.manager.respondToUIRequest(f.sessionId, {
      type: "extension_ui_response",
      id: requestId,
      value: JSON.stringify({ db: "Use SQLite for local dev" }),
    });
    await turnEnded;
    expect(await f.shownView()).toBeUndefined();
  });

  it("skips fixed-option asks, multi-question asks, and confirm dialogs, and respects /reload", async () => {
    const f = await fixture({ plugin: true, askPlugin: true });
    const askShown = new Promise<string>((resolve) => {
      const unsubscribe = f.manager.subscribe(f.sessionId, (message: ServerMessage) => {
        if (message.type === "extension_ui_request" && message.method === "ask") {
          unsubscribe();
          resolve(message.id);
        }
      });
    });
    const turnEnded = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(f.sessionId, (message: ServerMessage) => {
        if (message.type === "agent_end") {
          unsubscribe();
          resolve();
        }
      });
    });

    await f.manager.sendPrompt(f.sessionId, "ASK:fixed: Pick a database");
    const requestId = await askShown;
    await f.putRequest({ id: "req-confirm-skip", method: "confirm", title: "Proceed?" });
    await f.putRequest({
      id: "req-multi-skip",
      method: "ask",
      allowCustom: true,
      questions: [
        { id: "q1", question: "First?", options: [{ value: "a", label: "Option A" }] },
        { id: "q2", question: "Second?", options: [{ value: "b", label: "Option B" }] },
      ],
    });

    // Queue a valid `input` sentinel after the skipped requests so the watch/dispatch queue
    // flushes deterministically without sleeping.
    await f.putRequest({ id: "req-input-sentinel", method: "input", title: "Custom branch name?" });
    await vi.waitFor(async () =>
      expect(await f.shownView()).toEqual({
        suggestionsRequest: "req-input-sentinel",
        suggestions: [{ text: "Use SQLite for local dev" }, { text: "Keep the current setup" }],
      }),
    );
    expect(f.askSideCalls).toHaveLength(1);
    expect(
      textOf(f.askSideCalls[0]!.messages.find((message) => message.role === "user")),
    ).toContain("<question>\nCustom branch name?\n</question>");

    await f.clearRequest("req-confirm-skip");
    await f.clearRequest("req-multi-skip");
    await f.clearRequest("req-input-sentinel");
    await f.manager.respondToUIRequest(f.sessionId, {
      type: "extension_ui_response",
      id: requestId,
      value: JSON.stringify({ db: "pg" }),
    });
    await turnEnded;

    // Disabling composer-suggestions and reloading stops onUIRequest from running.
    await f.manager.setPluginEnabled("composer-suggestions", false);
    await f.manager.runCommand(f.sessionId, { type: "reload" });
    await f.putRequest({ id: "req-while-off", method: "input", title: "Ignored while off?" });
    await f.clearRequest("req-while-off");
    await f.manager.setPluginEnabled("composer-suggestions", true);
    await f.manager.runCommand(f.sessionId, { type: "reload" });
    await f.putRequest({ id: "req-after-on", method: "input", title: "Active after reload?" });
    await vi.waitFor(async () =>
      expect(await f.shownView()).toEqual({
        suggestionsRequest: "req-after-on",
        suggestions: [{ text: "Use SQLite for local dev" }, { text: "Keep the current setup" }],
      }),
    );
    expect(f.askSideCalls).toHaveLength(2);
    expect(
      textOf(f.askSideCalls[1]!.messages.find((message) => message.role === "user")),
    ).toContain("<question>\nActive after reload?\n</question>");
    await f.clearRequest("req-after-on");
  });

  it("logs every failed or empty result to stderr, not only the first per process", async () => {
    const stderr = vi.spyOn(process.stderr, "write").mockImplementation(() => true);
    const f = await fixture({ plugin: true });

    // First turn: model reply parses to no suggestions (all lines out of bounds).
    f.sideReply = "Yes\none two three four five six seven eight nine ten eleven twelve thirteen";
    await f.turn("First turn");
    await vi.waitFor(() => expect(f.sideCalls).toHaveLength(1));
    await vi.waitFor(() =>
      expect(
        stderr.mock.calls.filter(([line]) =>
          String(line).includes("[composer-suggestions] no suggestions:"),
        ),
      ).toHaveLength(1),
    );

    // Second turn: empty reply also logs (not suppressed after the first failure).
    f.sideReply = "";
    await f.turn("Second turn");
    await vi.waitFor(() => expect(f.sideCalls).toHaveLength(2));
    await vi.waitFor(() =>
      expect(
        stderr.mock.calls.filter(([line]) =>
          String(line).includes("[composer-suggestions] no suggestions:"),
        ),
      ).toHaveLength(2),
    );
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
  const toolResult = (id: number, details?: object): EntryRecord =>
    ({
      id,
      kind: "pi.tool-result",
      model: [
        {
          role: "toolResult",
          toolCallId: "c",
          toolName: "x",
          content: [],
          isError: false,
          ...(details ? { details } : {}),
        },
      ],
    }) as unknown as EntryRecord;
  /** A codemode result's details: the calls its script made (`CodemodeToolDetails`). */
  const scriptCalls = (...names: string[]) => ({
    calls: names.map((name, index) => ({ id: index + 1, name, args: "{}", status: "done" })),
  });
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
    ).toMatchObject({ user: "also update the docs", reply: "Fixed it and updated the docs." });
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
    ).toMatchObject({ user: "Set it up", reply: "Set up with Postgres." });
  });

  it("skips a reply whose tool round right before it asked from a codemode script", async () => {
    expect(
      await read([
        user(1, "Set it up"),
        assistant(2, [call("codemode")]),
        toolResult(3, scriptCalls("read", "ask")),
        assistant(4, [text("Using Postgres.")]),
      ]),
    ).toBeUndefined();
    // A script ask earlier in the turn, before more work, does not count.
    expect(
      await read([
        user(1, "Set it up"),
        assistant(2, [call("codemode")]),
        toolResult(3, scriptCalls("ask")),
        assistant(4, [call("codemode")]),
        toolResult(5, scriptCalls("bash")),
        assistant(6, [text("Set up with Postgres.")]),
      ]),
    ).toMatchObject({ user: "Set it up", reply: "Set up with Postgres." });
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
    // Suggestions matching a shown option label (case-insensitive after trimming punctuation) are dropped.
    expect(
      parseSuggestions(
        ["Use PostgreSQL!", "  my sql? ", "Use SQLite instead", '"Use Postgres"'].join("\n"),
        ["Use PostgreSQL", "My SQL", "Use Postgres."],
      ),
    ).toEqual([{ text: "Use SQLite instead" }]);
  });

  it("builds an ask prompt with question, capped shown options, and turn context", () => {
    const prompt = askSuggestionPrompt({
      question: "Which database should we use?",
      context: "Needed for local integration tests.",
      options: ["Use PostgreSQL", "Use MySQL"],
      user: "Set up the database",
      reply: "Checking current config.",
    });
    expect(prompt).toContain("<last_user_message>\nSet up the database\n</last_user_message>");
    expect(prompt).toContain("<assistant_reply>\nChecking current config.\n</assistant_reply>");
    expect(prompt).toContain(
      "<question>\nWhich database should we use?\n\nNeeded for local integration tests.\n</question>",
    );
    expect(prompt).toContain("<shown_options>\n- Use PostgreSQL\n- Use MySQL\n</shown_options>");

    const longOptions = Array.from({ length: 50 }, (_, index) => `Option ${index}: ${"x".repeat(40)}`);
    const capped = askSuggestionPrompt({
      question: "Pick one?",
      options: longOptions,
      user: "",
      reply: "",
    });
    const match = /<shown_options>\n([\s\S]*?)\n<\/shown_options>/.exec(capped);
    expect(match).not.toBeNull();
    expect(Array.from(match![1]!).length).toBe(MAX_OPTIONS_CHARS + 1);
    expect(match![1]!.endsWith("…")).toBe(true);
  });

  it("guards malformed ask question fields and multi-question asks in readAskContext", async () => {
    const fakeApi = {
      entries: async () => ({ items: [] }),
    } as never;

    // Multi-question ask is rejected.
    expect(
      await readAskContext(
        {
          id: "multi",
          method: "ask",
          allowCustom: true,
          questions: [
            { id: "q1", question: "First?", options: [] },
            { id: "q2", question: "Second?", options: [] },
          ],
        },
        fakeApi,
        context,
      ),
    ).toBeUndefined();

    // Malformed question (non-string) is rejected without throwing.
    expect(
      await readAskContext(
        {
          id: "bad-q",
          method: "ask",
          allowCustom: true,
          questions: [{ id: "q1", question: 123, options: "bad" }] as unknown as UIRequest["questions"],
        },
        fakeApi,
        context,
      ),
    ).toBeUndefined();

    // Missing/non-array options on a valid single-question ask falls back to empty options safely.
    expect(
      await readAskContext(
        {
          id: "bad-opts",
          method: "ask",
          allowCustom: true,
          questions: [
            { id: "q1", question: "Which branch?", options: null },
          ] as unknown as UIRequest["questions"],
        },
        fakeApi,
        context,
      ),
    ).toEqual({
      question: "Which branch?",
      options: [],
      user: "",
      reply: "",
    });
  });

  it("warns on every empty or unparseable model reply in suggest and suggestAsk", async () => {
    const warnings: string[] = [];
    const fakeModel = { provider: "faux", id: "faux-1", reasoning: false, cost: { input: 0, output: 0 } } as never;
    const makeModels = (text: string) => ({
      find: () => fakeModel,
      available: () => [fakeModel],
      complete: async () => fauxAssistantMessage(text),
    });

    await suggest({
      models: makeModels("Yes"),
      turn: { user: "Hi", reply: "Hello" },
      session: { provider: "faux", id: "faux-1" },
      set: async () => true,
      warn: (problem) => warnings.push(problem),
      config: {},
    });
    // Multi-word option label so MIN_WORDS does not drop it before option dedup runs.
    await suggestAsk({
      models: makeModels("Use PostgreSQL!"),
      ask: { question: "Which DB?", options: ["Use PostgreSQL"], user: "Pick DB", reply: "" },
      session: { provider: "faux", id: "faux-1" },
      set: async () => true,
      warn: (problem) => warnings.push(problem),
      config: {},
    });
    expect(warnings).toHaveLength(2);
    expect(warnings[0]).toContain("parsed to no suggestions");
    expect(warnings[1]).toContain("parsed to no suggestions");
  });
});
