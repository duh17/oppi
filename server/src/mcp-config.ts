import { existsSync, lstatSync, rmSync, writeFileSync } from "node:fs";
import { HttpStatusError } from "./shared/http-status-error.js";
import { readPlainFile } from "./shared/plain-file.js";
import { isRecord } from "./shared/json-shape.js";
import type { McpElicitation, McpPatchServerRequest, McpServerConfig } from "./types/mcp.js";

export class McpError extends HttpStatusError {}
export const MCP_EXPOSURES = ["codemode", "deferred", "direct", "hidden"] as const;
export const MCP_ELICITATIONS: readonly McpElicitation[] = ["off", "form", "form-and-links"];
/**
 * A server entry's elicitation switch, Oppi's own field: `oppi.elicitation` in its `mcp.json`
 * entry, which Pi keeps and ignores. Anything but `form` or `form-and-links` is off.
 */
export function elicitationOf(entry: object): McpElicitation {
  const oppi = (entry as { oppi?: unknown }).oppi;
  const value = isRecord(oppi) ? oppi.elicitation : undefined;
  return MCP_ELICITATIONS.includes(value as McpElicitation) ? (value as McpElicitation) : "off";
}
const MAX_MCP_CONFIG_BYTES = 1024 * 1024;

/** Undefined when there is no file. A link is followed: dotfiles tools make them. */
function readMcpText(path: string): string | undefined {
  if (!existsSync(path)) return undefined;
  const text = readPlainFile(path, MAX_MCP_CONFIG_BYTES, { followLink: true });
  if (text === null)
    throw new McpError(422, "mcp.json must be a readable plain file of at most 1 MB.");
  return text;
}
export function readMcpDocument(path: string): Record<string, unknown> {
  const text = readMcpText(path);
  return text === undefined ? {} : parseMcpDocument(text);
}
function parseMcpDocument(text: string): Record<string, unknown> {
  let document: unknown;
  try {
    document = JSON.parse(text);
  } catch {
    throw new McpError(422, "mcp.json is not valid JSON. Fix it on the host before editing.");
  }
  if (
    !isRecord(document) ||
    (document.mcpServers !== undefined && !isRecord(document.mcpServers))
  ) {
    throw new McpError(422, 'mcp.json must contain an object with an "mcpServers" object.');
  }
  return document;
}
/** Match Pi updateMcpServerConfig: preserve unrelated content/indentation, delete defaults. */
export function patchMcpConfig(path: string, name: string, patch: McpPatchServerRequest): void {
  const text = readMcpText(path) ?? "{}";
  const document = parseMcpDocument(text);
  const server = isRecord(document.mcpServers) ? document.mcpServers[name] : undefined;
  if (!isRecord(server)) throw new McpError(404, "MCP server not found in this scope");
  if (patch.enabled !== undefined) {
    if (patch.enabled) delete server.enabled;
    else server.enabled = false;
  }
  if (patch.exposure !== undefined) {
    if (patch.exposure === "codemode") delete server.exposure;
    else server.exposure = patch.exposure;
  }
  if (patch.elicitation !== undefined) {
    // Off is the default: the field goes, and so does an `oppi` object it leaves empty.
    const oppi = isRecord(server.oppi) ? server.oppi : {};
    if (patch.elicitation === "off") delete oppi.elicitation;
    else oppi.elicitation = patch.elicitation;
    if (Object.keys(oppi).length > 0) server.oppi = oppi;
    else delete server.oppi;
  }
  const indent = /^([ \t]+)\S/m.exec(text)?.[1] || "  ";
  writeFileSync(path, `${JSON.stringify(document, null, indent)}\n`);
}
/**
 * Deletes an `mcp.json` that is exactly `{"mcpServers": {}}`: no server and no other
 * top-level key. Pi's `mcp remove` writes that shape back after a file's last server, and in
 * a project folder the file alone makes every new session there ask for trust. A file
 * holding anything else, or one that does not parse, stays as it is. So does a symlink (a
 * dotfiles-managed file, say): Pi wrote through it, and deleting it would break the link.
 */
