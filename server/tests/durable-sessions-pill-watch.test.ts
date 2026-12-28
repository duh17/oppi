import { writeFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import type { Message } from "@earendil-works/pi-ai";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { SqliteStorage } from "@earendil-works/pi-durable/storage/sqlite";
import {
  LiveDoc,
  defineExtension,
  defineTask,
  type ConversationId,
  type Harness,
  type ToolExecutionApi,
} from "@earendil-works/pi-durable";
import { DurableJobs } from "../plugins/background-jobs/contract.js";
import { createDurableSessions } from "../plugins/subagents/server.js";
import { SubagentDismissals, SubagentPill, Subagents } from "../plugins/subagents/contract.js";
import {
  DISMISS,
  loadSubagents,
  subagentsView,
  type SubagentsState,
} from "../plugins/subagents/view.js";
import { rowDetail, widgetChrome } from "../plugins/subagents/subagents.js";
import { childState, liveTasks, wakingTaskRecords } from "../plugins/subagents/wakers.js";
import { ACTIVITY_INTERVAL_MS, WATCH_INVOCATION_MS } from "../plugins/subagents/widget.js";
import { collected } from "./helpers/collected.js";
import { declareWakingTask, wakingTasks } from "../src/durable-extension-api.js";
import { durableStoreSqlitePath } from "../src/durable-store.js";
import { SessionManager } from "../src/sessions.js";
import { readDurableTrace } from "../src/durable-history.js";
import { Storage } from "../src/storage.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import type { Session } from "../src/types.js";
import { toolArguments, toolNamed } from "./helpers/tool-arguments.js";
import {
  MANY_SESSIONS_TIMEOUT_MS,
  chatTarget,
  conversationOf,
  drawnHeadings,
  drawnPage,
  drawnRows,
  fixture,
  gate,
  installDurableSessionsHooks,
  managers,
  model,
  observe,
  pillPass,
  pillRowsOf,
  pillShown,
  reports,
  requestIds,
  spawnCall,
  subagentCall,
  toolCall,
  toolResults,
  until,
  userTexts,
  type ToolResult,
} from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

describe("durable-native threads: pill, watch, and stop", () => {
  it("runs a foreground child as a bound Session: parent busy until it is idle", async () => {
    const childGate = gate();
    let childStarted!: () => void;
    const started = new Promise<void>((resolve) => (childStarted = resolve));
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK scout", name: "Scout", wait: true });
        childStarted();
        await childGate.wait(signal);
        return fauxAssistantMessage("CHILD_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentEnd = observe(f.manager, f.parent.id).next(
      (message) => message.type === "agent_end",
    );
    await f.manager.sendPrompt(f.parent.id, "Delegate the scouting");
    await started;
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);

    // The child is a Session bound to its own conversation, owned by the parent's tool call.
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    expect(child.name).toBe("Scout");
    expect(child.workspaceId).toBe(f.workspace.id);
    expect(child.launch?.parentSessionId).toBe(f.parent.id);
    expect(f.manager.isActive(child.id)).toBe(true);
    const childConversation = conversationOf(f.storage, child);
    const record = await harness.commit((tx) => tx.conversation(childConversation), context);
    expect(record?.owner?.conversationId).toBe(parentConversation);

    // Busy until the child is idle.
    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeDefined();
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    childGate.open();
    await parentEnd;
    const [result] = await toolResults(harness, parentConversation);
    expect(result).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "CHILD_ANSWER",
      details: { name: "Scout", conversationId: childConversation, sessionId: child.id },
    });
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeUndefined();
  });

  it("aborts a foreground child with its parent's Stop", async () => {
    const childGate = gate();
    let childStarted!: () => void;
    const started = new Promise<void>((resolve) => (childStarted = resolve));
    const f = await fixture(
      model(async ({ text, signal }) => {
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK park", name: "Parked", wait: true });
        childStarted();
        await childGate.wait(signal);
        return fauxAssistantMessage("NEVER_ANSWERED");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate and wait");
    await started;
    const harness = await f.harness();
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    await f.manager.sendAbort(f.parent.id);

    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeUndefined();
    expect(
      (await harness.snapshot(LiveDoc, conversationOf(f.storage, f.parent), context))?.run,
    ).toBeUndefined();
    // The child Session stays: its lane keeps its history.
    expect(f.storage.getSession(child.id)).toBeDefined();
  });

  it("returns a background spawn at once and delivers the child's report as one follow-up", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK later", name: "Later" });
        await childGate.wait(signal);
        return fauxAssistantMessage("BACKGROUND_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentEvents = observe(f.manager, f.parent.id);
    const parentEnd = parentEvents.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await parentEnd;
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    // The parent is idle while the child still works; the child is owned through the anchor.
    await until(
      async () => (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
      "parent idle",
    );
    // The reporter attaches the child, then delivers the task, which parks on the gate.
    await until(
      async () => (await harness.snapshot(LiveDoc, childConversation, context))?.run !== undefined,
      "the child working",
    );
    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeUndefined();
    const [spawned] = await toolResults(harness, parentConversation);
    expect(spawned?.details).toMatchObject({ background: true, sessionId: child.id });
    const record = await harness.commit((tx) => tx.conversation(childConversation), context);
    expect(record?.owner?.conversationId).toBe(parentConversation);
    const anchor = await harness.getTask(record!.owner!.taskId, context);
    expect(anchor?.background).toBe(true);

    childGate.open();
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("BACKGROUND_ANSWER"),
        ),
      "the report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const reports = (await userTexts(harness, parentConversation)).filter((text) =>
      text.includes("finished, no reply needed"),
    );
    expect(reports).toEqual([
      `[session Later (${child.id}) finished, no reply needed] BACKGROUND_ANSWER`,
    ]);

    // The model reads the header; the transcript shows the child's answer, attributed to it.
    const report = {
      kind: "session",
      sessionId: child.id,
      name: "Later",
      intent: "report",
      outcome: "done",
    };
    const parentTrace = await readDurableTrace(harness, parentConversation, "full");
    expect(parentTrace.filter((event) => event.origin)).toEqual([
      expect.objectContaining({ type: "user", text: "BACKGROUND_ANSWER", origin: report }),
    ]);
    expect(
      parentEvents.messages.filter(
        (message) => message.type === "message_end" && message.role === "user",
      ),
    ).toEqual([
      expect.not.objectContaining({ origin: expect.anything() }),
      expect.objectContaining({ content: "BACKGROUND_ANSWER", origin: report }),
    ]);
    // The child's task is the parent's message.
    const childTrace = await readDurableTrace(harness, childConversation, "full");
    expect(childTrace.find((event) => event.type === "user")).toMatchObject({
      text: "CHILD_TASK later",
      origin: { kind: "session", sessionId: f.parent.id, intent: "task" },
    });
  });

  it("keeps a background child running through its busy parent's Stop", async () => {
    const childGate = gate();
    const parentGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") {
          await parentGate.wait(signal);
          return fauxAssistantMessage("STARTED");
        }
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK later", name: "Later" });
        await childGate.wait(signal);
        return fauxAssistantMessage("SURVIVOR_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "spawn result",
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    // The parent is mid-turn (parked on its next model call) and the child is working.
    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeDefined();

    await f.manager.sendAbort(f.parent.id);

    expect((await harness.snapshot(LiveDoc, parentConversation, context))?.run).toBeUndefined();
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
    childGate.open();
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("SURVIVOR_ANSWER"),
        ),
      "the report after Stop",
    );
  });

  it("shows children in a pill that links to each child and follows its runs, also after the watcher retires", async () => {
    const childGate = gate();
    const againGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK pill", name: "Scout" });
        await (text.includes("CHILD_TASK pill") ? childGate : againGate).wait(signal);
        return fauxAssistantMessage("PILL_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const rows = async () => pillRowsOf(harness, parentConversation);
    const row = async () => (await rows())[0];

    // A row's state, model and link are one write: take one snapshot per poll and wait on every
    // field the assertions read, not on a state that landed first.
    await until(async () => {
      const drawn = (await rows())[0];
      return drawn?.state === "running" && rowDetail(drawn) === "faux-1" && pillShown(await rows());
    }, "a working row with the child's model");
    expect(await row()).toMatchObject({
      id: child.id,
      title: "Scout",
      link: `oppi://session/${child.id}`,
    });
    expect(rowDetail((await row())!)).toBe("faux-1");
    expect((await row())?.since).toEqual(expect.any(Number));
    // The chat's subagents view reads those rows: its pill counts the working child.
    const target = chatTarget(f);
    const drawn = await subagentsView.load(
      { page: "list", target, summary: true },
      undefined,
      context,
    );
    expect(drawn && subagentsView.page(drawn, { page: "list", target })?.summary?.status).toEqual({
      text: "1 working",
      tone: "accent",
    });

    // Done, and nothing else is live: the pill goes away.
    childGate.open();
    await until(async () => !pillShown(await rows()), "the pill gone once nothing is live");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    // An idle store retires the watcher as a ticker (here: aborted directly); attaching the
    // parent again brings it back.
    const widgetTask = async () =>
      (await harness.snapshot(Subagents, parentConversation, context))?.widget;
    const retired = await widgetTask();
    await harness.abortTask(retired!, context);
    await f.manager.stopSession(f.parent.id);
    await f.manager.startSession(f.parent.id, f.workspace);
    // A watcher, not merely none: an aborted task reads as no watcher for a moment before the
    // attach replaces it.
    await until(async () => {
      const current = await widgetTask();
      return current !== undefined && current !== retired;
    }, "a new watcher");
    // The child stopped once it answered; the phone opens it from its row and messages it. The
    // row's Done follows the child's run, and its stop is a later event: a resume that overtakes
    // the stop races the auto-stop that is still deciding, so wait for the stop itself.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Once more");
    await until(
      async () => (await row())?.state === "running",
      "the new watcher follows the child",
    );
    againGate.open();
    await until(async () => !pillShown(await rows()), "done again");
  });

  it(
    "counts every child in the pill, keeps an old working child in its rows, lists the finished ones under Recent and Earlier, and moves one that starts again to Working",
    async () => {
      const slowGate = gate();
      const againGate = gate();
      const names = Array.from({ length: 10 }, (_, index) => `C${index}`);
      const f = await fixture(
        model(async ({ last, text, signal }) => {
          if (text.includes("[session")) return fauxAssistantMessage("NOTED");
          if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
          if (text.includes("Delegate many"))
            return fauxAssistantMessage(
              names.map((name) =>
                fauxToolCall("subagent__spawn", { name, task: `CHILD_TASK ${name}` }),
              ),
              { stopReason: "toolUse" },
            );
          if (text.includes("CHILD_TASK C0")) await slowGate.wait(signal);
          if (text.includes("AGAIN please")) await againGate.wait(signal);
          return fauxAssistantMessage("CHILD_OK");
        }),
      );
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Delegate many");
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      const rows = async () => pillRowsOf(harness, parentConversation);
      const byName = (name: string) =>
        f.storage.listSessions().find((session) => session.name === name)!;
      const finished = async () => (await rows()).filter((row) => row.state === "success").length;

      // The oldest child is still working; nine others finished, newest first under Recent. Every
      // child has a row, so none links the thread.
      await until(
        async () => widgetChrome(await rows()).subtitle === "1 working" && (await finished()) === 9,
        "nine children done",
      );
      expect(drawnHeadings(await rows())).toEqual(["Working", "Recent"]);
      const shown = drawnRows(await rows());
      expect(shown).toHaveLength(10);
      expect(shown[0]).toBe(byName("C0").id);
      expect(JSON.stringify(drawnPage(await rows()))).not.toContain("oppi://thread");
      // A finished row discloses its answer.
      expect(JSON.stringify(drawnPage(await rows()))).toContain("CHILD_OK");

      // An older finished child starts again: it moves to Working, and the count stays whole.
      const recent = shown.slice(1, 4);
      const hidden = names.slice(1).find((name) => !recent.includes(byName(name).id))!;
      const again = byName(hidden);
      // Its row's Done follows its run and its auto-stop comes later, as in the test above: a
      // resume that overtakes the stop finds it still busy, so wait for the stop itself.
      await until(() => f.storage.getSession(again.id)?.status === "stopped", "the child to stop");
      await f.manager.startSession(again.id, f.workspace);
      await f.manager.sendPrompt(again.id, "AGAIN please");
      // Two working, that one among them: a child that ends late can count as working a moment,
      // so wait for the exact first two rows, not just the count: the finish of a late child can
      // otherwise slip between the wait and what it promises and sort before the restarted child
      // (its interrupted run ended earlier than the new one began).
      await until(async () => {
        const now = await rows();
        return (
          widgetChrome(now).subtitle === "2 working" &&
          drawnRows(now).slice(0, 2).join() === [byName("C0").id, again.id].join()
        );
      }, "two working");
      slowGate.open();
      againGate.open();
      await until(async () => !pillShown(await rows()), "all done: the pill goes away");
    },
    MANY_SESSIONS_TIMEOUT_MS,
  );

  it("restarts its watch invocation without scanning the children's answers again", async () => {
    const names = Array.from({ length: 6 }, (_, index) => `D${index}`);
    const againGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            names.map((name) =>
              fauxToolCall("subagent__spawn", { name, task: `CHILD_TASK ${name}` }),
            ),
            { stopReason: "toolUse" },
          );
        if (text.includes("Once more")) await againGate.wait(signal);
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const byName = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name)!;
    const watcher = async () => {
      const id = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      return (await harness.inspect(context)).tasks.find(({ record }) => record.id === id)?.record;
    };
    const carried = async () =>
      Object.values(
        (
          (await watcher())?.state as {
            checkpoint?: { children?: Record<string, { busy: boolean }> };
          }
        )?.checkpoint?.children ?? {},
      );
    await until(
      async () => (await carried()).filter((child) => !child.busy).length === 6,
      "six children done",
    );
    await until(async () => !pillShown(await rows()), "all done: the pill goes away");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const first = (await watcher())?.id;

    const again = byName("D0");
    const answerScans = vi.spyOn(SqliteStorage.prototype, "scanEntries");
    const others = new Set(names.slice(1).map((name) => conversationOf(f.storage, byName(name))));
    // The invocation has run its length: the next pass (the child's run starting) ends it.
    const now = Date.now.bind(Date);
    vi.spyOn(Date, "now").mockImplementation(() => now() + WATCH_INVOCATION_MS);
    await f.manager.startSession(again.id, f.workspace);
    await f.manager.sendPrompt(again.id, "Once more");
    const row = async () => (await rows()).find((r) => r.id === again.id);
    await until(async () => (await row())?.state === "running", "the child working");
    againGate.open();
    await until(async () => !pillShown(await rows()), "the child done again");
    await until(async () => (await watcher())?.id === first, "the same watcher");

    // The new invocation read none of the other children's answers.
    const scanned = answerScans.mock.calls.filter(
      ([query, limit]) => limit === 50 && others.has(query.conversationId as ConversationId),
    );
    expect(scanned).toHaveLength(0);
    // What the watcher derived is in its checkpoint, to start the next invocation from.
    const checkpoint = (await watcher())?.state as {
      checkpoint?: { children?: Record<string, { busy: boolean; answer?: { provider: string } }> };
    };
    expect(Object.keys(checkpoint.checkpoint?.children ?? {})).toHaveLength(6);
    expect(
      Object.values(checkpoint.checkpoint?.children ?? {}).map((c) => c.answer?.provider),
    ).toEqual(Array(6).fill("faux"));
  });

  it("keeps a busy child's start time when its watch invocation restarts mid-run", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK busy", name: "Busy" });
        if (last.role === "toolResult" && last.toolName?.startsWith("subagent__"))
          return fauxAssistantMessage("STARTED");
        // The child: one tool call, so its transcript grows past what the watcher read, then a
        // long answer.
        if (last.role === "toolResult") {
          await childGate.wait(signal);
          return fauxAssistantMessage("BUSY_DONE");
        }
        return toolCall("bash", { command: "echo working" });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const row = async () => (await pillRowsOf(harness, parentConversation))[0];
    await until(async () => (await row())?.state === "running", "a working row");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    // The child's bash call and its result are in its transcript: newer than the watcher's read.
    await until(
      async () =>
        (
          await harness.commit(
            (tx) => tx.scanEntries({ conversationId: childConversation }, 20),
            context,
          )
        ).items.some((entry) => entry.model?.[0]?.role === "toolResult"),
      "the child's tool result",
    );
    const since = (await row())?.since;
    expect(since).toEqual(expect.any(Number));

    // The invocation has run its length: the next pass ends it, and the next invocation starts
    // from the checkpoint while the child still works.
    const widgetId = (await harness.snapshot(Subagents, parentConversation, context))!.widget!;
    const transitions: string[] = [];
    const commits = harness.observeCommits({
      advance: (publication) => {
        for (const change of publication.changes) {
          if (change.type === "task" && change.value.id === widgetId) {
            transitions.push(change.value.state.status);
          }
        }
      },
      end: () => {},
    });
    const scans = vi.spyOn(SqliteStorage.prototype, "scanEntries");
    const headChecks = () =>
      scans.mock.calls.filter(
        ([query, limit]) =>
          (query as { conversationId?: number }).conversationId === childConversation &&
          limit === 1,
      ).length;
    const now = Date.now.bind(Date);
    vi.spyOn(Date, "now").mockImplementation(() => now() + WATCH_INVOCATION_MS);
    try {
      const checksBefore = headChecks();
      await harness.commit(async (tx) => {
        (await tx.doc(Subagents, parentConversation)).calls["noise-end"] = "Busy";
      }, context);
      await until(() => {
        const slept = transitions.indexOf("sleeping");
        return (
          slept >= 0 &&
          transitions.indexOf("running", slept + 1) >= 0 &&
          headChecks() > checksBefore
        );
      }, "the watch invocation to restart and check the child's head");
      // A row that keeps its start writes no pill, so give the watcher a change it must write:
      // that pass comes after the restart's and draws from what it kept.
      await pillPass(harness, parentConversation, "Busy");
      expect(await row()).toMatchObject({ state: "running", since });
    } finally {
      commits.detach();
    }
    childGate.open();
    await until(async () => !pillShown(await pillRowsOf(harness, parentConversation)), "done");
  });

  it("reads a carried child's answer again when it ran and ended between two invocations", async () => {
    const names = ["F0", "F1", "F2"];
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            names.map((name) =>
              fauxToolCall("subagent__spawn", { name, task: `CHILD_TASK ${name}` }),
            ),
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const watcherOf = async (open: Harness = harness) =>
      (await open.snapshot(Subagents, parentConversation, context))?.widget;
    // The checkpoint holds each child's answer and where it was read.
    type Carried = { busy: boolean; answer?: { line?: string } };
    const carriedOf = async (open: Harness, widget: number) =>
      (
        (await open.inspect(context)).tasks.find(({ record }) => record.id === widget)?.record
          .state as { checkpoint?: { children?: Record<string, Carried> } }
      ).checkpoint?.children ?? {};
    await until(async () => {
      const widget = await watcherOf();
      if (widget === undefined) return false;
      const children = Object.values(await carriedOf(harness, widget));
      return children.length === 3 && children.every((child) => !child.busy && child.answer);
    }, "the carried children, all done");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const child = f.storage.listSessions().find((session) => session.name === "F0")!;
    const childConversation = conversationOf(f.storage, child);
    const widget = (await watcherOf())!;

    // A restart whose checkpoint is older than the child: it ran and ended in between (here the
    // checkpoint says the answer said something else, and was read before the child's entries).
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.parent.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const storeId = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const db = new DatabaseSync(durableStoreSqlitePath(f.dir, storeId));
    try {
      db.prepare("UPDATE tasks SET record = json_set(record, ?, 1, ?, 'STALE') WHERE id = ?").run(
        `$.state.checkpoint.children.${childConversation}.head`,
        `$.state.checkpoint.children.${childConversation}.answer.line`,
        widget,
      );
    } finally {
      db.close();
    }
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();

    const reopened = await f.harness();
    const carriedLine = async () =>
      (await carriedOf(reopened, widget))[String(childConversation)]?.answer?.line;
    // The watcher's first pass after the restart reads the child again, as its newest entry is
    // not the one the checkpoint read at, and writes what it read to the checkpoint.
    await until(async () => (await carriedLine()) !== "STALE", "the first pass after the restart");
    expect(await carriedLine()).toBe("CHILD_OK");
    // The same watcher went on from its checkpoint.
    expect(await watcherOf(reopened)).toBe(widget);
  });

  it("does not look again at every pass for the documents of an idle child that has none", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK real", name: "Real" });
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () =>
        (await harness.snapshot(Subagents, parentConversation, context))?.children.Real
          ?.sessionId !== undefined,
      "the child",
    );
    // A child with a Session but no run yet and nothing starting it: it has no `pi.live`.
    const ghost = await harness.commit(async (tx) => {
      const created = await tx.createConversation({ ownership: { kind: "ownerless" } });
      (await tx.doc(Subagents, parentConversation)).children.Ghost = {
        conversationId: created.id,
        sessionId: "ghost-session",
        background: true,
      };
      return created.id;
    }, context);
    const lookups = vi.spyOn(SqliteStorage.prototype, "findDocument");
    const dialogLookups = () =>
      lookups.mock.calls.filter(([address]) => {
        const where = address as { kind?: string; scope?: { conversationId?: number } };
        return where.kind === "oppi.extension-ui" && where.scope?.conversationId === ghost;
      }).length;
    // The watcher has looked for the ghost's documents once.
    await until(() => dialogLookups() >= 1, "both children");
    // Passes the pill makes for other reasons.
    for (let index = 0; index < 6; index += 1) {
      await harness.commit(async (tx) => {
        (await tx.doc(Subagents, parentConversation)).calls[`noise-${index}`] = "Real";
      }, context);
      await new Promise((resolve) => setTimeout(resolve, 40));
    }
    expect(dialogLookups()).toBeLessThanOrEqual(2);
  });

  it("lets its tickers release an uninstalled extension once their invocations ran their length, and keeps following the child", async () => {
    const childGate = gate();
    const againGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK phase", name: "Long" });
        await (text.includes("CHILD_TASK phase") ? childGate : againGate).wait(signal);
        return fauxAssistantMessage("PHASE_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    // Installed before the pill watcher and the child's working-words ticker are reserved, so the
    // snapshots they run with hold it, as they hold the MCP extension of every session alive then.
    const host = await f.owner();
    const probe = ((): WeakRef<object> => {
      const extension = { name: "test.retained-extension" };
      host.runtime.installExtension(extension);
      return new WeakRef(extension);
    })();
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const row = async () => (await rows())[0];
    const watcher = async () => {
      const id = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      return (await harness.inspect(context)).tasks.find(({ record }) => record.id === id)?.record;
    };
    await until(async () => (await row())?.state === "running", "a working row");
    const first = await watcher();
    host.runtime.uninstallExtension({ name: "test.retained-extension" });

    // The invocations have run their length: their next passes (the child's answer, the parent's
    // report turn) end them.
    const now = Date.now.bind(Date);
    vi.spyOn(Date, "now").mockImplementation(() => now() + WATCH_INVOCATION_MS);
    childGate.open();

    // Done, and nothing else is live: the pill goes away.
    await until(async () => !pillShown(await rows()), "the answer's end");
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((t) => t.includes("[session")),
      "the report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await collected(probe)).toBe(true);

    // The same watcher goes on in its next invocation: one task, not a replacement.
    await until(
      async () => (await watcher())?.state.status === "running",
      "the watcher running again",
    );
    expect((await watcher())?.id).toBe(first?.id);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Once more");
    await until(async () => (await row())?.state === "running", "the next run's row");
    againGate.open();
    await until(async () => !pillShown(await rows()), "done again");
  });

  it("writes what a working child does only while its page is on screen, at most every two seconds", async () => {
    let gatePath = "";
    // About ten seconds at 40 tokens a second: several activity intervals.
    const answer = Array.from({ length: 100 }, (_, index) => `progress line ${index + 1}`).join(
      "\n",
    );
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult" && last.toolName === "bash")
          return fauxAssistantMessage(answer);
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK activity", name: "Busy" });
        return toolCall("bash", {
          command: `for i in $(seq 1 400); do [ -f '${gatePath}' ] && break; echo waiting $i; sleep 0.05; done`,
        });
      }),
      { tokensPerSecond: 40 },
    );
    gatePath = join(f.dir, "activity-gate");
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const row = async () => (await rows())[0];
    await until(async () => (await row())?.state === "running", "a working row");
    // The page on screen, as the app's watch opens it: the view the plugin host serves, which
    // shares its module with the watcher (the test's own import is another copy).
    const target = chatTarget(f);
    const served = (await f.manager.pluginViews())!
      .views()
      .find(({ view }) => view.id === subagentsView.id)!.view;
    const open = () => served.watch!({ page: "list", target }, () => undefined, context);
    let close = open();

    // A running tool: its name, the row's second line. Its output streams without a write, as
    // the activity holds.
    const activity = async () => (await row())?.activity;
    await until(async () => (await activity()) === "Running bash", "the running tool");

    // Off screen, with only the pill watching, the answer streams and the row keeps what it said:
    // nothing reads the line.
    close();
    const pill = served.watch!({ page: "list", target, summary: true }, () => undefined, context);
    writeFileSync(gatePath, "");
    await until(async () => {
      const liveSnap = await harness.snapshot(LiveDoc, childConversation, context);
      const content = liveSnap?.generation?.message?.content;
      return Array.isArray(content) && JSON.stringify(content).includes("progress line");
    }, "the streaming answer to begin");

    // Scale virtual time (Date.now + setTimeout together) once bash has exited so the real 2 s
    // activity throttle and multi-interval stream run in ~1 s without loosening the literal 2 s
    // bound below. The throttle measures with Date.now and waits with setTimeout: both must run
    // on the scaled clock, or the interval it keeps and the one asserted below disagree.
    const TIME_SCALE = 15;
    const realNow = Date.now.bind(Date);
    const realSetTimeout = globalThis.setTimeout.bind(globalThis);
    const scaleOrigin = realNow();
    const nowSpy = vi
      .spyOn(Date, "now")
      .mockImplementation(() => scaleOrigin + (realNow() - scaleOrigin) * TIME_SCALE);
    const timeoutSpy = vi.spyOn(globalThis, "setTimeout").mockImplementation(((
      fn: (...args: unknown[]) => void,
      delay?: number,
      ...args: unknown[]
    ) => {
      const scaled =
        typeof delay === "number" && Number.isFinite(delay) && delay > 0
          ? Math.max(1, Math.ceil(delay / TIME_SCALE))
          : delay;
      return realSetTimeout(fn, scaled, ...args);
    }) as typeof setTimeout);

    const widgetWrites: number[] = [];
    let liveChanges = 0;
    let lastWidget: string | undefined;
    let openedAt = 0;
    let unsubscribe: (() => void) | undefined;
    try {
      await new Promise((resolve) => setTimeout(resolve, ACTIVITY_INTERVAL_MS + 1_500));
      expect((await row())?.state).toBe("running");
      expect(await activity()).toBe("Running bash");

      // On screen again: the current line at once, then in writes at least the interval apart.
      // Streamed progress is a deferred commit, stored (and published) later: count it as
      // memory adopts it.
      const live = await harness.observeDoc(
        LiveDoc,
        childConversation,
        { advance: () => (liveChanges += 1), end: () => {} },
        context,
      );
      const commits = harness.observeCommits({
        advance: (publication) => {
          for (const change of publication.changes) {
            if (change.type !== "document" || change.record.key !== undefined) continue;
            if (
              change.conversationId !== parentConversation ||
              change.record.kind !== SubagentPill.definition.kind
            )
              continue;
            const drawn = JSON.stringify(
              change.kind === "change" ? (change.value as { rows?: unknown }).rows : undefined,
            );
            if (drawn !== lastWidget) widgetWrites.push(Date.now());
            lastWidget = drawn;
          }
        },
        end: () => {},
      });
      unsubscribe = (): void => {
        live?.detach();
        commits.detach();
      };
      openedAt = Date.now();
      close = open();
      // A write takes the partial as it is, so the line can be cut mid-word ("progress li").
      const lines = answer.split("\n");
      await until(async () => {
        const shown = await activity();
        return !!shown && shown !== "Running bash" && lines.some((line) => line.startsWith(shown));
      }, "a line of the streaming answer");
      // Done, and nothing else is live: the pill goes away.
      await until(async () => !pillShown(await rows()), "the run's end");
    } finally {
      close();
      pill();
      unsubscribe?.();
      timeoutSpy.mockRestore();
      nowSpy.mockRestore();
    }
    // The answer streamed through many `pi.live` commits, and the row followed in a few writes.
    // A write pass begins at least 2 s after the previous one began (the interval the title
    // names), so however long the stream itself took, that many writes must fit in the time from
    // opening the page to the last write: `floor(elapsed / 2 s) + 1`, with slack for timer
    // jitter. Load can only delay a pass, never add one, so the bound loosens under load instead
    // of failing. The literal, not the plugin's constant: a test reading the same constant would
    // widen its own bound with a shorter throttle and could not see one.
    expect(liveChanges).toBeGreaterThan(10);
    expect(widgetWrites.length).toBeGreaterThanOrEqual(3);
    expect(widgetWrites.length).toBeLessThanOrEqual(
      Math.floor((widgetWrites.at(-1)! - openedAt) / 2_000) + 3,
    );
  }, 30_000);

  it("shows a child stopped before its first answer as done, not working", async () => {
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK quiet", name: "Quiet" });
        await gate().wait(signal);
        return fauxAssistantMessage("NEVER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(() => f.storage.listSessions().length === 2, "the child session");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const rows = async () => pillRowsOf(harness, parentConversation);
    const state = async () => (await rows())[0]?.state;
    await until(async () => (await state()) === "running", "a working row");

    // Stopped: finished, not working and not failed, so nothing is live and the pill goes away.
    await f.manager.sendAbort(child.id);
    await until(async () => !pillShown(await rows()), "the pill gone");
  });

  it("dismisses a failed child through the view's own action, keeps it dismissed as the child runs, and needs you again when it fails again", async () => {
    const busyGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__spawn", {
                name: "Failing",
                task: "CHILD_TASK failing",
              }),
              fauxToolCall("subagent__spawn", { name: "Busy", task: "CHILD_TASK busy" }),
            ],
            { stopReason: "toolUse" },
          );
        // The second child keeps working, so the pill stays while the first is dismissed.
        if (text.includes("CHILD_TASK busy")) {
          await busyGate.wait(signal);
          return fauxAssistantMessage("BUSY_DONE");
        }
        // The failing child: its first run fails, "Carry on" answers, "Fail again" fails again.
        if (text.includes("Carry on")) return fauxAssistantMessage("CARRIED_ON");
        return fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "Bad request: the provider refused the tool schema",
        });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const byName = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name)!;
    const failing = async () => (await rows()).find((row) => row.id === byName("Failing").id);
    await until(async () => (await failing())?.state === "error", "a failed row");
    const child = byName("Failing");
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");

    // The stopped child keeps its error's line on its Session, which the app lists in Your Turn.
    expect(f.storage.getSession(child.id)?.programStatus).toMatchObject({
      state: "error",
      message: "Bad request: the provider refused the tool schema",
    });

    // The owner taps Dismiss: the view's own action, on the state the page was drawn from, with
    // the chat's real target — the path a tap takes.
    const target = chatTarget(f);
    const state: SubagentsState = (await loadSubagents(target.conversation, context))!;
    await subagentsView.actions![DISMISS]!.run(
      { row: child.id, values: { child: child.id } },
      { at: { page: "list", target }, state },
      context,
    );

    // Dismissed on the child's own Session, the one owner: it reads idle, in the list too, and
    // the view's old document is not written.
    expect(f.storage.getSession(child.id)?.programStatus?.state).toBe("idle");
    expect(
      (await harness.snapshot(SubagentDismissals, parentConversation, context))?.dismissed ?? {},
    ).toEqual({});
    // The view's read of the child's Session: the dismissal applied to the watcher's rows.
    const shown = async () => loadSubagents(target.conversation, context);
    const shownRow = async () => (await shown())?.rows.find((row) => row.id === child.id);
    expect(await shownRow()).toMatchObject({
      state: "success",
      dismissed: true,
      activity: "Bad request: the provider refused the tool schema",
    });
    expect((await shownRow())?.since).toBeUndefined();
    expect(drawnHeadings((await shown())?.rows ?? [])).not.toContain("Needs You");

    // The child runs again and answers: the watcher's updates never make it need you.
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Carry on");
    await until(async () => (await failing())?.state === "success", "the child's answer");
    await until(async () => (await shownRow())?.state === "success", "the drawn answer row");
    expect((await shownRow())?.dismissed).toBeUndefined();
    expect(drawnHeadings((await shown())?.rows ?? [])).not.toContain("Needs You");

    // A run that ends after the dismissal fails: Needs You again, with Dismiss back. The child
    // auto-stopped when it answered, so it is started again for the second task.
    await f.manager.startSession(child.id, f.workspace);
    await f.manager.sendPrompt(child.id, "Fail again");
    await until(async () => (await shownRow())?.state === "error", "the failure again");
    const again = (await shown())?.rows ?? [];
    expect(drawnHeadings(again)).toContain("Needs You");
    expect(drawnPage(again).sections[0]?.rows[0]).toMatchObject({
      id: child.id,
      actions: [{ id: DISMISS }],
    });
    expect(drawnPage(again).sections[0]?.rows[0]?.action).toBeUndefined();
    busyGate.open();
  }, 30_000);

  it("keeps a failed child under Needs You with its error until it is dismissed, from anywhere", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK failing", name: "Failing" });
        return fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "Bad request: the provider refused the tool schema",
        });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    await until(async () => (await rows())[0]?.state === "error", "a failed row");
    expect(widgetChrome(await rows()).subtitle).toBe("1 failed");
    expect(drawnHeadings(await rows())).toEqual(["Needs You"]);
    expect((await rows())[0]).toMatchObject({
      activity: "Bad request: the provider refused the tool schema",
      since: expect.any(Number),
    });
    // The child settles and stops by itself; that does not dismiss the failure.
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");
    expect((await rows())[0]?.state).toBe("error");

    // A Dismiss from outside this chat (the list's swipe, `oppi session dismiss`) draws the
    // chat's pill again: its watch follows the children's Sessions.
    const target = chatTarget(f);
    const changed = vi.fn();
    const unwatch = subagentsView.watch!({ page: "list", target, summary: true }, changed, context);
    // The watch reads which Session the chat is before it follows its children: until then, an
    // unchanged status notice for the child, which the manager sends on any status change.
    await vi.waitFor(() => {
      f.manager.emit("program_status_change", f.storage.getSession(child.id));
      expect(changed).toHaveBeenCalled();
    });
    changed.mockClear();
    expect(f.manager.dismissError(child.id)?.changed).toBe(true);
    expect(changed).toHaveBeenCalledOnce();
    const afterDismiss = await loadSubagents(target.conversation, context);
    expect(afterDismiss?.rows).toEqual([
      expect.objectContaining({ id: child.id, state: "success", dismissed: true }),
    ]);
    // A Session that is not one of this chat's children does not draw it.
    changed.mockClear();
    f.manager.emit("program_status_change", f.storage.getSession(f.parent.id));
    expect(changed).not.toHaveBeenCalled();
    unwatch();
    f.manager.emit("program_status_change", f.storage.getSession(child.id));
    expect(changed).not.toHaveBeenCalled();
  });

  it("keeps a failed child under Needs You until the owner stops it", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK failing", name: "Failing" });
        return fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "Bad request: the provider refused the tool schema",
        });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const rows = async () => pillRowsOf(harness, conversationOf(f.storage, f.parent));
    await until(async () => (await rows())[0]?.state === "error", "a failed row");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child to stop");

    // The owner's Stop does: nothing is live, so the pill goes away.
    await f.manager.recordOwnerStop(child.id);
    await until(async () => !pillShown(await rows()), "the failure dismissed");
  });

  it("applies dismissals an earlier version saved in the view's document to the child's Session, once, and keeps one its Session cannot take", async () => {
    const busyGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate many"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__spawn", { name: "Failing", task: "CHILD_TASK x" }),
              fauxToolCall("subagent__spawn", { name: "Old", task: "CHILD_TASK old" }),
              fauxToolCall("subagent__spawn", { name: "Busy", task: "CHILD_TASK busy" }),
            ],
            { stopReason: "toolUse" },
          );
        if (text.includes("CHILD_TASK busy")) {
          await busyGate.wait(signal);
          return fauxAssistantMessage("BUSY_DONE");
        }
        // Not a retryable error (a 429 would be retried first).
        return fauxAssistantMessage("", {
          stopReason: "error",
          errorMessage: "Bad request: model not found",
        });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate many");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rows = async () => pillRowsOf(harness, parentConversation);
    const child = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name)!;
    const failedRow = async (name: string) => {
      await until(
        async () => (await rows()).find((row) => row.id === child(name)?.id)?.state === "error",
        `${name}'s failed row`,
      );
      const row = (await rows()).find((item) => item.id === child(name).id)!;
      await until(() => f.storage.getSession(row.id)?.status === "stopped", `${name} to stop`);
      return row;
    };
    const failed = await failedRow("Failing");
    const old = await failedRow("Old");
    expect(f.storage.getSession(failed.id)?.programStatus?.state).toBe("error");
    // A failure from before Sessions held such errors: its Session reads done.
    const oldSession = f.storage.getSession(old.id)!;
    f.storage.saveSession({
      ...oldSession,
      programStatus: { state: "done", since: oldSession.programStatus!.since },
    });

    // What an earlier version's Dismiss saved: each failure, at its run's end.
    const conversation = await harness.conversation(parentConversation, context);
    await conversation!.commit(async (tx) => {
      const doc = await tx.doc(SubagentDismissals, parentConversation);
      doc.dismissed[failed.id] = failed.finishedAt!;
      doc.dismissed[old.id] = old.finishedAt!;
    }, context);

    const target = chatTarget(f);
    const shown = await loadSubagents(target.conversation, context);
    for (const id of [failed.id, old.id])
      expect(shown?.rows.find((row) => row.id === id)).toMatchObject({
        state: "success",
        dismissed: true,
      });
    // Applied to the child's Session and removed; the one its Session could not take stays, and
    // is still read as a dismissal.
    expect(f.storage.getSession(failed.id)?.programStatus?.state).toBe("idle");
    expect(
      (await harness.snapshot(SubagentDismissals, parentConversation, context))?.dismissed,
    ).toEqual({ [old.id]: old.finishedAt });
    busyGate.open();
  }, 30_000);

  it("keeps a child whose Session was deleted in a reattached pill, in list, and in wait", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn gone"))
          return spawnCall({ task: "CHILD_TASK gone", name: "Gone" });
        if (text.includes("Spawn kept"))
          return spawnCall({ task: "CHILD_TASK kept", name: "Kept" });
        if (text.includes("List them")) return subagentCall("list");
        if (text.includes("Wait for Gone")) return subagentCall("wait", { names: ["Gone"] });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const ask = async (prompt: string, results: number) => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      await until(
        async () => (await toolResults(harness, parentConversation)).length === results,
        prompt,
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      return (await toolResults(harness, parentConversation))[results - 1]!;
    };
    // Every child the watcher follows is in its checkpoint, by conversation.
    const followed = async () => {
      const id = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      const record = (await harness.inspect(context)).tasks.find((task) => task.record.id === id);
      return Object.keys(
        (record?.record.state as { checkpoint?: { children?: Record<string, unknown> } })
          ?.checkpoint?.children ?? {},
      ).sort();
    };
    await ask("Spawn gone", 1);
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const gone = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(gone.id)?.status === "stopped", "the child stopping");
    f.storage.deleteSession(gone.id);

    // A new watcher sees the child for the first time, with no Session behind it.
    const widgetTask = async () =>
      (await harness.snapshot(Subagents, parentConversation, context))?.widget;
    const retired = await widgetTask();
    await harness.abortTask(retired!, context);
    await f.manager.stopSession(f.parent.id);
    await f.manager.startSession(f.parent.id, f.workspace);
    // A watcher, not merely none: an aborted task reads as no watcher for a moment.
    await until(async () => {
      const current = await widgetTask();
      return current !== undefined && current !== retired;
    }, "a new watcher");
    await ask("Spawn kept", 2);
    // Gone's Session is deleted: its conversation id comes from the children list.
    const children = (await harness.snapshot(Subagents, parentConversation, context))!.children;
    const expected = [children.Kept!.conversationId, children.Gone!.conversationId]
      .map(String)
      .sort();
    await until(
      async () => JSON.stringify(await followed()) === JSON.stringify(expected),
      "both children followed",
    );

    const list = await ask("List them", 3);
    expect(list.isError).toBeFalsy();
    expect(list.text).toContain("Gone | idle |");
    expect(list.text).toContain(`session: ${gone.id}`);
    // wait reports the missing Session in Gone's own line instead of failing the call.
    const waited = await ask("Wait for Gone", 4);
    expect(waited.text).toMatch(new RegExp(`^Gone: Session ${gone.id}`));
  });

  it("resumes a running child after a restart because its Session keeps it in resumeIds", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK long", name: "Long" });
        childCalls += 1;
        if (childCalls === 1) {
          // Interrupted by the shutdown: the answer must come from the resumed run.
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("RESUMED_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    const childConversation = conversationOf(f.storage, child);
    await until(
      async () => (await toolResults(await f.harness(), parentConversation)).length === 1,
      "spawn result",
    );

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(child.id);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(restarted.isActive(child.id)).toBe(true);
    const harness = await f.harness();
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("RESUMED_ANSWER"),
        ),
      "the resumed child's report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    // Delivered once on each side despite the rerun.
    expect(childCalls).toBe(2);
    expect(
      (await userTexts(harness, childConversation)).filter((text) => text === "CHILD_TASK long"),
    ).toHaveLength(1);
    expect(requestIds(f.storage, f.dir, child.id, "oppi-spawn:")).toHaveLength(1);
    expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toHaveLength(1);
    expect(
      (await userTexts(harness, parentConversation)).filter((text) =>
        text.includes("finished, no reply needed"),
      ),
    ).toHaveLength(1);
  });

  it("stops a child's current work by name; the child stays usable, and wait returns its answer", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ task: "CHILD_TASK work", name: "Worker" });
        if (text.includes("Stop nobody")) return subagentCall("stop", { name: "Nobody" });
        if (text.includes("Stop it")) return subagentCall("stop", { name: "Worker" });
        if (text.includes("Ask again"))
          return subagentCall("send", { name: "Worker", message: "SECOND_TASK" });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Worker"] });
        if (text.includes("List them")) return subagentCall("list");
        if (text.includes("CHILD_TASK")) {
          await childGate.wait(signal);
          return fauxAssistantMessage("CHILD_DONE");
        }
        if (text.includes("SECOND_TASK")) return fauxAssistantMessage("SECOND_ANSWER");
        return fauxAssistantMessage("OTHER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    let results = 0;
    const call = async (prompt: string): Promise<ToolResult> => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      results += 1;
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
      return (await toolResults(harness, parentConversation))[results - 1]!;
    };
    await call("Spawn it");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    expect(await call("Stop nobody")).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      isError: true,
      text: "No subagent named Nobody.",
    });
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    expect(await call("Stop it")).toMatchObject({
      text: "Stopped Worker.",
      details: { name: "Worker", sessionId: child.id },
    });
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeUndefined();

    // Stopped, not removed: its transcript stays and it takes new work, whose answer comes back.
    expect((await call("Ask again")).text).toMatch(/^Sent to Worker \(steer\)\./);
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // The phone opens each child from the row's ids.
    const ids = { name: "Worker", conversationId: childConversation, sessionId: child.id };
    expect(await call("Wait for it")).toMatchObject({
      text: "Worker: SECOND_ANSWER",
      details: { children: [ids] },
    });
    expect(await userTexts(harness, childConversation)).toEqual(["CHILD_TASK work", "SECOND_TASK"]);
    const listed = await call("List them");
    expect(listed.text).toBe(
      `Worker | idle | agent: none | model: faux/faux-1 | session: ${child.id}`,
    );
    expect(listed.details).toEqual({ children: [ids] });
    // The stopped task has no report; the message after it has one.
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Worker (${child.id}) finished, no reply needed] SECOND_ANSWER`,
    ]);
  });

  it("stops only the caller's own child when another store has the same name and conversation id", async () => {
    const ownerGate = gate();
    const strangerGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Owner spawn"))
          return spawnCall({ task: "OWNER_CHILD work", name: "Worker" });
        if (text.includes("Stranger spawn"))
          return spawnCall({ task: "STRANGER_CHILD work", name: "Worker" });
        if (text.includes("Stranger stop")) return subagentCall("stop", { name: "Worker" });
        if (text.includes("OWNER_CHILD")) {
          await ownerGate.wait(signal);
          return fauxAssistantMessage("OWNER_DONE");
        }
        if (text.includes("STRANGER_CHILD")) {
          await strangerGate.wait(signal);
          return fauxAssistantMessage("STRANGER_DONE");
        }
        return fauxAssistantMessage("OTHER");
      }),
    );
    const stranger = f.session("Stranger");
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.startSession(stranger.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Owner spawn");
    await f.manager.sendPrompt(stranger.id, "Stranger spawn");
    const ownerHarness = await f.harness();
    const strangerHarness = await f.openStore(stranger.id);
    const ownerConversation = conversationOf(f.storage, f.parent);
    const strangerConversation = conversationOf(f.storage, stranger);
    await until(
      async () => (await toolResults(ownerHarness, ownerConversation)).length === 1,
      "owner spawn",
    );
    await until(
      async () => (await toolResults(strangerHarness, strangerConversation)).length === 1,
      "stranger spawn",
    );
    const ownerChild = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === f.parent.id)!;
    const strangerChild = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === stranger.id)!;
    const ownerChildConversation = conversationOf(f.storage, ownerChild);
    const strangerChildConversation = conversationOf(f.storage, strangerChild);
    expect(ownerChildConversation).toBe(strangerChildConversation);
    expect(ownerChild.serverDurable?.storeId).not.toBe(strangerChild.serverDurable?.storeId);

    await until(
      async () =>
        (await ownerHarness.snapshot(LiveDoc, ownerChildConversation, context))?.run !== undefined,
      "owner child running",
    );
    await until(
      async () =>
        (await strangerHarness.snapshot(LiveDoc, strangerChildConversation, context))?.run !==
        undefined,
      "stranger child running",
    );

    await f.manager.sendPrompt(stranger.id, "Stranger stop");
    await until(
      async () => (await toolResults(strangerHarness, strangerConversation)).length === 2,
      "stranger stop",
    );
    expect((await toolResults(strangerHarness, strangerConversation))[1]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "Stopped Worker.",
      details: { sessionId: strangerChild.id },
    });
    expect(
      (await ownerHarness.snapshot(LiveDoc, ownerChildConversation, context))?.run,
    ).toBeDefined();
    expect(
      (await strangerHarness.snapshot(LiveDoc, strangerChildConversation, context))?.run,
    ).toBeUndefined();
  });

  it("records the oppi-send request id when a session messages its child, and reserves the prefix", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ task: "CHILD_TASK quick", name: "Quick" });
        if (text.includes("Message it"))
          return subagentCall("send", { name: "Quick", message: "HELLO_CHILD", followUp: true });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Quick"] });
        return fauxAssistantMessage("CHILD_REPLY");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Message it now");
    await until(async () => (await toolResults(harness, parentConversation)).length === 2, "send");
    const sent = (await toolResults(harness, parentConversation))[1]!;
    expect(sent.text).toMatch(/^Sent to Quick \(followUp\)\./);
    const parentStore = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const sendRequestId = String(sent.details?.requestId);
    const sendPrefix = `oppi-send:${parentStore}:${parentConversation}:`;
    expect(sendRequestId.startsWith(sendPrefix)).toBe(true);
    expect(sendRequestId.slice(sendPrefix.length)).toMatch(/^\d+$/);
    const receipt = await harness.commit(
      (tx) => tx.submissionByRequest(childConversation, sent.details!.requestId as string),
      context,
    );
    expect(receipt?.type).toBe("input");
    expect(requestIds(f.storage, f.dir, child.id, "oppi-send:")).toEqual([sent.details!.requestId]);
    expect(await userTexts(harness, childConversation)).toContain("HELLO_CHILD");
    const childTrace = await readDurableTrace(harness, childConversation, "full");
    expect(childTrace.find((event) => event.text === "HELLO_CHILD")?.origin).toEqual({
      kind: "session",
      sessionId: f.parent.id,
      name: f.parent.name,
      intent: "message",
    });
    // Spawn and send each report their answer.
    await until(async () => (await reports(harness, parentConversation)).length === 2, "reports");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Wait for it please");
    await until(async () => (await toolResults(harness, parentConversation)).length === 3, "wait");
    expect((await toolResults(harness, parentConversation))[2]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "Quick: CHILD_REPLY",
    });

    // Clients cannot occupy the namespace.
    await f.manager.startSession(child.id, f.workspace);
    await expect(
      f.manager.sendPrompt(child.id, "spoof", { clientTurnId: "oppi-send:1" }),
    ).rejects.toThrow("reserved durable requestId namespace");
  });

  it("stores a message another session sent through the CLI as that session's, with the header kept for the model", async () => {
    const f = await fixture(model(async () => fauxAssistantMessage("NOTED")));
    const sender = f.session("Lead");
    await f.manager.startSession(f.parent.id, f.workspace);
    const events = observe(f.manager, f.parent.id);
    const harness = await f.harness();
    const conversation = conversationOf(f.storage, f.parent);
    const send = async (text: string, count: number) => {
      await f.manager.sendPrompt(f.parent.id, text);
      await until(
        () => events.messages.filter((message) => message.type === "agent_end").length === count,
        text,
      );
    };

    // What `oppi session send` and `oppi session create` write from a managed caller.
    const header = `This is a message from session ${sender.id}: `;
    await send(`${header}REPORT_BODY`, 1);
    // A header that names no session this server has is someone's own typing.
    await send("This is a message from session not-a-session: TYPED", 2);

    // The model still reads which session to inspect.
    expect(await userTexts(harness, conversation)).toEqual([
      `${header}REPORT_BODY`,
      "This is a message from session not-a-session: TYPED",
    ]);
    // People see the sender's message, in history and live, without the header.
    const origin = { kind: "session", sessionId: sender.id, name: "Lead", intent: "message" };
    const users = (await readDurableTrace(harness, conversation, "full")).filter(
      (event) => event.type === "user",
    );
    expect(users).toEqual([
      expect.objectContaining({ text: "REPORT_BODY", origin }),
      expect.not.objectContaining({ origin: expect.anything() }),
    ]);
    expect(users[1]?.text).toBe("This is a message from session not-a-session: TYPED");
    expect(
      events.messages.filter(
        (message) => message.type === "message_end" && message.role === "user",
      ),
    ).toEqual([
      expect.objectContaining({ content: "REPORT_BODY", origin }),
      expect.not.objectContaining({ origin: expect.anything() }),
    ]);
    events.unsubscribe();
  });
});

/** A task of `name` that runs until it is aborted, then settles. */
function heldTask(name: string) {
  return defineTask<null, { phase: "hold" }, null>({
    name,
    version: 1,
    initial: () => ({ phase: "hold" }),
    phases: {
      hold: async (_task, runtime) => {
        await new Promise<void>((resolve) => {
          if (runtime.signal.aborted) resolve();
          else runtime.signal.addEventListener("abort", () => resolve(), { once: true });
        });
      },
    },
    abort: (_task, runtime, context) =>
      runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
  });
}

describe("declared waking tasks", () => {
  const WakingKind = "oppi.test-waking";
  const BlockedKind = "oppi.test-waking-blocked";
  const Waking = heldTask(WakingKind);
  const Blocked = heldTask(BlockedKind);

  it("counts a declared kind while live, and not when blocked or ended", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.parent.id, f.workspace);
    const host = await f.owner();
    host.runtime.installExtension(defineExtension({ name: "oppi.test-waking", tasks: [Waking] }));
    declareWakingTask(WakingKind);
    declareWakingTask(BlockedKind);
    const harness = await f.harness();
    const id = conversationOf(f.storage, f.parent);
    const conversation = (await harness.conversation(id, context))!;
    const waking = await conversation.commit(
      (tx) => tx.createTask(Waking, null, { ownership: { kind: "conversation" } }),
      context,
    );
    const blocked = await conversation.commit(
      (tx) => tx.createTask(Blocked, null, { ownership: { kind: "conversation" } }),
      context,
    );
    await until(async () => {
      const states = new Map(
        (await harness.inspect(context)).tasks.map(({ record, state }) => [record.id, state.kind]),
      );
      return states.get(waking) === "running" && states.get(blocked) === "blocked";
    }, "the waking task running and the other blocked");

    const live = (await harness.inspect(context)).tasks.map(({ record }) => record);
    expect(wakingTasks(id, live, null).sort((a, b) => a - b)).toEqual(
      [waking, blocked].sort((a, b) => a - b),
    );
    expect((await host.pendingWakers(id)).sort((a, b) => a - b)).toEqual([waking]);

    await harness.abortTask(waking, context);
    await harness.waitForTask(waking, context);
    await until(
      async () => (await host.pendingWakers(id)).length === 0,
      "the ended waking task to leave",
    );
    await harness.abortTask(blocked, context);
  });

  it("aborts a declared kind on Stop while a background job keeps running", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.parent.id, f.workspace);
    const host = await f.owner();
    const Job = heldTask("oppi.test-waking-job");
    host.runtime.installExtension(
      defineExtension({ name: "oppi.test-waking-jobs", tasks: [Waking, Job] }),
    );
    declareWakingTask(WakingKind);
    const harness = await f.harness();
    const id = conversationOf(f.storage, f.parent);
    const conversation = (await harness.conversation(id, context))!;
    const background = { ownership: { kind: "conversation" }, background: true } as const;
    const waking = await conversation.commit(
      (tx) => tx.createTask(Waking, null, background),
      context,
    );
    const job = await conversation.commit((tx) => tx.createTask(Job, null, background), context);
    await conversation.commit(async (tx) => {
      (await tx.doc(DurableJobs, id)).jobs.push({
        id: "stop-job",
        taskId: job,
        starter: job,
        command: "sleep 60",
        cwd: f.dir,
        status: "running",
        startedAt: Date.now(),
        deadline: Date.now(),
        foregroundOnly: false,
        cancelRequested: false,
        delivered: false,
        receiptId: "stop-job",
        exitCode: null,
        decision: "background",
      });
    }, context);
    await until(async () => {
      const live = new Set((await harness.inspect(context)).tasks.map(({ record }) => record.id));
      return live.has(waking) && live.has(job);
    }, "the waking task and the job task running");
    expect((await host.pendingWakers(id)).sort((a, b) => a - b)).toEqual(
      [waking, job].sort((a, b) => a - b),
    );

    await f.manager.stopSession(f.parent.id);

    await until(
      async () => (await harness.getTask(waking, context))?.state.status === "terminal",
      "Stop to abort the waking task",
    );
    expect((await harness.getTask(job, context))?.state.status).not.toBe("terminal");
    expect(
      (await harness.snapshot(DurableJobs, id, context))?.jobs.map((entry) => entry.id),
    ).toContain("stop-job");
    await harness.abortTask(job, context);
  });

  it("is read by the subagents follower and pill", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.parent.id, f.workspace);
    const host = await f.owner();
    const Other = heldTask("oppi.test-waking-other");
    host.runtime.installExtension(
      defineExtension({ name: "oppi.test-waking-readers", tasks: [Waking, Other] }),
    );
    declareWakingTask(WakingKind);
    const harness = await f.harness();
    const id = conversationOf(f.storage, f.parent);
    const conversation = (await harness.conversation(id, context))!;
    const waking = await conversation.commit(
      (tx) => tx.createTask(Waking, null, { ownership: { kind: "conversation" } }),
      context,
    );
    const other = await conversation.commit(
      (tx) => tx.createTask(Other, null, { ownership: { kind: "conversation" } }),
      context,
    );
    await until(async () => {
      const live = new Set((await harness.inspect(context)).tasks.map(({ record }) => record.id));
      return live.has(waking) && live.has(other);
    }, "both tasks running");

    const read = await harness.commit(
      async (tx) => ({
        wakers: (await wakingTaskRecords(tx, id)).map((task) => task.id),
        pill: await liveTasks(tx, wakingTasks(id, await wakingTaskRecords(tx, id), undefined)),
        state: await childState(tx, id, { started: false, jobs: undefined }),
      }),
      context,
    );
    expect(read.wakers).toEqual([waking]);
    expect(read.pill).toEqual([waking]);
    expect(read.state.busy).toBe(false);
    expect(read.state.seen).toMatch(new RegExp(`^idle:\\d+:${waking}$`));
    await harness.abortTask(waking, context);
    await harness.abortTask(other, context);
  });
});

describe("subagent stop replay", () => {
  it("does not abort again when a crash came after the stop decided to abort", async () => {
    const memos = new Map<string, unknown>();
    let aborts = 0;
    const child = { conversationId: 7 as ConversationId, sessionId: "child", background: true };
    // The tool against a minimal call API whose memos survive a rerun, as the Harness keeps them.
    const api = {
      conversationId: 1 as ConversationId,
      snapshot: async () => ({ children: { Worker: child }, calls: {} }),
      conversation: async () => ({
        abort: async () => {
          aborts += 1;
          // The process dies once the abort has reached the child, before the call returns.
          if (aborts === 1) throw new Error("crash after abort");
        },
      }),
      memo: async (name: string, ...rest: unknown[]) => {
        if (rest.length === 1) return memos.get(name);
        if (!memos.has(name)) memos.set(name, rest[0]);
        return memos.get(name);
      },
    } as unknown as ToolExecutionApi;
    const subagent = toolNamed(createDurableSessions(() => undefined).tools, "subagent__stop");
    const stop = () => subagent.execute({ name: "Worker" }, api, context);

    await expect(stop()).rejects.toThrow("crash after abort");
    // The rerun reports the stop without aborting the child's newer work.
    expect(await stop()).toMatchObject({ details: { name: "Worker", sessionId: "child" } });
    expect(aborts).toBe(1);
  });
});

// Argument shapes models sent subagent in recorded durable sessions, each now the call of its
// action's own tool.
describe("subagent arguments", () => {
  const tools = createDurableSessions(() => undefined).tools;
  const toolOf = (action: string) => toolNamed(tools, `subagent__${action}`);

  it("takes every recorded action and spawn option, and rejects a field the tool does not have", () => {
    for (const { action, ...args } of [
      { action: "list" },
      { action: "stop", name: "worker" },
      { action: "wait", names: ["review", "worker"] },
      { action: "send", name: "review", message: "Re-review please." },
      { action: "send", name: "worker", message: "Note on your baseline.", followUp: true },
      { action: "spawn", name: "pill-review", task: "Review the change." },
      {
        action: "spawn",
        name: "review",
        task: "Review commit 50706be54.",
        model: "anthropic/claude-opus-5-5",
        thinking: "high",
        readOnly: true,
        wait: true,
      },
      {
        action: "spawn",
        name: "worker",
        task: "Implement slice 1.",
        agent: "Worker",
        worktree: "new",
        tools: ["read", "bash", "edit", "write"],
        excludeTools: ["subagent"],
      },
      { action: "spawn", name: "reviewer", task: "Review.", worktree: "wt_night-experience-2" },
      { action: "spawn", name: "remote", task: "Fix.", workspace: "kiwi", worktree: "new" },
      { action: "spawn", name: "ios", task: "Build.", worktree: { branch: "subagent/ios" } },
      {
        action: "spawn",
        name: "ios",
        task: "Build.",
        worktree: { branch: "subagent/ios", base: "subagent/core" },
      },
      {
        action: "spawn",
        name: "triage",
        task: "Triage tonight's run.",
        agent: "Night Shift Triage",
        allowNestedDelegation: true,
      },
    ])
      expect(toolArguments(toolOf(action), args)).toEqual(args);
    expect(() => toolArguments(toolOf("spawn"), { name: "w", task: "t", timeout: 600 })).toThrow(
      "timeout: unknown field",
    );
    expect(() =>
      toolArguments(toolOf("spawn"), {
        name: "w",
        task: "t",
        worktree: { branch: "b", path: "/tmp/b" },
      }),
    ).toThrow("worktree.path: unknown field");
  });
});
