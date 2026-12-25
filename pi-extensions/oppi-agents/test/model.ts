// A scripted model that keeps what it was really sent. What it answers goes by the marks in a conversation's messages:
// `{do 3}` runs script 3 once, in code mode; what `on` was told of comes next, and everything else is answered with "Done.".

import { createServer } from "node:http";
import type { AddressInfo } from "node:net";

export type Asked = { readonly model: string; readonly thinking: string; readonly tools: readonly string[]; readonly system: string; readonly messages: readonly string[]; readonly raw: string };
const textOf = (content: unknown) => (Array.isArray(content) ? content.map((part: { text?: string }) => part.text ?? "").join("\n") : String(content ?? ""));

/** An answer, or a failure; `until`: held back until it is released. */
export type Step = { readonly say?: string; readonly fail?: string; readonly until?: true };

export async function scriptedModel() {
  const steps: { readonly words: string; readonly step: Step; readonly held: Promise<void> | undefined }[] = [];
  const scripts: string[] = [];
  const ran = new Set<string>();
  const asked: Asked[] = [];
  const reactions: { readonly words: string; readonly code: () => string }[] = [];
  const server = createServer(async (request, response) => {
    let raw = "";
    for await (const chunk of request) raw += chunk;
    const { messages, model, tools = [], reasoning_effort: thinking = "off" } = JSON.parse(raw) as { messages: { role: string; content: unknown }[]; model: string; tools?: { function: { name: string } }[]; reasoning_effort?: string };
    const isSystem = ({ role }: { role: string }) => role === "system" || role === "developer";
    const talk = messages.filter((each) => !isSystem(each)).map(({ role, content }) => `${role}: ${textOf(content)}`);
    asked.push({ model, thinking, tools: tools.map((tool) => tool.function.name), system: messages.filter(isSystem).map(({ content }) => textOf(content)).join("\n"), messages: talk, raw });
    const script = talk.flatMap((text) => (text.startsWith("user:") ? [...text.matchAll(/\{do \d+\}/g)].map(([mark]) => mark) : [])).find((mark) => !ran.has(mark));
    if (script !== undefined) ran.add(script);
    const newest = talk.findLast((text) => text.startsWith("user:")) ?? "";
    const isReport = newest.includes('<sender kind="plugin"');
    const reaction = script === undefined && isReport && talk.at(-1) === newest ? reactions.find(({ words }) => newest.includes(words))?.code() : undefined;
    // A report has the words of the work it is about.
    const { step, held } = (script === undefined && !isReport && steps.find(({ words }) => newest.includes(words))) || { step: {} as Step, held: undefined };
    await held;
    if (step.fail !== undefined) return void response.writeHead(400, { "content-type": "application/json" }).end(JSON.stringify({ error: { message: step.fail } }));
    const chunk = (delta: object, finish: string | null = null) => `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model, choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
    const out =
      script === undefined && reaction === undefined
        ? chunk({ role: "assistant", content: step.say ?? "Done." }) + chunk({}, "stop")
        : chunk({ role: "assistant", tool_calls: [{ index: 0, id: `call_${asked.length}`, type: "function", function: { name: "codemode", arguments: JSON.stringify({ code: reaction ?? scripts[Number(script!.slice(4, -1))] }) } }] }) + chunk({}, "tool_calls");
    response.writeHead(200, { "content-type": "text/event-stream" }).end(`${out}data: [DONE]\n\n`);
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const provider = (...models: string[]) => ({
    baseUrl: `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`, api: "openai-completions", apiKey: "x",
    models: models.map((id) => ({ id, name: `${id[0]!.toUpperCase()}${id.slice(1)}`, input: ["text"], reasoning: true, contextWindow: 100_000, maxTokens: 4_000 })),
  });
  return {
    /** What Roam's `models.json` says of it. */
    providers: { providers: { orchard: provider("apple", "pear"), meadow: provider("clover"), faraway: provider("fig") } },
    /** What to say to an agent for it to run `code`. */
    script: (code: string) => `{do ${scripts.push(code) - 1}}`,
    /** What is answered while the newest message has `words`, unless that is a report. */
    on: (words: string, step: Step) => {
      const { promise, resolve } = Promise.withResolvers<void>();
      steps.push({ words, step, held: step.until ? promise : undefined });
      return { release: () => resolve() };
    },
    /** Has an agent that is told of a session's end with `words` run what `code` gives. */
    react: (words: string, code: () => string) => void reactions.push({ words, code }),
    asked,
    /** The requests of conversations whose first message has `words`. */
    of: (words: string) => asked.filter(({ messages }) => messages.find((message) => message.startsWith("user:"))?.includes(words)),
    close: () => {
      server.closeAllConnections();
      server.close();
    },
  };
}