export function deleteEmptyMcpConfig(path: string): void {
  let document: Record<string, unknown>;
  try {
    if (lstatSync(path).isSymbolicLink()) return;
    document = readMcpDocument(path);
  } catch {
    return;
  }
  const keys = Object.keys(document);
  if (
    keys.length === 1 &&
    keys[0] === "mcpServers" &&
    isRecord(document.mcpServers) &&
    Object.keys(document.mcpServers).length === 0
  )
    rmSync(path, { force: true });
}
/** Only whole command references or values made exclusively of variable references and
 * non-secret header syntax pass through. Mixed literal secrets fail closed. */
export function redactMcpValue(value: string): string {
  if (value.startsWith("!") && value.length > 1) return value;
  if (/^(?:Bearer |Basic )?\$\{[A-Za-z_][A-Za-z0-9_]*\}$/.test(value)) return value;
  return "[redacted]";
}
function stringMap(value: unknown): Record<string, string> | undefined {
  if (!isRecord(value)) return undefined;
  return Object.fromEntries(
    Object.entries(value).map(([key, item]) => [
      key,
      typeof item === "string" ? redactMcpValue(item) : "[redacted]",
    ]),
  );
}
function safeMcpUrl(value: string): string {
  try {
    const url = new URL(value);
    url.username = "";
    url.password = "";
    url.hash = "";
    url.search = new URLSearchParams(
      [...url.searchParams.keys()].map((key) => [key, "[redacted]"]),
    ).toString();
    return url.href;
  } catch {
    return "[invalid URL]";
  }
}
export function safeMcpConfig(value: Record<string, unknown>): McpServerConfig {
  const oauth = isRecord(value.oauth) ? value.oauth : undefined;
  return {
    ...(typeof value.url === "string" ? { url: safeMcpUrl(value.url) } : {}),
    ...(typeof value.command === "string" ? { command: value.command } : {}),
    ...(Array.isArray(value.args)
      ? { args: value.args.filter((arg): arg is string => typeof arg === "string") }
      : {}),
    ...(typeof value.cwd === "string" ? { cwd: value.cwd } : {}),
    ...(value.env === undefined ? {} : { env: stringMap(value.env) }),
    ...(value.headers === undefined ? {} : { headers: stringMap(value.headers) }),
    ...(oauth
      ? {
          oauth: {
            ...(typeof oauth.clientId === "string" ? { clientId: oauth.clientId } : {}),
            ...(typeof oauth.clientSecret === "string"
              ? { clientSecret: redactMcpValue(oauth.clientSecret) }
              : {}),
            ...(typeof oauth.callbackPort === "number" ? { callbackPort: oauth.callbackPort } : {}),
          },
        }
      : {}),
  };
}
/** Subprocess diagnostics can repeat configured secrets. Never send syntax-error excerpts. */
export function redactMcpDiagnostic(text: string, documents: Record<string, unknown>[]): string {
  const secrets = new Set<string>();
  for (const document of documents) {
    const servers = isRecord(document.mcpServers) ? document.mcpServers : {};
    for (const server of Object.values(servers)) {
      if (!isRecord(server)) continue;
      const maps = [
        server.env,
        server.headers,
        isRecord(server.oauth) ? { secret: server.oauth.clientSecret } : {},
      ];
      for (const map of maps) {
        if (!isRecord(map)) continue;
        for (const value of Object.values(map)) {
          if (typeof value === "string" && value && redactMcpValue(value) === "[redacted]")
            secrets.add(value);
        }
      }
    }
  }
  let safe = text;
  for (const secret of [...secrets].sort((a, b) => b.length - a.length))
    safe = safe.split(secret).join("[redacted]");
  // Provider diagnostics must not leak callback codes or OAuth query parameters.
  return safe.replace(/https?:\/\/[^\s]+/g, (value) => {
    try {
      const url = new URL(value);
      url.search = "";
      url.hash = "";
      url.username = "";
      url.password = "";
      return url.href;
    } catch {
      return "[URL]";
    }
  });
}
