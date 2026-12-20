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
import { serveLocalPhoneMcp } from "./mcp-phone.js";

function serversPath(scope: string): string {
  return `/mcp/scopes/${encodeURIComponent(scope)}/servers`;
}

/** The switch in a few words: never asks, asks on a card, or asks and opens links too. */
function asksLine(elicitation: McpServerSummary["elicitation"]): string {
  switch (elicitation) {
    case "form":
      return "asks questions";
    case "form-and-links":
      return "asks questions and opens links";
    default:
      return "never asks";
  }
}

function listingLine(server: McpServerSummary): string {
  const enabled = server.enabled ? c.green("on ") : c.dim("off");
  const asks = asksLine(server.elicitation);
  const detail = [server.transport, server.exposure, asks, server.state].join(" \u00b7 ");
  return `${enabled}  ${server.name}  ${c.dim(detail)}`;
}

/**
 * `oppi mcp phone` serves the iPhone's phone tools over stdio (`mcp-phone.ts`). `oppi mcp list|set`: one scope's MCP servers (the global `mcp.json`, or a host workspace's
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
  if (action === "phone" && positional.length === 0) {
    await serveLocalPhoneMcp(connection, flags);
    return;
  }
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
        "Usage: oppi mcp list [--workspace <id>] | set <server> --elicitation <off|form|form-and-links> [--workspace <id>] | phone [--client <label>]",
      );
    await call(`${serversPath(scope)}/${encodeURIComponent(name)}`, {
      method: "PATCH",
      body: { elicitation },
    });
    output({ server: name, elicitation }, () =>
      writeHumanLine(
        elicitation === "off"
          ? `${name} is never told it may ask questions. New sessions pick it up.`
          : elicitation === "form"
            ? `${name} may ask questions in durable sessions. New sessions pick it up.`
            : `${name} may ask questions and open links in your browser in durable sessions. New sessions pick it up.`,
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
