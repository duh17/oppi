import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import { Harness, createRegistry, type Conversation } from "@earendil-works/pi-durable";
import { createCodemodeExtension, CODEMODE_TOOL_NAME } from "@earendil-works/pi-durable/codemode";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { DurableAsk } from "../plugins/ask/server.js";
import { codemodeScriptSandbox } from "../src/durable-harness.js";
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

describe("codemode scripts on the server", () => {
  it("runs a new script while ten scripts wait on a person, then finishes them all", async () => {
    const WAITING = 10;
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
    const sandbox = codemodeScriptSandbox();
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
      }
      await until(
        async () => (await Promise.all(waiting.map((c) => askCard(harness, c)))).every(Boolean),
        "every script waiting on its ask",
      );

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
    } finally {
      await harness.close(context);
      await sandbox.close();
    }
  }, 60_000);

  it("fails a script past 32 alive, waiting ones included, and starts one again once one ends", async () => {
    const sandbox = codemodeScriptSandbox();
    // Each run's answer, by run: scripts make their calls in no fixed order.
    const calls = new Map<unknown, () => void>();
    const start = (code: string) => {
      const run = sandbox.start(code, {
        startedAt: Date.now(),
        seed: 1,
        tools: [{ name: "wait", description: "waits" }],
        onCall: (call) =>
          calls.set(run, () => run.deliver(1, Date.now(), call.id, { ok: true, value: "done" })),
      });
      return run;
    };
    try {
      const waiting = Array.from({ length: 32 }, () => start("return await tools.wait({});"));
      await until(async () => calls.size === 32, "32 scripts waiting");
      expect(await start('return "one too many";').result).toMatchObject({
        ok: false,
        error: {
          message: expect.stringContaining(
            "32 codemode scripts are already running or waiting on this server; try again when one finishes",
          ),
        },
      });
      calls.get(waiting[0])!();
      expect(await waiting[0]!.result).toMatchObject({ ok: true, value: "done" });
      // Its VM is released once its worker exits.
      await until(
        async () => (await start('return "again";').result).ok,
        "a script starting again",
      );
      for (const run of waiting.slice(1)) {
        calls.get(run)!();
        expect(await run.result).toMatchObject({ ok: true, value: "done" });
      }
    } finally {
      await sandbox.close();
    }
  }, 60_000);
});
