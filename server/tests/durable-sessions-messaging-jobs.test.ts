import { existsSync, writeFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { SettingsManager } from "@earendil-works/pi-coding-agent";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import {
  AgentDoc,
  InboxDoc,
  LiveDoc,
  type ConversationId,
  type TaskId,
} from "@earendil-works/pi-durable";
import {
  SUBAGENT_WIDGET_TASK,
  SubagentPill,
  Subagents,
  ensureSubagentWidget,
} from "../plugins/subagents/contract.js";
import { rowDetail, widgetChrome } from "../plugins/subagents/subagents.js";
import { DurableJobs } from "../plugins/background-jobs/contract.js";
import { OppiAgentDoc } from "../src/durable-agent-doc.js";
import { DurableRuntime } from "../src/durable-harness.js";
import { durableStoreDir, durableStoreSqlitePath } from "../src/durable-store.js";
import { BasePromptDoc, ProjectContextDoc } from "../plugins/project-context/contract.js";
import { SessionManager } from "../src/sessions.js";
import { durableStoreId } from "../src/session-runtime-capabilities.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { readDurableTrace } from "../src/durable-history.js";
import { Storage } from "../src/storage.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import type { Session } from "../src/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import {
  conversationOf,
  drawnPage,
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
  subagentSlot,
  textOf,
  toolCall,
  toolResults,
  until,
  userTexts,
  type Fixture,
  type ToolResult,
} from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

describe("durable-native threads: messaging, jobs, and agents", () => {
  it("steers a busy child or queues after its answer, and reports both answers once it settles", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Busy", task: "BUSY_TASK" });
        if (text.includes("Steer it"))
          return subagentCall("send", { name: "Busy", message: "STEER_MSG" });
        if (text.includes("Queue it"))
          return subagentCall("send", { name: "Busy", message: "QUEUE_MSG", followUp: true });
        // The task's run calls a tool, so the steer joins that run after it.
        if (text.includes("BUSY_TASK")) {
          await childGate.wait(signal);
          return toolCall("read", { path: "BUSY_FILE" });
        }
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    for (const [prompt, results] of [
      ["Spawn it", 1],
      ["Steer it", 2],
      ["Queue it", 3],
    ] as const) {
      await f.manager.sendPrompt(f.parent.id, prompt);
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
    }
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    // Each send's reporter delivers it after the call returns.
    const inbox = async () =>
      (await harness.snapshot(InboxDoc, childConversation, context))?.items.map((item) => [
        item.mode,
        item.mode === "write" ? undefined : item.content,
      ]);
    await until(async () => (await inbox())?.length === 2, "both messages queued");
    expect(await inbox()).toEqual([
      ["steer", "STEER_MSG"],
      ["followUp", "QUEUE_MSG"],
    ]);

    childGate.open();
    await until(async () => (await reports(harness, parentConversation)).length > 0, "the report");
    await until(
      async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
      "the parent's reporters to end",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await userTexts(harness, childConversation)).toEqual([
      "BUSY_TASK",
      "STEER_MSG",
      "QUEUE_MSG",
    ]);
    // The task and the steer end in one answer; the queued message's run starts as it ends, so
    // the child settles after that one: one report carries both, each once.
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Busy (${child.id}) finished, no reply needed; 2 answers, oldest first] ` +
        "ANSWER STEER_MSG\n\n---\n\nANSWER QUEUE_MSG",
    ]);
  });

  it("reports the answer to a message sent to an idle background child as a follow-up", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Idle", task: "IDLE_TASK" });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Idle", message: "IDLE_QUESTION" });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (count: number, what: string) => {
      await until(async () => (await reports(harness, parentConversation)).length === count, what);
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await settle(1, "the spawn's report");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    await f.manager.sendPrompt(f.parent.id, "Ask it");
    await settle(2, "the send's report");

    const header = `[session Idle (${child.id}) finished, no reply needed] `;
    expect(await reports(harness, parentConversation)).toEqual([
      `${header}ANSWER IDLE_TASK`,
      `${header}ANSWER IDLE_QUESTION`,
    ]);
    const childTrace = await readDurableTrace(harness, childConversation, "full");
    expect(childTrace.find((event) => event.text === "IDLE_QUESTION")?.origin).toMatchObject({
      sessionId: f.parent.id,
      intent: "message",
    });
    const parentTrace = await readDurableTrace(harness, parentConversation, "full");
    expect(parentTrace.filter((event) => event.origin).map((event) => event.text)).toEqual([
      "ANSWER IDLE_TASK",
      "ANSWER IDLE_QUESTION",
    ]);
  });

  it("stops a child once it answers; a restart leaves it stopped, and send and wait still reach it", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Idle", task: "IDLE_TASK" });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Idle", message: "LATER_QUESTION" });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Idle"] });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (count: number, what: string) => {
      const harness = await f.harness();
      await until(async () => (await reports(harness, parentConversation)).length === count, what);
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await settle(1, "the spawn's report");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    // One settle with nothing pending stops it. Of its conversation only the working-words
    // ticker is left, which the store fence may abort and the next attach starts again; no job
    // or reporter whose loss would drop an answer.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child stopping");
    expect(f.manager.isActive(child.id)).toBe(false);
    expect(f.storage.getSession(child.id)?.launch?.autoStop).toBe(true);
    expect(await (await f.owner()).pendingWakers(childConversation)).toEqual([]);
    const childTasks = (await (await f.harness()).inspect(context)).tasks.filter(
      ({ record }) => record.conversationId === childConversation,
    );
    expect(childTasks.map(({ record }) => record.kind)).toEqual(["oppi.working-words"]);

    // A restart resumes the parent, not the stopped child.
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.parent.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    expect(restarted.isActive(f.parent.id)).toBe(true);
    expect(restarted.isActive(child.id)).toBe(false);
    expect(f.storage.getSession(child.id)?.status).toBe("stopped");

    // send attaches it again; its answer comes back once, and it stops again.
    await restarted.sendPrompt(f.parent.id, "Ask it");
    await settle(2, "the send's report");
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "stopping again");
    const header = `[session Idle (${child.id}) finished, no reply needed] `;
    expect(await reports(await f.harness(), parentConversation)).toEqual([
      `${header}ANSWER IDLE_TASK`,
      `${header}ANSWER LATER_QUESTION`,
    ]);
    expect(await userTexts(await f.harness(), childConversation)).toEqual([
      "IDLE_TASK",
      "LATER_QUESTION",
    ]);

    // wait on the stopped child returns its latest answer.
    await restarted.sendPrompt(f.parent.id, "Wait for it");
    const harness = await f.harness();
    await until(
      async () =>
        (await toolResults(harness, parentConversation)).some(
          (result) => result.text === "Idle: ANSWER LATER_QUESTION",
        ),
      "the wait",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await reports(harness, parentConversation)).toHaveLength(2);
  });

  it("tells the parent when a stopped child cannot start for its message", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Idle", task: "IDLE_TASK" });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Idle", message: "LOST_QUESTION" });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "the child stopping");

    // Its sandbox VM, say, does not boot any more.
    const start = f.manager.startSession.bind(f.manager);
    vi.spyOn(f.manager, "startSession").mockImplementation((sessionId, workspace) =>
      sessionId === child.id
        ? Promise.reject(new Error("VM did not boot"))
        : start(sessionId, workspace),
    );
    await f.manager.sendPrompt(f.parent.id, "Ask it");

    const failure = `[session Idle (${child.id}) failed: could not start: VM did not boot]`;
    await until(
      async () => (await userTexts(harness, parentConversation)).includes(failure),
      "the failure report",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    expect(
      (await userTexts(harness, parentConversation)).filter((text) => text === failure),
    ).toHaveLength(1);
    expect(await userTexts(harness, conversationOf(f.storage, child))).toEqual(["IDLE_TASK"]);
    expect(f.manager.isActive(child.id)).toBe(false);
  });

  it("returns the answer to a send from a wait right after it, not the previous answer", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ name: "Quick", task: "FIRST_TASK" });
        // Send, then wait, in one answer.
        if (text.includes("Ask and wait"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__send", { name: "Quick", message: "SECOND_Q" }),
              fauxToolCall("subagent__wait", { names: ["Quick"] }),
            ],
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // The child stopped after its answer; the send and the wait reach it all the same.
    const quick = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(() => f.storage.getSession(quick.id)?.status === "stopped", "the child stopping");

    await f.manager.sendPrompt(f.parent.id, "Ask and wait");
    await until(async () => (await toolResults(harness, parentConversation)).length === 3, "wait");
    expect((await toolResults(harness, parentConversation))[2]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "Quick: ANSWER SECOND_Q",
    });
    // Once everything settled, the parent read the answer once, as the wait result: the send's
    // reporter posted no report of it.
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await until(
      async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
      "the reporters to end",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Quick (${child.id}) finished, no reply needed] ANSWER FIRST_TASK`,
    ]);
    expect(
      (await toolResults(harness, parentConversation)).filter((result) =>
        result.text.includes("ANSWER SECOND_Q"),
      ),
    ).toHaveLength(1);
    expect(
      (await userTexts(harness, conversationOf(f.storage, child))).filter(
        (text) => text === "SECOND_Q",
      ),
    ).toEqual(["SECOND_Q"]);
  });

  it("returns the answer to a send from a wait started beside it in one script", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn"))
          return toolCall("codemode", {
            code: 'return await tools.subagent__spawn({ name: "Quick", task: "FIRST_TASK" });',
          });
        if (text.includes("Ask and wait"))
          return toolCall("codemode", {
            code:
              "const [, waited] = await Promise.all([" +
              'tools.subagent__send({ name: "Quick", message: "SECOND_Q" }), ' +
              'tools.subagent__wait({ names: ["Quick"] })]);\nreturn waited;',
          });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
      { settings: { defaultTools: ["read", "bash", "edit", "write", "codemode"] } },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "report");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Ask and wait");
    await until(async () => (await toolResults(harness, parentConversation)).length === 2, "wait");
    const [, script] = await toolResults(harness, parentConversation);
    expect(script).toMatchObject({ toolName: "codemode", isError: false });
    expect(script!.text).toContain("Quick: ANSWER SECOND_Q");
    expect(script!.text).not.toContain("ANSWER FIRST_TASK");
  });

  it("holds no script VM while two waits of one script follow a working child", async () => {
    let finish!: () => void;
    const working = new Promise<void>((resolve) => {
      finish = resolve;
    });
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate"))
          return toolCall("codemode", {
            code:
              'await tools.subagent__spawn({ name: "Slow", task: "SLOW_TASK" });\n' +
              'const wait = () => tools.subagent__wait({ names: ["Slow"] });\n' +
              'return (await Promise.all([wait(), wait()])).join(" + ");',
          });
        await working;
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
      { settings: { defaultTools: ["read", "bash", "edit", "write", "codemode"] } },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Delegate");
    try {
      // `waiting`: the script parked, which it does only once every call it waits on has.
      await until(
        async () =>
          (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.some(
            (slot) => slot.name === "codemode" && slot.status === "waiting",
          ) === true,
        "the script parking",
      );
    } finally {
      finish();
    }
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "wait");
    const [script] = await toolResults(harness, parentConversation);
    expect(script).toMatchObject({ toolName: "codemode", isError: false });
    expect(script!.text).toContain("Slow: ANSWER SLOW_TASK + Slow: ANSWER SLOW_TASK");
  });

  it("does not send again what a foreground spawn of a server before returned", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn it"))
          return spawnCall({ name: "Fg", task: "FG_TASK", wait: true });
        if (text.includes("Ask it"))
          return subagentCall("send", { name: "Fg", message: "LATER_QUESTION" });
        if (text.includes("Wait for it")) return subagentCall("wait", { names: ["Fg"] });
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (what: string, done: () => Promise<boolean>) => {
      await until(done, what);
      await until(
        async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
        `${what}: the reporters to end`,
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    // A server before recorded nothing of what a foreground spawn returned.
    const asBefore = () =>
      harness.commit(async (tx) => {
        delete (await tx.doc(Subagents, parentConversation)).children.Fg!.reported;
      }, context);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await settle("the spawn", async () =>
      (await toolResults(harness, parentConversation)).some(
        (result) => result.text === "ANSWER FG_TASK",
      ),
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await asBefore();

    await f.manager.sendPrompt(f.parent.id, "Ask it");
    await settle(
      "the send's report",
      async () => (await reports(harness, parentConversation)).length > 0,
    );
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Fg (${child.id}) finished, no reply needed] ANSWER LATER_QUESTION`,
    ]);

    await asBefore();
    await f.manager.sendPrompt(f.parent.id, "Wait for it");
    await settle("the wait", async () =>
      (await toolResults(harness, parentConversation)).some((result) =>
        result.text.startsWith("Fg: "),
      ),
    );
    expect(
      (await toolResults(harness, parentConversation)).map((result) => result.text).at(-1),
    ).toBe("Fg: ANSWER LATER_QUESTION");
  });

  it("keeps an answer of a multi-child wait that is aborted while another child works", async () => {
    const held = gate();
    let bStarted!: () => void;
    const bStarting = new Promise<void>((resolve) => (bStarted = resolve));
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn A")) return spawnCall({ name: "A", task: "A_TASK" });
        if (text.includes("Spawn B")) return spawnCall({ name: "B", task: "B_TASK" });
        if (text.includes("Ask both"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__send", { name: "A", message: "QA" }),
              fauxToolCall("subagent__send", { name: "B", message: "QB" }),
              fauxToolCall("subagent__wait", { names: ["A", "B"] }),
            ],
            { stopReason: "toolUse" },
          );
        if (text === "QB") {
          bStarted();
          await held.wait(signal);
        }
        return fauxAssistantMessage(`ANSWER ${text}`);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const settle = async (count: number) => {
      await until(
        async () => (await reports(harness, parentConversation)).length === count,
        "report",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    };
    await f.manager.sendPrompt(f.parent.id, "Spawn A");
    await settle(1);
    await f.manager.sendPrompt(f.parent.id, "Spawn B");
    await settle(2);
    const childA = f.storage.listSessions().find((session) => session.name === "A")!;

    await f.manager.sendPrompt(f.parent.id, "Ask both");
    await bStarting;
    // A answered QA and its report reached the parent's queue (the parent is busy in the round),
    // after the report of its task.
    const reportOfA = `oppi-report:${conversationOf(f.storage, childA)}:`;
    await until(
      () => requestIds(f.storage, f.dir, f.parent.id, reportOfA).length === 2,
      "A's report",
    );
    // Once the pill's watcher has read A's answer and woken the wait call for it, the call is
    // still parked on B.
    const waitTask = (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.[2]
      ?.taskId;
    const conversationOfB = conversationOf(
      f.storage,
      f.storage.listSessions().find((session) => session.name === "B")!,
    );
    await until(async () => {
      const followers =
        (await harness.snapshot(Subagents, parentConversation, context))?.followers ?? {};
      const under = (child: ConversationId) =>
        followers[String(child)]?.some((entry) => entry.task === waitTask) ?? false;
      return under(conversationOfB) && !under(conversationOf(f.storage, childA));
    }, "the wait call parked on B alone");
    // Abort the wait call alone, while B still works; the parent's run goes on.
    const waitCall = (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.[2];
    expect(waitCall?.status).not.toBe("done");
    await harness.abortTask(waitCall!.taskId!, context);
    held.open();

    // The aborted wait returned no answer, so A's answer still reaches the parent, once.
    await settle(4);
    const childB = f.storage.listSessions().find((session) => session.name === "B")!;
    const header = (name: string, id: string) =>
      `[session ${name} (${id}) finished, no reply needed] `;
    expect((await reports(harness, parentConversation)).toSorted()).toEqual(
      [
        `${header("A", childA.id)}ANSWER A_TASK`,
        `${header("A", childA.id)}ANSWER QA`,
        `${header("B", childB.id)}ANSWER B_TASK`,
        `${header("B", childB.id)}ANSWER QB`,
      ].toSorted(),
    );
  });

  it("holds wait on a child idle while its own subagent works, and ends that wait with the parent's Stop", async () => {
    const held = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session Grand")) return fauxAssistantMessage("LEAD_DONE");
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("LEAD_WAITING");
        if (text.includes("Delegate lead"))
          return spawnCall({ name: "Lead", task: "LEAD_TASK", allowNestedDelegation: true });
        if (text.includes("Wait for Lead")) return subagentCall("wait", { names: ["Lead"] });
        if (text.includes("LEAD_TASK")) return spawnCall({ name: "Grand", task: "GRAND_TASK" });
        if (text.includes("GRAND_TASK")) {
          await held.wait(signal);
          return fauxAssistantMessage("GRAND_DONE");
        }
        return fauxAssistantMessage("OTHER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Delegate lead");
    await until(
      () => f.storage.listSessions().some((session) => session.name === "Grand"),
      "Grand's session",
    );
    const lead = f.storage.listSessions().find((session) => session.name === "Lead")!;
    const leadConversation = conversationOf(f.storage, lead);
    // Lead answered and is idle; its only pending waker is its reporter of Grand, still working.
    await until(
      async () =>
        (await harness.snapshot(LiveDoc, leadConversation, context))?.run === undefined &&
        (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
      "Lead and the parent idle",
    );
    expect(await (await f.owner()).pendingWakers(leadConversation)).toHaveLength(1);
    // Grand ends on its own, so Lead's answer meanwhile is interim and held.
    expect(await reports(harness, parentConversation)).toEqual([]);

    await f.manager.sendPrompt(f.parent.id, "Wait for Lead");
    const slot = async () =>
      (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.find((candidate) =>
        candidate.name.startsWith("subagent__"),
      );
    // Parked until Lead changes, with no process.
    await until(async () => (await slot())?.status === "sleeping", "the wait call parked");
    await pillPass(harness, parentConversation, "Lead", [
      { task: (await slot())!.taskId!, child: leadConversation },
    ]);
    expect((await slot())?.status).toBe("sleeping");
    expect(await toolResults(harness, parentConversation)).toHaveLength(1);
    // Deciding that Lead waits on its own subagent wrote nothing for jobs it never started.
    expect(await harness.snapshot(DurableJobs, leadConversation, context)).toBeUndefined();

    await f.manager.sendAbort(f.parent.id);
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // The parent is idle while Grand still works; the aborted wait returned no answer of Lead.
    expect(await (await f.owner()).pendingWakers(leadConversation)).toHaveLength(1);
    expect(
      (await toolResults(harness, parentConversation)).filter((result) =>
        result.text.includes("LEAD_"),
      ),
    ).toEqual([]);

    // Grand's answer wakes Lead, whose answers then reach the parent as its one report.
    held.open();
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "Lead's report after Grand",
    );
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Lead (${lead.id}) finished, no reply needed; 2 answers, oldest first] ` +
        "LEAD_WAITING\n\n---\n\nLEAD_DONE",
    ]);
  });

  describe("a child that answers while its background job runs", () => {
    /**
     * Builder's model: on its task it starts `command()` as a job (with `start`'s extra
     * arguments), ends that turn (once `turn` resolves), then answers on its receipt (`receipt`).
     * The parent calls `wait` once `beforeWait` resolves.
     */
    const jobModel = (
      command: () => string,
      turn?: Promise<void>,
      start: Record<string, unknown> = {},
      receipt = () => fauxAssistantMessage("BUILD_DONE"),
      beforeWait?: Promise<void>,
    ) =>
      model(async ({ last, text }) => {
        if (text.includes("DIRECT_QUESTION")) return fauxAssistantMessage("DIRECT_ANSWER");
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (text.includes("Break Builder"))
          return subagentCall("send", { name: "Builder", message: "FAIL_ME" });
        if (last.role === "user" && text.includes("FAIL_ME"))
          return fauxAssistantMessage("", { stopReason: "error", errorMessage: "provider down" });
        if (last.role === "toolResult" && last.toolName?.startsWith("background_job__")) {
          await turn;
          return fauxAssistantMessage("WAITING_ON_JOB");
        }
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate")) return spawnCall({ name: "Builder", task: "BUILD_TASK" });
        if (text.includes("Build in the foreground"))
          return spawnCall({ name: "Builder", task: "BUILD_TASK", wait: true });
        if (text.includes("Wait for Builder")) {
          await beforeWait;
          return subagentCall("wait", { names: ["Builder"] });
        }
        if (text.includes("List them")) return subagentCall("list");
        if (text.includes("BUILD_TASK"))
          return toolCall("background_job__start", { command: command(), ...start });
        // The job's receipt, finished or interrupted.
        if (text.includes("Background job bash-1")) return receipt();
        return fauxAssistantMessage("OTHER");
      });
    /** A job command that runs until the gate file exists. */
    const gated = (gatePath: string) =>
      `for i in $(seq 1 400); do [ -f '${gatePath}' ] && break; sleep 0.05; done; echo JOB_OUTPUT`;

    async function jobFixture() {
      let command = "";
      const f = await fixture(jobModel(() => command));
      const gatePath = join(f.dir, "job-gate");
      command = gated(gatePath);
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Delegate the build");
      const parentConversation = conversationOf(f.storage, f.parent);
      const harness = await f.harness();
      await until(
        async () => (await reports(harness, parentConversation)).length === 1,
        "the first report",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      return { f, child, parentConversation, open: () => writeFileSync(gatePath, "") };
    }

    /** Waits for both reports and for the parent to let go of the child, then checks them. */
    async function expectTwoReports(
      f: Fixture,
      child: Session,
      parentConversation: ConversationId,
    ): Promise<void> {
      const harness = await f.harness();
      await until(
        async () => (await reports(harness, parentConversation)).length >= 2,
        "the report after the job",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      // Nothing of the child holds the parent awake any more.
      await until(
        async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
        "the parent's reporter to end",
      );
      const header = `[session Builder (${child.id}) finished, no reply needed] `;
      expect(await reports(harness, parentConversation)).toEqual([
        `${header}WAITING_ON_JOB`,
        `${header}BUILD_DONE`,
      ]);
      expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toHaveLength(2);
    }

    it("reports its answer after the job's receipt turn, once, and stops only after that turn", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      // The parent's reporter waits on the child's job, so the parent's idle timeout holds.
      expect(await (await f.owner()).hasPendingWake(parentConversation)).toBe(true);
      // The child settled with its job running: it stays attached for the receipt. Decide again
      // as a settle does, and watch that decision end at its wake check.
      const internals = f.manager as unknown as {
        active: Map<string, { sdkBackend: { hasPendingWake(): Promise<boolean> } }>;
        lifecycleCoordinator: { handleSessionSettled(key: string): void };
        autoStopSession(sessionId: string, guard: unknown): Promise<boolean>;
      };
      expect(f.manager.isActive(child.id)).toBe(true);
      // `oppi session wait` reads this through the events snapshot: the child is not settled.
      expect(await f.manager.awaitsNextTurn(child.id)).toBe(true);
      const wake = vi.spyOn(internals.active.get(child.id)!.sdkBackend, "hasPendingWake");
      const autoStop = vi.spyOn(internals, "autoStopSession");
      internals.lifecycleCoordinator.handleSessionSettled(child.id);
      expect(wake).toHaveBeenCalledOnce();
      // The decision awaited this promise first, so it has returned once the test sees it.
      expect(await wake.mock.results[0]!.value).toBe(true);
      expect(autoStop).not.toHaveBeenCalled();
      expect(f.manager.isActive(child.id)).toBe(true);
      expect(f.storage.getSession(child.id)?.status).toBe("ready");
      autoStop.mockRestore();

      open();
      await expectTwoReports(f, child, parentConversation);
      await until(
        () => f.storage.getSession(child.id)?.status === "stopped",
        "the child stopping after its receipt turn",
      );
      expect(f.manager.isActive(child.id)).toBe(false);
    });

    /**
     * `text` is `answer` and then a note that names the job still running, which it still is.
     */
    const expectAnswerNamingRunningJob = async (
      f: Fixture,
      child: Session,
      text: string,
      answer: string,
    ) => {
      expect(text.startsWith(`${answer}\n\n`)).toBe(true);
      expect(text.slice(answer.length)).toContain("bash-1");
      const harness = await f.harness();
      expect(
        (await harness.snapshot(DurableJobs, conversationOf(f.storage, child), context))?.jobs,
      ).toMatchObject([{ id: "bash-1", status: "running" }]);
    };

    it("returns the child's answer from wait with a note while only its job runs, and the job's end still wakes it", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      const harness = await f.harness();
      const childConversation = conversationOf(f.storage, child);
      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the wait result",
      );
      const waited = (await toolResults(harness, parentConversation))[1]!;
      expect(waited.toolName).toMatch(/^subagent__/);
      expect(waited.isError).toBeFalsy();
      await expectAnswerNamingRunningJob(f, child, waited.text, "Builder: WAITING_ON_JOB");
      // The child still waits on its job.
      expect(await (await f.owner()).pendingWakers(childConversation)).toHaveLength(1);

      // Its end wakes the child, whose answer arrives as a report.
      open();
      await expectTwoReports(f, child, parentConversation);
    });

    it("holds wait while the child is busy in a turn, even with its job running, and returns once it ends that turn", async () => {
      let command = "";
      const turn = gate();
      const f = await fixture(jobModel(() => command, turn.wait()));
      const gatePath = join(f.dir, "job-gate");
      command = gated(gatePath);
      await f.manager.startSession(f.parent.id, f.workspace);
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      await f.manager.sendPrompt(f.parent.id, "Delegate the build");
      await until(() => f.storage.listSessions().length === 2, "the child session");
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      const childConversation = conversationOf(f.storage, child);
      // The child started its job and is still in that turn.
      await until(
        async () =>
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs[0]?.status ===
          "running",
        "the child's job",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      const slot = async () =>
        (await harness.snapshot(LiveDoc, parentConversation, context))?.tools?.find((candidate) =>
          candidate.name.startsWith("subagent__"),
        );
      await until(async () => (await slot())?.status === "sleeping", "the wait call parked");
      await pillPass(harness, parentConversation, "Builder", [
        { task: (await slot())!.taskId!, child: childConversation },
      ]);
      expect((await slot())?.status).toBe("sleeping");
      expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
      expect(await toolResults(harness, parentConversation)).toHaveLength(1);

      turn.open();
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the wait result",
      );
      await expectAnswerNamingRunningJob(
        f,
        child,
        (await toolResults(harness, parentConversation))[1]!.text,
        "Builder: WAITING_ON_JOB",
      );

      // wait took that answer, so only the answer after the job's receipt is reported.
      writeFileSync(gatePath, "");
      await until(
        async () => (await reports(harness, parentConversation)).length === 1,
        "the report after the job",
      );
      expect(await reports(harness, parentConversation)).toEqual([
        `[session Builder (${child.id}) finished, no reply needed] BUILD_DONE`,
      ]);
    });

    it("returns the child's answer from spawn with wait with a note while only its job runs; a later wait returns its answer after the job", async () => {
      let command = "";
      const f = await fixture(jobModel(() => command));
      const gatePath = join(f.dir, "job-gate");
      command = gated(gatePath);
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Build in the foreground");
      const harness = await f.harness();
      const parentConversation = conversationOf(f.storage, f.parent);
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 1,
        "the spawn result",
      );
      const spawned = (await toolResults(harness, parentConversation))[0]!;
      expect(spawned.toolName).toMatch(/^subagent__/);
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      await expectAnswerNamingRunningJob(f, child, spawned.text, "WAITING_ON_JOB");
      const childConversation = conversationOf(f.storage, child);
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

      writeFileSync(gatePath, "");
      await until(
        async () =>
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs[0]?.status !==
          "running",
        "the job's end",
      );
      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the wait result",
      );
      expect((await toolResults(harness, parentConversation))[1]).toMatchObject({
        toolName: expect.stringMatching(/^subagent__/),
        text: "Builder: BUILD_DONE",
      });
    });

    it("shows the child as working in its pill and list while its job runs, and done after", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      const harness = await f.harness();
      const rows = async () => pillRowsOf(harness, parentConversation);
      const row = async () => (await rows())[0];

      // It says which job it waits on.
      await until(
        async () => String((await row())?.activity).startsWith("Waiting on a background job: "),
        "the waiting row",
      );
      expect(await row()).toMatchObject({ state: "running" });
      expect(rowDetail((await row())!)).toBe("faux-1");
      expect(widgetChrome(await rows()).subtitle).toBe("1 working");
      await f.manager.sendPrompt(f.parent.id, "List them");
      await until(
        async () => (await toolResults(harness, parentConversation)).length === 2,
        "the list result",
      );
      expect((await toolResults(harness, parentConversation))[1]?.text).toContain(
        "Builder | waiting on background work |",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

      open();
      await until(async () => !pillShown(await rows()), "done: the pill goes away");
      await expectTwoReports(f, child, parentConversation);
    });

    it("shows the child as working in a pill whose watcher starts while the parent has no execution env", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      const harness = await f.harness();
      const rows = async () => pillRowsOf(harness, parentConversation);
      const row = async () => (await rows())[0];
      const waiting = async () => String((await row())?.activity).startsWith("Waiting on");
      await until(waiting, "the waiting row");
      // A sandbox parent with no VM attached: the server refuses to build its env. The pill's
      // rows are cleared so the new watcher's first pass is what it shows.
      const setRuntime = (kind: "host" | "sandbox") =>
        harness.commit(async (tx) => {
          (await tx.doc(DurableRuntime, parentConversation)).kind = kind;
        }, context);
      await setRuntime("sandbox");
      const retired = (await harness.snapshot(Subagents, parentConversation, context))?.widget;
      await harness.abortTask(retired!, context);
      await harness.waitForTask(retired!, context);
      const host = await f.owner();
      await harness.commit(async (tx) => {
        (await tx.doc(SubagentPill, parentConversation)).rows = [];
        await ensureSubagentWidget(
          tx,
          parentConversation,
          host.runtime.installedTask(SUBAGENT_WIDGET_TASK),
        );
      }, context);

      await until(async () => (await row()) !== undefined, "the new watcher's row");
      expect(await row()).toMatchObject({ state: "running" });
      expect(await waiting()).toBe(true);

      // The parent's follower needs its env again after the job.
      await setRuntime("host");
      open();
      await until(async () => !pillShown(await rows()), "done: the pill goes away");
      await expectTwoReports(f, child, parentConversation);
    });

    it("reports its answer once when a restart interrupts the job its parked follower waits on", async () => {
      const { f, child, parentConversation } = await jobFixture();
      // The parent's reporter follows the child with no process while the job runs.
      const harness = await f.harness();
      await until(async () => {
        const follower = (await harness.snapshot(Subagents, parentConversation, context))?.children
          .Builder?.follower;
        return (
          follower !== undefined &&
          (await harness.getTask(follower, context))?.state.status === "sleeping"
        );
      }, "the follower parked");

      recordLiveSessionsForRestart(f.storage, [
        f.manager.getActiveSession(f.parent.id)!,
        f.manager.getActiveSession(child.id)!,
      ]);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      const restarted = new SessionManager(new Storage(f.dir));
      managers.push(restarted);
      await restarted.resumeDurableSessions();

      await expectTwoReports(f, child, parentConversation);
    });

    it("keeps following its child after a long run of crashes", async () => {
      const { f, child, parentConversation } = await jobFixture();
      // Cut off by 9 crashes in a row while it waited; pi-durable's default would park it at 5.
      await restartWithFollower(f, [child], parentConversation, "$.restarts", 9);
      await expectTwoReports(f, child, parentConversation);
    });

    it("ends a wait on a child busy in its receipt turn with the parent's Stop, and leaves nothing waiting on the child", async () => {
      const receiptTurn = gate();
      let command = "";
      const f = await fixture(
        model(async ({ last, text, signal }) => {
          if (text.includes("[session")) return fauxAssistantMessage("NOTED");
          if (last.role === "toolResult" && last.toolName?.startsWith("background_job__"))
            return fauxAssistantMessage("WAITING_ON_JOB");
          if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
          if (text.includes("Delegate")) return spawnCall({ name: "Builder", task: "BUILD_TASK" });
          if (text.includes("Wait for Builder"))
            return subagentCall("wait", { names: ["Builder"] });
          if (text.includes("BUILD_TASK")) return toolCall("background_job__start", { command });
          // The job's receipt: the child's turn that the parent's wait then finds it in.
          if (text.includes("Background job bash-1")) {
            await receiptTurn.wait(signal);
            return fauxAssistantMessage("BUILD_DONE");
          }
          return fauxAssistantMessage("OTHER");
        }),
      );
      command = gated(join(f.dir, "job-gate"));
      await f.manager.startSession(f.parent.id, f.workspace);
      await f.manager.sendPrompt(f.parent.id, "Delegate the build");
      const parentConversation = conversationOf(f.storage, f.parent);
      const harness = await f.harness();
      await until(
        async () => (await reports(harness, parentConversation)).length === 1,
        "the first report",
      );
      await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
      const childConversation = conversationOf(f.storage, child);
      // The job ends and its receipt starts a turn of the child that stays open.
      writeFileSync(join(f.dir, "job-gate"), "");
      await until(
        async () =>
          (await harness.snapshot(LiveDoc, childConversation, context))?.run !== undefined,
        "the child's receipt turn",
      );

      await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
      // The wait parks until the child's turn ends, registered with the pill's watcher.
      await until(
        async () => (await subagentSlot(harness, parentConversation))?.status === "sleeping",
        "the wait parked on the child",
      );
      const waitTask = (await subagentSlot(harness, parentConversation))!.taskId!;
      const registered = async () =>
        (
          (await harness.snapshot(Subagents, parentConversation, context))?.followers?.[
            String(childConversation)
          ] ?? []
        ).some((entry) => entry.task === waitTask);
      expect(await registered()).toBe(true);
      await f.manager.sendAbort(f.parent.id);
      // Stop does not cascade to a background child, whose turn goes on: the parent's Stop must
      // not wait for it, and it ends the parked wait.
      const idle = (await harness.conversation(parentConversation, context))!.waitForIdle(context);
      let timeout: ReturnType<typeof setTimeout> | undefined;
      const outcome = await Promise.race([
        idle.then(() => "idle"),
        new Promise<string>((resolve) => {
          timeout = setTimeout(() => resolve("still waiting"), 5_000);
        }),
      ]).finally(() => clearTimeout(timeout));
      expect(outcome).toBe("idle");
      expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
      expect((await harness.getTask(waitTask, context))?.state.status).toBe("terminal");
      expect(
        (await toolResults(harness, parentConversation)).filter((result) =>
          result.text.includes("BUILD_"),
        ),
      ).toEqual([]);

      // The child's turn is unaffected; its answer reaches the parent as a report, and the turn's
      // end drops the ended wait's registration.
      receiptTurn.open();
      await until(
        async () => (await reports(harness, parentConversation)).length === 2,
        "the report after the receipt turn",
      );
      await until(async () => !(await registered()), "the ended wait's registration dropped");
    });

    it("lets the parent idle when its follower cannot run", async () => {
      const { f, child, parentConversation, open } = await jobFixture();
      // Stored by a newer Oppi than this one: no installed definition takes it.
      const follower = await restartWithFollower(f, [child], parentConversation, "$.version", 99);
      const harness = await f.harness();
      const inspected = async () =>
        (await harness.inspect(context)).tasks.find(({ record }) => record.id === follower)?.state;
      // Parked, it runs nothing until the child changes; the job's end wakes it, and then no
      // definition can run it.
      open();
      await until(async () => (await inspected())?.kind === "blocked", "the follower woken");
      expect(await inspected()).toMatchObject({ kind: "blocked", reason: "task_too_old" });
      // A blocked task never ends by itself, so it must not hold the parent's idle timeout.
      expect(await (await f.owner()).hasPendingWake(parentConversation)).toBe(false);
    });

    describe("with a job that ends on its own", () => {
      /**
       * Builder starts a gated job with a timeout and ends its turn, idle while it runs; it
       * answers the job's receipt with `receipt`. The parent calls `wait` once `beforeWait`
       * resolves.
       */
      async function timedJobFixture(
        receipt?: () => ReturnType<typeof fauxAssistantMessage>,
        beforeWait?: Promise<void>,
      ) {
        let command = "";
        const f = await fixture(
          jobModel(() => command, undefined, { timeout: 600 }, receipt, beforeWait),
        );
        const gatePath = join(f.dir, "job-gate");
        command = gated(gatePath);
        await f.manager.startSession(f.parent.id, f.workspace);
        await f.manager.sendPrompt(f.parent.id, "Delegate the build");
        const harness = await f.harness();
        const parentConversation = conversationOf(f.storage, f.parent);
        await until(() => f.storage.listSessions().length === 2, "the child session");
        const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
        const childConversation = conversationOf(f.storage, child);
        await until(async () => {
          const newest = (
            await (await harness.conversation(childConversation, context))!.entries(
              {},
              1,
              undefined,
              context,
            )
          ).items[0]?.model?.[0];
          return (
            newest?.role === "assistant" &&
            textOf(newest) === "WAITING_ON_JOB" &&
            (await harness.snapshot(LiveDoc, childConversation, context))?.run === undefined
          );
        }, "the child idle after its job's start");
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        return { f, harness, child, parentConversation, childConversation, gatePath };
      }

      it("holds the answer it gives while the job runs and reports it in full with its answer after", async () => {
        const { f, harness, child, parentConversation, childConversation, gatePath } =
          await timedJobFixture();
        // Idle with its job running: its answer is held.
        expect(
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs,
        ).toMatchObject([{ id: "bash-1", status: "running", timeout: 600 }]);
        await until(async () => {
          const follower = (await harness.snapshot(Subagents, parentConversation, context))
            ?.children.Builder?.follower;
          return (
            follower !== undefined &&
            (await harness.getTask(follower, context))?.state.status === "sleeping"
          );
        }, "the follower parked");
        await harness.commit(() => undefined, context);
        expect(await reports(harness, parentConversation)).toEqual([]);

        writeFileSync(gatePath, "");
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        // The held answer may be the child's final one: its text is in the one report.
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed; 2 answers, oldest first] ` +
            "WAITING_ON_JOB\n\n---\n\nBUILD_DONE",
        ]);
        expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toHaveLength(1);
      });

      it("reports once after the run its job's result starts as its answering run ends", async () => {
        const turn = gate();
        const f = await fixture(jobModel(() => "echo JOB_OUTPUT", turn.wait(), { timeout: 600 }));
        await f.manager.startSession(f.parent.id, f.workspace);
        await f.manager.sendPrompt(f.parent.id, "Delegate the build");
        const harness = await f.harness();
        const parentConversation = conversationOf(f.storage, f.parent);
        await until(() => f.storage.listSessions().length === 2, "the child session");
        const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
        const childConversation = conversationOf(f.storage, child);
        // The job ends while the child is still in the turn that started it: its result waits in
        // the child's inbox and starts the next run as that turn's answer ends it.
        await until(
          async () =>
            ((await harness.snapshot(InboxDoc, childConversation, context))?.items.length ?? 0) > 0,
          "the job's result queued",
        );
        turn.open();
        await until(
          async () => (await reports(harness, parentConversation)).length > 0,
          "the report",
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed; 2 answers, oldest first] ` +
            "WAITING_ON_JOB\n\n---\n\nBUILD_DONE",
        ]);
      });

      it("reports the held answer with the failure of the run on the job's receipt", async () => {
        const { f, harness, child, parentConversation, gatePath } = await timedJobFixture(() =>
          fauxAssistantMessage("", { stopReason: "error", errorMessage: "provider down" }),
        );
        writeFileSync(gatePath, "");
        await until(
          async () => (await reports(harness, parentConversation)).length === 1,
          "the report after the failed receipt run",
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed] WAITING_ON_JOB\n\n` +
            `[session Builder (${child.id}) failed: provider down]`,
        ]);
        // The report says the child's run failed, not only in its text.
        const trace = await readDurableTrace(harness, parentConversation, "full");
        expect(
          trace
            .filter((event) => event.origin?.intent === "report")
            .map((event) => event.origin?.outcome),
        ).toEqual(["failed"]);
      });

      it("returns that failure from a wait that withdraws its report", async () => {
        const parentTurn = gate();
        const { f, harness, child, parentConversation, gatePath } = await timedJobFixture(
          () => fauxAssistantMessage("", { stopReason: "error", errorMessage: "provider down" }),
          parentTurn.wait(),
        );
        // The parent is busy deciding to wait while the child's report queues behind it.
        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        writeFileSync(gatePath, "");
        await until(
          async () =>
            ((await harness.snapshot(InboxDoc, parentConversation, context))?.items.length ?? 0) >
            0,
          "the report queued in the parent",
        );
        parentTurn.open();
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        expect((await toolResults(harness, parentConversation))[1]!.text).toBe(
          `Builder: WAITING_ON_JOB\n\n[session Builder (${child.id}) failed: provider down]`,
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        expect(await reports(harness, parentConversation)).toEqual([]);
      });

      it("keeps a worktree line a child without a worktree ends its withdrawn answer with", async () => {
        const parentTurn = gate();
        const { f, harness, parentConversation, gatePath } = await timedJobFixture(
          () => fauxAssistantMessage("BUILD_DONE\n\n[worktree: x]"),
          parentTurn.wait(),
        );
        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        writeFileSync(gatePath, "");
        await until(
          async () =>
            ((await harness.snapshot(InboxDoc, parentConversation, context))?.items.length ?? 0) >
            0,
          "the report queued in the parent",
        );
        parentTurn.open();
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        expect((await toolResults(harness, parentConversation))[1]!.text).toBe(
          "Builder: WAITING_ON_JOB\n\n---\n\nBUILD_DONE\n\n[worktree: x]",
        );
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
        expect(await reports(harness, parentConversation)).toEqual([]);
      });

      it("returns every answer the parent has not read from wait, oldest first", async () => {
        const { f, harness, child, parentConversation, childConversation, gatePath } =
          await timedJobFixture();
        // A second answer while the job still runs, to a message the parent did not send.
        await f.manager.sendPrompt(child.id, "DIRECT_QUESTION");
        await until(
          async () =>
            (await harness.snapshot(LiveDoc, childConversation, context))?.run === undefined &&
            (await userTexts(harness, childConversation)).includes("DIRECT_QUESTION"),
          "the child's direct answer",
        );
        expect(await reports(harness, parentConversation)).toEqual([]);

        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        await expectAnswerNamingRunningJob(
          f,
          child,
          (await toolResults(harness, parentConversation))[1]!.text,
          "Builder: WAITING_ON_JOB\n\n---\n\nDIRECT_ANSWER",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

        // wait took both, so the report after the job carries only the answer after it.
        writeFileSync(gatePath, "");
        await until(
          async () => !(await (await f.owner()).hasPendingWake(parentConversation)),
          "the parent's reporter to end",
        );
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed] BUILD_DONE`,
        ]);
      });

      it("still returns the held answer from wait at once, with its note, and reports only the answer after", async () => {
        const { f, harness, child, parentConversation, gatePath } = await timedJobFixture();
        await f.manager.sendPrompt(f.parent.id, "Wait for Builder");
        await until(
          async () => (await toolResults(harness, parentConversation)).length === 2,
          "the wait result",
        );
        await expectAnswerNamingRunningJob(
          f,
          child,
          (await toolResults(harness, parentConversation))[1]!.text,
          "Builder: WAITING_ON_JOB",
        );
        await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

        writeFileSync(gatePath, "");
        await until(
          async () => (await reports(harness, parentConversation)).length === 1,
          "the report after the job",
        );
        // wait took the held answer, so the report counts none.
        expect(await reports(harness, parentConversation)).toEqual([
          `[session Builder (${child.id}) finished, no reply needed] BUILD_DONE`,
        ]);
      });

      it("reports a failed run at once while the job still runs", async () => {
        const { f, harness, child, parentConversation, childConversation, gatePath } =
          await timedJobFixture();
        await f.manager.sendPrompt(f.parent.id, "Break Builder");
        const failed = `[session Builder (${child.id}) failed: `;
        await until(
          async () =>
            (await userTexts(harness, parentConversation)).some((text) => text.includes(failed)),
          "the failure report",
        );
        expect(
          (await harness.snapshot(DurableJobs, childConversation, context))?.jobs[0]?.status,
        ).toBe("running");
        // The answer held before the failure goes with it.
        const [report, ...more] = await reports(harness, parentConversation);
        expect(more).toEqual([]);
        const start = `[session Builder (${child.id}) finished, no reply needed] WAITING_ON_JOB\n\n${failed}`;
        expect(report?.slice(0, start.length)).toBe(start);
        writeFileSync(gatePath, "");
      });
    });
  });

  /**
   * Restart the server with the parent's follower of Builder stored with `value` at `path` of
   * its task record. Returns the follower's id.
   */
  async function restartWithFollower(
    f: Fixture,
    children: Session[],
    parentConversation: ConversationId,
    path: string,
    value: number,
  ): Promise<TaskId> {
    const harness = await f.harness();
    const followerOf = async () =>
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Builder?.follower;
    // A reporter becomes the follower in its first follow round.
    await until(async () => (await followerOf()) !== undefined, "the follower");
    const follower = (await followerOf())!;
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      ...children.map((child) => f.manager.getActiveSession(child.id)!),
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const storeId = f.storage.getSession(f.parent.id)!.serverDurable!.storeId!;
    const db = new DatabaseSync(durableStoreSqlitePath(f.dir, storeId));
    try {
      db.prepare("UPDATE tasks SET record = json_set(record, ?, ?) WHERE id = ?").run(
        path,
        value,
        follower,
      );
    } finally {
      db.close();
    }
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    return follower;
  }

  it("leads a child's row with the icon of the saved Agent it was spawned as", async () => {
    const gateOpen = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__spawn", {
                name: "Fox",
                task: "CHILD_TASK fox",
                agent: "Fox",
              }),
              fauxToolCall("subagent__spawn", {
                name: "Plain",
                task: "CHILD_TASK plain",
              }),
            ],
            { stopReason: "toolUse" },
          );
        await gateOpen.wait(signal);
        return fauxAssistantMessage("CHILD_OK");
      }),
    );
    f.storage
      .getAgentDefinitionStore()
      .createAgent({ name: "Fox", icon: { kind: "emoji", value: "\u{1F98A}" } });
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate both");
    const harness = await f.harness();
    const rows = async () => pillRowsOf(harness, conversationOf(f.storage, f.parent));
    await until(async () => (await rows()).length === 2, "both children");
    const byTitle = async (title: string) => (await rows()).find((row) => row.title === title);
    // The name alone is the title; the Agent's icon is its own field, which the page leads with.
    expect((await byTitle("Fox"))?.icon).toEqual({ kind: "emoji", value: "\u{1F98A}" });
    expect((await byTitle("Plain"))?.icon).toBeUndefined();
    const page = drawnPage(await rows());
    const items = page.sections.flatMap((section) => section.rows);
    expect(items.find((row) => row.kind === "item" && row.title === "Fox")).toMatchObject({
      symbol: "person",
      icon: { kind: "emoji", value: "\u{1F98A}" },
    });
    gateOpen.open();
  });

  it("spawns a saved Agent as its AgentChange: model, tools, replaced instructions without project context", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Review it"))
          return spawnCall({ name: "Rev", task: "REVIEW_TASK", agent: "Reviewer", wait: true });
        if (text.includes("Fence it"))
          return spawnCall({ name: "Fence", task: "T", agent: "Fenced", wait: true });
        if (text.includes("List them")) return subagentCall("list");
        return fauxAssistantMessage("REVIEWED");
      }),
    );
    writeFileSync(join(f.dir, "AGENTS.md"), "PROJECT_RULES_MARKER");
    const agents = f.storage.getAgentDefinitionStore();
    const reviewer = agents.createAgent({
      name: "Reviewer",
      instructions: { mode: "replace", text: "REVIEWER_PROMPT" },
      sessionDefaults: { model: "faux/faux-2", thinkingLevel: "high" },
      capabilities: { tools: ["read", "bash"], ask: true, plugins: [], mcp: {} },
    });
    agents.createAgent({
      name: "Fenced",
      launchConstraints: { allowedWorkspaceIds: ["elsewhere"] },
    });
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

    expect(await call("Review it")).toMatchObject({ text: "REVIEWED" });
    const child = f.storage.listSessions().find((session) => session.name === "Rev")!;
    const childConversation = conversationOf(f.storage, child);
    const stored = await harness.snapshot(AgentDoc, childConversation, context);
    expect(stored).toMatchObject({
      model: { provider: "faux", modelId: "faux-2" },
      thinkingLevel: "high",
    });
    // The read-only tier's tools, plus the `ask` toggle; never a writer.
    expect(stored?.tools).toEqual(expect.arrayContaining(["read", "ask"]));
    expect(stored?.tools).not.toContain("write");
    expect(stored?.tools).not.toContain("edit");
    expect(await harness.snapshot(BasePromptDoc, childConversation, context)).toEqual({
      preamble: "REVIEWER_PROMPT",
    });
    expect(await harness.snapshot(OppiAgentDoc, childConversation, context)).toMatchObject({
      agent: { id: reviewer.id, version: 1, name: "Reviewer", icon: { kind: "default" } },
      spawn: false,
      grant: false,
      replacePrompt: true,
    });
    // Both read the project's AGENTS.md: prompt text is not a context switch, only
    // `context.contextFiles` is (the reviewer's replaced prompt no longer hides it).
    expect(
      (await harness.snapshot(ProjectContextDoc, parentConversation, context))?.projectContext,
    ).toContain("PROJECT_RULES_MARKER");
    expect(
      (await harness.snapshot(ProjectContextDoc, childConversation, context))?.projectContext,
    ).toContain("PROJECT_RULES_MARKER");
    // A launch records the model; its capabilities compile in the session, not on the row.
    expect(child.launch).toMatchObject({
      agentId: reviewer.id,
      agentVersion: 1,
      model: "faux/faux-2",
    });

    const fenced = await call("Fence it");
    expect(fenced).toMatchObject({ isError: true });
    expect(fenced.text).toContain("Start it as a top-level session instead");
    expect(
      f.storage
        .listSessions()
        .map((session) => session.name)
        .sort(),
    ).toEqual(["Parent", "Rev"]);
    expect((await call("List them")).text).toBe(
      `Rev | idle | agent: Reviewer | model: faux/faux-2 | session: ${child.id}`,
    );
  });

  it("refuses a spawn whose model is not in the catalog, naming close matches; accepts an alias", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Retired"))
          return spawnCall({ name: "Old", task: "T", model: "faux/faux-2", wait: true });
        if (text.includes("Typo"))
          return spawnCall({ name: "Typo", task: "T", model: "faux/fuax-1", wait: true });
        if (text.includes("Alias"))
          return spawnCall({ name: "Alias", task: "T", model: "faux-1:low", wait: true });
        return fauxAssistantMessage("CHILD_DONE");
      }),
    );
    // The catalog is Pi's enabled models: faux-2 stays in the registry, as a retired model does.
    vi.mocked(SettingsManager.create).mockImplementation(() =>
      SettingsManager.inMemory({
        defaultProvider: "faux",
        defaultModel: "faux-1",
        enabledModels: ["faux/faux-1"],
        compaction: { enabled: false },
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

    for (const [prompt, requested] of [
      ["Retired", "faux/faux-2"],
      ["Typo", "faux/fuax-1"],
    ]) {
      const refused = await call(prompt!);
      expect(refused).toMatchObject({ isError: true });
      expect(refused.text).toContain(
        `Model "${requested}" is not in the model catalog. Close matches: faux/faux-1`,
      );
    }
    expect(f.storage.listSessions().map((session) => session.name)).toEqual(["Parent"]);

    expect(await call("Alias")).toMatchObject({ text: "CHILD_DONE" });
    const child = f.storage.listSessions().find((session) => session.name === "Alias")!;
    expect(
      await harness.snapshot(AgentDoc, conversationOf(f.storage, child), context),
    ).toMatchObject({ model: { provider: "faux", modelId: "faux-1" } });
  });

  it("does not start new host turns from a background report once its parent is stopped", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK later", name: "Later" });
        await childGate.wait(signal);
        return fauxAssistantMessage("LATE_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () =>
        (await toolResults(harness, parentConversation)).length === 1 &&
        (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
      "idle parent with a background child",
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);

    await f.manager.stopSession(f.parent.id);

    // The child is not the parent's to stop.
    expect(f.manager.isActive(f.parent.id)).toBe(false);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
    childGate.open();
    // The child answers and stops; with nothing attached and nothing live, the store closes.
    await until(() => f.storage.getSession(child.id)?.status === "stopped", "child stopped");
    await until(
      async () =>
        !(await f.owner().then(
          () => true,
          () => false,
        )),
      "the store to close",
    );

    // No report reached the stopped parent, so no turn of it started.
    expect(requestIds(f.storage, f.dir, f.parent.id, "oppi-report:")).toEqual([]);
  });

  it("does not adopt a Session row that is not bound to the child's conversation", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn")) return spawnCall({ task: "CHILD_TASK work", name: "Worker" });
        await childGate.wait(signal);
        return fauxAssistantMessage("OK");
      }),
    );
    const stranger = f.session("Stranger");
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.startSession(stranger.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const child = f.storage
      .listSessions()
      .find((session) => session.id !== f.parent.id && session.id !== stranger.id)!;
    const childConversation = conversationOf(f.storage, child);
    const sessions = (await f.threads()).forCaller(await f.owner(), parentConversation);
    // The row holding the child's key is now one a client made: it points elsewhere, or nowhere.
    for (const serverDurable of [
      { conversationId: conversationOf(f.storage, stranger) },
      undefined,
    ]) {
      f.storage.saveSession({ ...child, serverDurable });
      await expect(
        sessions.materialize({ conversationId: childConversation, name: "Again" }),
      ).rejects.toThrow(/not bound to the child conversation/);
    }
    expect(f.storage.listSessions()).toHaveLength(3);
    f.storage.saveSession(child);
    await expect(
      sessions.materialize({ conversationId: childConversation, name: "Again" }),
    ).resolves.toBe(child.id);
  });

  it("keeps the surviving children in one thread after their parent's Session is deleted", async () => {
    const childGate = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Spawn one")) return spawnCall({ task: "CHILD_TASK one", name: "One" });
        if (text.includes("Spawn two")) return spawnCall({ task: "CHILD_TASK two", name: "Two" });
        await childGate.wait(signal);
        return fauxAssistantMessage("OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const spawn = async (prompt: string, results: number) => {
      await f.manager.sendPrompt(f.parent.id, prompt);
      await until(
        async () =>
          (await toolResults(harness, parentConversation)).length === results &&
          (await harness.snapshot(LiveDoc, parentConversation, context))?.run === undefined,
        prompt,
      );
    };
    await spawn("Spawn one", 1);
    await spawn("Spawn two", 2);
    const children = f.storage.listSessions().filter((session) => session.id !== f.parent.id);
    expect(children).toHaveLength(2);

    await f.manager.stopSession(f.parent.id);
    f.storage.deleteSession(f.parent.id);

    // The children keep their launch edge to the deleted parent: a client roots each at itself.
    for (const child of children) {
      expect(f.storage.getSession(child.id)?.launch?.parentSessionId).toBe(f.parent.id);
    }
    expect(f.storage.getSession(f.parent.id)).toBeUndefined();
  });

  it("deleting a parent leaves its background child's running turn to finish, unreported", async () => {
    let childStarted!: () => void;
    const started = new Promise<void>((resolve) => {
      childStarted = resolve;
    });
    const childGate = gate();
    let childAborted = false;
    let reported = false;
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) {
          reported = true;
          return fauxAssistantMessage("NOTED");
        }
        if (text.includes("CHILD_TASK")) {
          childStarted();
          await childGate.wait(signal);
          childAborted = signal?.aborted === true;
          return fauxAssistantMessage("CHILD_ANSWER");
        }
        if (last.role === "toolResult") return fauxAssistantMessage("SPAWNED");
        return spawnCall({ task: "CHILD_TASK long", name: "Long" });
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await started;
    const harness = await f.harness();
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const parentConversation = conversationOf(f.storage, f.parent);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();

    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const path = `/workspaces/${f.workspace.id}/sessions/${f.parent.id}`;
    const res = makeResponse();
    await dispatch({
      method: "DELETE",
      path,
      url: new URL(path, "http://localhost"),
      req: makeRequest() as never,
      res: res as never,
    });
    expect(res.statusCode).toBe(200);

    // Delete aborts the parent conversation's work: its reporter and the anchor that owns the
    // background child end, but the abort does not reach into the child's conversation. Its
    // running turn goes on and answers; nobody reports that answer to the deleted parent.
    const live = (await harness.inspect(context)).tasks.map(({ record }) => record);
    expect(live.filter((task) => task.conversationId === parentConversation)).toEqual([]);
    expect((await harness.snapshot(LiveDoc, childConversation, context))?.run).toBeDefined();
    childGate.open();
    // The child answers, settles and auto-stops; with nothing left the store closes too.
    await until(() => !f.manager.isActive(child.id), "the child to answer and stop");
    expect(childAborted).toBe(false);
    const trace = (await f.manager.durableAccess.getServerDurableTrace(child.id, "full"))!;
    expect(trace.filter((event) => event.type === "assistant").at(-1)?.text).toBe("CHILD_ANSWER");
    expect(reported).toBe(false);
    expect(f.storage.getSession(f.parent.id)).toBeUndefined();
    expect(f.storage.getSession(child.id)).toBeDefined();
  });

  it("deletes a session tree's store with its last Session and leaves other stores alone", async () => {
    const f = await fixture(
      model(({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK scout", name: "Scout", wait: true });
        if (text.includes("CHILD_TASK")) return fauxAssistantMessage("CHILD_ANSWER");
        return fauxAssistantMessage("SIBLING_ANSWER");
      }),
    );
    const sibling = f.session("Sibling");
    const ask = async (sessionId: string, prompt: string) => {
      await f.manager.startSession(sessionId, f.workspace);
      const end = observe(f.manager, sessionId).next((message) => message.type === "agent_end");
      await f.manager.sendPrompt(sessionId, prompt);
      await end;
    };
    await ask(f.parent.id, "Delegate the scouting");
    await ask(sibling.id, "Hello sibling");
    const child = f.storage
      .listSessions()
      .find((session) => session.launch?.parentSessionId === f.parent.id)!;
    expect(durableStoreId(child)).toBe(f.parent.id);
    const treeStore = durableStoreDir(f.dir, f.parent.id);
    const siblingStore = durableStoreSqlitePath(f.dir, sibling.id);
    expect(existsSync(durableStoreSqlitePath(f.dir, f.parent.id))).toBe(true);
    expect(existsSync(siblingStore)).toBe(true);

    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const remove = async (sessionId: string) => {
      const path = `/workspaces/${f.workspace.id}/sessions/${sessionId}`;
      const res = makeResponse();
      await dispatch({
        method: "DELETE",
        path,
        url: new URL(path, "http://localhost"),
        req: makeRequest() as never,
        res: res as never,
      });
      expect(res.statusCode).toBe(200);
    };
    const transcript = async (sessionId: string) =>
      ((await f.manager.durableAccess.getServerDurableTrace(sessionId, "full")) ?? [])
        .filter((event) => event.type === "assistant")
        .map((event) => event.text);

    // The child's conversation lives in its parent's store: deleting the parent keeps it.
    await remove(f.parent.id);
    expect(existsSync(treeStore)).toBe(true);
    expect(await transcript(child.id)).toEqual(["CHILD_ANSWER"]);

    // The tree's last Session takes the store with it; another tree's store stays.
    await remove(child.id);
    expect(existsSync(treeStore)).toBe(false);
    expect(existsSync(siblingStore)).toBe(true);
    expect(await transcript(sibling.id)).toEqual(["SIBLING_ANSWER"]);
  });
});
