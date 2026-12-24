import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage, type FauxResponseStep } from "@earendil-works/pi-ai/providers/faux";
import {
  configure,
  LiveDoc,
  type ConversationId,
  type EntryRecord,
  type Harness,
} from "@earendil-works/pi-durable";
import {
  DURABLE_FAILURE_ENTRY_KIND,
  SWITCH_MODEL_ACTION,
  switchRequestId,
} from "../src/durable-failure-cards.js";
import { MODEL_SWITCH_ENTRY_KIND } from "../src/durable-model-switch.js";
import type { ProgramStatusSync } from "../src/program-status.js";
import { sanitizeTranscriptCard } from "../src/shared/transcript-card.js";
import { projectCustomEntry } from "../src/trace.js";
import type { ServerMessage, Session } from "../src/types.js";
import { fixture, installServerDurableHooks, observe } from "./helpers/server-durable-harness.js";

installServerDurableHooks();

const QUOTA = "429 RESOURCE_EXHAUSTED: quota exceeded";

/** Each request answers by its model: a model in `failing` fails with `error`, the rest answer. */
function byModel(failing: readonly string[], error = QUOTA): FauxResponseStep[] {
  const step: FauxResponseStep = (_context, _options, _state, model) =>
    failing.includes(model.id)
      ? fauxAssistantMessage("", { stopReason: "error", errorMessage: error })
      : fauxAssistantMessage(`ANSWER from ${model.id}`);
  return Array.from({ length: 12 }, () => step);
}

async function setup(
  responses: FauxResponseStep[],
  options: { fallbackModels?: string[]; slow?: boolean } = {},
) {
  const f = await fixture(responses, {
    fauxModels: [{ id: "faux-1" }, { id: "faux-2" }, { id: "faux-3" }],
    settings: { retry: { enabled: false, maxRetries: 0, baseDelayMs: 1 } },
    ...(options.slow ? { slow: true } : {}),
  });
  if (options.fallbackModels) {
    const agent = f.storage.getAgentDefinitionStore().createAgent({
      name: "Lead",
      sessionDefaults: { model: "faux/faux-1", fallbackModels: options.fallbackModels },
    });
    const row = f.storage.getSession(f.session.id)!;
    row.launch = {
      status: "launching",
      requestedAt: 1,
      agentId: agent.id,
      agentVersion: 1,
    } as Session["launch"];
    f.storage.saveSession(row);
  }
  await f.manager.startSession(f.session.id, f.workspace);
  const observed = observe(f.manager, f.session.id);
  const harness = (
    f.manager as unknown as { active: Map<string, { sdkBackend: { harness: Harness } }> }
  ).active.get(f.session.id)!.sdkBackend.harness;
  const entries = async (): Promise<EntryRecord[]> => {
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const page = await (await harness.conversation(id, context))!.entries(
      {},
      500,
      undefined,
      context,
    );
    return [...page.items].reverse();
  };
  const cards = async (kind: string) =>
    (await entries())
      .filter((entry) => entry.kind === kind)
      .map((entry) => ({ id: entry.id, ...(entry.data as Record<string, unknown>) }));
  const answered = (text: string) =>
    observed.next(
      (message) => message.type === "message_end" && JSON.stringify(message).includes(text),
    );
  const runAction = async (entry: number, model: string) => {
    const requestId = `card-${entry}-${model}`;
    const result = observed.next(
      (message) => message.type === "command_result" && message.requestId === requestId,
    );
    await f.manager.forwardClientCommand(
      f.session.id,
      { type: "run_card_action", entry, action: SWITCH_MODEL_ACTION.id, model, requestId },
      requestId,
    );
    return (await result) as Extract<ServerMessage, { type: "command_result" }>;
  };
  return { f, observed, entries, cards, answered, runAction };
}

