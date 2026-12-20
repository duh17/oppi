/**
 * `oppi mcp phone`: an MCP server over stdio that forwards each request to a fake Oppi server's
 * `POST /phone-tools/mcp` on the owner's local socket, as a real CLI process.
 */
import { spawn } from "node:child_process";
import { createServer, type Server } from "node:http";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import { cliSpawnEnv } from "./harness/cli-process.js";
import { seedConfiguredHost } from "./harness/cli-test-env.js";
import { listenOnLocalApiFixture } from "./harness/local-api-socket.js";
import { makeTempDir } from "./harness/temp-dir.js";

type Rpc = Record<string, unknown> & { id?: number | string; method?: string };

const servers: Server[] = [];

afterEach(async () => {
  for (const server of servers.splice(0)) {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  }
});

/** A fake server: `answer` replies to each posted message; undefined holds the request open. */
async function fakeServer(
  dataDir: string,
  answer: (message: Rpc) => { status: number; body?: unknown } | undefined,
) {
  const seen: { url: string; message: Rpc; hungUp: boolean }[] = [];
  const server = createServer((req, res) => {
    let text = "";
    req.setEncoding("utf8");
    req.on("data", (chunk: string) => (text += chunk));
    req.on("end", () => {
      const entry = { url: req.url ?? "", message: JSON.parse(text) as Rpc, hungUp: false };
      seen.push(entry);
      res.on("close", () => {
        if (!res.writableFinished) entry.hungUp = true;
      });
      const reply = answer(entry.message);
      if (!reply) return;
      res.writeHead(reply.status, { "Content-Type": "application/json" });
      res.end(reply.body === undefined ? undefined : JSON.stringify(reply.body));
    });
  });
  servers.push(server);
  await listenOnLocalApiFixture(server, dataDir);
  return seen;
}

function startCli(dataDir: string, args: string[]) {
  const cli = spawn("bun", ["src/cli.ts", "mcp", "phone", ...args], {
    cwd: join(import.meta.dirname, ".."),
    env: cliSpawnEnv({ OPPI_DATA_DIR: dataDir, OPPI_MCP_CLIENT: "" }),
    stdio: ["pipe", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  cli.stdout.setEncoding("utf8").on("data", (text: string) => (stdout += text));
  cli.stderr.setEncoding("utf8").on("data", (text: string) => (stderr += text));
  const exit = new Promise<number | null>((resolve) => cli.on("close", resolve));
  return {
    send: (message: Rpc) => cli.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`),
    end: () => cli.stdin.end(),
    replies: () =>
      stdout
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line) as Rpc),
    stderr: () => stderr,
    exit,
  };
}

async function until(predicate: () => boolean, what: string): Promise<void> {
  const deadline = Date.now() + 15_000;
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

describe("oppi mcp phone", { timeout: 30_000 }, () => {
  it("relays requests with its label, never forwards notifications, and hangs up a cancelled call", async () => {
    const dataDir = makeTempDir("oppi-cli-mcp-phone-");
    seedConfiguredHost(dataDir);
    const seen = await fakeServer(dataDir, (message) =>
      message.method === "tools/call" && (message.params as { name: string }).name === "slow"
        ? undefined
        : {
            status: 200,
            body: { jsonrpc: "2.0", id: message.id, result: { echo: message.method } },
          },
    );
    const cli = startCli(dataDir, ["--client", "Pi Roam"]);

    cli.send({ id: 0, method: "initialize", params: { protocolVersion: "2025-06-18" } });
    cli.send({ method: "notifications/initialized" });
    cli.send({ id: "slow-1", method: "tools/call", params: { name: "slow", arguments: {} } });
    await until(() => seen.length === 2, "the slow call");
    cli.send({ method: "notifications/cancelled", params: { requestId: "slow-1" } });
    await until(() => seen[1]!.hungUp, "the cancelled call hanging up");
    cli.send({ id: 2, method: "tools/call", params: { name: "calendar_list", arguments: {} } });
    await until(() => cli.replies().length === 2, "two replies");
    cli.end();

    expect(await cli.exit).toBe(0);
    expect(cli.replies()).toEqual([
      { jsonrpc: "2.0", id: 0, result: { echo: "initialize" } },
      { jsonrpc: "2.0", id: 2, result: { echo: "tools/call" } },
    ]);
    expect(seen.map((entry) => [entry.url, entry.message.method])).toEqual([
      ["/phone-tools/mcp?client=Pi%20Roam", "initialize"],
      ["/phone-tools/mcp?client=Pi%20Roam", "tools/call"],
      ["/phone-tools/mcp?client=Pi%20Roam", "tools/call"],
    ]);
    expect(seen[2]!.message).toEqual({
      jsonrpc: "2.0",
      id: 2,
      method: "tools/call",
      params: { name: "calendar_list", arguments: {} },
    });
  });

  it("answers with the server's refusal and exits 1 when the server has it off", async () => {
    const dataDir = makeTempDir("oppi-cli-mcp-phone-off-");
    seedConfiguredHost(dataDir);
    const off = "Phone tools for local MCP clients are off on this Oppi server.";
    await fakeServer(dataDir, () => ({ status: 404, body: { error: off } }));
    const cli = startCli(dataDir, []);

    cli.send({ id: 0, method: "initialize", params: {} });

    expect(await cli.exit).toBe(1);
    expect(cli.replies()).toEqual([
      { jsonrpc: "2.0", id: 0, error: { code: -32000, message: off } },
    ]);
    expect(cli.stderr()).toContain(`oppi mcp phone: ${off}`);
  });
});
