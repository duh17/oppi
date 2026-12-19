import { mkdirSync, existsSync, readFileSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it, vi } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { obj } from "@earendil-works/pi-schema";
import {
  Harness,
  ToolTask,
  AssistantEntry,
  InboxDoc,
  LiveDoc,
  type ConversationId,
  type LiveState,
  type ToolRegistration,
} from "@earendil-works/pi-durable";
import { CodingTools } from "@earendil-works/pi-durable/tools";
import { NodeExecutionEnv } from "@earendil-works/pi-durable/env/node";
import { SdkBackend } from "../src/sdk-backend.js";
import { resolveSandboxGuestCwd } from "../src/workspace-folder.js";
import type { GondolinVm } from "../src/gondolin-ops.js";
import { DurableBackend } from "../src/durable-backend.js";
import { Storage } from "../src/storage.js";
import { SessionManager } from "../src/sessions.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import type { WorkspaceRuntime } from "../src/workspace-runtime.js";
import { DurableHarness, SessionHost } from "../src/durable-harness.js";
import { durableStoreDir, durableStoreLockPath } from "../src/durable-store.js";
import { DURABLE_FAILURE_ENTRY_KIND } from "../src/durable-failure-cards.js";
import { readDurableTrace } from "../src/durable-history.js";
import {
  queueOrphanedSessionsForRestart,
  recordLiveSessionsForRestart,
} from "../src/session-restart-resume.js";
import type { ChatAttachmentRef, ServerMessage, Session } from "../src/types.js";
import { DurableJobs } from "../plugins/background-jobs/contract.js";
import { GondolinExecutionEnv } from "../src/durable-gondolin-env.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { RouteContext } from "../src/routes/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { pngFixture } from "./harness/image-fixtures.js";
import {
  answer,
  attachHost,
  backend,
  crashImage,
  crashedQueuedTools,
  createDurableSession,
  fixture,
  harnesses,
  installServerDurableHooks,
  managers,
  mockDurableOpen,
  observe,
  openHarness,
  restoreStarts,
  sessionRoute,
} from "./helpers/server-durable-harness.js";

installServerDurableHooks();

