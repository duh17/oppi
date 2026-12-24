import { join } from "node:path";
import { mkdirSync, writeFileSync } from "node:fs";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import type { TranscriptContext } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxToolCall,
  type FauxResponseStep,
} from "@earendil-works/pi-ai/providers/faux";
import type { ConversationId, EntryRecord, Harness } from "@earendil-works/pi-durable";
import { FreshStart } from "../plugins/fresh-start/server.js";
import { SessionHost } from "../src/durable-harness.js";
import { projectEntry } from "../src/shared/durable-conversation-view.js";
import { readDurableTrace } from "../src/durable-history.js";
import { entryDisplay } from "../src/shared/transcript-card.js";
import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { ServerMessage, Session } from "../src/types.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { makeTempDir } from "./harness/temp-dir.js";

// The `fresh-start` built-in: offered only to a saved Agent that names it, and a fresh start
// that never drops a request, whatever the hand-off says.

const managers: SessionManager[] = [];
const previousAgentDir = process.env.PI_CODING_AGENT_DIR;
beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);
afterEach(async () => {
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
  else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
});

/** An owner plugin in `<agentDir>/plugins/<name>/`: its `server.ts` source. */
type OwnerPlugins = Record<string, string>;

async function fixture(responses: FauxResponseStep[] = [], ownerPlugins: OwnerPlugins = {}) {
  const dir = makeTempDir("oppi-fresh-start-");
  process.env.PI_CODING_AGENT_DIR = join(dir, "agent");
  for (const [name, source] of Object.entries(ownerPlugins)) {
    const root = join(dir, "agent", "plugins", name);
    mkdirSync(root, { recursive: true });
    writeFileSync(
      join(root, "package.json"),
      JSON.stringify({ name, type: "module", files: ["server.ts", "package.json"] }),
    );
    writeFileSync(join(root, "server.ts"), source);
  }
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
  const opening = vi.spyOn(SessionHost.prototype, "open");
  const storage = new Storage(dir);
  storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
  const manager = new SessionManager(storage);
  managers.push(manager);
  await manager.resumeDurableSessions();
  return { dir, storage, manager, opening };
}

type Fixture = Awaited<ReturnType<typeof fixture>>;

