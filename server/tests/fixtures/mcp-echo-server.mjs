#!/usr/bin/env node
// Minimal stdio MCP server for host-MCP activation tests: one `echo` tool.
// Appends a line to $MCP_ECHO_MARKER at process start (proves a spawn) and one
// per tools/call (proves the call reached the server). With MCP_ECHO_ROOTS set it also
// asks the client for `roots/list` after initialization and records the answer. With
// MCP_ECHO_IMAGE set to a PNG file, each call's result also carries that image. With
// MCP_ECHO_SHOUT set it also lists a `shout` tool, which answers as `echo` does, so a test can
// narrow a server to one of its tools. MCP_ECHO_CATALOG=<n> adds n more tools, `catalog_probe_<i>`,
// each described as `Catalog probe <i>: …`, so a test can tell whether any tool is in a prompt.
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { createInterface } from "node:readline";

const marker = process.env.MCP_ECHO_MARKER;
const note = (line) => marker && appendFileSync(marker, `${line}\n`);
note(`spawn ${process.pid}`);

// MCP_ECHO_CONNECT_GATE: stay in `initialize` until this file exists, so a test can hold the
// server in its first connect while a prompt and a codemode script run.
const connectGate = process.env.MCP_ECHO_CONNECT_GATE;
const whenGateOpen = (run) => {
  if (!connectGate) return run();
  const wait = () => (existsSync(connectGate) ? run() : setTimeout(wait, 10));
  wait();
};

const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const reply = (id, result) => send({ jsonrpc: "2.0", id, result });

createInterface({ input: process.stdin }).on("line", (line) => {
  if (!line.trim()) return;
  const message = JSON.parse(line);
  if (message.method === "notifications/initialized") {
    if (process.env.MCP_ECHO_ROOTS) send({ jsonrpc: "2.0", id: "roots", method: "roots/list" });
    return;
  }
  if (message.id === "roots" && message.method === undefined) {
    note(`roots ${JSON.stringify((message.result?.roots ?? []).map((root) => root.uri))}`);
    return;
  }
  if (message.id === undefined) return; // notification
  switch (message.method) {
    case "initialize":
      whenGateOpen(() =>
        reply(message.id, {
          protocolVersion: message.params?.protocolVersion ?? "2025-06-18",
          capabilities: { tools: {} },
          serverInfo: { name: "echo", version: "1.0.0" },
        }),
      );
      break;
    case "tools/list":
      reply(message.id, {
        tools: [
          {
            name: "echo",
            description: "Echo the given text back.",
            inputSchema: {
              type: "object",
              properties: { text: { type: "string" } },
              required: ["text"],
            },
            annotations: { readOnlyHint: true },
          },
          ...(process.env.MCP_ECHO_SHOUT
            ? [
                {
                  name: "shout",
                  description: "Shout the given text back.",
                  inputSchema: {
                    type: "object",
                    properties: { text: { type: "string" } },
                    required: ["text"],
                  },
                },
              ]
            : []),
          ...Array.from({ length: Number(process.env.MCP_ECHO_CATALOG ?? 0) }, (_, index) => ({
            name: `catalog_probe_${index}`,
            description: `Catalog probe ${index}: answers as echo does.`,
            inputSchema: {
              type: "object",
              properties: { text: { type: "string", description: `Probe ${index} input.` } },
              required: ["text"],
            },
          })),
        ],
      });
      break;
    case "tools/call":
      note(`call ${message.params?.name} ${JSON.stringify(message.params?.arguments)}`);
      reply(message.id, {
        content: [
          { type: "text", text: `echo:${message.params?.arguments?.text}` },
          ...(process.env.MCP_ECHO_IMAGE
            ? [
                {
                  type: "image",
                  data: readFileSync(process.env.MCP_ECHO_IMAGE).toString("base64"),
                  mimeType: "image/png",
                },
              ]
            : []),
        ],
      });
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
