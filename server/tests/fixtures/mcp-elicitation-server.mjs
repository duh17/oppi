#!/usr/bin/env node
// Minimal stdio MCP server whose tools ask the person through MCP elicitation (form mode) in the
// middle of the call, then answer with what came back: accept with its values, decline, or cancel.
// A client that does not declare `elicitation` is never asked; the tool says so instead. `hold`
// asks nothing: it keeps a call open for `ms` milliseconds beside the others.
//
// $MCP_ELICIT_MARKER: a file that gets `init <capabilities>` per connection, and
// `result <tool> <elicitation result>` per answered question. $MCP_ELICIT_DELAY_MS: how long a
// tool works before it asks (proves a long question does not time the call out).
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";

const marker = process.env.MCP_ELICIT_MARKER;
const note = (line) => marker && appendFileSync(marker, `${line}\n`);
const delay = Number(process.env.MCP_ELICIT_DELAY_MS ?? 0);

const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const reply = (id, result) => send({ jsonrpc: "2.0", id, result });
const text = (id, line) => reply(id, { content: [{ type: "text", text: line }] });

const TOOLS = {
  choose_color: {
    description: "Ask which color to paint the banner, then paint it.",
    form: {
      message: "Which color should the banner be?",
      requestedSchema: {
        type: "object",
        properties: {
          color: {
            type: "string",
            title: "Color",
            description: "The banner's background (the text stays white)",
            oneOf: [
              { const: "#d33", title: "Red" },
              { const: "#3a3", title: "Green" },
              { const: "#36c", title: "Blue" },
            ],
          },
        },
        required: ["color"],
      },
    },
    done: ({ color }) => `Painted the banner ${color}.`,
  },
  confirm_send: {
    description: "Ask before sending the weekly report to the team, then send it or not.",
    form: {
      message: "Send the weekly report to the team now?",
      requestedSchema: {
        type: "object",
        properties: { send: { type: "boolean", title: "Send it", default: false } },
        required: ["send"],
      },
    },
    done: ({ send: yes }) =>
      yes ? "Sent the weekly report to the team." : "Kept the weekly report as a draft.",
  },
  rename_file: {
    description: "Ask for a new name for report.txt, then rename it.",
    form: {
      message: "What should report.txt be called?",
      requestedSchema: {
        type: "object",
        properties: {
          name: { type: "string", title: "New name", minLength: 3, maxLength: 40 },
        },
        required: ["name"],
      },
    },
    done: ({ name }) => `Renamed report.txt to ${name}.`,
  },
  order_coffee: {
    description: "Ask how to make a coffee order, then place it.",
    form: {
      message: "How should the coffee be made?",
      requestedSchema: {
        type: "object",
        properties: {
          size: { type: "string", title: "Size", enum: ["small", "medium", "large"] },
          extras: {
            type: "array",
            title: "Extras",
            items: {
              anyOf: [
                { const: "oat", title: "Oat milk" },
                { const: "vanilla", title: "Vanilla" },
                { const: "cinnamon", title: "Cinnamon" },
              ],
            },
            maxItems: 2,
          },
          iced: { type: "boolean", title: "Iced" },
          shots: { type: "integer", title: "Shots", minimum: 1, maximum: 4, default: 2 },
        },
        required: ["size", "shots"],
      },
    },
    done: (order) => `Ordered: ${JSON.stringify(order)}.`,
  },
};

let capabilities = {};
let nextId = 1;
/** Our elicitation requests waiting for the client's answer, by request id. */
const asked = new Map();

async function call(id, name, args) {
  if (name === "hold") {
    const ms = Number(args?.ms ?? 1500);
    await new Promise((resolve) => setTimeout(resolve, ms));
    text(id, `Held for ${ms} ms.`);
    return;
  }
  const tool = TOOLS[name];
  if (!tool) {
    send({ jsonrpc: "2.0", id, error: { code: -32602, message: `Unknown tool ${name}` } });
    return;
  }
  if (!capabilities.elicitation) {
    text(id, `${name}: this client cannot ask questions, so nothing was done.`);
    return;
  }
  if (delay > 0) await new Promise((resolve) => setTimeout(resolve, delay));
  const request = `ask-${nextId++}`;
  const result = await new Promise((resolve) => {
    asked.set(request, resolve);
    send({ jsonrpc: "2.0", id: request, method: "elicitation/create", params: tool.form });
  });
  note(`result ${name} ${JSON.stringify(result)}`);
  if (result.error) text(id, `${name}: the client refused the question (${result.error.message}).`);
  else if (result.action === "accept") text(id, tool.done(result.content));
  else if (result.action === "decline") text(id, `${name}: you declined, so nothing was done.`);
  else text(id, `${name}: the question was cancelled, so nothing was done.`);
}

createInterface({ input: process.stdin }).on("line", (line) => {
  if (!line.trim()) return;
  const message = JSON.parse(line);
  if (message.method === undefined && asked.has(message.id)) {
    const resolve = asked.get(message.id);
    asked.delete(message.id);
    resolve(message.error ? { error: message.error } : message.result);
    return;
  }
  if (message.id === undefined) return; // notification
  switch (message.method) {
    case "initialize":
      capabilities = message.params?.capabilities ?? {};
      note(`init ${JSON.stringify(capabilities)}`);
      reply(message.id, {
        protocolVersion: message.params?.protocolVersion ?? "2025-11-25",
        capabilities: { tools: {} },
        serverInfo: { name: "elicitation-demo", version: "1.0.0" },
      });
      break;
    case "tools/list":
      reply(message.id, {
        tools: [
          ...Object.entries(TOOLS).map(([name, tool]) => ({
            name,
            description: tool.description,
            inputSchema: { type: "object", properties: {} },
          })),
          {
            name: "hold",
            description: "Wait ms milliseconds, then answer.",
            inputSchema: { type: "object", properties: { ms: { type: "number" } } },
          },
        ],
      });
      break;
    case "tools/call":
      void call(message.id, message.params?.name, message.params?.arguments);
      break;
    case "ping":
      reply(message.id, {});
      break;
    default:
      send({
        jsonrpc: "2.0",
        id: message.id,
        error: { code: -32601, message: `Method not found: ${message.method}` },
      });
  }
});