/** A host workspace session, launched from the saved Agent `agentId` when given. */
function hostSession(f: Fixture, agentId?: string) {
  const workspace = f.storage.createWorkspace({ name: "host", hostMount: f.dir });
  const session = f.storage.createSession("host", "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  if (agentId)
    session.launch = {
      status: "launching",
      requestedAt: 1,
      agentId,
      agentVersion: 1,
    } as Session["launch"];
  f.storage.saveSession(session);
  return { workspace, session };
}

async function conversationOf(f: Fixture, sessionId: string) {
  const harness: Harness = (await f.opening.mock.results.at(-1)!.value).harness;
  const id = f.storage.getSession(sessionId)!.serverDurable!.conversationId as ConversationId;
  return { harness, id, conversation: (await harness.conversation(id, context))! };
}

async function offeredTools(f: Fixture, sessionId: string): Promise<string[]> {
  const { conversation } = await conversationOf(f, sessionId);
  return (await conversation.agent(context)).tools.map((tool) => tool.name);
}

/** The text of each user-role message a request carried, oldest first. */
function userTexts(request: TranscriptContext): string[] {
  return request.messages.flatMap((message) =>
    message.role !== "user"
      ? []
      : [
          typeof message.content === "string"
            ? message.content
            : message.content
                .flatMap((block) => (block.type === "text" ? [block.text] : []))
                .join(""),
        ],
  );
}

describe("fresh-start plugin", () => {
  it("is offered only to a saved Agent that names it", async () => {
    const f = await fixture();
    const agents = f.storage.getAgentDefinitionStore();
    const standing = agents.createAgent({
      name: "Standing",
      capabilities: { plugins: ["fresh-start"] },
    });
    const other = agents.createAgent({ name: "Other", capabilities: { plugins: [] } });
    const offered = async (agentId?: string) => {
      const { session, workspace } = hostSession(f, agentId);
      await f.manager.startSession(session.id, workspace);
      const tools = await offeredTools(f, session.id);
      // Scripts (code mode) resolve among `callable`: a nested call's hand-off is ignored, so
      // it would report a fresh start that never happens.
      const { conversation } = await conversationOf(f, session.id);
      const scripts = (await conversation.agent(context)).callable.map((tool) => tool.name);
      await f.manager.stopSession(session.id);
      expect(scripts).not.toContain("fresh_start");
      return tools.includes("fresh_start");
    };
    expect(await offered()).toBe(false);
    expect(await offered(other.id)).toBe(false);
    expect(await offered(standing.id)).toBe(true);
  }, 30_000);

  it("shows no card, never one dated 1970, for a reset without a hand-off", () => {
    expect(entryDisplay({ kind: "pi.reset" })).toBeUndefined();
  });

  it("refuses an empty hand-off when no message waits for an answer", async () => {
    const tool = FreshStart.tools!.find((candidate) => candidate.name === "fresh_start")!;
    // A run a task started: no inputs, and no reset yet.
    const tx = { doc: async () => ({ run: undefined }) };
    const api = {
      conversationId: 1,
      commit: (read: (value: typeof tx) => Promise<unknown>) => read(tx),
    };
    const run = (handoff: string) =>
      tool.execute({ handoff }, api as never, context as never) as Promise<{
        isError?: boolean;
        control?: { handoff: string };
      }>;
    expect(await run("  \n")).toMatchObject({ isError: true });
    expect((await run("")).control).toBeUndefined();
    expect((await run("Notes")).control).toEqual({ handoff: "Notes" });
  });

  it("continues the run in a new context that answers every message, whatever the hand-off says", async () => {
    const requests: TranscriptContext[] = [];
    const record =
      (step: (request: TranscriptContext) => ReturnType<typeof fauxAssistantMessage>) =>
      (request: TranscriptContext) => {
        requests.push(structuredClone(request));
        return step(request);
      };
    let steer: () => Promise<void> = async () => {};
    let markNewerHead: () => Promise<void> = async () => {};
    const f = await fixture([
      // While the first answer is in flight, the person asks to start fresh.
      async (request) => {
        requests.push(structuredClone(request));
        await steer();
        return fauxAssistantMessage([fauxToolCall("read", { path: "notes.txt" })], {
          stopReason: "toolUse",
        });
      },
      // The hand-off leaves the request out.
      record(() =>
        fauxAssistantMessage(
          [fauxToolCall("fresh_start", { handoff: "Notes: the release branch is cut." })],
          { stopReason: "toolUse" },
        ),
      ),
      // The carried "start fresh" must not start it fresh again: a second call is refused,
      // also once a newer head (as a compaction writes) follows the reset.
      async (request) => {
        requests.push(structuredClone(request));
        await markNewerHead();
        return fauxAssistantMessage([fauxToolCall("fresh_start", { handoff: "again" })], {
          stopReason: "toolUse",
        });
      },
      record(() => fauxAssistantMessage("Build 42 is deployed.")),
    ]);
    writeFileSync(join(f.dir, "notes.txt"), "release notes\n");
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Standing",
      capabilities: { tools: ["read"], plugins: ["fresh-start"] },
    });
    const { session, workspace } = hostSession(f, agent.id);
    await f.manager.startSession(session.id, workspace);
    steer = () => f.manager.sendSteer(session.id, "start fresh", { clientTurnId: "turn-steer" });
    markNewerHead = async () => {
      const { id, conversation } = await conversationOf(f, session.id);
      await conversation.commit(async (tx) => {
        const reset = await tx.latestHeadMarker(id);
        expect(reset?.kind).toBe("pi.reset");
        // A head that opens with the same hand-off, as a compaction opens with its summary, so
        // the requests below still compare; only the newest head moves.
        await tx.appendEntry(id, { kind: "test.head", model: reset!.model, head: reset!.id });
      }, context);
    };
    const ended = new Promise<void>((resolve) => {
      const unsubscribe = f.manager.subscribe(session.id, (message: ServerMessage) => {
        if (message.type !== "agent_end") return;
        unsubscribe();
        resolve();
      });
    });
    await f.manager.sendPrompt(session.id, "Please deploy build 42", {
      clientTurnId: "turn-ask",
    });
    await ended;

    // The new context holds only the hand-off: the notes, then both messages word for word.
    expect(requests).toHaveLength(4);
    expect(userTexts(requests[1]!)).toEqual(["Please deploy build 42", "start fresh"]);
    const fresh = requests[2]!;
    expect(fresh.messages.filter((message) => message.role !== "system")).toHaveLength(1);
    expect(userTexts(fresh)).toEqual([
      "Notes: the release branch is cut.\n\n" +
        "You have started fresh. The messages of this run not answered yet follow word for word. " +
        "What your notes above say is done is done, and so is a request to start fresh: do only " +
        "what remains, and answer them in this context:\n\n" +
        "<message>\nPlease deploy build 42\n</message>\n\n<message>\nstart fresh\n</message>",
    ]);

    // The second call was refused, and the run stayed in the one new context.
    const refused = requests[3]!.messages.at(-1);
    expect(refused).toMatchObject({ role: "toolResult", toolName: "fresh_start", isError: true });
    expect(userTexts(requests[3]!)).toEqual(userTexts(fresh));

    // Both requests are answered, by the answer in the new context.
    const { harness, id, conversation } = await conversationOf(f, session.id);
    const settled = await conversation.commit(
      async (tx) => [
        await tx.submissionByRequest(id, "turn-ask"),
        await tx.submissionByRequest(id, "turn-steer"),
      ],
      context,
    );
    const page = await conversation.entries({ order: "ascending" }, 50, undefined, context);
    const answer = page.items.at(-1)!;
    expect(answer.model?.[0]).toMatchObject({ role: "assistant" });
    expect(settled.map((record) => [record?.status, record?.answer])).toEqual([
      ["done", answer.id],
      ["done", answer.id],
    ]);

    // The reset shows as a Fresh start card holding the hand-off, never as the person's message,
    // in the stream's entries and in trace history alike.
    const resets = page.items.filter((entry) => entry.kind === "pi.reset");
    expect(resets).toHaveLength(1);
    const reset = resets[0] as EntryRecord;
    const card = {
      kind: "custom",
      title: "Fresh start",
      status: "hand-off",
      body: userTexts(fresh)[0],
      accent: "info",
      at: expect.any(Number),
    };
    const tools = { call: () => ({}), committedCall: () => undefined };
    expect(projectEntry(reset, new MobileRendererRegistry(), tools)).toEqual({
      id: reset.id,
      kind: "pi.reset",
      card,
    });
    const marker = String(page.items.find((entry) => entry.kind === "test.head")!.id);
    const trace = await readDurableTrace(harness, id, "full");
    const people = trace.filter((event) => event.type === "user" && event.id !== marker);
    expect(people.map((event) => event.text)).toEqual(["Please deploy build 42", "start fresh"]);
    expect(trace.find((event) => event.id === String(reset.id))).toMatchObject({
      type: "system",
      presentation: { title: "Fresh start", status: "hand-off", body: card.body },
    });
    await f.manager.stopSession(session.id);
  }, 30_000);

  it("no longer offers /handoff itself; an owner plugin's /handoff lists only where named and expands into fresh_start", async () => {
    const requests: TranscriptContext[] = [];
    const record =
      (step: (request: TranscriptContext) => ReturnType<typeof fauxAssistantMessage>) =>
      (request: TranscriptContext) => {
        requests.push(structuredClone(request));
        return step(request);
      };
    const f = await fixture(
      [
        // 1. Unselected session: `/handoff note` reaches the model verbatim.
        record(() => fauxAssistantMessage("Verbatim.")),
        // 2-3. Selected session: `/handoff focus on auth` expands -> model calls fresh_start ->
        //      model answers in the new context.
        record(() =>
          fauxAssistantMessage(
            [fauxToolCall("fresh_start", { handoff: "Auth migration halfway done." })],
            { stopReason: "toolUse" },
          ),
        ),
        record(() => fauxAssistantMessage("Continuing with auth.")),
        // 4. Selected session: `/handoff` with no note expands without `The owner adds:`.
        record(() => fauxAssistantMessage("Ready to hand off.")),
      ],
      {
        // An owner plugin shaped like the owner's own `handoff` extension: `/handoff` is no longer
        // a built-in's, so this one loads (a built-in's command of the same name would refuse it).
        "owner-handoff": [
          'import { defineCommand, defineExtension, definePlugin } from "oppi/v1";',
          "const handoff = defineCommand({",
          '  name: "handoff",',
          '  description: "Start fresh with a hand-off the agent writes",',
          "  prompt(args) {",
          '    const base = "Write a hand-off and call the `fresh_start` tool with it. Once you have started fresh, this request is done.";',
          "    return args ? `${base}\\n\\nThe owner adds: ${args}` : base;",
          "  },",
          "});",
          "export default definePlugin({",
          '  extension: defineExtension({ name: "owner-handoff", runtimes: ["host"], selection: "named", commands: [handoff] }),',
          "});",
        ].join("\n"),
      },
    );

    const agents = f.storage.getAgentDefinitionStore();
    const standing = agents.createAgent({
      name: "Standing",
      capabilities: { plugins: ["fresh-start", "owner-handoff"] },
    });
    const other = agents.createAgent({
      name: "Other",
      capabilities: { plugins: ["fresh-start"] },
    });

    const runTurn = async (sessionId: string, text: string) => {
      const ended = new Promise<void>((resolve) => {
        const unsubscribe = f.manager.subscribe(sessionId, (message: ServerMessage) => {
          if (message.type !== "agent_end") return;
          unsubscribe();
          resolve();
        });
      });
      await f.manager.sendPrompt(sessionId, text);
      await ended;
    };

    type CommandList = { commands: Array<{ name: string; description?: string; source: string }> };

    // Plain session: the owner plugin is named-only, so /handoff is neither listed nor expanded.
    const plain = hostSession(f);
    await f.manager.startSession(plain.session.id, plain.workspace);
    const plainCommands = (await f.manager.runCommand(plain.session.id, {
      type: "get_commands",
    })) as CommandList;
    expect(plainCommands.commands.map((c) => c.name)).not.toContain("handoff");
    await runTurn(plain.session.id, "/handoff ignored when unselected");
    expect(userTexts(requests[0]!)).toEqual(["/handoff ignored when unselected"]);
    await f.manager.stopSession(plain.session.id);

    // Saved Agent with fresh-start alone: the built-in provides no /handoff.
    const without = hostSession(f, other.id);
    await f.manager.startSession(without.session.id, without.workspace);
    const withoutCommands = (await f.manager.runCommand(without.session.id, {
      type: "get_commands",
    })) as CommandList;
    expect(withoutCommands.commands.map((c) => c.name)).not.toContain("handoff");
    await f.manager.stopSession(without.session.id);

    // Saved Agent naming both: lists the owner's /handoff with source "extension" and expands it.
    const selected = hostSession(f, standing.id);
    await f.manager.startSession(selected.session.id, selected.workspace);
    const selectedCommands = (await f.manager.runCommand(selected.session.id, {
      type: "get_commands",
    })) as CommandList;
    expect(selectedCommands.commands).toContainEqual({
      name: "handoff",
      description: "Start fresh with a hand-off the agent writes",
      source: "extension",
    });

    await runTurn(selected.session.id, "/handoff   focus on auth  ");
    const expandedWithNote = userTexts(requests[1]!)[0]!;
    expect(expandedWithNote).toContain("fresh_start");
    expect(expandedWithNote).toContain("The owner adds: focus on auth");
    expect(expandedWithNote).not.toMatch(/^\/handoff/);
    // The new context opens with the hand-off, the carried instruction marked done.
    expect(userTexts(requests[2]!)[0]).toContain("Auth migration halfway done.");
    expect(userTexts(requests[2]!)[0]).toContain("The owner adds: focus on auth");
    expect(userTexts(requests[2]!)[0]).toContain("this request is done");

    // No-argument /handoff expands cleanly without an owner note.
    await runTurn(selected.session.id, "/handoff");
    const expandedBare = userTexts(requests[3]!).at(-1)!;
    expect(expandedBare).toContain("fresh_start");
    expect(expandedBare).not.toContain("The owner adds:");
    expect(expandedBare).not.toMatch(/^\/handoff/);

    await f.manager.stopSession(selected.session.id);
  }, 30_000);
});
