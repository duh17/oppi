import { existsSync, mkdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import type { Message } from "@earendil-works/pi-ai";
import {
  fauxAssistantMessage,
  fauxToolCall,
  type FauxResponseFactory,
} from "@earendil-works/pi-ai/providers/faux";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { AgentDoc } from "@earendil-works/pi-durable";
import { Subagents } from "../plugins/subagents/contract.js";
import { createWorkspaceWorktree, listWorkspaceWorktrees } from "../src/worktrees.js";
import { CONTEXT_NOTE_ENTRY_KIND } from "../src/shared/transcript-card.js";
import { DurableThreads } from "../src/durable-threads.js";
import { DurableRuntime } from "../src/durable-harness.js";
import { BasePromptDoc } from "../plugins/project-context/contract.js";
import { SessionManager } from "../src/sessions.js";
import { durableStoreId } from "../src/session-runtime-capabilities.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { Storage } from "../src/storage.js";
import { recordLiveSessionsForRestart } from "../src/session-restart-resume.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import type { Session } from "../src/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";
import {
  conversationOf,
  fixture,
  gate,
  gitIn,
  installDurableSessionsHooks,
  managers,
  model,
  observe,
  otherRepo,
  pillRowsOf,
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
} from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

describe("durable-native threads: restart parks and worktrees", () => {
  it("parks a foreground spawn on its child's answer through a restart, with the same child and Session", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK foreground", name: "Fg", wait: true });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("FG_RESUMED");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate and wait");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    // The call holds no process while the child answers: a restart runs none of its code.
    await until(
      async () =>
        (await subagentSlot(await f.harness(), parentConversation))?.status === "sleeping",
      "the spawn parked",
    );

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const reopened = new Storage(f.dir);
    const restarted = new SessionManager(reopened);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    const harness = await f.harness();
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "tool result",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      text: "FG_RESUMED",
      details: { sessionId: child.id },
    });
    // One child, one Session: the rerun found them instead of making more.
    expect(reopened.listSessions().filter((session) => session.id !== f.parent.id)).toHaveLength(1);
    expect(childCalls).toBe(2);
  });

  /**
   * A parent whose child is busy in its first model call: that call waits for the restart, which
   * cuts it off, and the child's rerun answers `answer`.
   */
  async function busyChildFixture(answer: string) {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate")) return spawnCall({ task: "CHILD_TASK busy", name: "Busy" });
        if (text.includes("Wait for Busy")) return subagentCall("wait", { names: ["Busy"] });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage(answer);
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    await until(() => childCalls === 1, "the child's first model call");
    const parentConversation = conversationOf(f.storage, f.parent);
    await (await (await f.harness()).conversation(parentConversation, context))!.waitForIdle(
      context,
    );
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const restart = async () => {
      recordLiveSessionsForRestart(f.storage, [
        f.manager.getActiveSession(f.parent.id)!,
        f.manager.getActiveSession(child.id)!,
      ]);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      const restarted = new SessionManager(new Storage(f.dir));
      managers.push(restarted);
      await restarted.resumeDurableSessions();
      return f.harness();
    };
    return { f, child, parentConversation, restart, childCalls: () => childCalls };
  }

  it("parks a background child's reporter while the child answers its task, and reports the answer after a restart", async () => {
    const { f, child, parentConversation, restart, childCalls } =
      await busyChildFixture("BUSY_ANSWER");
    const harness = await f.harness();
    const reporter = (await harness.snapshot(Subagents, parentConversation, context))!.children
      .Busy!.reporter!;
    await until(
      async () => (await harness.getTask(reporter, context))?.state.status === "sleeping",
      "the reporter parked on the delivery",
    );

    const reopened = await restart();
    await until(
      async () => (await reports(reopened, parentConversation)).length === 1,
      "the report",
    );
    expect(await reports(reopened, parentConversation)).toEqual([
      `[session Busy (${child.id}) finished, no reply needed] BUSY_ANSWER`,
    ]);
    expect(childCalls()).toBe(2);
  });

  it("parks wait on a busy child through a restart, and returns the answer the child gives after it", async () => {
    const { f, parentConversation, restart, childCalls } = await busyChildFixture("BUSY_ANSWER");
    await f.manager.sendPrompt(f.parent.id, "Wait for Busy");
    // The call holds no process while the child works.
    await until(
      async () =>
        (await subagentSlot(await f.harness(), parentConversation))?.status === "sleeping",
      "the wait parked",
    );

    const reopened = await restart();
    await until(
      async () => (await toolResults(reopened, parentConversation)).length === 2,
      "the wait result",
    );
    expect((await toolResults(reopened, parentConversation))[1]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "Busy: BUSY_ANSWER",
    });
    // wait took the answer, so it is not also reported.
    await (await reopened.conversation(parentConversation, context))!.waitForIdle(context);
    expect(await reports(reopened, parentConversation)).toEqual([]);
    expect(childCalls()).toBe(2);
  });

  it("keeps a multi-child wait's finished child through a restart while it waits on the other", async () => {
    let busyCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate both"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__spawn", { name: "Quick", task: "QUICK_TASK" }),
              fauxToolCall("subagent__spawn", { name: "Busy", task: "BUSY_TASK" }),
            ],
            { stopReason: "toolUse" },
          );
        if (text.includes("Wait for both"))
          return subagentCall("wait", { names: ["Quick", "Busy"] });
        if (text.includes("QUICK_TASK")) return fauxAssistantMessage("QUICK_ANSWER");
        busyCalls += 1;
        if (busyCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        return fauxAssistantMessage("BUSY_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentConversation = conversationOf(f.storage, f.parent);
    const harness = await f.harness();
    await f.manager.sendPrompt(f.parent.id, "Delegate both");
    await until(async () => (await reports(harness, parentConversation)).length === 1, "Quick");
    await until(() => busyCalls === 1, "Busy's first model call");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Wait for both");
    await until(
      async () => (await subagentSlot(harness, parentConversation))?.status === "sleeping",
      "the wait parked on Busy",
    );

    const sessions = f.storage.listSessions().filter((session) => session.id !== f.parent.id);
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      ...sessions.flatMap((session) => f.manager.getActiveSession(session.id) ?? []),
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    const reopened = await f.harness();
    await until(
      async () => (await toolResults(reopened, parentConversation)).length === 3,
      "the wait result",
    );
    expect((await toolResults(reopened, parentConversation))[2]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "Quick: QUICK_ANSWER\n\nBusy: BUSY_ANSWER",
    });
    expect(busyCalls).toBe(2);
  });

  /**
   * Make the next `activate` of a child first submit what a release before parks did: the same
   * request id (`requestIdOf`) without `notify`. The new submit then returns that record.
   */
  function submitLegacyFirst(f: Fixture, requestIdOf: () => Promise<string>, content: string) {
    const threads = DurableThreads.prototype as unknown as {
      activate(sessionId: string, submit: () => Promise<unknown>): Promise<unknown>;
    };
    const original = threads.activate;
    const spy = vi.spyOn(threads, "activate").mockImplementation(async function (
      this: unknown,
      sessionId,
      submit,
    ) {
      spy.mockRestore();
      const harness = await f.harness();
      const child = await harness.conversation(conversationOf(f.storage, sessionId), context);
      await child!.submit({ type: "input", content, requestId: await requestIdOf() }, context);
      return original.call(this, sessionId, submit);
    });
  }

  it("finishes a foreground spawn whose task a release before parks submitted", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK legacy", name: "Legacy", wait: true });
        return fauxAssistantMessage("LEGACY_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    submitLegacyFirst(
      f,
      async () => `oppi-spawn:${(await subagentSlot(harness, parentConversation))!.taskId}`,
      "CHILD_TASK legacy",
    );
    await f.manager.sendPrompt(f.parent.id, "Delegate and wait");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "the spawn result",
    );
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      text: "LEGACY_ANSWER",
    });
  });

  it("reports the answer to a background task a release before parks submitted", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("STARTED");
        if (text.includes("Delegate"))
          return spawnCall({ task: "CHILD_TASK legacy", name: "Legacy" });
        return fauxAssistantMessage("LEGACY_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    submitLegacyFirst(
      f,
      async () =>
        `oppi-spawn:${(await harness.snapshot(Subagents, parentConversation, context))!.children.Legacy!.reporter}`,
      "CHILD_TASK legacy",
    );
    await f.manager.sendPrompt(f.parent.id, "Delegate in the background");
    const child = async () =>
      f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the report",
    );
    expect(await reports(harness, parentConversation)).toEqual([
      `[session Legacy (${(await child()).id}) finished, no reply needed] LEGACY_ANSWER`,
    ]);
  });

  it("reruns a worktree spawn after a restart into one child and one worktree", async () => {
    let childCalls = 0;
    const firstCall = gate();
    const f = await fixture(
      model(async ({ last, text, signal }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (toolName === "bash") return fauxAssistantMessage("TREE_RESUMED");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Tree", task: "TREE_TASK", worktree: "new", wait: true });
        childCalls += 1;
        if (childCalls === 1) {
          await firstCall.wait(signal);
          throw new Error("interrupted by shutdown");
        }
        // A file the worktree keeps, so it survives the end of the child and can be counted.
        return toolCall("bash", { command: "printf 'kept\\n' > resume.txt" });
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    await until(() => childCalls === 1, "the child's first model call");
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const parentConversation = conversationOf(f.storage, f.parent);
    expect(child.worktreeId).toMatch(/^wt_/);

    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.parent.id)!,
      f.manager.getActiveSession(child.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    const reopened = new Storage(f.dir);
    const restarted = new SessionManager(reopened);
    managers.push(restarted);
    await restarted.resumeDurableSessions();
    const harness = await f.harness();
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "tool result",
    );
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      text: expect.stringContaining("TREE_RESUMED"),
      details: { sessionId: child.id },
    });
    // One child, one Session, one worktree: the rerun found the child instead of branching again.
    expect(reopened.listSessions().filter((session) => session.id !== f.parent.id)).toHaveLength(1);
    const worktrees = await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir });
    expect(worktrees.map((tree) => tree.id)).toEqual(["main", child.worktreeId]);
    expect(existsSync(join(worktrees[1]!.path, "resume.txt"))).toBe(true);
  });

  it("gives a child no subagent tool without the grant; a granted child's subtree spawns two levels down", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Delegate plain"))
          return spawnCall({ name: "Plain", task: "PLAIN_TASK", wait: true });
        if (text.includes("Delegate lead"))
          return spawnCall({
            name: "Lead",
            task: "LEAD_TASK",
            wait: true,
            allowNestedDelegation: true,
          });
        // The plain child tries anyway; the lead's subtree really spawns.
        if (text.includes("PLAIN_TASK")) return spawnCall({ name: "Grand", task: "GRAND_TASK" });
        if (text.includes("LEAD_TASK"))
          return spawnCall({ name: "Mid", task: "MID_TASK", wait: true });
        if (text.includes("MID_TASK"))
          return spawnCall({ name: "Leaf", task: "LEAF_TASK", wait: true });
        return fauxAssistantMessage("LEAF_ANSWER");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const rowNamed = (name: string) =>
      f.storage.listSessions().find((session) => session.name === name);
    const agentOf = async (session: Session) =>
      (await harness.conversation(conversationOf(f.storage, session), context))!.agent(context);
    const toolsOf = async (session: Session) =>
      (await agentOf(session)).tools.map((tool) => tool.name);

    await f.manager.sendPrompt(f.parent.id, "Delegate plain");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "plain spawn",
    );
    const plain = rowNamed("Plain")!;
    const plainConversation = conversationOf(f.storage, plain);
    expect(plain.launch?.allowsNestedDelegation).toBeUndefined();
    expect(await toolsOf(plain)).not.toContain("subagent__spawn");
    // Nor its guidance: the extension is not selected, also after the child attached.
    expect((await agentOf(plain)).sections.map((section) => section.key)).not.toContain("sessions");
    expect(await toolsOf(f.parent)).toContain("subagent__spawn");
    const [refused] = await toolResults(harness, plainConversation);
    expect(refused).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      isError: true,
    });
    expect(
      (
        await harness.commit(
          (tx) => tx.scanConversations({ ownerConversationId: plainConversation }, 10),
          context,
        )
      ).items,
    ).toHaveLength(0);

    await f.manager.sendPrompt(f.parent.id, "Delegate lead");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "lead spawn",
    );
    const [lead, mid, leaf] = ["Lead", "Mid", "Leaf"].map((name) => rowNamed(name)!);
    // The grant passes down; each row's parent is its direct parent.
    expect(lead!.launch).toMatchObject({
      parentSessionId: f.parent.id,
      allowsNestedDelegation: true,
    });
    expect(mid!.launch).toMatchObject({ parentSessionId: lead!.id, allowsNestedDelegation: true });
    expect(leaf!.launch).toMatchObject({ parentSessionId: mid!.id, allowsNestedDelegation: true });
    expect(await toolsOf(leaf!)).toContain("subagent__spawn");
    expect((await toolResults(harness, conversationOf(f.storage, mid!)))[0]).toMatchObject({
      text: "LEAF_ANSWER",
      details: { name: "Leaf", sessionId: leaf!.id },
    });
    // Clients build the thread from these launch edges: every row's chain ends at the parent.
    const byId = new Map(f.storage.listSessions().map((session) => [session.id, session]));
    const chain = (id: string): string[] => {
      const up: string[] = [];
      for (let at = byId.get(id); at; at = byId.get(at.launch?.parentSessionId ?? ""))
        up.push(at.id);
      return up;
    };
    expect(chain(leaf!.id)).toEqual([leaf!.id, mid!.id, lead!.id, f.parent.id]);
    expect(chain(plain.id)).toEqual([plain.id, f.parent.id]);
  });

  it("refuses a grant from a sandbox parent, before any child exists", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Grant"))
          return spawnCall({ name: "Granted", task: "T", allowNestedDelegation: true });
        return fauxAssistantMessage("OK");
      }),
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await harness.commit(async (tx) => {
      const runtime = await tx.doc(DurableRuntime, parentConversation);
      runtime.kind = "sandbox";
      runtime.workspaceId = f.workspace.id;
    }, context);
    (await f.owner()).bindSandboxEnv(parentConversation, new NodeExecutionEnv({ cwd: f.dir }));

    await f.manager.sendPrompt(f.parent.id, "Grant it");
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "grant");
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      isError: true,
      text: expect.stringContaining("Sandbox sessions cannot authorize nested delegation"),
    });
    expect(f.storage.listSessions().map((session) => session.id)).toEqual([f.parent.id]);
  });

  it("runs a worktree child in its own checkout and leaves the parent's clean", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("WORKER_DONE");
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Worker", task: "WORK_COMMIT", worktree: "new", wait: true });
        return toolCall("bash", {
          command:
            "pwd && printf 'work\\n' > work.txt && git add work.txt && " +
            "git commit -qm work && git rev-parse --short HEAD",
        });
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const [result] = await toolResults(harness, parentConversation);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const worktreeId = child.worktreeId!;
    expect(worktreeId).toMatch(/^wt_/);
    expect(child.launch?.target?.worktreeId).toBe(worktreeId);
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === worktreeId,
    )!;
    expect(worktree.branch).toBe("subagent/worker");
    expect(worktree.path).toContain(join("worktrees", f.workspace.id));
    // The child ran in the worktree: its bash `pwd` is there, and the file it committed is not
    // in the parent's checkout.
    expect((await toolResults(harness, childConversation))[0]!.text.trim().split("\n")[0]).toBe(
      worktree.path,
    );
    expect((await harness.snapshot(AgentDoc, childConversation, context))?.cwd).toBe(worktree.path);
    expect(existsSync(join(worktree.path, "work.txt"))).toBe(true);
    expect(existsSync(join(f.repo, "work.txt"))).toBe(false);
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
    // Its answer reports the worktree, one commit past its base, clean, and it stays: a commit
    // is something to review or land.
    expect(result).toMatchObject({ toolName: expect.stringMatching(/^subagent__/) });
    expect(result!.text).toContain("WORKER_DONE");
    expect(result!.text).toContain(`worktree: ${worktree.branch} \u00b7 ${worktreeId}`);
    expect(result!.text).toContain("1 commit ahead");
    expect(result!.text).toContain("clean");
    expect(existsSync(worktree.path)).toBe(true);
    expect(gitIn(f.repo, ["branch", "--list", "subagent/worker"])).toContain("subagent/worker");
  });

  it("keeps a worktree child's checkout so a later message still runs there", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("CHILD_OK");
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Spawn"))
          return spawnCall({ name: "Quiet", task: "QUIET_TASK", worktree: "new" });
        if (text.includes("Again"))
          return subagentCall("send", { name: "Quiet", message: "AGAIN_TASK" });
        if (text.includes("AGAIN_TASK")) return toolCall("bash", { command: "pwd" });
        return fauxAssistantMessage("CHILD_OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the child's report",
    );
    // Its first answer wrote nothing, and nothing takes the checkout away: the worktree and
    // the branch are still there for the correction that may follow.
    const quiet = f.storage.listSessions().find((session) => session.name === "Quiet")!;
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === quiet.worktreeId,
    )!;
    expect(worktree.branch).toBe("subagent/quiet");
    expect(existsSync(worktree.path)).toBe(true);
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);

    await f.manager.sendPrompt(f.parent.id, "Again please");
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("could not start:"),
        ) === false && (await toolResults(harness, conversationOf(f.storage, quiet))).length === 1,
      "the follow-up run in the child's worktree",
    );
    // The correction ran in the same checkout, not in the parent's.
    expect((await toolResults(harness, conversationOf(f.storage, quiet)))[0]!.text.trim()).toBe(
      worktree.path,
    );
    expect(existsSync(worktree.path)).toBe(true);
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
  });

  it("tells a wake of a child whose worktree was removed once, and the owner's resume puts the worktree back where it was", async () => {
    // Every request, so the child's system prompt and context can be read as the model got them.
    const requests: Array<{ system: string; users: string[] }> = [];
    const route = ({ last, text }: { last: Message; text: string }) => {
      const toolName = (last as { toolName?: string }).toolName;
      if (toolName === "bash") return fauxAssistantMessage("WORKER_DONE");
      if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
      if (text.includes("Delegate"))
        return spawnCall({ name: "Worker", task: "WORK_COMMIT", worktree: "new", wait: true });
      if (text.includes("Again"))
        return subagentCall("send", { name: "Worker", message: "MORE_WORK" });
      if (text.includes("WORK_COMMIT"))
        return toolCall("bash", {
          command:
            "printf 'work\\n' > work.txt && git add work.txt && git commit -qm work && " +
            "printf 'scratch\\n' > scratch.txt",
        });
      if (text.includes("WHERE")) return toolCall("bash", { command: "pwd" });
      return fauxAssistantMessage("PARENT_DONE");
    };
    const f = await fixture(
      Array.from({ length: 60 }, (): FauxResponseFactory => (transcript) => {
        const last = transcript.messages.findLast((message) => message.role !== "system")!;
        requests.push({
          // The prompt as the provider gets it: each system message's text and named sections.
          system: JSON.stringify(
            transcript.messages.flatMap((message) =>
              message.role === "system" ? [[message.content, message.sections]] : [],
            ),
          ),
          users: transcript.messages
            .filter((message) => message.role === "user")
            .map((message) => textOf(message)),
        });
        return route({ last, text: textOf(last) });
      }),
      { git: true },
    );
    const childRequests = () =>
      requests.filter((request) => request.users[0]?.includes("WORK_COMMIT"));
    await f.manager.startSession(f.parent.id, f.workspace);
    const parentEvents = observe(f.manager, f.parent.id);
    // The spawn waits for its child's answer, so the parent's turn ends after the spawn's result:
    // the turn's end is the product's own signal that the child has answered.
    const spawned = parentEvents.next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    await spawned;
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    // The spawn answered once, with the child's answer, before the parent's turn ended.
    expect(await toolResults(harness, parentConversation)).toHaveLength(1);
    const child = f.storage.listSessions().find((session) => session.id !== f.parent.id)!;
    const childConversation = conversationOf(f.storage, child);
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    const tip = gitIn(worktree.path, ["rev-parse", "HEAD"]);
    // Its parent's record holds the commit the child had at its answer: what a restore starts
    // a deleted branch from, once that commit landed.
    expect(
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Worker?.progress,
    ).toMatchObject({ ahead: 1, head: tip });
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    // Oppi stops a child once it settles, and the wake below needs it stopped. Checked before
    // subscribing, so a stop that already happened is not waited for again.
    if (f.manager.isActive(child.id))
      await observe(f.manager, child.id).next((message) => message.type === "session_ended");
    const agentBefore = await harness.snapshot(AgentDoc, childConversation, context);
    const [firstChildRequest] = childRequests();

    // The branch lands by fast-forward, main moves on, and cleanup takes the worktree and the
    // branch.
    gitIn(f.repo, ["merge", "--ff-only", "subagent/worker"]);
    gitIn(f.repo, ["commit", "--allow-empty", "-m", "later work on main"]);
    gitIn(f.repo, ["worktree", "remove", "--force", worktree.path]);
    gitIn(f.repo, ["branch", "-D", "subagent/worker"]);

    // A message from its parent cannot start it. The parent hears why once, nothing tries
    // again, and the child's conversation is untouched.
    const starts = vi.spyOn(f.manager, "startSession");
    // The reporter answers the failed wake with one report in the parent's conversation, and the
    // server broadcasts that user message: wait for the report itself, not for its text to show.
    const reported = parentEvents.next(
      (message) =>
        message.type === "message_end" &&
        message.role === "user" &&
        message.content.includes("could not start:"),
    );
    await f.manager.sendPrompt(f.parent.id, "Again please");
    await reported;
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    const failures = async () =>
      (await userTexts(harness, parentConversation)).filter((text) =>
        text.includes("could not start:"),
      );
    expect(await failures()).toHaveLength(1);
    expect(starts.mock.calls.filter(([id]) => id === child.id)).toHaveLength(1);
    expect(f.manager.isActive(child.id)).toBe(false);
    expect(existsSync(worktree.path)).toBe(false);
    expect(await userTexts(harness, childConversation)).toHaveLength(1);

    // The owner's Resume, as the app and `oppi session resume` send it.
    const dispatch = createSessionRoutes(
      {
        storage: f.storage,
        sessions: f.manager,
        sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
        ensureSessionContextWindow: (session: Session) => session,
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const resume = async () => {
      const path = `/workspaces/${f.workspace.id}/sessions/${child.id}/resume`;
      const res = makeResponse();
      await dispatch({
        method: "POST",
        path,
        url: new URL(path, "http://localhost"),
        req: makeRequest() as never,
        res: res as never,
      });
      return res;
    };
    expect((await resume()).statusCode).toBe(200);

    // The same worktree id at the same path, on a branch of the old name, at the commit the
    // branch landed as (not at main's newer HEAD). Only the uncommitted file is gone.
    const restored = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    expect(restored).toMatchObject({ path: worktree.path, branch: "subagent/worker" });
    expect(gitIn(worktree.path, ["rev-parse", "HEAD"])).toBe(tip);
    expect(gitIn(f.repo, ["rev-parse", "HEAD"])).not.toBe(tip);
    expect(existsSync(join(worktree.path, "work.txt"))).toBe(true);
    expect(existsSync(join(worktree.path, "scratch.txt"))).toBe(false);
    expect(f.storage.getSession(child.id)?.worktreeId).toBe(child.worktreeId);
    // Its agent is as it was: same working directory, same instructions.
    expect(await harness.snapshot(AgentDoc, childConversation, context)).toEqual(agentBefore);
    // One note in its context, and no turn of its own: the child still waits for input.
    const notes = async () =>
      (
        await (await harness.conversation(childConversation, context))!.entries(
          {},
          200,
          undefined,
          context,
        )
      ).items
        .filter((entry) => entry.kind === CONTEXT_NOTE_ENTRY_KIND)
        .map((entry) => textOf(entry.model?.[0]));
    const [note, ...moreNotes] = await notes();
    expect(moreNotes).toEqual([]);
    // It names where the child works and the commit its branch was created again from.
    expect(note).toContain(worktree.path);
    expect(note).toContain("subagent/worker");
    expect(note).toContain(tip.slice(0, 12));
    expect(childRequests()).toHaveLength(2);

    // A second resume finds the worktree there and says nothing more. Nor does handing the
    // same note over again (a write that was stored but whose answer was lost).
    expect((await resume()).statusCode).toBe(200);
    const [noteId] = requestIds(f.storage, f.dir, child, "oppi-worktree-restored:");
    expect(await f.manager.appendContextNote(child.id, { id: noteId!, text: note! })).toBe(true);
    expect(await notes()).toEqual([note]);

    // Its next turn runs in the recreated checkout, with the note before the new message and
    // the system prompt it always had.
    const answered = observe(f.manager, child.id).next((message) => message.type === "agent_end");
    await f.manager.sendPrompt(child.id, "WHERE are you");
    await answered;
    const results = await toolResults(harness, childConversation);
    expect(results).toHaveLength(2);
    expect(results[1]!.text.trim()).toBe(worktree.path);
    const resumedRequest = childRequests().find((request) =>
      request.users.at(-1)?.includes("WHERE"),
    )!;
    expect(resumedRequest.users.slice(-2)).toEqual([note, expect.stringContaining("WHERE")]);
    expect(resumedRequest.system).toBe(firstChildRequest!.system);
    expect(resumedRequest.system).toContain(worktree.path);
  });

  it("gives concurrent spawns of one name distinct worktrees", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Twins"))
          return fauxAssistantMessage(
            [
              fauxToolCall("subagent__spawn", {
                name: "Twin",
                task: "TWIN_A",
                worktree: "new",
                wait: true,
              }),
              fauxToolCall("subagent__spawn", {
                name: "twin",
                task: "TWIN_B",
                worktree: "new",
                wait: true,
              }),
            ],
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage("CHILD_OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Twins, please");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "both spawns",
    );
    // A spawn that refuses (its branch taken, a worktree id still referenced) answers with an error
    // result and makes no Session, so the child rows below would only show one child. Its own answer
    // carries the reason: check both before the rows, so a red names what the spawn said.
    const spawns = await toolResults(harness, parentConversation);
    for (const spawn of spawns) expect(spawn.isError, spawn.text).toBeFalsy();
    const children = f.storage
      .listSessions()
      .filter((session) => session.id !== f.parent.id)
      .sort((lhs, rhs) => (lhs.name < rhs.name ? -1 : 1));
    // Both names slug to `subagent/twin`; each spawn holds its branch, so neither takes the
    // other's checkout.
    expect(children.map((session) => session.name)).toEqual(["Twin", "twin"]);
    expect(new Set(children.map((session) => session.worktreeId)).size).toBe(2);
    const worktrees = await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir });
    const branches = worktrees
      .filter((tree) => !tree.isMain)
      .map((tree) => tree.branch)
      .sort();
    expect(branches).toEqual(["subagent/twin", "subagent/twin-2"]);
    const paths: string[] = [];
    for (const session of children) {
      const worktree = worktrees.find((tree) => tree.id === session.worktreeId)!;
      expect(worktree.path).toContain(join("worktrees", f.workspace.id));
      // Each child was bound to its own checkout, not to the one the other spawn made.
      expect(
        (await harness.snapshot(AgentDoc, conversationOf(f.storage, session), context))?.cwd,
      ).toBe(worktree.path);
      paths.push(worktree.path);
    }
    expect(new Set(paths).size).toBe(2);
  });

  it("lists a worktree child's branch, commits ahead, and dirt", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("CHILD_OK");
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Spawn"))
          return spawnCall({ name: "Dirty", task: "DIRTY_TASK", worktree: "new" });
        if (text.includes("Show them")) return subagentCall("list");
        if (text.includes("DIRTY_TASK")) return fauxAssistantMessage("CHILD_OK");
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "the child's report",
    );
    const child = f.storage.listSessions().find((session) => session.name === "Dirty")!;
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    writeFileSync(join(worktree.path, "dirty.txt"), "x\n");
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await f.manager.sendPrompt(f.parent.id, "Show them");
    await until(async () => (await toolResults(harness, parentConversation)).length === 2, "list");
    const [listed] = (await toolResults(harness, parentConversation)).filter((result) =>
      result.text.includes("Dirty |"),
    );
    expect(listed!.text).toContain(`worktree: subagent/dirty \u00b7 ${worktree.id}`);
    expect(listed!.text).toContain("0 commits ahead");
    expect(listed!.text).toContain("dirty");
    expect(existsSync(worktree.path)).toBe(true);
  });

  it("spawns from a script beside codemode, and a namespace in tools grants its tools with codemode", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("JOBS_TASK")) return fauxAssistantMessage("CHILD_OK");
        if (text.includes("Delegate"))
          return toolCall("codemode", {
            code:
              'return await tools.subagent__spawn({ name: "Jobs", task: "JOBS_TASK", ' +
              'tools: ["read", "background_job"], wait: true });',
          });
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true, settings: { defaultTools: ["read", "bash", "edit", "write", "codemode"] } },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const agentOf = async (session: Session) =>
      (await harness.conversation(conversationOf(f.storage, session), context))!.agent(context);
    const parent = await agentOf(f.parent);
    // The parent is offered the direct tools only; its scripts reach the subagent tools.
    expect(parent.tools.map((tool) => tool.name)).toEqual([
      "read",
      "write",
      "edit",
      "bash",
      "codemode",
    ]);
    expect(parent.callable.map((tool) => tool.name)).toContain("subagent__spawn");
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    await until(
      async () => (await toolResults(harness, conversationOf(f.storage, f.parent))).length === 1,
      "the script",
    );
    const [result] = await toolResults(harness, conversationOf(f.storage, f.parent));
    expect(result).toMatchObject({ toolName: "codemode", isError: false });
    expect(result!.text).toContain("CHILD_OK");
    const jobs = f.storage.listSessions().find((session) => session.name === "Jobs")!;
    const child = await agentOf(jobs);
    // `background_job` names the namespace: both its tools, and codemode for the scripts that call them.
    expect(
      [...new Set([...child.tools, ...child.callable].map((tool) => tool.name))].sort(),
    ).toEqual(["background_job__cancel", "background_job__start", "codemode", "read"]);
    expect(child.tools.map((tool) => tool.name)).toEqual(["read", "codemode"]);
  });

  it("narrows a child's tools and never widens them", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("RO_TASK") || text.includes("NARROW_TASK"))
          return fauxAssistantMessage("CHILD_OK");
        if (text.includes("Read only"))
          return spawnCall({ name: "Solo", task: "RO_TASK", readOnly: true, wait: true });
        if (text.includes("Narrow"))
          return spawnCall({
            name: "Narrow",
            task: "NARROW_TASK",
            tools: ["edit", "subagent", "not_a_tool"],
            excludeTools: ["write"],
            wait: true,
          });
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const toolsOf = async (session: Session) =>
      (
        await (await harness.conversation(conversationOf(f.storage, session), context))!.agent(
          context,
        )
      ).tools
        .map((tool) => tool.name)
        .sort();
    await f.manager.sendPrompt(f.parent.id, "Read only please");
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "solo");
    const solo = f.storage.listSessions().find((session) => session.name === "Solo")!;
    expect(await toolsOf(solo)).toEqual(["bash", "read"]);
    // The task says what readOnly means, and that bash is not a sandbox.
    const [soloTask] = await userTexts(harness, conversationOf(f.storage, solo));
    expect(soloTask).toContain("[Read-only subagent:");
    expect(soloTask).toContain("not a sandbox");
    expect(soloTask).toContain("RO_TASK");
    // The parent keeps its own tools; a named tool it lacks is dropped, never added.
    expect(await toolsOf(f.parent)).toEqual(
      expect.arrayContaining(["read", "bash", "edit", "write"]),
    );
    await f.manager.sendPrompt(f.parent.id, "Narrow it");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "narrow",
    );
    const narrow = f.storage.listSessions().find((session) => session.name === "Narrow")!;
    expect(await toolsOf(narrow)).toEqual(["edit"]);
  });

  it("adopts a worktree by id and refuses another workspace's", async () => {
    const other = join(makeTempDir("oppi-durable-other-ws-"), "repo");
    mkdirSync(other, { recursive: true });
    gitIn(other, ["init", "--initial-branch=main"]);
    gitIn(other, ["config", "user.email", "oppi-test@example.invalid"]);
    gitIn(other, ["config", "user.name", "Oppi Test"]);
    writeFileSync(join(other, "README.md"), "other\n");
    gitIn(other, ["add", "README.md"]);
    gitIn(other, ["commit", "-m", "initial"]);
    let adoptedId = "";
    let strangerId = "";
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("REVIEWER_DONE");
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Review the worker"))
          return spawnCall({
            name: "Reviewer",
            task: "REVIEW_TASK",
            worktree: adoptedId,
            wait: true,
          });
        if (text.includes("Borrow the stranger"))
          return spawnCall({ name: "Stranger", task: "T", worktree: strangerId, wait: true });
        if (text.includes("REVIEW_TASK")) return toolCall("bash", { command: "pwd" });
        return fauxAssistantMessage("PARENT_DONE");
      }),
      { git: true },
    );
    const adopted = await createWorkspaceWorktree(
      f.workspace,
      { branch: "review/worker-source" },
      { dataDir: f.dir },
    );
    const otherWorkspace = f.storage.createWorkspace({ name: "Other", hostMount: other });
    const stranger = await createWorkspaceWorktree(
      otherWorkspace,
      { branch: "review/stranger" },
      { dataDir: f.dir },
    );
    adoptedId = adopted.id;
    strangerId = stranger.id;
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Review the worker's source");
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "adopt");
    const reviewer = f.storage.listSessions().find((session) => session.name === "Reviewer")!;
    expect(reviewer.worktreeId).toBe(adopted.id);
    expect((await toolResults(harness, conversationOf(f.storage, reviewer)))[0]!.text.trim()).toBe(
      adopted.path,
    );
    expect(existsSync(adopted.path)).toBe(true);

    await f.manager.sendPrompt(f.parent.id, "Borrow the stranger's");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 2,
      "refusal",
    );
    const refused = (await toolResults(harness, parentConversation))[1]!;
    expect(refused).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      isError: true,
    });
    expect(refused.text).toContain("is not a worktree of workspace");
    expect(existsSync(stranger.path)).toBe(true);
  });

  it("runs a child in another workspace's main checkout, shows it in the parent's pill and list, and wakes the parent with its answer", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("REMOTE_DONE");
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({ name: "Remote", task: "REMOTE_TASK", workspace: "Other" });
        if (text.includes("Show them")) return subagentCall("list");
        if (text.includes("Again"))
          return subagentCall("send", { name: "Remote", message: "AGAIN_TASK" });
        return toolCall("bash", { command: "pwd" });
      }),
      { git: true },
    );
    const repo = otherRepo();
    const other = f.storage.createWorkspace({ name: "Other", hostMount: repo });
    // The parent runs in a worktree of its own workspace, which its child must not inherit.
    const own = await createWorkspaceWorktree(
      f.workspace,
      { branch: "lead/own" },
      { dataDir: f.dir },
    );
    f.parent.worktreeId = own.id;
    f.storage.saveSession(f.parent);
    // Its project's own system prompt files, which its trusted checkout puts in its base prompt.
    mkdirSync(join(own.path, ".pi"), { recursive: true });
    writeFileSync(join(own.path, ".pi", "SYSTEM.md"), "OWN_PROJECT_SYSTEM_PROMPT");
    writeFileSync(join(own.path, ".pi", "APPEND_SYSTEM.md"), "OWN_PROJECT_APPEND_PROMPT");
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const parentBase = (await harness.snapshot(BasePromptDoc, parentConversation, context))!;
    expect(parentBase.preamble).toContain("OWN_PROJECT_SYSTEM_PROMPT");
    expect(parentBase.addendum).toContain("OWN_PROJECT_APPEND_PROMPT");
    const parentAnswers = async () =>
      (
        await (await harness.conversation(parentConversation, context))!.entries(
          {},
          200,
          undefined,
          context,
        )
      ).items.flatMap((entry) =>
        entry.model?.[0]?.role === "assistant" ? [textOf(entry.model[0])] : [],
      );
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the child's report",
    );

    // The child is a Session of the other workspace, in the parent's store and thread.
    const child = f.storage.listSessions().find((session) => session.name === "Remote")!;
    expect(child).toMatchObject({
      workspaceId: other.id,
      launch: {
        parentSessionId: f.parent.id,
        target: { workspaceId: other.id, runtime: "host" },
      },
    });
    expect(child.worktreeId).toBeUndefined();
    expect(child.launch?.target?.worktreeId).toBeUndefined();
    expect(durableStoreId(child)).toBe(durableStoreId(f.storage.getSession(f.parent.id)!));
    const childConversation = conversationOf(f.storage, child);
    // It ran in that workspace's main checkout, and its instructions say so.
    const ranIn = (await toolResults(harness, childConversation))[0]!.text.trim();
    expect(realpathSync(ranIn)).toBe(realpathSync(repo));
    const childAgent = await harness.snapshot(AgentDoc, childConversation, context);
    const childBase = await harness.snapshot(BasePromptDoc, childConversation, context);
    expect(realpathSync(childAgent!.cwd!)).toBe(realpathSync(repo));
    // Its prompt starts from Pi's base for that workspace, not from its parent's project files.
    expect(childBase?.preamble).toMatch(/^You are a coding assistant running inside pi/);
    expect(childBase?.preamble).not.toContain("OWN_PROJECT_SYSTEM_PROMPT");
    expect(childBase?.addendum ?? "").not.toContain("OWN_PROJECT_APPEND_PROMPT");

    // Its answer came back as a report, and the report woke the parent.
    expect((await reports(harness, parentConversation))[0]).toContain("REMOTE_DONE");
    await until(async () => (await parentAnswers()).includes("NOTED"), "the parent's turn");
    // The parent's record names where it runs, and the pill has its row.
    expect(
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Remote,
    ).toMatchObject({ sessionId: child.id, workspace: { id: other.id, name: "Other" } });
    await until(
      async () => (await pillRowsOf(harness, parentConversation))[0]?.state === "success",
      "the child's finished row",
    );
    expect((await pillRowsOf(harness, parentConversation))[0]).toMatchObject({
      id: child.id,
      title: "Remote",
      link: `oppi://session/${child.id}`,
    });

    // `list` names the workspace, and `send` reaches the child where it runs.
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await f.manager.sendPrompt(f.parent.id, "Show them");
    await until(
      async () =>
        (await toolResults(harness, parentConversation)).some((result) =>
          result.text.includes("Remote |"),
        ),
      "list",
    );
    const listed = (await toolResults(harness, parentConversation)).find((result) =>
      result.text.includes("Remote |"),
    )!;
    expect(listed.text).toContain(`session: ${child.id} | workspace: Other`);
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    await f.manager.sendPrompt(f.parent.id, "Again please");
    await until(
      async () => (await reports(harness, parentConversation)).length === 2,
      "the answer to the message",
    );
    const again = (await toolResults(harness, childConversation))[1]!.text.trim();
    expect(realpathSync(again)).toBe(realpathSync(repo));
    // Nothing of it touched the parent's workspace.
    expect(await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).toHaveLength(2);
    expect(await listWorkspaceWorktrees(other, { dataDir: f.dir })).toHaveLength(1);
  });

  it("branches a child's new worktree in another workspace from that workspace's HEAD", async () => {
    let otherId = "";
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName === "bash") return fauxAssistantMessage("WORKER_DONE");
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Delegate"))
          return spawnCall({
            name: "Worker",
            task: "WORK_COMMIT",
            workspace: otherId,
            worktree: "new",
            wait: true,
          });
        return toolCall("bash", {
          command: "pwd && printf 'work\\n' > work.txt && git add work.txt && git commit -qm work",
        });
      }),
      { git: true },
    );
    const repo = otherRepo();
    const other = f.storage.createWorkspace({ name: "Other", hostMount: repo });
    otherId = other.id;
    // The parent's HEAD is a commit the other repository does not have.
    writeFileSync(join(f.repo, "ahead.txt"), "ahead\n");
    gitIn(f.repo, ["add", "ahead.txt"]);
    gitIn(f.repo, ["commit", "-m", "ahead"]);
    const otherHead = gitIn(repo, ["rev-parse", "HEAD"]);
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate it");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "spawn");
    const [result] = await toolResults(harness, parentConversation);
    expect(result!.isError, result!.text).toBeFalsy();
    const child = f.storage.listSessions().find((session) => session.name === "Worker")!;
    expect(child.workspaceId).toBe(other.id);
    expect(child.worktreeId).toMatch(/^wt_/);
    // The worktree is the other workspace's, on a branch of its repository from its HEAD.
    const worktree = (await listWorkspaceWorktrees(other, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    expect(worktree.branch).toBe("subagent/worker");
    expect(worktree.path).toContain(join("worktrees", other.id));
    expect(gitIn(worktree.path, ["rev-parse", "HEAD~1"])).toBe(otherHead);
    expect(
      (await harness.snapshot(Subagents, parentConversation, context))?.children.Worker?.worktree,
    ).toMatchObject({ id: worktree.id, base: otherHead });
    // The child ran and committed there, and its answer reports that worktree.
    const ranIn = (await toolResults(harness, conversationOf(f.storage, child)))[0]!.text
      .trim()
      .split("\n")[0]!;
    expect(realpathSync(ranIn)).toBe(realpathSync(worktree.path));
    expect(result!.text).toContain("WORKER_DONE");
    expect(result!.text).toContain(`worktree: subagent/worker \u00b7 ${worktree.id}`);
    expect(result!.text).toContain("1 commit ahead");
    // Neither main checkout changed, and the parent's repository got no branch or worktree.
    expect(gitIn(repo, ["status", "--porcelain"])).toBe("");
    expect(existsSync(join(repo, "work.txt"))).toBe(false);
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
    expect(gitIn(f.repo, ["branch", "--list", "subagent/worker"])).toBe("");
    expect(await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).toHaveLength(1);
  });

  it("resolves a spawn's workspace by id or unique name and refuses the ones it may not reach", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Reach"))
          return spawnCall({ name: "Lost", task: "LOST_TASK", workspace: "Nowhere" });
        return fauxAssistantMessage("OK");
      }),
      { git: true },
    );
    const other = f.storage.createWorkspace({ name: "Other", hostMount: otherRepo() });
    const twins = ["a", "b"].map((suffix) =>
      f.storage.createWorkspace({
        name: "Twin",
        hostMount: makeTempDir(`oppi-durable-twin-${suffix}-`),
      }),
    );
    const box = f.storage.createWorkspace({
      name: "Box",
      hostMount: makeTempDir("oppi-durable-box-"),
      runtime: "sandbox",
    });
    const mine = await createWorkspaceWorktree(
      f.workspace,
      { branch: "review/mine" },
      { dataDir: f.dir },
    );
    const theirs = await createWorkspaceWorktree(
      other,
      { branch: "review/theirs" },
      { dataDir: f.dir },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    const parent = (await harness.conversation(parentConversation, context))!;
    const agent = await parent.agent(context);
    const sessions = (await f.threads()).forCaller(await f.owner(), parentConversation);

    const elsewhere = { id: other.id, name: "Other" };
    await expect(sessions.resolveWorkspace(other.id)).resolves.toEqual(elsewhere);
    await expect(sessions.resolveWorkspace(" Other ")).resolves.toEqual(elsewhere);
    // The caller's own workspace is no other one: the spawn runs as without `workspace`.
    await expect(sessions.resolveWorkspace(f.workspace.id)).resolves.toBeUndefined();
    await expect(sessions.resolveWorkspace(f.workspace.name)).resolves.toBeUndefined();
    await expect(sessions.resolveWorkspace("Nowhere")).rejects.toThrow(
      "Workspace not found: Nowhere",
    );
    // An ambiguous name says so and offers the ids, whichever order the store lists them in.
    const ambiguous = await sessions
      .resolveWorkspace("Twin")
      .catch((error: Error) => error.message);
    expect(ambiguous).toContain("Workspace reference is ambiguous: 2 workspaces are named Twin");
    for (const twin of twins) expect(ambiguous).toContain(twin.id);
    // A sandbox workspace takes no child, by name or by an id handed straight to the host.
    const sandboxed = "Workspace Box is a sandbox workspace";
    await expect(sessions.resolveWorkspace("Box")).rejects.toThrow(sandboxed);
    await expect(sessions.resolveAgent({ workspaceId: box.id }, agent)).rejects.toThrow(sandboxed);
    await expect(sessions.planWorktree("new", "Boxed", "call-box", box.id)).rejects.toThrow(
      sandboxed,
    );
    // A worktree id is one of the target workspace's, never one of the caller's.
    await expect(
      sessions.planWorktree({ id: mine.id }, "Mine", "call-mine", other.id),
    ).rejects.toThrow(`Worktree ${mine.id} is not a worktree of workspace Other`);
    await expect(
      sessions.planWorktree({ id: theirs.id }, "Theirs", "call-theirs", other.id),
    ).resolves.toEqual({ mode: "adopt", id: theirs.id, workspaceId: other.id });

    // A refusal is the spawn's error result, and no child exists.
    await f.manager.sendPrompt(f.parent.id, "Reach out");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "the refusal",
    );
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      isError: true,
      text: expect.stringContaining("Workspace not found: Nowhere"),
    });
    expect(f.storage.listSessions().map((session) => session.id)).toEqual([f.parent.id]);

    // A sandbox session reaches no workspace but its own, and learns of no other one.
    await parent.waitForIdle(context);
    await harness.commit(async (tx) => {
      const runtime = await tx.doc(DurableRuntime, parentConversation);
      runtime.kind = "sandbox";
      runtime.workspaceId = f.workspace.id;
    }, context);
    const confined = "A sandbox session can only spawn children in its own workspace";
    await expect(sessions.resolveWorkspace("Other")).rejects.toThrow(confined);
    await expect(sessions.resolveWorkspace("Nowhere")).rejects.toThrow(confined);
    await expect(sessions.resolveWorkspace(f.workspace.name)).resolves.toBeUndefined();
    await expect(sessions.resolveAgent({ workspaceId: other.id }, agent)).rejects.toThrow(confined);
  });

  it("gives a nested child its parent's worktree", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("LEAD_ANSWER");
        if (text.includes("Delegate lead"))
          return spawnCall({
            name: "Lead",
            task: "LEAD_TASK",
            worktree: "new",
            wait: true,
            allowNestedDelegation: true,
          });
        if (text.includes("LEAD_TASK"))
          return spawnCall({ name: "Mid", task: "MID_TASK", wait: true });
        return fauxAssistantMessage("MID_ANSWER");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    await f.manager.sendPrompt(f.parent.id, "Delegate lead");
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await until(async () => (await toolResults(harness, parentConversation)).length === 1, "lead");
    const lead = f.storage.listSessions().find((session) => session.name === "Lead")!;
    const mid = f.storage.listSessions().find((session) => session.name === "Mid")!;
    const cwdOf = async (session: Session) =>
      (await harness.snapshot(AgentDoc, conversationOf(f.storage, session), context))?.cwd;
    expect(lead.worktreeId).toMatch(/^wt_/);
    expect(mid.worktreeId).toBe(lead.worktreeId);
    expect(mid.launch?.parentSessionId).toBe(lead.id);
    // The nested child runs in the same checkout, under the same path.
    expect(await cwdOf(mid)).toBe(await cwdOf(lead));
    expect(await cwdOf(mid)).toContain(join("worktrees", f.workspace.id));
  });

  it("refuses a worktree from a sandbox parent before any child exists", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        if (text.includes("Worktree it"))
          return spawnCall({ name: "Sand", task: "SAND_TASK", worktree: "new" });
        return fauxAssistantMessage("OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await harness.commit(async (tx) => {
      const runtime = await tx.doc(DurableRuntime, parentConversation);
      runtime.kind = "sandbox";
      runtime.workspaceId = f.workspace.id;
    }, context);
    (await f.owner()).bindSandboxEnv(parentConversation, new NodeExecutionEnv({ cwd: f.dir }));

    await f.manager.sendPrompt(f.parent.id, "Worktree it");
    await until(
      async () => (await toolResults(harness, parentConversation)).length === 1,
      "worktree refusal",
    );
    expect((await toolResults(harness, parentConversation))[0]).toMatchObject({
      toolName: expect.stringMatching(/^subagent__/),
      isError: true,
      text: expect.stringContaining("sandbox session cannot spawn a worktree child"),
    });
    expect(f.storage.listSessions().map((session) => session.id)).toEqual([f.parent.id]);
    expect(await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).toHaveLength(1);
  });

  it("fails a worktree child closed when its worktree is gone, never in the main checkout", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("[session")) return fauxAssistantMessage("NOTED");
        const toolName = (last as { toolName?: string }).toolName;
        if (toolName?.startsWith("subagent__")) return fauxAssistantMessage("PARENT_DONE");
        if (text.includes("Spawn"))
          return spawnCall({ name: "Gone", task: "GONE_TASK", worktree: "new" });
        if (text.includes("Message it"))
          return subagentCall("send", { name: "Gone", message: "AGAIN" });
        return fauxAssistantMessage("CHILD_OK");
      }),
      { git: true },
    );
    await f.manager.startSession(f.parent.id, f.workspace);
    const harness = await f.harness();
    const parentConversation = conversationOf(f.storage, f.parent);
    await f.manager.sendPrompt(f.parent.id, "Spawn it");
    await until(
      async () => (await reports(harness, parentConversation)).length === 1,
      "the child's report",
    );
    const child = f.storage.listSessions().find((session) => session.name === "Gone")!;
    const worktree = (await listWorkspaceWorktrees(f.workspace, { dataDir: f.dir })).find(
      (candidate) => candidate.id === child.worktreeId,
    )!;
    await (await harness.conversation(parentConversation, context))!.waitForIdle(context);
    rmSync(worktree.path, { recursive: true, force: true });

    await f.manager.sendPrompt(f.parent.id, "Message it");
    await until(
      async () =>
        (await userTexts(harness, parentConversation)).some((text) =>
          text.includes("could not start:"),
        ),
      "the failure report",
    );
    const failure = (await userTexts(harness, parentConversation)).find((text) =>
      text.includes("could not start:"),
    )!;
    expect(failure).toContain("Gone");
    expect(failure).toContain("worktree is no longer available");
    // Nothing ran in the main checkout instead.
    expect(gitIn(f.repo, ["status", "--porcelain"])).toBe("");
    expect(existsSync(join(f.repo, "work.txt"))).toBe(false);
  });
});
