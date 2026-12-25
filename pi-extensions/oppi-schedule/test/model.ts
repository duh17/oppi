// A scripted model: what it answers goes by the word in brackets in a conversation's first message, `[pears] …`.

import { createServer } from "node:http";
import type { AddressInfo } from "node:net";

/** One answer: words, or a code mode script, or a failure; `until` holds it back. */
export type Step = { readonly say: string; readonly until?: Promise<unknown> } | { readonly code: string; readonly until?: Promise<unknown> } | { readonly fail: string; readonly until?: Promise<unknown> };
type Message = { readonly role: string; readonly content: unknown };

/** $2 a million tokens in, $10 out: 1,000 and 100 of each answer make $0.003. */
export const ANSWER_COST = 0.003;
const COST = { input: 2, output: 10, cacheRead: 0, cacheWrite: 0 };
export const ask = (question: string) => `return await tools.pi__things__workspace__ask({ question: ${JSON.stringify(question)} })`;
const textOf = (content: unknown) => (Array.isArray(content) ? content.map((part: { text?: string }) => part.text ?? "").join("\n") : String(content));

export async function scriptedModel() {
  const plans = new Map<string, readonly Step[]>();
  const scripts: string[] = [];
  const ran = new Set<string>();
  const asked: { readonly key: string; readonly host: string; readonly model: string; readonly messages: readonly string[]; readonly system: string; readonly tools: readonly string[]; readonly thinking: string }[] = [];
  const server = createServer(async (request, response) => {
    let raw = "";
    for await (const chunk of request) raw += chunk;
    const { messages, model, tools = [], reasoning_effort: thinking = "off" } = JSON.parse(raw) as { messages: Message[]; model: string; tools?: { function: { name: string } }[]; reasoning_effort?: string };
    const talk = messages.filter(({ role }) => role !== "system" && role !== "developer");
    const key = /\[([\w-]+)\]/.exec(textOf(talk.find(({ role }) => role === "user")?.content))?.[1] ?? "";
    asked.push({ key, host: String(request.headers.host).split(":")[0]!, model, messages: talk.map(({ role, content }) => `${role}: ${textOf(content)}`), system: messages.filter((each) => !talk.includes(each)).map(({ content }) => textOf(content)).join("\n"), tools: tools.map((tool) => tool.function.name), thinking });
    const steps = plans.get(key) ?? [{ say: "Done." }];
    // Each once, also when something else was said to the agent since.
    const script = talk.flatMap(({ role, content }) => (role === "user" ? [.../\{do \d+\}/g[Symbol.matchAll](textOf(content))].map(([mark]) => mark) : [])).find((mark) => !ran.has(mark));
    if (script !== undefined) ran.add(script);
    const step: Step = script !== undefined ? { code: scripts[Number(script.slice(4, -1))]! } : steps[Math.min(talk.filter(({ role }) => role === "assistant").length, steps.length - 1)]!;
    if ("until" in step) await step.until;
    if ("fail" in step) return void response.writeHead(400, { "content-type": "application/json" }).end(JSON.stringify({ error: { message: step.fail } }));
    const chunk = (delta: object, finish: string | null = null) =>
      `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "m", choices: [{ index: 0, delta, finish_reason: finish }], ...(finish ? { usage: { prompt_tokens: 1000, completion_tokens: 100, total_tokens: 1100 } } : {}) })}\n\n`;
    const out =
      "code" in step
        ? chunk({ role: "assistant", tool_calls: [{ index: 0, id: `call_${asked.length}`, type: "function", function: { name: "codemode", arguments: JSON.stringify({ code: step.code }) } }] }) + chunk({}, "tool_calls")
        : chunk({ role: "assistant", content: step.say }) + chunk({}, "stop");
    response.writeHead(200, { "content-type": "text/event-stream" }).end(`${out}data: [DONE]\n\n`);
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const model = (id: string, more: object) => ({ id, name: id, input: ["text"], contextWindow: 100_000, maxTokens: 4_000, ...more });
  return {
    /** What Roam's `models.json` says of it: one model with a price, and one without. */
    providers: { providers: { orchard: { baseUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`, api: "openai-completions", apiKey: "x", models: [model("apple", { cost: COST }), model("unpriced", {})] } } },
    /** The answers of conversations that begin with `[key]`, one after the other; the last repeats. */
    plan: (key: string, ...steps: Step[]) => void plans.set(key, steps),
    /** What to say to an agent for it to run `code`. */
    script: (code: string) => `{do ${scripts.push(code) - 1}}`,
    /** The requests of those conversations. */
    of: (key: string) => asked.filter((each) => each.key === key),
    close: () => {
      server.closeAllConnections();
      server.close();
    },
  };
}
