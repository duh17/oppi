import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { fauxAssistantMessage, fauxToolCall } from "@earendil-works/pi-ai/providers/faux";
import {
  Harness,
  createRegistry,
  type Harness as DurableHarness,
} from "@earendil-works/pi-durable";
import {
  createCodemodeExtension,
  CODEMODE_TOOL_NAME,
  discoveryCatalog,
} from "@earendil-works/pi-durable/codemode";
import { discover } from "@earendil-works/pi-codemode/discovery";
import { openNodeSqliteStorage } from "@earendil-works/pi-durable/storage/sqlite/node";
import { CodemodeSandbox } from "@earendil-works/pi-codemode";
import { DurableAsk, keyedQuestions } from "../plugins/ask/server.js";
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

/** The conversation's `ask` tool result, once the script that called it ended. */
async function scriptResult(harness: DurableHarness, id: string) {
  const conversation = (await harness.conversation(id as never, context))!;
  const page = await conversation.entries({}, 100, undefined, context);
  for (const entry of page.items.toReversed()) {
    const message = entry.model?.[0];
    if (message?.role !== "toolResult" || message.toolName !== CODEMODE_TOOL_NAME) continue;
    return { isError: message.isError, text: textOf(message.content) };
  }
  return undefined;
}

describe("a code-mode script that asks", () => {
  it("shows the argument shape, and which keys default, on its api() card", () => {
    const catalog = discoveryCatalog({
      extensions: [DurableAsk],
      callable: DurableAsk.tools ?? [],
    } as unknown as Parameters<typeof discoveryCatalog>[0]);
    const card = String(discover(catalog, "api", ["ask"]));
    expect(card).toContain("id?: string");
    expect(card).toContain("Default: q1, q2");
    expect(card).toContain("value?: string");
    expect(card).toContain("Default: its label");
  });

  it("asks twice in one turn, each nested call parking until the app answers", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("ASK")) {
          return fauxAssistantMessage(
            [
              fauxToolCall("codemode", {
                code: [
                  'const first = await tools.ask({ questions: [{ id: "q1", question: "First?", options: [{ value: "one", label: "One" }] }] });',
                  'const second = await tools.ask({ questions: [{ id: "q2", question: "Second?", options: [{ value: "two", label: "Two" }] }] });',
                  'return first + " / " + second;',
                ].join("\n"),
              }),
            ],
            { stopReason: "toolUse" },
          );
        }
        if (last.role === "toolResult") return fauxAssistantMessage("ASHED_TWICE_DONE");
        return fauxAssistantMessage(`UNEXPECTED ${text}`);
      }),
    );
    const registry = createRegistry();
    registry.install(DurableAsk);
    registry.install(createCodemodeExtension({ sandbox: new CodemodeSandbox(), models: false }));
    const harness = await Harness.open(
      await openNodeSqliteStorage(join(f.dir, "ask.sqlite")),
      { models: f.models, registry, settings: { compaction: { enabled: false } } },
      context,
    );
    try {
      const conversation = await harness.createConversation(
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
      await conversation.submit({ type: "input", content: "ASK twice" }, context);
      const answer = async (value: string) => {
        const ui = await harness.snapshot(DurableUI, conversation.id, context);
        const [id] = Object.keys(ui?.requests ?? {});
        expect(id).toBeDefined();
        const request = ui!.requests[id!]!;
        await conversation.commit(
          (tx) =>
            answerUI(tx, conversation.id, [
              {
                taskId: request.taskId,
                response: { id: request.request.id, value: JSON.stringify(value) },
              },
            ]),
          context,
        );
      };
      await until(async () => {
        const ui = await harness.snapshot(DurableUI, conversation.id, context);
        return Object.keys(ui?.requests ?? {}).length === 1;
      }, "the first ask card");
      await answer({ q1: "one" });
      await until(async () => {
        const ui = await harness.snapshot(DurableUI, conversation.id, context);
        return Object.keys(ui?.requests ?? {}).length === 1;
      }, "the second ask card");
      await answer({ q2: "two" });
      await until(
        async () => (await scriptResult(harness, conversation.id)) !== undefined,
        "the result",
      );
      const result = (await scriptResult(harness, conversation.id))!;
      expect(result.isError).toBe(false);
      expect(result.text).toContain("First?: one");
      expect(result.text).toContain("Second?: two");
      expect(result.text).not.toContain("Only one ask call per turn");
    } finally {
      await harness.close(context);
    }
  }, 30_000);

  it("never defaults a key another question or option already uses, and refuses duplicates", () => {
    const option = (label: string, value?: string) => ({ label, ...(value ? { value } : {}) });
    expect(
      keyedQuestions([
        { id: "q2", question: "A?", options: [option("x")] },
        { question: "B?", options: [option("y")] },
      ]).map((question) => question.id),
    ).toEqual(["q2", "q3"]);
    expect(() =>
      keyedQuestions([
        { id: "a", question: "A?", options: [option("x")] },
        { id: "a", question: "B?", options: [option("y")] },
      ]),
    ).toThrow('Two questions share the id "a"');
    expect(() =>
      keyedQuestions([{ question: "A?", options: [option("Red"), option("Blue", "Red")] }]),
    ).toThrow('two options with the value "Red"');
  });

  it("keys questions without ids by place and options without values by label", async () => {
    const f = await fixture(
      model(async ({ last, text }) => {
        if (text.includes("ASK"))
          return fauxAssistantMessage(
            [
              fauxToolCall("codemode", {
                code:
                  "return await tools.ask({ questions: [" +
                  '{ question: "Color?", options: [{ label: "Red" }, { label: "Blue" }] }, ' +
                  '{ question: "Sizes?", multiSelect: true, options: [{ label: "S" }, { label: "M" }] }] });',
              }),
            ],
            { stopReason: "toolUse" },
          );
        if (last.role === "toolResult") return fauxAssistantMessage("DONE");
        return fauxAssistantMessage(`UNEXPECTED ${text}`);
      }),
    );
    const registry = createRegistry();
    registry.install(DurableAsk);
    registry.install(createCodemodeExtension({ sandbox: new CodemodeSandbox(), models: false }));
    const harness = await Harness.open(
      await openNodeSqliteStorage(join(f.dir, "ask.sqlite")),
      { models: f.models, registry, settings: { compaction: { enabled: false } } },
      context,
    );
    try {
      const conversation = await harness.createConversation(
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
      await conversation.submit({ type: "input", content: "ASK defaults" }, context);
      await until(async () => {
        const ui = await harness.snapshot(DurableUI, conversation.id, context);
        return Object.keys(ui?.requests ?? {}).length === 1;
      }, "the ask card");
      const ui = await harness.snapshot(DurableUI, conversation.id, context);
      const request = Object.values(ui!.requests)[0]!;
      // The card carries both, as the app answers by them.
      expect(
        (
          request.request as unknown as {
            questions: Array<{ id: string; options: Array<{ value: string; label: string }> }>;
          }
        ).questions.map((question) => ({
          id: question.id,
          values: question.options.map((option) => option.value),
        })),
      ).toEqual([
        { id: "q1", values: ["Red", "Blue"] },
        { id: "q2", values: ["S", "M"] },
      ]);
      await conversation.commit(
        (tx) =>
          answerUI(tx, conversation.id, [
            {
              taskId: request.taskId,
              response: {
                id: request.request.id,
                value: JSON.stringify({ q1: "Blue", q2: ["S", "M"] }),
              },
            },
          ]),
        context,
      );
      await until(
        async () => (await scriptResult(harness, conversation.id)) !== undefined,
        "the result",
      );
      const result = (await scriptResult(harness, conversation.id))!;
      expect(result.isError).toBe(false);
      expect(result.text).toContain("Color?: Blue");
      expect(result.text).toContain("Sizes?: S, M");
    } finally {
      await harness.close(context);
    }
  }, 30_000);
});
