import { join } from "node:path";
import type { Worker } from "node:worker_threads";
import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { Harness, createRegistry, type Conversation } from "@earendil-works/pi-durable";
import type { CodemodeSandbox } from "@earendil-works/pi-codemode";
import { createCodemodeExtension, CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { DurableAsk } from "../plugins/ask/server.js";
import { codemodeScriptSandbox } from "../src/codemode-sandbox.js";
import { answerUI, DurableUI } from "../src/durable-ui.js";
import {
  fixture,
  installDurableSessionsHooks,
  model,
  until,
} from "./helpers/durable-sessions-harness.js";

installDurableSessionsHooks();

const textOf = (content: unknown): string => {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.flatMap((part) => (part?.type === "text" ? [part.text] : [])).join("\n");
};

/** The conversation's codemode result, once its script ended. */
async function scriptResult(conversation: Conversation) {
  const page = await conversation.entries({}, 100, undefined, context);
  for (const entry of page.items.toReversed()) {
    const message = entry.model?.[0];
    if (message?.role !== "toolResult" || message.toolName !== CODEMODE_TOOL_NAME) continue;
    return { isError: message.isError, text: textOf(message.content) };
  }
  return undefined;
}

/** The open ask card of `conversation`: its task and request id. */
async function askCard(harness: Harness, conversation: Conversation) {
  const ui = await harness.snapshot(DurableUI, conversation.id, context);
  const [request] = Object.values(ui?.requests ?? {});
  return request;
}

/** The worker threads alive in this process from now on: here, one per script VM. */
function countVMs() {
  const vms = { alive: 0, peak: 0, stop: () => void process.off("worker", started) };
  const started = (worker: Worker) => {
    vms.peak = Math.max(vms.peak, ++vms.alive);
    worker.once("exit", () => vms.alive--);
  };
  process.on("worker", started);
  return vms;
}

describe("codemode scripts on the server", () => {
  it("runs a new script while more scripts than there are VMs wait on a person, then finishes them all", async () => {
    const VMS = 3;
    const WAITING = 10;
    const vms = countVMs();
    const f = await fixture(
      model(async ({ last, text }) => {
        if (last.role === "toolResult") return fauxAssistantMessage("SCRIPT_DONE");
        if (text.includes("ASK")) {
          const id = /ASK (\d+)/.exec(text)![1];
          return fauxAssistantMessage(
            [
              fauxToolCall("codemode", {
                code: `return await tools.ask({ questions: [{ id: "q", question: "Go ${id}?", options: [{ value: "yes", label: "Yes" }] }] });`,
              }),
            ],
            { stopReason: "toolUse" },
          );
        }
        if (text.includes("RUN"))
          return fauxAssistantMessage(
            [fauxToolCall("codemode", { code: 'return "ran while they waited";' })],
            { stopReason: "toolUse" },
          );
        return fauxAssistantMessage(`UNEXPECTED ${text}`);
      }),
    );
    const sandbox = codemodeScriptSandbox(VMS);
    const registry = createRegistry();
    registry.install(DurableAsk);
    registry.install(createCodemodeExtension({ sandbox, models: false }));
    const harness = await Harness.open(
      await openNodeSqliteStorage(join(f.dir, "slots.sqlite")),
      { models: f.models, registry, settings: { compaction: { enabled: false } } },
      context,
    );
    const open = () =>
      harness.createConversation(
        {
          ownership: { kind: "ownerless" },
          agent: {
            model: { provider: "faux", modelId: "faux-1" },
            extensions: [DurableAsk, { name: "codemode" } as never],
            cwd: f.dir,
          },
        },
        context,
      );
    try {
      const waiting: Conversation[] = [];
      for (let index = 0; index < WAITING; index++) {
        const conversation = await open();
        await conversation.submit({ type: "input", content: `ASK ${index}` }, context);
        waiting.push(conversation);
        await until(async () => !!(await askCard(harness, conversation)), "the script's ask");
      }
      await until(() => vms.alive === 0, "every waiting script giving up its VM");

      const runner = await open();
      await runner.submit({ type: "input", content: "RUN" }, context);
      await until(async () => (await scriptResult(runner)) !== undefined, "the new script");
      expect(await scriptResult(runner)).toEqual({
        isError: false,
        text: expect.stringContaining("ran while they waited"),
      });

      // Every person answers at once.
      await Promise.all(
        waiting.map(async (conversation) => {
          const card = (await askCard(harness, conversation))!;
          await conversation.commit(
            (tx) =>
              answerUI(tx, conversation.id, [
                {
                  taskId: card.taskId,
                  response: { id: card.request.id, value: JSON.stringify({ q: "yes" }) },
                },
              ]),
            context,
          );
        }),
      );
      await until(
        async () =>
          (await Promise.all(waiting.map((c) => scriptResult(c)))).every(
            (result) => result !== undefined,
          ),
        "every waiting script",
      );
      for (const [index, conversation] of waiting.entries())
        expect(await scriptResult(conversation)).toEqual({
          isError: false,
          text: expect.stringContaining(`Go ${index}?: yes`),
        });
      expect(vms.peak).toBe(VMS);
    } finally {
      vms.stop();
      await harness.close(context);
      await sandbox.close();
    }
  }, 60_000);

  /** A script waiting on its one call until `answer` is called. */
  function startWaiting(
    sandbox: CodemodeSandbox,
    limits: { timeoutMs?: number; signal?: AbortSignal } = {},
  ) {
    let answer: (() => void) | undefined;
    const run = sandbox.start("return await tools.wait({});", {
      startedAt: Date.now(),
      seed: 1,
      tools: [{ name: "wait", description: "waits" }],
      onCall: (call) => {
        answer = () => run.deliver(1, Date.now(), call.id, { ok: true, value: "done" });
      },
      ...limits,
    });
    return { result: run.result, started: () => answer !== undefined, answer: () => answer!() };
  }

  it("ends a script stopped or timed out in line without giving away a slot", async () => {
    const vms = countVMs();
    const sandbox = codemodeScriptSandbox(2);
    try {
      const holders = [startWaiting(sandbox), startWaiting(sandbox)];
      await until(() => holders.every((run) => run.started()), "both slots taken");

      const stop = new AbortController();
      const stopped = startWaiting(sandbox, { signal: stop.signal });
      const timed = startWaiting(sandbox, { timeoutMs: 50 });
      const next = startWaiting(sandbox);
      stop.abort(new Error("Stopped by the user"));
      expect(await stopped.result).toMatchObject({
        ok: false,
        error: { kind: "aborted", message: "Stopped by the user" },
      });
      expect(await timed.result).toMatchObject({ ok: false, error: { kind: "timeout" } });
      // Neither took a slot, so neither freed one.
      await new Promise((resolve) => setTimeout(resolve, 200));
      expect(next.started()).toBe(false);
      expect(vms.alive).toBe(2);

      holders[0]!.answer();
      expect(await holders[0]!.result).toMatchObject({ ok: true, value: "done" });
      await until(() => next.started(), "the script behind them");
      expect([stopped.started(), timed.started()]).toEqual([false, false]);
      for (const run of [holders[1]!, next]) {
        run.answer();
        expect(await run.result).toMatchObject({ ok: true, value: "done" });
      }
      await until(() => vms.alive === 0, "every VM ending");

      // Both slots are free again, and only two.
      const after = [startWaiting(sandbox), startWaiting(sandbox), startWaiting(sandbox)];
      await until(() => after[0]!.started() && after[1]!.started(), "both slots taken again");
      expect(after[2]!.started()).toBe(false);
      for (const run of after) {
        await until(() => run.started(), "its turn");
        run.answer();
        expect(await run.result).toMatchObject({ ok: true, value: "done" });
      }
      expect(vms.peak).toBe(2);
    } finally {
      vms.stop();
      await sandbox.close();
    }
  }, 60_000);
});
