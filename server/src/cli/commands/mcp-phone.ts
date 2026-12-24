import { createInterface } from "node:readline";

import { isRecord } from "../../shared/json-shape.js";
import { localApiText, type LocalApiConnection } from "../local-api-client.js";
import { exitCli, writeStderrLine } from "../output.js";

/** The environment variable a client may name itself with instead of `--client`. */
export const MCP_CLIENT_ENV = "OPPI_MCP_CLIENT";

type JsonRpcId = string | number;

/**
 * `oppi mcp phone [--client <label>]`: the iPhone's phone tools as an MCP server over stdio, for
 * any MCP client of the owner's on this machine. Each JSON-RPC request read from stdin (one per
 * line) is posted to `POST /phone-tools/mcp` on the owner's local socket, and its answer written
 * to stdout. `notifications/cancelled` hangs up that request, which cancels the call on the
 * phone; other notifications have nothing to do. The label (`--client`, else `OPPI_MCP_CLIENT`)
 * is what the phone's approval sheet names the client.
 *
 * A refusal from the server (the experiment off, no server, an older server) answers that
 * request with an error, writes the reason to stderr, and exits 1.
 */
export async function serveLocalPhoneMcp(
  connection: LocalApiConnection,
  flags: Record<string, string>,
): Promise<void> {
  const label = flags.client ?? process.env[MCP_CLIENT_ENV];
  const path = `/phone-tools/mcp${label ? `?client=${encodeURIComponent(label)}` : ""}`;
  const inFlight = new Map<JsonRpcId, AbortController>();
  const write = (message: unknown): Promise<void> =>
    new Promise((resolve) => process.stdout.write(`${JSON.stringify(message)}\n`, () => resolve()));
  let failure: string | undefined;
  const lines = createInterface({ input: process.stdin, crlfDelay: Infinity });

  const forward = async (id: JsonRpcId, message: Record<string, unknown>): Promise<void> => {
    const controller = new AbortController();
    inFlight.set(id, controller);
    try {
      const { status, body } = await localApiText(connection, path, {
        method: "POST",
        body: message,
        signal: controller.signal,
      });
      if (status === 204) return;
      if (status === 200) {
        await write(JSON.parse(body) as unknown);
        return;
      }
      failure ??= refusal(status, body);
      await write({ jsonrpc: "2.0", id, error: { code: -32000, message: failure } });
    } catch (error) {
      if (controller.signal.aborted) return;
      failure ??= unreachable(error);
      await write({ jsonrpc: "2.0", id, error: { code: -32000, message: failure } });
    } finally {
      inFlight.delete(id);
    }
    // Refused: read no more requests.
    lines.close();
  };

  const pending = new Set<Promise<void>>();
  for await (const line of lines) {
    if (failure) break;
    if (!line.trim()) continue;
    let message: unknown;
    try {
      message = JSON.parse(line);
    } catch {
      await write({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } });
      continue;
    }
    if (!isRecord(message) || typeof message.method !== "string") continue;
    const id = message.id;
    if (typeof id === "string" || typeof id === "number") {
      const call = forward(id, message);
      pending.add(call);
      void call.finally(() => pending.delete(call));
    } else if (message.method === "notifications/cancelled" && isRecord(message.params)) {
      const requestId = message.params.requestId;
      if (typeof requestId === "string" || typeof requestId === "number")
        inFlight.get(requestId)?.abort();
    }
  }
  // Stdin ended: answer what is still running, then leave.
  await Promise.all(pending);
  if (failure) {
    writeStderrLine(`oppi mcp phone: ${failure}`);
    exitCli(1);
  }
}

function refusal(status: number, body: string): string {
  try {
    const parsed: unknown = JSON.parse(body);
    if (isRecord(parsed) && typeof parsed.error === "string")
      return status === 404 && parsed.error === "Not found"
        ? "This Oppi server does not serve phone tools to local MCP clients. Update the server."
        : parsed.error;
  } catch {
    // Not JSON: the status says enough.
  }
  return `The Oppi server answered HTTP ${status}.`;
}

function unreachable(error: unknown): string {
  const code = (error as NodeJS.ErrnoException).code;
  if (code === "ENOENT" || code === "ECONNREFUSED")
    return "The Oppi server is not running on this machine. Start it with 'oppi serve'.";
  return error instanceof Error ? error.message : String(error);
}
