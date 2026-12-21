import {} from "node:fs";
import { join } from "node:path";

import { ModelRuntime } from "@earendil-works/pi-coding-agent";
import { normalizeContext } from "@earendil-works/pi-ai/utils/transcript";
import { afterEach, describe, expect, it, vi } from "vitest";

import {
  E2E_FAUX_MODEL_ID,
  E2E_FAUX_PROVIDER_ID,
  e2eFauxReplyText,
  e2eFauxToolCalls,
  registerE2EFauxProvider,
} from "../src/e2e-faux-provider.js";
import { makeTempDir } from "./harness/temp-dir.js";

const FAST_TOKENS_PER_SECOND = 100_000;

async function modelRuntime(): Promise<ModelRuntime> {
  const dir = makeTempDir("oppi-e2e-faux-");
  return ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
}

function prompt(text: string) {
  return { messages: [{ role: "user" as const, content: text, timestamp: Date.now() }] };
}

describe("E2E faux provider", () => {
  afterEach(() => {
    vi.unstubAllEnvs();
  });

  it.each([
    { harness: undefined, faux: "1" },
    { harness: "1", faux: undefined },
    { harness: "0", faux: "1" },
  ])("stays off unless both E2E gates are set: %o", async ({ harness, faux }) => {
    vi.stubEnv("OPPI_E2E_UI_HARNESS", harness);
    vi.stubEnv("OPPI_E2E_FAUX_PROVIDER", faux);
    const models = await modelRuntime();

    expect(await registerE2EFauxProvider(models, FAST_TOKENS_PER_SECOND)).toBe(false);
    expect(models.getRegisteredNativeProvider(E2E_FAUX_PROVIDER_ID)).toBeUndefined();
  });

  it("answers every request, including concurrent ones, with the scripted reply", async () => {
    vi.stubEnv("OPPI_E2E_UI_HARNESS", "1");
    vi.stubEnv("OPPI_E2E_FAUX_PROVIDER", "1");
    const models = await modelRuntime();
    expect(await registerE2EFauxProvider(models, FAST_TOKENS_PER_SECOND)).toBe(true);
    await models.refresh({ allowNetwork: false });

    const model = models.getModel(E2E_FAUX_PROVIDER_ID, E2E_FAUX_MODEL_ID);
    expect(model).toBeDefined();
    const replies = await Promise.all(
      ["first", "second", "third"].map((text) => models.completeSimple(model!, prompt(text))),
    );

    expect(replies.map((reply) => reply.stopReason)).toEqual(["stop", "stop", "stop"]);
    expect(replies.map((reply) => reply.content)).toEqual(
      ["first", "second", "third"].map((text) => [{ type: "text", text: e2eFauxReplyText(text) }]),
    );
  }, 60_000);

  it("calls a tool for a directive on the prompt's last line, and answers its result with text", async () => {
    vi.stubEnv("OPPI_E2E_UI_HARNESS", "1");
    vi.stubEnv("OPPI_E2E_FAUX_PROVIDER", "1");
    const models = await modelRuntime();
    expect(await registerE2EFauxProvider(models, FAST_TOKENS_PER_SECOND)).toBe(true);
    await models.refresh({ allowNetwork: false });
    const model = models.getModel(E2E_FAUX_PROVIDER_ID, E2E_FAUX_MODEL_ID)!;

    // A child's task arrives under a model-only header; the directive is its last line.
    const spawn = await models.completeSimple(
      model,
      prompt("faux:subagent kid faux:bash echo tick"),
    );
    expect(spawn.stopReason).toBe("toolUse");
    expect(spawn.content).toMatchObject([
      {
        type: "toolCall",
        name: "subagent__spawn",
        arguments: { name: "kid", task: "faux:bash echo tick" },
      },
    ]);
    expect(e2eFauxToolCalls(prompt("faux:subagent-wait kid faux:bash echo tick").messages)).toEqual(
      [
        {
          name: "subagent__spawn",
          arguments: { name: "kid", task: "faux:bash echo tick", wait: true },
        },
      ],
    );
    // Several children in one answer.
    expect(
      e2eFauxToolCalls(prompt("faux:subagents a Plan it. || b faux:bash sleep 9").messages),
    ).toEqual([
      { name: "subagent__spawn", arguments: { name: "a", task: "Plan it." } },
      { name: "subagent__spawn", arguments: { name: "b", task: "faux:bash sleep 9" } },
    ]);
    // A request that offers codemode but not the tool calls it from a script, as a durable
    // session's model does; an offered tool stays a direct call.
    const offering = (text: string) =>
      normalizeContext({
        ...prompt(text),
        tools: ["bash", "codemode"].map((name) => ({
          name,
          description: name,
          parameters: { type: "object", properties: {} },
        })),
      }).messages;
    expect(e2eFauxToolCalls(offering("faux:subagent-wait kid Plan it."))).toEqual([
      {
        name: "codemode",
        arguments: {
          code: 'return await tools.subagent__spawn({"name":"kid","task":"Plan it.","wait":true});',
        },
      },
    ]);
    expect(e2eFauxToolCalls(offering("faux:bash echo tick"))).toEqual([
      { name: "bash", arguments: { command: "echo tick" } },
    ]);
    const child = await models.completeSimple(
      model,
      prompt("[From parent]\n\nfaux:bash echo tick"),
    );
    expect(child.content).toMatchObject([
      { type: "toolCall", name: "bash", arguments: { command: "echo tick" } },
    ]);

    // A one-line prompt hands over a multi-line brief whose last line the child acts on.
    expect(
      e2eFauxToolCalls(
        prompt("faux:subagent kid Read the brief.\\n\\nfaux:bash echo tick").messages,
      ),
    ).toEqual([
      {
        name: "subagent__spawn",
        arguments: { name: "kid", task: "Read the brief.\n\nfaux:bash echo tick" },
      },
    ]);

    // A one-line prompt carries a multi-line script.
    expect(e2eFauxToolCalls(prompt("faux:codemode const a = 1;\\nreturn a;").messages)).toEqual([
      { name: "codemode", arguments: { code: "const a = 1;\nreturn a;" } },
    ]);

    // A plugin's own tool, with JSON arguments; anything but a JSON object makes no call.
    expect(
      e2eFauxToolCalls(prompt('faux:tool example_board_add {"title":"Ship it"}').messages),
    ).toEqual([{ name: "example_board_add", arguments: { title: "Ship it" } }]);
    expect(e2eFauxToolCalls(prompt("faux:tool example_board_add {not json}").messages)).toEqual([]);

    // The tool's result is answered with text, and an echoed directive is not a call.
    expect(
      e2eFauxToolCalls([
        ...prompt("faux:bash echo tick").messages,
        {
          role: "toolResult",
          toolCallId: "c",
          toolName: "bash",
          content: [],
          isError: false,
          timestamp: 0,
        },
      ]),
    ).toEqual([]);
    expect(e2eFauxToolCalls(prompt(e2eFauxReplyText("faux:bash echo tick")).messages)).toEqual([]);

    // A child can ask the user, and fail the way a provider refuses a request.
    expect(
      e2eFauxToolCalls(prompt("[From parent]\n\nfaux:ask Land which first?").messages),
    ).toMatchObject([
      { name: "ask", arguments: { questions: [{ question: "Land which first?" }] } },
    ]);
    const failed = await models.completeSimple(model, prompt("faux:fail Bad request: refused"));
    expect(failed).toMatchObject({ stopReason: "error", errorMessage: "Bad request: refused" });

    // Side calls from composer-suggestions get scripted turn and ask suggestions.
    const { ASK_SUGGESTION_INSTRUCTIONS, SUGGESTION_INSTRUCTIONS } =
      await import("../plugins/composer-suggestions/contract.js");
    const turnSide = await models.completeSimple(model, {
      systemPrompt: SUGGESTION_INSTRUCTIONS,
      messages: prompt("user turn").messages,
    });
    expect(turnSide.content[0]).toMatchObject({ type: "text" });
    expect((turnSide.content[0] as { text: string }).text).toContain("Run the tests");
    const askSide = await models.completeSimple(model, {
      systemPrompt: ASK_SUGGESTION_INSTRUCTIONS,
      messages: prompt("question").messages,
    });
    expect(askSide.content[0]).toMatchObject({ type: "text" });
    expect((askSide.content[0] as { text: string }).text).toContain("Use SQLite for local dev");
  }, 60_000);
});