describe("durable model switch", () => {
  it("Switch model… on a failure card switches, says so, and answers the failed request", async () => {
    const t = await setup(byModel(["faux-1"]));
    await t.f.manager.sendPrompt(t.f.session.id, "hello");
    await vi.waitFor(async () => expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toHaveLength(1));
    const [failure] = await t.cards(DURABLE_FAILURE_ENTRY_KIND);
    expect(failure!.card).toMatchObject({
      title: "Run failed",
      status: QUOTA,
      actions: [SWITCH_MODEL_ACTION],
    });

    const answered = t.answered("ANSWER from faux-2");
    const result = await t.runAction(Number(failure!.id), "faux/faux-2");
    expect(result).toMatchObject({
      success: true,
      data: { provider: "faux", id: "faux-2", switched: true, continued: true },
    });
    await answered;
    // The session follows the switch, and one card says what changed and why.
    expect(t.f.manager.getActiveSession(t.f.session.id)?.model).toBe("faux/faux-2");
    const switches = await t.cards(MODEL_SWITCH_ENTRY_KIND);
    expect(switches.map((entry) => entry.card)).toEqual([
      expect.objectContaining({
        title: "Switched to faux-2",
        body: expect.stringContaining("faux-1: 429"),
      }),
    ]);
    expect((switches[0]!.card as Record<string, unknown>).status).toBeUndefined();
    expect(t.f.faux.state.callCount).toBe(2);
    t.observed.unsubscribe();
  });

  it("only switches when something ran since the failure, or the session is busy", async () => {
    const t = await setup(byModel(["faux-1"]), { slow: true });
    await t.f.manager.sendPrompt(t.f.session.id, "first");
    await vi.waitFor(async () => expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toHaveLength(1));
    // A second message fails too: the first card's run is no longer the newest failure.
    await t.f.manager.sendPrompt(t.f.session.id, "second");
    await vi.waitFor(async () => expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toHaveLength(2));
    const [first, second] = await t.cards(DURABLE_FAILURE_ENTRY_KIND);
    const stale = await t.runAction(Number(first!.id), "faux/faux-3");
    expect(stale.data).toMatchObject({ switched: true, continued: false });
    expect(t.f.faux.state.callCount).toBe(2);

    // A new message runs on the switched model; Switch model while it runs only switches.
    const started = t.observed.next((message) => message.type === "agent_start");
    await t.f.manager.sendPrompt(t.f.session.id, "third");
    await started;
    const busy = await t.runAction(Number(second!.id), "faux/faux-2");
    expect(busy.data).toMatchObject({ switched: true, continued: false });
    await t.answered("ANSWER from faux-3");
    expect(t.f.faux.state.callCount).toBe(3);
    expect(t.f.manager.getActiveSession(t.f.session.id)?.model).toBe("faux/faux-2");
    t.observed.unsubscribe();
  });

  it("switches to the Agent's fallback models on a 429, each once, with a card per switch", async () => {
    const t = await setup(byModel(["faux-1", "faux-2"]), {
      fallbackModels: ["faux/faux-2", "faux/faux-3"],
    });
    const statusChanges: Array<{ from?: string; to: string }> = [];
    t.f.manager.on("program_status_change", (session: Session, change: ProgramStatusSync) => {
      if (session.id === t.f.session.id)
        statusChanges.push({ from: change.previous?.state, to: change.current.state });
    });
    const answered = t.answered("ANSWER from faux-3");
    await t.f.manager.sendPrompt(t.f.session.id, "hello");
    await answered;
    await vi.waitFor(() =>
      expect(t.f.manager.getActiveSession(t.f.session.id)?.programStatus?.state).toBe("done"),
    );
    expect(t.f.faux.state.callCount).toBe(3);
    expect((await t.cards(MODEL_SWITCH_ENTRY_KIND)).map((entry) => entry.card)).toEqual([
      expect.objectContaining({
        title: "Switched to faux-2",
        body: expect.stringContaining("faux-1: 429"),
      }),
      expect.objectContaining({
        title: "Switched to faux-3",
        body: expect.stringContaining("faux-2: 429"),
      }),
    ]);
    expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toEqual([]);
    expect(t.f.manager.getActiveSession(t.f.session.id)?.model).toBe("faux/faux-3");
    // Automatic fallback holds the settle: status never flashes `error` (no Session Failed push)
    // and no live `error` event is broadcast.
    expect(statusChanges.map((change) => change.to)).not.toContain("error");
    expect(t.observed.messages.filter((message) => message.type === "error")).toEqual([]);
    t.observed.unsubscribe();
  });

  it("leaves one failure card offering Switch model once every fallback failed, and stops", async () => {
    const t = await setup(byModel(["faux-1", "faux-2", "faux-3"]), {
      fallbackModels: ["faux/faux-2", "faux/faux-3", "faux/faux-1"],
    });
    await t.f.manager.sendPrompt(t.f.session.id, "hello");
    await vi.waitFor(async () => expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toHaveLength(1));
    await vi.waitFor(() =>
      expect(t.f.manager.getActiveSession(t.f.session.id)?.status).toBe("ready"),
    );
    await vi.waitFor(() =>
      expect(t.f.manager.getActiveSession(t.f.session.id)?.programStatus?.state).toBe("error"),
    );
    // Each model once: no loop back to the first.
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(t.f.faux.state.callCount).toBe(3);
    expect(await t.cards(MODEL_SWITCH_ENTRY_KIND)).toHaveLength(2);
    const failures = await t.cards(DURABLE_FAILURE_ENTRY_KIND);
    expect(failures).toHaveLength(1);
    expect(failures[0]!.card).toMatchObject({ status: QUOTA, actions: [SWITCH_MODEL_ACTION] });
    t.observed.unsubscribe();
  });

  it("does not switch on a model error that is no quota or rate limit", async () => {
    const t = await setup(byModel(["faux-1"], "400 invalid request: bad tool schema"), {
      fallbackModels: ["faux/faux-2"],
    });
    await t.f.manager.sendPrompt(t.f.session.id, "hello");
    await vi.waitFor(async () => expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toHaveLength(1));
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(t.f.faux.state.callCount).toBe(1);
    expect(await t.cards(MODEL_SWITCH_ENTRY_KIND)).toEqual([]);
    expect(t.f.manager.getActiveSession(t.f.session.id)?.model).toBe("faux/faux-1");
    t.observed.unsubscribe();
  });

  it("resumes an uncontinued switch on attach after a crash between switch and continue", async () => {
    const t = await setup(byModel(["faux-1"]));
    await t.f.manager.sendPrompt(t.f.session.id, "hello");
    await vi.waitFor(async () => expect(await t.cards(DURABLE_FAILURE_ENTRY_KIND)).toHaveLength(1));
    const harness = (
      t.f.manager as unknown as { active: Map<string, { sdkBackend: { harness: Harness } }> }
    ).active.get(t.f.session.id)!.sdkBackend.harness;
    const convId = t.f.storage.getSession(t.f.session.id)!.serverDurable!
      .conversationId as ConversationId;
    const failure = (await harness.snapshot(LiveDoc, convId, context))?.runFailure;
    expect(failure).toBeDefined();
    // Simulate a crash right after switchInCommit committed the model switch + switch record,
    // before `continueRun` could submit `oppi-continue:<taskId>`.
    const conversation = (await harness.conversation(convId, context))!;
    await conversation.commit(async (tx) => {
      await configure(tx, convId, { model: { provider: "faux", modelId: "faux-2" } });
      const entry = await tx.appendEntry(convId, {
        kind: MODEL_SWITCH_ENTRY_KIND,
        data: {
          card: {
            title: "Switched to faux-2",
            body: "faux-1: 429\n\nThis session stays on faux/faux-2 until you pick another model.",
            accent: "info",
            at: Date.now(),
          },
        },
      });
      await tx.createSubmission({
        conversationId: convId,
        requestId: switchRequestId(failure!.taskId),
        type: "write",
        status: "done",
        entry: entry.id,
      });
    }, context);
    t.observed.unsubscribe();
    await t.f.manager.stopSession(t.f.session.id);

    // Re-attaching finds the switch record with no `oppi-continue:<taskId>` and submits it.
    await t.f.manager.startSession(t.f.session.id, t.f.workspace);
    const reattached = observe(t.f.manager, t.f.session.id);
    await vi.waitFor(() => expect(t.f.faux.state.callCount).toBe(2));
    await vi.waitFor(() =>
      expect(t.f.manager.getActiveSession(t.f.session.id)?.programStatus?.state).toBe("done"),
    );
    expect(t.f.manager.getActiveSession(t.f.session.id)?.model).toBe("faux/faux-2");
    reattached.unsubscribe();
  });

  it("drops card actions on plugin cards and keeps them only on oppi.failure entries", () => {
    const rawCard = {
      title: "Plugin card",
      body: "Something happened",
      accent: "error",
      actions: [SWITCH_MODEL_ACTION],
      at: 1_791_650_010_000,
    };
    expect(sanitizeTranscriptCard(rawCard)?.actions).toBeUndefined();
    expect(sanitizeTranscriptCard(rawCard, { allowActions: true })?.actions).toEqual([
      SWITCH_MODEL_ACTION,
    ]);
    const pluginTrace = projectCustomEntry({
      type: "custom",
      customType: "my.plugin.card",
      id: "10",
      parentId: null,
      timestamp: new Date(rawCard.at).toISOString(),
      data: { card: rawCard },
    });
    expect(pluginTrace?.presentation?.actions).toBeUndefined();
    const failureTrace = projectCustomEntry({
      type: "custom",
      customType: DURABLE_FAILURE_ENTRY_KIND,
      id: "11",
      parentId: null,
      timestamp: new Date(rawCard.at).toISOString(),
      data: { card: rawCard },
    });
    expect(failureTrace?.presentation?.actions).toEqual([SWITCH_MODEL_ACTION]);
  });
});
