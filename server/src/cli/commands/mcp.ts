import * as c from "../../ansi.js";
import type { McpElicitation, McpServersResponse, McpServerSummary } from "../../types/mcp.js";
import { createLocalApiCommandContext } from "../command-support.js";
import type { LocalApiConnection } from "../local-api-client.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
  writeStderrLine,
} from "../output.js";
import { apiStatus } from "../resources.js";

function serversPath(scope: string): string {
  return `/mcp/scopes/${encodeURIComponent(scope)}/servers`;
}

function listingLine(server: McpServerSummary): string {
  const enabled = server.enabled ? c.green("on ") : c.dim("off");
  const asks = server.elicitation === "form" ? "asks questions" : "never asks";
  const detail = [server.transport, server.exposure, asks, server.state].join(" \u00b7 ");
  return `${enabled}  ${server.name}  ${c.dim(detail)}`;
}

/**
 * `oppi mcp list|set`: one scope's MCP servers (the global `mcp.json`, or a host workspace's
 * own with `--workspace`) and their per-server settings, through the server's MCP management, as
 * the app's MCP Servers screen reads and writes them.
 */
export async function cmdMcp(
  connection: LocalApiConnection,
  action: string | undefined,
  positional: string[],
  flags: Record<string, string>,
  signal?: AbortSignal,
): Promise<void> {
  const json = flags.json === "true";
  const { call, output } = createLocalApiCommandContext(connection, json, signal);
  const scope = flags.workspace ?? "global";
  try {
    if (action === "list" && positional.length === 0) {
      // The last known status at once; the app's list probes the servers live.
      const { scope: listed } = await call<McpServersResponse>(`${serversPath(scope)}?cached=true`);
      output({ scope: listed }, () => {
        for (const error of listed.errors) writeHumanLine(c.red(error));
        if (listed.servers.length === 0) writeHumanLine("No MCP servers configured.");
        for (const server of listed.servers) writeHumanLine(listingLine(server));
      });
      return;
    }
    const [name] = positional;
    const elicitation = flags.elicitation as McpElicitation | undefined;
    if (action !== "set" || !name || positional.length !== 1 || elicitation === undefined)
      throw new Error(
        "Usage: oppi mcp list [--workspace <id>] | set <server> --elicitation <form|off> [--workspace <id>]",
      );
    await call(`${serversPath(scope)}/${encodeURIComponent(name)}`, {
      method: "PATCH",
      body: { elicitation },
    });
    output({ server: name, elicitation }, () =>
      writeHumanLine(
        elicitation === "form"
          ? `${name} may ask questions in durable sessions. New sessions pick it up.`
          : `${name} is never told it may ask questions. New sessions pick it up.`,
      ),
    );
  } catch (error) {
    const message = error instanceof Error ? error.message : "MCP command failed";
    if (json)
      writeJsonEnvelope({
        ok: false,
        error: { message, ...(apiStatus(error) ? { status: apiStatus(error) } : {}) },
      });
    writeStderrLine(c.red(`  Error: ${message}`));
    captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
    setCapturedCliExitCode(1);
  }
}