describe("server durable managed runtime: lifecycle, sandbox, and recovery", () => {
  it("enrolls sandbox sessions without SDK fallback, reads guest images and refuses runtime changes", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall("write", { path: "note.txt", content: "guest only" }),
          fauxToolCall("read", { path: "image.png" }),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("done"),
    ]);
    f.workspace.runtime = "sandbox";
    f.storage.updateWorkspace(f.workspace.id, { runtime: "sandbox" });
    const root = resolveSandboxGuestCwd(f.workspace);
    const png = Buffer.from(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
      "base64",
    );
    const files = new Map<string, Buffer>([[`${root}/image.png`, png]]);
    const vm: GondolinVm = {
      fs: {
        mkdir: async () => {},
        access: async (path) => {
          if (path !== root && !files.has(path)) throw new Error("ENOENT");
        },
        readFile: async (path) => {
          const bytes = files.get(path);
          if (!bytes) throw new Error("ENOENT");
          return bytes;
        },
        writeFile: async (path, content) => {
          files.set(path, Buffer.from(content));
        },
      },
      exec: (argv) =>
        Object.assign(
          Promise.resolve({
            ok: true,
            exitCode: 0,
            stdout: argv.includes("oppi-realpath") ? `${argv.at(-1)}\0` : "",
            stdoutBuffer: argv.includes("oppi-realpath")
              ? Buffer.from(`${argv.at(-1)}\0`)
              : Buffer.alloc(0),
          }),
          {
            async *output() {},
            write() {},
            end() {},
          },
        ),
    };
    const ensure = vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    const sdk = vi.spyOn(SdkBackend, "create");
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const conversation = (await harness.conversation(id, context))!;
    const agent = await conversation.agent(context);
    expect(agent.cwd).toBe(root);
    expect(agent.tools.map((tool) => tool.name)).toEqual([
      "read",
      "write",
      "edit",
      "bash",
      "ask",
      "background_job__start",
      "background_job__cancel",
      "sqlite_schema",
      "sqlite_query",
      "subagent__spawn",
      "subagent__send",
      "subagent__wait",
      "subagent__stop",
      "subagent__list",
    ]);
    const settled = await (
      await conversation.submit({ type: "input", content: "write and read" }, context)
    ).wait(context);
    expect(settled.status).toBe("done");
    expect(files.get(`${root}/note.txt`)?.toString()).toBe("guest only");
    expect(existsSync(join(f.dir, "note.txt"))).toBe(false);
    const page = await conversation.entries({}, 40, undefined, context);
    const image = page.items
      .flatMap((entry) => entry.model ?? [])
      .find((message) => message.role === "toolResult" && message.toolName === "read");
    expect(image).toMatchObject({
      isError: false,
      content: expect.arrayContaining([
        expect.objectContaining({ type: "image", mimeType: "image/png" }),
      ]),
    });
    expect(ensure).toHaveBeenCalledOnce();
    expect(sdk).not.toHaveBeenCalled();
    await f.manager.stopSession(f.session.id);
    f.workspace.runtime = "host";
    f.storage.updateWorkspace(f.workspace.id, { runtime: "host" });
    await expect(f.manager.startSession(f.session.id, f.workspace)).rejects.toThrow(
      "cannot switch execution runtime",
    );
    expect(sdk).not.toHaveBeenCalled();
  });

  it.each(["live", "stopped", "workspace-gone"] as const)(
    "real startup fences user-stopped background jobs and resumes idle live ones (%s)",
    async (mode) => {
      // A queued session whose workspace is gone is fenced like a stopped one.
      const stopped = mode === "stopped";
      const fenced = mode !== "live";
      const f = await fixture([
        fauxAssistantMessage(
          [fauxToolCall("background_job__start", { command: "controlled startup job" })],
          { stopReason: "toolUse" },
        ),
        fauxAssistantMessage("STARTED"),
        fauxAssistantMessage("INTERRUPTED_RESULT_RECEIVED"),
      ]);
      let entered!: () => void;
      const started = new Promise<void>((resolve) => {
        entered = resolve;
      });
      let executions = 0;
      vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
        async (_command, _options, execContext) => {
          executions++;
          entered();
          // Harness detach models process loss, not a successful guest/host kill.
          return await new Promise((_resolve, reject) => {
            execContext.abortSignal!.addEventListener(
              "abort",
              () => reject(execContext.abortSignal!.reason),
              { once: true },
            );
          });
        },
      );
      let harness = await openHarness(f.dir, f.models);
      const first = await backend(harness, f.models, f.session, f.dir);
      const id = f.session.serverDurable!.conversationId! as ConversationId;
      let root = (await harness.conversation(id, context))!;
      await first.prompt("Start a conversation-owned job");
      await started;
      await root.waitForIdle(context);
      const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
      f.session.status = "ready";
      f.storage.saveSession(f.session);
      const opening = mockDurableOpen(harness, f.models);
      if (stopped) {
        await f.manager.startSession(f.session.id, f.workspace);
        await f.manager.stopSession(f.session.id);
        expect(f.storage.getSession(f.session.id)?.status).toBe("stopped");
        // Ordinary Stop preserves the running execution in this process.
        expect((await harness.getTask(job.taskId, context))?.abortRequested).toBe(false);
      }
      await first.detachForRestart();
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      await harness.close(context);
      harnesses.splice(harnesses.indexOf(harness), 1);
      harness = await openHarness(f.dir, f.models);
      opening.use(harness);
      expect((await harness.inspect(context)).scheduling).toBe("paused");
      const storage = new Storage(f.dir);
      queueOrphanedSessionsForRestart(storage);
      expect(storage.listRestartResume().map((entry) => entry.sessionId)).toEqual(
        stopped ? [] : [f.session.id],
      );
      if (mode === "workspace-gone") storage.deleteWorkspace(f.workspace.id);
      const restarted = new SessionManager(storage);
      managers.push(restarted);
      await restarted.resumeDurableSessions();
      // A stopped session is not in the resume queue, so startup does not open
      // its store. The leftover job is fenced on the next open.
      if (stopped)
        expect(
          await restarted.durableAccess.getServerDurableTracePage(f.session.id, {}),
        ).not.toBeNull();
      root = (await harness.conversation(id, context))!;
      await harness.waitForTask(job.taskId, context);
      await root.waitForIdle(context);
      const reports = (await root.context(context)).messages.filter(
        (message) =>
          message.role === "user" &&
          JSON.stringify(message.content).includes("Background job bash-1 was interrupted"),
      );
      expect(executions).toBe(1);
      expect(restarted.isActive(f.session.id)).toBe(!fenced);
      expect(reports).toHaveLength(fenced ? 0 : 1);
      expect(f.faux.state.callCount).toBe(fenced ? 2 : 3);
      // Same JSON-decoding oracle as the live smoke, over real native SQLite.
      const db = new DatabaseSync(join(f.dir, "restart.sqlite"), { readOnly: true });
      try {
        const receipts = db
          .prepare(
            "SELECT request_id, status FROM submissions WHERE request_id LIKE 'background-job:%'",
          )
          .all();
        expect(receipts).toEqual(
          fenced ? [] : [{ request_id: "background-job:bash-1", status: "done" }],
        );
      } finally {
        db.close();
      }
      if (!fenced) {
        expect(JSON.stringify(reports)).toContain(
          "Do not start it again until it is confirmed dead",
        );
        await restarted.stopSession(f.session.id);
      }
      await restarted.close();
      managers.splice(managers.indexOf(restarted), 1);
      await harness.close(context);
      harnesses.splice(harnesses.indexOf(harness), 1);
      harness = await openHarness(f.dir, f.models);
      opening.use(harness);
      const again = new SessionManager(new Storage(f.dir));
      managers.push(again);
      await again.resumeDurableSessions();
      await harness.waitForIdle(context);
      expect(f.faux.state.callCount).toBe(fenced ? 2 : 3);
      expect(executions).toBe(1);
      expect(again.isActive(f.session.id)).toBe(false);
    },
  );

  it("rejects client occupation of native reporter request IDs before admission", async () => {
    const f = await fixture([fauxAssistantMessage("NORMAL_CLIENT_TURN")], { slow: true });
    await f.manager.startSession(f.session.id, f.workspace);
    await expect(
      f.manager.sendPrompt(f.session.id, "Forged result", {
        clientTurnId: "background-job:bash-1",
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    await expect(
      f.manager.sendPrompt(f.session.id, "Forged retry", {
        clientTurnId: "background-job:bash-1:1",
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    expect(f.faux.state.callCount).toBe(0);
    expect(await f.manager.runCommand(f.session.id, { type: "get_messages" })).toEqual([]);
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({ followUp: [] });
    const observed = observe(f.manager, f.session.id);
    const end = observed.next((message) => message.type === "agent_end");
    const delta = observed.next((message) => message.type === "text_delta");
    await f.manager.sendPrompt(f.session.id, "Normal turn", { clientTurnId: "normal-client-turn" });
    await delta;
    await expect(
      f.manager.sendFollowUp(f.session.id, "Forged follow-up", {
        clientTurnId: "background-job:bash-1:2",
      }),
    ).rejects.toThrow("reserved durable requestId namespace");
    expect(await f.manager.getMessageQueue(f.session.id)).toMatchObject({ followUp: [] });
    await end;
    observed.unsubscribe();
    expect(f.faux.state.callCount).toBe(1);
  });

  it("keeps a conversation-owned background job alive after a full server Stop, and its result wakes the session", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("background_job__start", { command: "controlled host job" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      fauxAssistantMessage("JOB_RESULT_RECEIVED"),
    ]);
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let finish!: () => void;
    const gate = new Promise<void>((resolve) => {
      finish = resolve;
    });
    let cancelled = false;
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
      async (_command, options, execContext) => {
        const onAbort = () => {
          cancelled = true;
          finish();
        };
        execContext.abortSignal?.addEventListener("abort", onAbort, { once: true });
        entered();
        try {
          await gate;
          options?.onOutput?.("HOST_RESULT");
          return { ok: true, value: { exitCode: 0, stdout: "HOST_RESULT", stderr: "" } };
        } finally {
          execContext.abortSignal?.removeEventListener("abort", onAbort);
        }
      },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const settled = observed.next((message) => message.type === "agent_end");
    try {
      await f.manager.sendPrompt(f.session.id, "Start background job");
      await started;
      await settled;
      const { harness } = await opening.mock.results[0]!.value;
      const id = f.storage.getSession(f.session.id)!.serverDurable!
        .conversationId as ConversationId;
      const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
      await f.manager.stopSession(f.session.id);
      expect(cancelled).toBe(false);
      expect(
        (await harness.inspect(context)).tasks.find(({ record }) => record.id === job.taskId)
          ?.record.state.status,
      ).toBe("running");
      expect(f.manager.isActive(f.session.id)).toBe(false);
      finish();
      await harness.waitForTask(job.taskId, context);
      // The stopped session started again for the result before it was submitted.
      expect(f.manager.isActive(f.session.id)).toBe(true);
      await (await harness.conversation(id, context))!.waitForIdle(context);
      expect(f.faux.state.callCount).toBe(3);
      const history = (await f.manager.runCommand(f.session.id, {
        type: "get_messages",
      })) as Array<{ role: string; content: unknown }>;
      expect(
        history.filter(
          (message) =>
            message.role === "user" &&
            JSON.stringify(message.content).includes("Background job bash-1"),
        ),
      ).toHaveLength(0);
      const conversation = (await harness.conversation(id, context))!;
      const modelHistory = (await conversation.context(context)).messages;
      expect(
        modelHistory.filter(
          (message) =>
            message.role === "user" && JSON.stringify(message.content).includes("HOST_RESULT"),
        ),
      ).toHaveLength(1);
      const trace = await readDurableTrace(harness, id, "full");
      expect(
        trace.filter((event) => event.presentation?.title === "Background job bash-1"),
      ).toEqual([
        expect.objectContaining({
          type: "system",
          presentation: expect.objectContaining({ status: "completed" }),
        }),
      ]);
      expect(JSON.stringify(trace)).not.toContain("HOST_RESULT");
      const output = trace.find((event) => event.presentation?.output)!.presentation!.output!;
      const dispatch = createSessionRoutes(
        {
          storage: f.storage,
          sessions: f.manager,
          sessionRuntimes: new SessionRuntimes(f.storage, f.manager, {} as never),
          ensureSessionContextWindow: (session: Session) => session,
        } as unknown as RouteContext,
        createRouteHelpers(),
      );
      for (const [path, status] of [
        [
          `/workspaces/${f.workspace.id}/sessions/${f.session.id}/input-card-output/${output.entryId}`,
          200,
        ],
        [`/workspaces/wrong/sessions/${f.session.id}/input-card-output/${output.entryId}`, 404],
        [`/workspaces/${f.workspace.id}/sessions/${f.session.id}/input-card-output/999999`, 404],
      ] as const) {
        const res = makeResponse();
        expect(
          await dispatch({
            method: "GET",
            path,
            url: new URL(path, "http://localhost"),
            req: makeRequest(),
            res: res as never,
          }),
        ).toBe(true);
        expect(res.statusCode).toBe(status);
        if (status === 200) expect(JSON.parse(res.body)).toEqual({ output: "HOST_RESULT" });
      }
      expect(
        history.filter(
          (message) =>
            message.role === "assistant" &&
            JSON.stringify(message.content).includes("JOB_RESULT_RECEIVED"),
        ),
      ).toHaveLength(1);
    } finally {
      finish();
      observed.unsubscribe();
    }
  });

  it("auto-stops an idle autoStop session whose job result a Stop kept queued", async () => {
    let holding!: () => void;
    const held = new Promise<void>((resolve) => {
      holding = resolve;
    });
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("background_job__start", { command: "controlled host job" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      async (_transcript, options) => {
        holding();
        await new Promise<void>((_resolve, reject) => {
          options!.signal!.addEventListener("abort", () => reject(options!.signal!.reason), {
            once: true,
          });
        });
        return fauxAssistantMessage("Must not finish the interrupted turn");
      },
      fauxAssistantMessage("JOB_RESULT_RECEIVED"),
    ]);
    const row = f.storage.getSession(f.session.id)!;
    row.launch = { ...row.launch, autoStop: true };
    f.storage.saveSession(row);
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let finish!: () => void;
    const gate = new Promise<void>((resolve) => {
      finish = resolve;
    });
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(async (_command, options) => {
      entered();
      await gate;
      options?.onOutput?.("HOST_RESULT");
      return { ok: true, value: { exitCode: 0, stdout: "HOST_RESULT", stderr: "" } };
    });
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    try {
      const settled = observed.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, "Start background job");
      await started;
      await settled;
      // The running job holds the session: its result will wake it.
      expect(f.manager.isActive(f.session.id)).toBe(true);
      const { harness } = await opening.mock.results[0]!.value;
      const id = f.storage.getSession(f.session.id)!.serverDurable!
        .conversationId as ConversationId;
      await f.manager.sendPrompt(f.session.id, "Hold a turn");
      await held;
      const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
      finish();
      // The runner ends once the result is admitted, queued behind the held turn.
      await harness.waitForTask(job.taskId, context);
      await f.manager.sendAbort(f.session.id);
      // Stop keeps the result queued for the next message, and it does not hold the session.
      await vi.waitFor(() => expect(f.manager.isActive(f.session.id)).toBe(false), {
        timeout: 8_000,
      });
      expect(f.faux.state.callCount).toBe(3);
      // Its idle store closed with it; opening it again fences the stopped conversation, and the
      // result, which starts no run, stays for the next message.
      await f.manager.startSession(f.session.id, f.workspace);
      const { harness: reopened } = await opening.mock.results.at(-1)!.value;
      expect(reopened).not.toBe(harness);
      expect((await reopened.snapshot(InboxDoc, id, context))!.items).toEqual([
        expect.objectContaining({ mode: "followUp", onAbort: "keep" }),
      ]);
      // The next message joins the kept result: one turn reads the result, then the message, and
      // answers once. The model never spends a turn on the result before it sees the message.
      const next = observe(f.manager, f.session.id);
      const settledAgain = next.next((message) => message.type === "agent_settled");
      await f.manager.sendPrompt(f.session.id, "Next message");
      await settledAgain;
      next.unsubscribe();
      expect(f.faux.state.callCount).toBe(4);
      const messages = (await (await reopened.conversation(id, context))!.context(context))
        .messages;
      const result = messages.findIndex((message) =>
        JSON.stringify(message.content).includes("HOST_RESULT"),
      );
      expect(
        messages.slice(result).map((message) => {
          const text = JSON.stringify(message.content);
          return text.includes("HOST_RESULT")
            ? "result"
            : text.includes("Next message")
              ? "next"
              : text.includes("JOB_RESULT_RECEIVED")
                ? "answer"
                : message.role;
        }),
      ).toEqual(["result", "next", "answer"]);
    } finally {
      finish();
      observed.unsubscribe();
    }
  });

  it("kills a deleted session's background job instead of starting a turn nobody watches", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("background_job__start", { command: "controlled host job" })],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("STARTED"),
      fauxAssistantMessage("UNATTENDED_TURN"),
    ]);
    let entered!: () => void;
    const started = new Promise<void>((resolve) => {
      entered = resolve;
    });
    let cancelled = false;
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
      async (_command, _options, execContext) => {
        entered();
        await new Promise<void>((resolve) => {
          execContext.abortSignal?.addEventListener(
            "abort",
            () => {
              cancelled = true;
              resolve();
            },
            { once: true },
          );
        });
        return { ok: false, error: { code: "aborted", message: "aborted" } } as never;
      },
    );
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const observed = observe(f.manager, f.session.id);
    const settled = observed.next((message) => message.type === "agent_settled");
    await f.manager.sendPrompt(f.session.id, "Start background job");
    await started;
    await settled;
    observed.unsubscribe();
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId as ConversationId;
    const job = (await harness.snapshot(DurableJobs, id, context))!.jobs[0]!;
    // A fork keeps the store open after the source goes, so the job's runner would live on.
    const { messages: forkPoints } = (await f.manager.runCommand(f.session.id, {
      type: "get_fork_messages",
    })) as { messages: Array<{ entryId: string }> };
    const route = sessionRoute(f.manager, f.storage);
    const base = `/workspaces/${f.workspace.id}/sessions/${f.session.id}`;
    const forked = await route("POST", `${base}/fork`, { entryId: forkPoints[0]!.entryId });
    expect(forked.statusCode).toBe(201);
    const fork = (JSON.parse(forked.body) as { session: Session }).session;
    const storeId = f.storage.getSession(f.session.id)!.serverDurable!.storeId;
    expect(storeId).toBeDefined();
    expect(fork.serverDurable?.storeId).toBe(storeId);

    expect((await route("DELETE", base)).statusCode).toBe(200);
    // The job was killed and its runner ended without a report; no turn ran for it.
    expect(cancelled).toBe(true);
    await harness.waitForTask(job.taskId, context);
    expect((await harness.snapshot(DurableJobs, id, context))!.jobs[0]).toMatchObject({
      status: "cancelled",
      delivered: true,
    });
    await (await harness.conversation(id, context))!.waitForIdle(context);
    expect(f.faux.state.callCount).toBe(2);
    expect(f.storage.getSession(f.session.id)).toBeUndefined();
  });

  it("deletes a session whose store cannot open", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.stopSession(f.session.id);
    // Close every store, then corrupt this one's database: opening it now fails.
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    writeFileSync(
      join(durableStoreDir(f.dir, f.session.id), "session.sqlite"),
      "not a sqlite file",
    );
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    expect(storage.getSession(f.session.id)?.serverDurable?.conversationId).toBeDefined();

    const deleted = await sessionRoute(restarted, storage)(
      "DELETE",
      `/workspaces/${f.workspace.id}/sessions/${f.session.id}`,
    );
    expect(deleted.statusCode).toBe(200);
    expect(storage.getSession(f.session.id)).toBeUndefined();
  });

  it("does not confirm cancellation when the sandbox environment cannot prove the guest stopped", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const runtime = new DurableHarness(f.dir);
    const owner = await attachHost(runtime, harness, f.models, f.session.id);
    await owner.releaseResume();
    const conversation = await harness.createConversation(
      { ownership: { kind: "ownerless" } },
      context,
    );
    const env = new GondolinExecutionEnv({} as GondolinVm, "workspace", "/workspace/project");
    const confirmation = vi
      .spyOn(env, "confirmCancelledCalls")
      .mockRejectedValue(new Error("Guest cancellation was not confirmed"));
    owner.bindSandboxEnv(conversation.id, env);
    await expect(owner.abortConversation(conversation.id)).rejects.toThrow(
      "Guest cancellation was not confirmed",
    );
    expect(confirmation).toHaveBeenCalledOnce();
  });

  it("gates an early HTTP-equivalent open and prompt before bootstrap even begins", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const early = new SessionManager(f.storage);
    managers.push(early);
    const a = crashed.sessions[0]!;
    await early.startSession(a.id, f.workspace);
    await expect(early.sendPrompt(a.id, "Early launch prompt")).rejects.toMatchObject({
      code: "server_durable_startup_pending",
      retryable: true,
    });
    expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(a.id);
    await early.stopSession(a.id);
    expect(crashed.effects).toEqual([]);
    expect((await crashed.harness.inspect(context)).scheduling).toBe("paused");
    await early.resumeDurableSessions();
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(crashed.effects).toEqual([crashed.sessions[1]!.serverDurable!.conversationId]);
  });

  it("keeps admission gated until an in-flight paused cancellation mark commits", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const runtime = new DurableHarness(f.dir);
    const owner = await attachHost(
      runtime,
      crashed.harness,
      f.models,
      crashed.sessions[0]!.serverDurable?.storeId ?? crashed.sessions[0]!.id,
    );
    let admit!: () => void;
    let marking!: () => void;
    const allowed = new Promise<void>((resolve) => {
      admit = resolve;
    });
    const started = new Promise<void>((resolve) => {
      marking = resolve;
    });
    const abortTask = crashed.harness.abortTask.bind(crashed.harness);
    vi.spyOn(crashed.harness, "abortTask").mockImplementation(async (...args) => {
      if (args[0] === crashed.tasks[1]) {
        marking();
        await allowed;
      }
      return abortTask(...args);
    });
    const a = crashed.sessions[0]!;
    const active = await DurableBackend.create({
      harness: crashed.harness,
      host: owner,
      models: f.models,
      session: a,
      dataDir: f.dir,
      persistBinding: () => {},
      onEvent: () => {},
      onRunState: () => {},
    });
    const stopped = owner.abortConversations(
      new Set([crashed.sessions[1]!.serverDurable!.conversationId! as ConversationId]),
    );
    await started;
    const released = owner.releaseResume();
    try {
      await expect(active.prompt("Do not resume before the stop mark")).rejects.toMatchObject({
        code: "server_durable_startup_pending",
        retryable: true,
      });
      expect(crashed.effects).toEqual([]);
      expect((await crashed.harness.inspect(context)).scheduling).toBe("paused");
    } finally {
      admit();
      await stopped;
      await released;
      await active.detachForRestart();
    }
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(crashed.effects).toEqual([a.serverDurable!.conversationId]);
  });

  it.each(["stop", "agent-launch prompt"])(
    "keeps shared scheduling paused during an attached %s while the next workspace disappears",
    async (action) => {
      const f = await fixture([]);
      const crashed = await crashedQueuedTools(f);
      const [a, b] = crashed.sessions;
      // Input sent while the store restores waits for the restore instead of being refused.
      let prompted: Promise<unknown> | undefined;
      let promptSettled = false;
      const start = restoreStarts(f.manager).startSessionNow.bind(f.manager);
      vi.spyOn(restoreStarts(f.manager), "startSessionNow").mockImplementation(
        async (id, workspace) => {
          const result = await start(id, workspace);
          expect(id).toBe(a!.id);
          if (action === "stop") await f.manager.stopSession(a!.id);
          else {
            prompted = f.manager
              .sendPrompt(a!.id, "Launch input during startup", {
                clientTurnId: "startup-launch",
              })
              .then(
                () => undefined,
                (error: unknown) => error,
              )
              .finally(() => {
                promptSettled = true;
              });
            expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(a!.id);
          }
          // If a broken stop enabled scheduling, join B's already-enabled work
          // before resolving B's workspace. Never enable a paused scheduler here.
          if ((await crashed.harness.inspect(context)).scheduling === "running")
            await crashed.harness.waitForTask(crashed.tasks[1]!, context);
          expect(crashed.effects).toEqual([]);
          expect((await crashed.harness.inspect(context)).scheduling).toBe("paused");
          // It existed at the first fence and disappears after A has been exposed.
          f.storage.deleteWorkspace(crashed.secondWorkspace.id);
          expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(b!.id);
          expect(promptSettled).toBe(false);
          return result;
        },
      );
      await f.manager.resumeDurableSessions();
      if (action !== "stop")
        expect(await prompted).not.toMatchObject({ code: "server_durable_startup_pending" });
      await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
      expect(crashed.effects).toEqual(action === "stop" ? [] : [a!.serverDurable!.conversationId]);
      expect(f.manager.isActive(b!.id)).toBe(false);
    },
  );

  it("starts when a queued session's worktree is gone, fencing that session's work", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const [a, b] = crashed.sessions;
    // B was queued in a worktree that no longer exists (removed while the server was down).
    f.storage.saveSession({ ...f.storage.getSession(b!.id)!, worktreeId: "wt_removed" });

    await f.manager.resumeDurableSessions();
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(f.manager.isActive(a!.id)).toBe(true);
    expect(f.manager.isActive(b!.id)).toBe(false);
    // A's interrupted tool resumes; B's stays aborted, as for a session whose workspace is gone.
    expect(crashed.effects).toEqual([a!.serverDurable!.conversationId]);
    expect(f.storage.listRestartResume()).toEqual([]);
  });

  it("never starts a queued session with no workspace, as a server with Oppi Control queued one", async () => {
    const f = await fixture([]);
    const crashed = await crashedQueuedTools(f);
    const [a, b] = crashed.sessions;
    // A former Oppi Control row reads back with no workspace; it once resumed without one.
    f.storage.saveSession({ ...f.storage.getSession(b!.id)!, workspaceId: undefined });

    await f.manager.resumeDurableSessions();
    await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
    expect(f.manager.isActive(a!.id)).toBe(true);
    expect(f.manager.isActive(b!.id)).toBe(false);
    expect(crashed.effects).toEqual([a!.serverDurable!.conversationId]);
    expect(f.storage.listRestartResume()).toEqual([]);
  });

  it.each([
    [
      "corrupt",
      (storeDir: string) => writeFileSync(join(storeDir, "session.sqlite"), "not a sqlite file"),
    ],
    ["missing", (storeDir: string) => rmSync(storeDir, { recursive: true, force: true })],
  ])(
    "starts when a queued session's %s store cannot open, stopping only that session",
    async (_damage, damage) => {
      const f = await fixture([]);
      const broken = createDurableSession(f.storage, "Unopenable store");
      broken.workspaceId = f.workspace.id;
      f.storage.saveSession(broken);
      await f.manager.startSession(f.session.id, f.workspace);
      await f.manager.startSession(broken.id, f.workspace);
      recordLiveSessionsForRestart(f.storage, [
        f.manager.getActiveSession(f.session.id)!,
        f.manager.getActiveSession(broken.id)!,
      ]);
      await f.manager.close();
      managers.splice(managers.indexOf(f.manager), 1);
      damage(durableStoreDir(f.dir, broken.id));

      const storage = new Storage(f.dir);
      const restarted = new SessionManager(storage);
      managers.push(restarted);
      await restarted.resumeDurableSessions();

      expect(restarted.isActive(f.session.id)).toBe(true);
      expect(restarted.isActive(broken.id)).toBe(false);
      expect(storage.listRestartResume()).toEqual([]);
      const row = storage.getSession(broken.id)!;
      expect(row.status).toBe("stopped");
      expect(row.warnings?.join("\n")).toContain("could not resume after the server restarted");
    },
  );

  it("starts when a queued session's store opens but its startup fence fails", async () => {
    const f = await fixture([]);
    const broken = createDurableSession(f.storage, "Unfenceable store");
    broken.workspaceId = f.workspace.id;
    f.storage.saveSession(broken);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.startSession(broken.id, f.workspace);
    // A stopped session of the same store: the fence has work to abort there.
    const leftover = createDurableSession(f.storage, "Stopped in the same store");
    leftover.serverDurable = { storeId: broken.id, conversationId: 99 };
    f.storage.saveSession(leftover);
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.session.id)!,
      f.manager.getActiveSession(broken.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const abort = SessionHost.prototype.abortConversations;
    vi.spyOn(SessionHost.prototype, "abortConversations").mockImplementation(function (
      this: SessionHost,
      ...args
    ) {
      if (this.storeId === broken.id) return Promise.reject(new Error("fence failed"));
      return abort.apply(this, args);
    });
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();

    expect(restarted.isActive(f.session.id)).toBe(true);
    expect(restarted.isActive(broken.id)).toBe(false);
    expect(storage.listRestartResume()).toEqual([]);
    expect(storage.getSession(broken.id)?.warnings?.join("\n")).toContain("fence failed");
  });

  it("resumes a queued session once a crashed server's store lock goes stale", async () => {
    const f = await fixture([]);
    await f.manager.startSession(f.session.id, f.workspace);
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    // A server that crashed while holding the store left its lock, last refreshed just before.
    const lockPath = durableStoreLockPath(f.dir, f.session.id);
    mkdirSync(lockPath);
    const refreshed = new Date(Date.now() - 1_500);
    utimesSync(lockPath, refreshed, refreshed);

    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    await restarted.resumeDurableSessions();

    expect(restarted.isActive(f.session.id)).toBe(true);
    expect(storage.getSession(f.session.id)?.warnings ?? []).toEqual([]);
  });

  it("restores a client's session first, once, while the background restore is busy", async () => {
    const f = await fixture([fauxAssistantMessage("Back already")]);
    // Enough other stores to keep every background worker busy.
    const others = Array.from({ length: 4 }, (_, index) => {
      const session = createDurableSession(f.storage, `Queued ${index}`);
      session.workspaceId = f.workspace.id;
      f.storage.saveSession(session);
      return session;
    });
    for (const session of [f.session, ...others])
      await f.manager.startSession(session.id, f.workspace);
    recordLiveSessionsForRestart(
      f.storage,
      [f.session, ...others].map((session) => f.manager.getActiveSession(session.id)!),
    );
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const storage = new Storage(f.dir);
    // Least recent, so the background pass reaches the tapped session last.
    storage.saveSession({ ...storage.getSession(f.session.id)!, lastActivity: 1 });
    let releaseOthers!: () => void;
    const othersReleased = new Promise<void>((resolve) => {
      releaseOthers = resolve;
    });
    const openHost = DurableHarness.prototype.openHost;
    vi.spyOn(DurableHarness.prototype, "openHost").mockImplementation(async function (
      this: DurableHarness,
      ...args
    ) {
      if (args[0] !== f.session.id) await othersReleased;
      return openHost.apply(this, args);
    });
    const create = vi.spyOn(DurableBackend, "create");
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    const background = restarted.resumeDurableSessions();

    // The app opens the session twice at once (a reconnect racing the tap).
    const [first, second] = await Promise.all([
      restarted.startSession(f.session.id, f.workspace),
      restarted.startSession(f.session.id, f.workspace),
    ]);
    expect(first).toBe(second);
    expect(others.some((session) => restarted.isActive(session.id))).toBe(false);
    // Its store is restored, so input is admitted while the others still wait.
    const observed = observe(restarted, f.session.id);
    const end = observed.next((message) => message.type === "agent_end");
    await restarted.sendPrompt(f.session.id, "Still there?");
    await end;
    observed.unsubscribe();

    releaseOthers();
    await background;
    expect([f.session, ...others].every((session) => restarted.isActive(session.id))).toBe(true);
    const started = create.mock.calls.map(([options]) => options.session.id);
    expect(started.filter((id) => id === f.session.id)).toHaveLength(1);
    expect(storage.listRestartResume()).toEqual([]);
  });

  /** A restarted manager over `f`'s queued session, whose store opens only once released. */
  async function restartWithBlockedStore(f: Awaited<ReturnType<typeof fixture>>) {
    await f.manager.startSession(f.session.id, f.workspace);
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    let release!: () => void;
    const released = new Promise<void>((resolve) => {
      release = resolve;
    });
    let reached!: () => void;
    const blocked = new Promise<void>((resolve) => {
      reached = resolve;
    });
    const openHost = DurableHarness.prototype.openHost;
    vi.spyOn(DurableHarness.prototype, "openHost").mockImplementation(async function (
      this: DurableHarness,
      ...args
    ) {
      if (args[0] === f.session.id) {
        reached();
        await released;
      }
      return openHost.apply(this, args);
    });
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    return { storage, restarted, release, blocked };
  }

  it("delivers input sent to a session once its restore ends", async () => {
    const f = await fixture([fauxAssistantMessage("Back with an answer")]);
    const { restarted, release, blocked } = await restartWithBlockedStore(f);
    const background = restarted.resumeDurableSessions();
    await blocked;

    const sent = restarted.sendPrompt(f.session.id, "Are you back?").then(
      () => "sent",
      (error: unknown) => String(error),
    );
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(restarted.isActive(f.session.id)).toBe(false);
    release();

    expect(await sent).toBe("sent");
    await background;
    await vi.waitFor(async () => {
      const history = await restarted.runCommand(f.session.id, { type: "get_messages" });
      expect(JSON.stringify(history)).toContain("Back with an answer");
    });
  });

  it("keeps the restart queue when the server closes during a restore", async () => {
    const f = await fixture([]);
    const { storage, restarted, release, blocked } = await restartWithBlockedStore(f);
    const background = restarted.resumeDurableSessions();
    await blocked;

    await restarted.close();
    managers.splice(managers.indexOf(restarted), 1);
    release();
    await background;

    expect(storage.listRestartResume().map((entry) => entry.sessionId)).toEqual([f.session.id]);
    expect(storage.getSession(f.session.id)?.warnings ?? []).toEqual([]);
  });

  it("finishes startup when a store's restore throws after attaching", async () => {
    const f = await fixture([]);
    const broken = createDurableSession(f.storage, "Restore throws");
    broken.workspaceId = f.workspace.id;
    f.storage.saveSession(broken);
    await f.manager.startSession(f.session.id, f.workspace);
    await f.manager.startSession(broken.id, f.workspace);
    // A stopped session of the same store: each fence of it has work to abort.
    const leftover = createDurableSession(f.storage, "Stopped in the same store");
    leftover.serverDurable = { storeId: broken.id, conversationId: 99 };
    f.storage.saveSession(leftover);
    recordLiveSessionsForRestart(f.storage, [
      f.manager.getActiveSession(f.session.id)!,
      f.manager.getActiveSession(broken.id)!,
    ]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);

    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    // The fence after the session attached fails once; the restore throws there.
    let thrown = false;
    const fences: string[] = [];
    const abort = SessionHost.prototype.abortConversations;
    vi.spyOn(SessionHost.prototype, "abortConversations").mockImplementation(function (
      this: SessionHost,
      ...args
    ) {
      if (this.storeId === broken.id) {
        fences.push(restarted.isActive(broken.id) ? "attached" : "before");
        if (!thrown && restarted.isActive(broken.id)) {
          thrown = true;
          return Promise.reject(new Error("fence failed after attach"));
        }
      }
      return abort.apply(this, args);
    });
    await restarted.resumeDurableSessions();

    expect(thrown).toBe(true);
    expect(storage.listRestartResume()).toEqual([]);
    expect(restarted.isActive(f.session.id)).toBe(true);
    expect(restarted.isActive(broken.id)).toBe(true);
    // Startup fenced the store again before it released it, and finished.
    expect(fences.filter((fence) => fence === "attached")).toHaveLength(2);
    const runtime = await (restarted as unknown as { durableHarness: Promise<DurableHarness> })
      .durableHarness;
    expect(runtime.startupHeld).toBe(false);
    expect(runtime.openHosts().some((host) => host.isResumeHeld)).toBe(false);
  });

  it.each(["prompt", "steer", "follow-up"])(
    "preserves restart intent when an inactive startup %s fails admission",
    async (kind) => {
      const f = await fixture([]);
      const crashed = await crashedQueuedTools(f);
      const b = crashed.sessions[1]!;
      const send =
        kind === "prompt"
          ? f.manager.sendPrompt.bind(f.manager)
          : kind === "steer"
            ? f.manager.sendSteer.bind(f.manager)
            : f.manager.sendFollowUp.bind(f.manager);
      await expect(send(b.id, "Not admitted")).rejects.toThrow("Session not active");
      expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(b.id);
      await f.manager.resumeDurableSessions();
      await Promise.all(crashed.tasks.map((id) => crashed.harness.waitForTask(id, context)));
      expect(new Set(crashed.effects)).toEqual(
        new Set(crashed.sessions.map((session) => session.serverDurable!.conversationId)),
      );
    },
  );

  it.each(["follow-up", "steer", "prompt-followUp", "prompt-steer"])(
    "publishes one rich image chip for native %s, including inbox refresh and failed-submit rollback",
    async (kind) => {
      const f = await fixture(
        [
          fauxAssistantMessage(
            "A long streaming answer leaves time for deterministic native queue admission.",
          ),
        ],
        { slow: true },
      );
      const harness = await openHarness(f.dir, f.models);
      mockDurableOpen(harness, f.models);
      const creating = vi.spyOn(harness, "createConversation");
      await f.manager.startSession(f.session.id, f.workspace);
      const conversation = await creating.mock.results[0]!.value;
      const submit = conversation.submit.bind(conversation);
      let rejectNext = false;
      vi.spyOn(conversation, "submit").mockImplementation(async (...args) => {
        if (rejectNext) {
          rejectNext = false;
          throw new Error("native admission rejected");
        }
        return submit(...args);
      });
      vi.spyOn(harness, "conversation").mockResolvedValue(conversation);
      const png = pngFixture();
      writeFileSync(join(f.dir, "queue.png"), png);
      const attachment: ChatAttachmentRef = {
        type: "attachment",
        id: "image-proof",
        source: "workspace",
        name: "queue.png",
        mimeType: "image/png",
        kind: "image",
        sizeBytes: png.length,
        workspacePath: "queue.png",
      };
      const projection = observe(f.manager, f.session.id);
      const delta = projection.next((message) => message.type === "text_delta");
      await f.manager.sendPrompt(f.session.id, "Stream");
      await delta;
      const send = (text: string, id: string) => {
        const opts = { clientTurnId: id, attachments: [attachment] };
        if (kind === "follow-up") return f.manager.sendFollowUp(f.session.id, text, opts);
        if (kind === "steer") return f.manager.sendSteer(f.session.id, text, opts);
        return f.manager.sendPrompt(f.session.id, text, {
          ...opts,
          streamingBehavior: kind === "prompt-steer" ? "steer" : "followUp",
        });
      };
      const before = projection.messages.length;
      f.storage.queueRestartResume([{ sessionId: f.session.id, wasBusy: true }], Date.now());
      rejectNext = true;
      await expect(send("Failed rich input", "failed-image-turn")).rejects.toThrow(
        "native admission rejected",
      );
      expect(f.storage.listRestartResume().map((entry) => entry.sessionId)).toContain(f.session.id);
      const failedFrames = projection.messages
        .slice(before)
        .filter((message) => message.type === "queue_state");
      for (const frame of failedFrames)
        expect([...frame.queue.steering, ...frame.queue.followUp]).toEqual([]);
      const acceptedAt = projection.messages.length;
      const richFrame = projection.next(
        (message) =>
          message.type === "queue_state" &&
          [...message.queue.steering, ...message.queue.followUp].some(
            (item) => item.message === "Rich input",
          ),
      );
      await send("Rich input", "rich-image-turn");
      await richFrame;
      expect(f.storage.listRestartResume()).toEqual([]);
      const inbox = await harness.snapshot(InboxDoc, conversation.id, context);
      expect(inbox!.items).toHaveLength(1);
      expect(inbox!.items[0]).toMatchObject({
        content: expect.arrayContaining([
          { type: "image", data: png.toString("base64"), mimeType: "image/png" },
        ]),
      });
      // Force another native inbox update, with no Oppi enqueue involved.
      const transient = await conversation.submit(
        { type: "input", content: "Native refresh tick", whenBusy: "followUp" },
        context,
      );
      const refreshed = projection.next(
        (message) =>
          message.type === "queue_state" &&
          [...message.queue.steering, ...message.queue.followUp].length === 1,
      );
      await transient.abort(context);
      await refreshed;
      const receipt = (await harness.inspect(context)).submissions.find(
        (record) => record.requestId === "rich-image-turn",
      )!;
      const frames = projection.messages
        .slice(acceptedAt)
        .filter((message) => message.type === "queue_state");
      expect(frames.length).toBeGreaterThan(0);
      for (const frame of frames) {
        const rich = [...frame.queue.steering, ...frame.queue.followUp].filter(
          (item) => item.id === String(receipt.id),
        );
        expect(rich).toHaveLength(1);
        expect(rich[0]).toMatchObject({ message: "Rich input", attachments: [attachment] });
        expect(
          [...frame.queue.steering, ...frame.queue.followUp].filter((item) =>
            item.message.includes("queue.png"),
          ),
        ).toEqual([]);
      }
      await f.manager.sendAbort(f.session.id);
      projection.unsubscribe();
    },
  );

  it("rebinds SQLite state and resumes the same unfinished submission without a continuation user message", async () => {
    const f = await fixture(
      [
        fauxAssistantMessage(
          "An interrupted streaming response that remains pending across a close.",
        ),
      ],
      { slow: true },
    );
    // Real Harness close models process loss without a recorded Oppi shutdown.
    let harness = await openHarness(f.dir, f.models);
    const first = await backend(harness, f.models, f.session, f.dir);
    const conversation = (await harness.conversation(
      f.session.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    const events = await conversation.watch(context);
    let partial!: () => void;
    const started = new Promise<void>((resolve) => {
      partial = resolve;
    });
    events.start(async (call) => {
      if (
        call.kind === "value" &&
        (call.value.docs["pi.live"] as LiveState | undefined)?.generation?.message
      )
        partial();
    });
    await first.prompt("Continue exactly this original turn", { clientTurnId: "restart-turn" });
    await expect(
      first.prompt("Conflicting live text", { clientTurnId: "restart-turn" }),
    ).rejects.toThrow("clientTurnId conflict");
    await started;
    const persisted = JSON.parse(JSON.stringify(f.session)) as Session;
    await events.stop();
    await harness.close(context);
    harnesses.splice(harnesses.indexOf(harness), 1);
    f.faux.setResponses([fauxAssistantMessage("RESUMED_EXACTLY_ONCE")]);
    // Fast provider for the resumed answer; the faux response may still stream.
    harness = await openHarness(f.dir, f.models);
    const resumed = await backend(harness, f.models, persisted, f.dir);
    expect(persisted.serverDurable).toEqual(f.session.serverDurable);
    harness.resume();
    const rebound = (await harness.conversation(
      persisted.serverDurable!.conversationId! as ConversationId,
      context,
    ))!;
    await rebound.waitForIdle(context);
    expect((await resumed.messages()).filter((message) => message.role === "user")).toHaveLength(1);
    expect(
      (await resumed.messages()).filter(
        (message) =>
          message.role === "assistant" &&
          Array.isArray(message.content) &&
          message.content.some((block: { text?: string }) => block.text === "RESUMED_EXACTLY_ONCE"),
      ),
    ).toHaveLength(1);
    const accepted = vi.fn();
    await resumed.prompt("Continue exactly this original turn", {
      clientTurnId: "restart-turn",
      onPreflightAccepted: accepted,
    });
    expect(accepted).not.toHaveBeenCalled();
    await expect(
      resumed.prompt("Different text", {
        clientTurnId: "restart-turn",
        onPreflightAccepted: accepted,
      }),
    ).rejects.toThrow("clientTurnId conflict");
    expect(accepted).not.toHaveBeenCalled();
    expect(f.faux.state.callCount).toBe(2);
    await resumed.dispose();
  }, 15_000);

  // pi-durable charges a request a crash cut off as a failed attempt instead of resending it.
  // With a retry left the backoff resends it; with none the run ends `interrupted`, and the
  // backend continues it, so the turn still gets its answer and no failure card.
  it.each([
    ["retries", { enabled: true, baseDelayMs: 1 }],
    ["continues once no retry is left", { enabled: false }],
  ] as const)(
    "answers a turn a crash cut off mid-answer: %s",
    async (_label, retry) => {
      const f = await fixture(
        [fauxAssistantMessage("A long answer the host dies in the middle of. ".repeat(20))],
        { slow: true },
      );
      const harness = await openHarness(f.dir, f.models);
      const first = await backend(harness, f.models, f.session, f.dir);
      const id = f.session.serverDurable!.conversationId! as ConversationId;
      const conversation = (await harness.conversation(id, context))!;
      await first.prompt("Answer this once", { clientTurnId: "crash-turn" });
      const crashed = await crashImage(harness, conversation.id, f.dir);
      await first.dispose();
      f.faux.setResponses([fauxAssistantMessage("ANSWERED_AFTER_CRASH")]);
      const reopened = await openHarness(crashed, f.models, undefined, retry);
      const resumed = await backend(reopened, f.models, f.session, crashed);
      const rebound = (await reopened.conversation(id, context))!;
      await vi.waitFor(
        async () => {
          const messages = await resumed.messages();
          expect(
            messages.filter(
              (message) =>
                message.role === "assistant" &&
                JSON.stringify(message.content).includes("ANSWERED_AFTER_CRASH"),
            ),
          ).toHaveLength(1);
        },
        { timeout: 10_000 },
      );
      await rebound.waitForIdle(context);
      const messages = await resumed.messages();
      expect(messages.filter((message) => message.role === "user")).toHaveLength(1);
      const entries = (await rebound.entries({}, 50, undefined, context)).items;
      expect(entries.some((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND)).toBe(false);
      await resumed.dispose();
    },
    20_000,
  );

  /** A store whose run a crash cut off and pi-durable then ended `interrupted`, with nothing attached. */
  async function interruptedWithoutSession(
    f: Awaited<ReturnType<typeof fixture>>,
    id: ConversationId,
    crashed: string,
  ): Promise<Harness> {
    const reopened = await openHarness(crashed, f.models, undefined, { enabled: false });
    reopened.resume();
    await vi.waitFor(
      async () => {
        const live = await reopened.snapshot(LiveDoc, id, context);
        expect(live?.run).toBeUndefined();
        expect(live?.runFailure?.reason).toBe("interrupted");
      },
      { timeout: 10_000 },
    );
    return reopened;
  }

  it("continues a run a crash cut off before any session attached, once one attaches", async () => {
    const f = await fixture(
      [fauxAssistantMessage("A long answer the host dies in the middle of. ".repeat(20))],
      { slow: true },
    );
    const harness = await openHarness(f.dir, f.models);
    const first = await backend(harness, f.models, f.session, f.dir);
    const id = f.session.serverDurable!.conversationId! as ConversationId;
    await first.prompt("Answer this once", { clientTurnId: "attach-crash-turn" });
    const crashed = await crashImage(harness, id, f.dir);
    await first.dispose();
    f.faux.setResponses([fauxAssistantMessage("ANSWERED_ON_ATTACH")]);
    const reopened = await interruptedWithoutSession(f, id, crashed);
    const resumed = await backend(reopened, f.models, f.session, crashed);
    await vi.waitFor(
      async () => expect(JSON.stringify(await resumed.messages())).toContain("ANSWERED_ON_ATTACH"),
      { timeout: 10_000 },
    );
    const conversation = (await reopened.conversation(id, context))!;
    await conversation.waitForIdle(context);
    const entries = (await conversation.entries({}, 50, undefined, context)).items;
    expect(entries.some((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND)).toBe(false);
    await resumed.dispose();
  }, 20_000);

  it("continues a crash-cut run once, then shows a card when its continue is cut off too", async () => {
    const long = "A long answer the host dies in the middle of. ".repeat(20);
    const f = await fixture([fauxAssistantMessage(long)], { slow: true });
    const harness = await openHarness(f.dir, f.models);
    const first = await backend(harness, f.models, f.session, f.dir);
    const id = f.session.serverDurable!.conversationId! as ConversationId;
    await first.prompt("Answer this once", { clientTurnId: "twice-crash-turn" });
    const crashedOnce = await crashImage(harness, id, f.dir);
    await first.dispose();
    // The continue streams slowly too, and the host dies in the middle of it as well.
    f.faux.setResponses([fauxAssistantMessage(long)]);
    const second = await openHarness(crashedOnce, f.models, undefined, { enabled: false });
    const continuing = await backend(second, f.models, f.session, crashedOnce);
    const crashedTwice = await crashImage(second, id, crashedOnce);
    await continuing.dispose();
    const calls = f.faux.state.callCount;
    f.faux.setResponses([fauxAssistantMessage("MUST_NOT_RUN")]);
    const third = await interruptedWithoutSession(f, id, crashedTwice);
    const failure = (await third.snapshot(LiveDoc, id, context))!.runFailure!;
    const records = await Promise.all(
      failure.inputs.map(async (input) =>
        (await third.submission(input, context))!.status(context),
      ),
    );
    // The run the second crash ended was Oppi's continue.
    expect(records.some((record) => record.type === "continue")).toBe(true);
    const resumed = await backend(third, f.models, f.session, crashedTwice);
    const conversation = (await third.conversation(id, context))!;
    await vi.waitFor(
      async () => {
        const entries = (await conversation.entries({}, 50, undefined, context)).items;
        const cards = entries.filter((entry) => entry.kind === DURABLE_FAILURE_ENTRY_KIND);
        expect(cards).toHaveLength(1);
        expect(JSON.stringify(cards[0]!.data)).toContain(
          "The host stopped while the model was answering",
        );
      },
      { timeout: 10_000 },
    );
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect((await third.snapshot(LiveDoc, id, context))?.run).toBeUndefined();
    expect(f.faux.state.callCount).toBe(calls);
    expect(JSON.stringify(await resumed.messages())).not.toContain("MUST_NOT_RUN");
    await resumed.dispose();
  }, 30_000);

  it("marks two crashed stopped conversations while paused before the third runs its tool", async () => {
    const f = await fixture([]);
    const sessions = [
      f.session,
      createDurableSession(f.storage, "stopped-2"),
      createDurableSession(f.storage, "continue-3"),
    ];
    const effects: number[] = [];
    let recoveredAll!: () => void;
    const allRecovered = new Promise<void>((resolve) => {
      recoveredAll = resolve;
    });
    let recovering = false;
    let entered = 0;
    let allEntered!: () => void;
    const started = new Promise<void>((resolve) => {
      allEntered = resolve;
    });
    const tool: ToolRegistration = {
      name: "side_effect_counter",
      description: "Deterministic restart probe",
      parameters: obj({}),
      replay: "safe",
      async execute(_args, api, callContext) {
        if (!recovering) {
          if (++entered === 3) allEntered();
          await new Promise<void>((_resolve, reject) => {
            callContext.abortSignal!.addEventListener(
              "abort",
              () => reject(callContext.abortSignal!.reason),
              { once: true },
            );
          });
        }
        effects.push(api.conversationId);
        if (effects.length === 3) recoveredAll();
        return { output: [{ type: "text", text: "counted" }] };
      },
    };
    let harness = await openHarness(f.dir, f.models, tool);
    const taskIds = [];
    for (const [index, session] of sessions.entries()) {
      const conversation = await harness.createConversation(
        {
          ownership: { kind: "ownerless" },
          agent: { model: { provider: "faux", modelId: "faux-1" }, tools: [tool], cwd: f.dir },
        },
        context,
      );
      session.workspaceId = f.workspace.id;
      session.serverDurable = {
        storeId: sessions[0]!.id,
        conversationId: conversation.id,
      };
      session.status = index === 2 ? "busy" : "stopping";
      f.storage.saveSession(session);
      if (index < 2)
        await conversation.commit(async (tx) => {
          const inbox = await tx.doc(InboxDoc, conversation.id);
          const input = await tx.createSubmission({
            conversationId: conversation.id,
            type: "input",
            status: "queued",
            requestId: `stopped-input-${index}`,
          });
          inbox.items.push({ id: input.id, mode: "followUp", content: "Never deliver" });
        }, context);
      taskIds.push(
        await conversation.commit(async (tx) => {
          const assistant = await tx.appendEntry(AssistantEntry, conversation.id, {
            model: [
              {
                role: "assistant",
                content: [fauxToolCall(tool.name, {}, { id: "counter" })],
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
                timestamp: 1,
              },
            ],
          });
          return tx.createTask(
            ToolTask,
            { assistant: assistant.id, callId: "counter" },
            { ownership: { kind: "conversation" } },
          );
        }, context),
      );
    }
    harness.resume();
    await started;
    await harness.close(context);
    harnesses.splice(harnesses.indexOf(harness), 1);
    recovering = true;
    harness = await openHarness(f.dir, f.models, tool);
    expect((await harness.inspect(context)).scheduling).toBe("paused");
    const idle = f.storage.createSession("Already idle stopped conversation", "faux/faux-1");
    idle.status = "stopped";
    idle.serverDurable = {
      storeId: sessions[0]!.id,
      conversationId: (
        await harness.createConversation({ ownership: { kind: "ownerless" } }, context)
      ).id,
    };
    f.storage.saveSession(idle);
    // The idle cleanup is first. A delayed next handle read is a plausible
    // startup interleaving: if cleanup enabled scheduling, tools can run before
    // the remaining stopped conversations have been marked.
    vi.spyOn(f.storage, "listSessions").mockImplementation(() =>
      [idle, ...sessions].map((session) => structuredClone(session)),
    );
    const conversation = harness.conversation.bind(harness);
    vi.spyOn(harness, "conversation").mockImplementation(async (id, callContext) => {
      if (
        id === sessions[0]!.serverDurable!.conversationId &&
        (await harness.inspect(context)).scheduling === "running"
      )
        await allRecovered;
      return conversation(id, callContext);
    });
    mockDurableOpen(harness, f.models);
    queueOrphanedSessionsForRestart(f.storage);
    await f.manager.resumeDurableSessions();
    await Promise.all(taskIds.map((id) => harness.waitForTask(id, context)));
    expect(effects).toEqual([sessions[2]!.serverDurable!.conversationId]);
    expect((await harness.inspect(context)).submissions).toEqual([]);
    expect(f.manager.isActive(sessions[0]!.id)).toBe(false);
    expect(f.manager.isActive(sessions[1]!.id)).toBe(false);
    expect(f.manager.isActive(sessions[2]!.id)).toBe(true);
  });

  it("rechecks the restart queue after an earlier attach so a startup stop wins", async () => {
    const f = await fixture([]);
    const harness = await openHarness(f.dir, f.models);
    const second = createDurableSession(f.storage, "Stop during startup");
    for (const session of [f.session, second]) {
      await backend(harness, f.models, session, f.dir);
      session.workspaceId = f.workspace.id;
      session.status = "busy";
      f.storage.saveSession(session);
    }
    mockDurableOpen(harness, f.models);
    queueOrphanedSessionsForRestart(f.storage);
    const ordered = f.storage
      .listSessions()
      .filter((session) => session.serverDurable?.conversationId !== undefined);
    const stopped = ordered[1]!;
    const start = restoreStarts(f.manager).startSessionNow.bind(f.manager);
    const starts = vi
      .spyOn(restoreStarts(f.manager), "startSessionNow")
      .mockImplementation(async (id, workspace) => {
        await f.manager.stopSession(stopped.id);
        return start(id, workspace);
      });
    await f.manager.resumeDurableSessions();
    expect(starts.mock.calls.map(([id]) => id)).toEqual([ordered[0]!.id]);
    expect(f.manager.isActive(stopped.id)).toBe(false);
  });

  it.each(["startEvents", "resume"] as const)(
    "leaves no live runtime behind when %s fails after the session registered",
    async (failing) => {
      const f = await fixture([]);
      const dispose = vi.spyOn(DurableBackend.prototype, "dispose");
      const failure = new Error(`${failing} failed`);
      if (failing === "startEvents")
        vi.spyOn(DurableBackend.prototype, "startEvents").mockRejectedValueOnce(failure);
      else vi.spyOn(SessionHost.prototype, "resume").mockRejectedValueOnce(failure);

      await expect(f.manager.startSession(f.session.id, f.workspace)).rejects.toBe(failure);

      // The session is not live, its backend is gone, and its workspace slot is free.
      expect(f.manager.isActive(f.session.id)).toBe(false);
      expect(dispose).toHaveBeenCalled();
      expect((dispose.mock.contexts[0] as DurableBackend).isDisposed).toBe(true);
      const runtime = (f.manager as unknown as { runtimeManager: WorkspaceRuntime }).runtimeManager;
      expect(runtime.getWorkspaceSessionCount(f.workspace.id)).toBe(0);
      expect(f.storage.getSession(f.session.id)?.status).toBe("stopped");
    },
  );

  it("ends a row stopped without registering when a stop wins the durable start race", async () => {
    const f = await fixture([]);
    const realCreate = DurableBackend.create.bind(DurableBackend);
    let releaseGate!: () => void;
    const gate = new Promise<void>((resolve) => {
      releaseGate = resolve;
    });
    let createCalled!: () => void;
    const creating = new Promise<void>((resolve) => {
      createCalled = resolve;
    });
    vi.spyOn(DurableBackend, "create").mockImplementation(async (config) => {
      createCalled();
      await gate;
      return realCreate(config);
    });
    const savedStatuses: Array<Session["status"]> = [];
    const realSaveSession = f.storage.saveSession.bind(f.storage);
    vi.spyOn(f.storage, "saveSession").mockImplementation((session) => {
      savedStatuses.push(session.status);
      return realSaveSession(session);
    });

    const start = f.manager.startSession(f.session.id, f.workspace);
    await creating;
    const stop = f.manager.stopSession(f.session.id);
    releaseGate();
    const [startedSession] = await Promise.all([start, stop]);

    // The start resolves rather than rejects: a stop that wins the race is a cooperative
    // return, not a failure.
    expect(startedSession.status).toBe("stopped");
    expect(f.manager.isActive(f.session.id)).toBe(false);
    expect(f.storage.getSession(f.session.id)?.status).toBe("stopped");
    // The start never registers a runtime: the row is never saved `ready` on the way to
    // `stopped`, and none of the live-session stop machinery (which needs a registered
    // runtime) runs either.
    expect(savedStatuses).not.toContain("ready");
  });

  it("still fences a stopped conversation that a focused socket once watched", async () => {
    const f = await fixture([]);
    // A socket that subscribed to startup dialogs and left, with no start of its own.
    const leftover = createDurableSession(f.storage, "Watched, then stopped");
    leftover.serverDurable = { storeId: f.session.id, conversationId: 99 };
    f.storage.saveSession(leftover);
    f.manager.subscribeStartupUI(leftover.id, () => {})();
    leftover.status = "stopped";
    f.storage.saveSession(leftover);
    const abort = vi.spyOn(SessionHost.prototype, "abortConversations");

    await f.manager.startSession(f.session.id, f.workspace);

    expect(abort).toHaveBeenCalledWith(new Set([99]), { background: true });
    await f.manager.stopSession(f.session.id);
  });

  it("persists a busy sandbox restart attachment until its original submission settles once", async () => {
    let finishReply!: () => void;
    const replyGate = new Promise<void>((resolve) => {
      finishReply = resolve;
    });
    let generating!: () => void;
    const generationStarted = new Promise<void>((resolve) => {
      generating = resolve;
    });
    const f = await fixture([
      fauxAssistantMessage(
        [fauxToolCall("bash", { command: "controlled guest tool" }, { id: "sandbox-restart" })],
        { stopReason: "toolUse" },
      ),
      async () => {
        generating();
        await replyGate;
        return fauxAssistantMessage("SANDBOX_RECOVERED");
      },
    ]);
    f.workspace.runtime = "sandbox";
    f.storage.updateWorkspace(f.workspace.id, { runtime: "sandbox" });
    const result = { ok: true, exitCode: 0, stdout: "", stdoutBuffer: Buffer.alloc(0) };
    let stopGuest!: () => void;
    const guestStopped = new Promise<void>((resolve) => {
      stopGuest = resolve;
    });
    let guestCalls = 0;
    let markGuestStarted!: () => void;
    const guestStarted = new Promise<void>((resolve) => {
      markGuestStarted = resolve;
    });
    const vm: GondolinVm = {
      fs: {
        mkdir: async () => {},
        access: async () => {},
        readFile: async () => Buffer.alloc(0),
        writeFile: async () => {},
      },
      exec: (argv) => {
        const tool = argv.includes("oppi-exec");
        if (tool) guestCalls++;
        if (argv.includes("oppi-kill")) stopGuest();
        return Object.assign(tool ? guestStopped.then(() => result) : Promise.resolve(result), {
          async *output() {
            if (tool) {
              yield { stream: "stdout" as const, data: Buffer.from("42 12345\n") };
              yield { stream: "stdout" as const, data: Buffer.from("MID_TOOL\n") };
              markGuestStarted();
              await guestStopped;
            }
          },
          write() {},
          end() {},
        });
      },
    };
    vi.spyOn(SdkBackend, "ensureSandboxWorkspaceVm").mockResolvedValue(vm);
    const sdk = vi.spyOn(SdkBackend, "create");
    const opening = vi.spyOn(SessionHost.prototype, "open");
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    // Native background jobs retain final output only. Synchronize on guest
    // execution, not CodingTools' former streaming-output projection.
    await f.manager.sendPrompt(f.session.id, "Keep this original turn", {
      clientTurnId: "sandbox-restart-turn",
    });
    await guestStarted;
    const { harness } = await opening.mock.results[0]!.value;
    const id = f.storage.getSession(f.session.id)!.serverDurable!.conversationId! as ConversationId;
    const placed = (await harness.inspect(context)).submissions.find(
      (item) => item.conversationId === id,
    )!;
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    projection.unsubscribe();
    const storage = new Storage(f.dir);
    const restarted = new SessionManager(storage);
    managers.push(restarted);
    let observed!: ReturnType<typeof observe>;
    let end!: Promise<ServerMessage>;
    // The row saved once the attachment found the run, before startup resumes scheduling and
    // before any state read: a crash there must find it busy.
    const savedAtResume: Array<string | undefined> = [];
    const resume = SessionHost.prototype.resume;
    vi.spyOn(SessionHost.prototype, "resume").mockImplementation(function (this: SessionHost) {
      savedAtResume.push(storage.getSession(f.session.id)?.status);
      return resume.call(this);
    });
    const start = restoreStarts(restarted).startSessionNow.bind(restarted);
    vi.spyOn(restoreStarts(restarted), "startSessionNow").mockImplementation(
      async (sessionId, workspace) => {
        const session = await start(sessionId, workspace);
        observed = observe(restarted, sessionId);
        end = observed.next((message) => message.type === "agent_end");
        return session;
      },
    );
    try {
      await restarted.resumeDurableSessions();
      await generationStarted;
      expect(new Set(savedAtResume)).toEqual(new Set(["busy"]));
      // GET /sessions reads persisted state, not the in-memory event projection.
      // No save-debounce delay or extra continuation input may be required.
      expect(restarted.isActive(f.session.id)).toBe(true);
      expect(restarted.getActiveSession(f.session.id)?.status).toBe("busy");
      expect(storage.getSession(f.session.id)?.status).toBe("busy");
      await restarted.refreshSessionState(f.session.id);
      expect(storage.getSession(f.session.id)?.status).toBe("busy");
      finishReply();
      await end;
      const resumed = (await opening.mock.results.at(-1)!.value).harness;
      expect(await (await resumed.submission(placed.id, context))!.status(context)).toMatchObject({
        status: "done",
      });
      const conversation = (await resumed.conversation(id, context))!;
      const entries = (await conversation.entries({}, 100, undefined, context)).items;
      expect(entries.filter((entry) => entry.kind === "pi.user")).toHaveLength(1);
      expect(
        entries
          .flatMap((entry) => entry.model ?? [])
          .filter((message) => message.role === "assistant" && message.stopReason === "stop"),
      ).toHaveLength(1);
      expect(
        entries.filter(
          (entry) =>
            entry.kind === "pi.tool-result" &&
            entry.data?.diagnostics?.some(
              (diagnostic: { code: string }) => diagnostic.code === "interrupted",
            ),
        ),
      ).toHaveLength(1);
      expect(guestCalls).toBe(1);
      expect(sdk).not.toHaveBeenCalled();
      expect(restarted.getActiveSession(f.session.id)?.status).toBe("ready");
    } finally {
      finishReply();
      observed?.unsubscribe();
    }
  });

  it("continues the same submission once after graceful shutdown mid-tool", async () => {
    const f = await fixture([
      fauxAssistantMessage(
        [
          fauxToolCall(
            "bash",
            { command: "printf 'once\\n' >> graceful-effects.log; printf 'MID_TOOL\\n'; sleep 60" },
            { id: "graceful-bash" },
          ),
        ],
        { stopReason: "toolUse" },
      ),
      fauxAssistantMessage("GRACEFUL_RESUMED"),
    ]);
    let markStarted!: () => void;
    const marker = new Promise<void>((resolve) => {
      markStarted = resolve;
    });
    const exec = NodeExecutionEnv.prototype.exec;
    vi.spyOn(NodeExecutionEnv.prototype, "exec").mockImplementation(
      function (command, options, execContext) {
        return exec.call(
          this,
          command,
          {
            ...options,
            onOutput: (text, stream) => {
              options?.onOutput?.(text, stream);
              if (text.includes("MID_TOOL")) markStarted();
            },
          },
          execContext,
        );
      },
    );
    await f.manager.startSession(f.session.id, f.workspace);
    const projection = observe(f.manager, f.session.id);
    await f.manager.sendPrompt(f.session.id, "Continue the original submission", {
      clientTurnId: "graceful-turn",
    });
    await marker;
    recordLiveSessionsForRestart(f.storage, [f.manager.getActiveSession(f.session.id)!]);
    await f.manager.close();
    managers.splice(managers.indexOf(f.manager), 1);
    projection.unsubscribe();
    const restarted = new SessionManager(new Storage(f.dir));
    managers.push(restarted);
    let observed!: ReturnType<typeof observe>;
    let end!: Promise<ServerMessage>;
    const start = restoreStarts(restarted).startSessionNow.bind(restarted);
    vi.spyOn(restoreStarts(restarted), "startSessionNow").mockImplementation(
      async (id, workspace) => {
        const result = await start(id, workspace);
        observed = observe(restarted, id);
        end = observed.next((message) => message.type === "agent_end");
        return result;
      },
    );
    await restarted.resumeDurableSessions();
    await end;
    const history = (await restarted.runCommand(f.session.id, { type: "get_messages" })) as {
      role: string;
      content: unknown;
    }[];
    expect(history.filter((message) => message.role === "user")).toHaveLength(1);
    expect(
      history.filter(
        (message) =>
          message.role === "assistant" &&
          JSON.stringify(message.content).includes("GRACEFUL_RESUMED"),
      ),
    ).toHaveLength(1);
    expect(readFileSync(join(f.dir, "graceful-effects.log"), "utf8")).toBe("once\n");
    const count = restarted.getActiveSession(f.session.id)!.messageCount;
    await restarted.sendPrompt(f.session.id, "Continue the original submission", {
      clientTurnId: "graceful-turn",
    });
    expect(restarted.getActiveSession(f.session.id)!.messageCount).toBe(count);
    await expect(
      restarted.sendPrompt(f.session.id, "Conflicting retry", { clientTurnId: "graceful-turn" }),
    ).rejects.toThrow("clientTurnId conflict");
    observed.unsubscribe();
  });
});
