import { join } from "node:path";
import {
  createCodemodeExtension,
  createMcpExtension,
  createToolSearchExtension,
  type InlineExtension,
  type McpExtensionOptions,
  type McpTransportFactory,
} from "@earendil-works/pi-coding-agent";
import { createLogger } from "./logger.js";
import { ensureOwnerOnlyRealDirectory } from "./owner-directory.js";
import { loadPiMcpInternals } from "./pi-mcp-internals.js";

const log = createLogger({ base: { component: "host_mcp" } });

/** Pi resolves `additionalExtensionPaths: ["builtin:<name>"]` against named `builtin: true` factories. */
export const BUILTIN_EXTENSION_PATH_PREFIX = "builtin:";

/**
 * Pi 0.99 built-ins Oppi can supply. Names match upstream's `builtin:<name>`
 * settings (`-builtin:mcp` still disables one). Note the hyphen in `tool-search`.
 */
export const MCP_BUILTIN_NAMES = ["mcp", "codemode", "tool-search"] as const;
export type McpBuiltinName = (typeof MCP_BUILTIN_NAMES)[number];

export function isBuiltinExtensionPath(path: string): boolean {
  return path.startsWith(BUILTIN_EXTENSION_PATH_PREFIX);
}

/** Sandboxes run no agent-written code on the host, so they never get codemode. */
const SANDBOX_MCP_BUILTIN_NAMES: readonly McpBuiltinName[] = ["mcp", "tool-search"];

/**
 * Built-in extensions a session may load: all three for managed host sessions, none
 * otherwise. `-builtin:<name>` in Pi's `extensions` setting still disables one.
 *
 * Managed sandbox sessions get `mcp` (built with `sandbox-mcp.ts`: owner-picked
 * servers, stdio in the VM) and `tool-search`, but not `codemode`: its scripts are
 * model-written code running in this host process. Sandbox servers reach their tools
 * through `tool_search` instead. Pi TUI mirror sessions are terminal-owned, so their
 * runtime is left to the terminal's own Pi.
 */
export function availableMcpBuiltinNames(input: {
  managed: boolean;
  sandbox: boolean;
}): readonly McpBuiltinName[] {
  if (!input.managed) return [];
  return input.sandbox ? SANDBOX_MCP_BUILTIN_NAMES : MCP_BUILTIN_NAMES;
}

/**
 * Managed sessions must never launch the host browser. OAuth for MCP servers
 * can use the host's `pi mcp login` or the session's paste-redirect dialog;
 * credentials land in Pi's shared `mcp-auth.json`. The URL is logged without
 * query/fragment (it carries OAuth
 * state and PKCE material).
 */
function suppressHostBrowser(url: string): void {
  let target = "unparseable URL";
  try {
    const parsed = new URL(url);
    target = `${parsed.origin}${parsed.pathname}`;
  } catch {
    // Keep the placeholder; never log the raw value.
  }
  log.warn("mcp.open_url_suppressed", {
    target,
    hint: "Run `pi mcp login <server>` on the host to sign in.",
  });
}

/** A folder of Oppi's own, made when missing, where MCP servers start that belong to no project. */
export function mcpNeutralCwd(dataDir: string): string {
  const folder = join(dataDir, "mcp-cwd");
  ensureOwnerOnlyRealDirectory(folder, `Not a real folder: ${folder}`);
  return folder;
}

/**
 * `createTransport` with the folder a server starts in replaced while `folder` gives one: for a
 * project marked not trusted, whose folder could otherwise decide what a global server's command
 * runs. An absolute `cwd` in the server's own config still wins, and the project stays the MCP
 * root the server is told.
 */
export function startsOutsideProject(
  createTransport: McpTransportFactory,
  folder: () => string | undefined,
): McpTransportFactory {
  return (entry, cwd, authProvider) => createTransport(entry, folder() ?? cwd, authProvider);
}

/** A host session's options: `folder` is asked at each connect, as `/reload` can change trust. */
export async function hostMcpOptions(
  folder: () => string | undefined,
): Promise<McpExtensionOptions> {
  const { createDefaultTransport } = await loadPiMcpInternals();
  return { createTransport: startsOutsideProject(createDefaultTransport, folder) };
}

const FACTORIES: Record<McpBuiltinName, (mcp?: McpExtensionOptions) => InlineExtension> = {
  mcp: (mcp) => ({
    name: "mcp",
    builtin: true,
    replaceable: true,
    factory: createMcpExtension({ ...mcp, openUrl: suppressHostBrowser }),
  }),
  codemode: () => ({
    name: "codemode",
    builtin: true,
    replaceable: true,
    factory: createCodemodeExtension(),
  }),
  "tool-search": () => ({
    name: "tool-search",
    builtin: true,
    replaceable: true,
    factory: createToolSearchExtension(),
  }),
};

/** Sandbox sessions must pass their `SandboxMcpOptions` as `mcp`: it replaces Pi's MCP config loading and transports. */
export function createMcpBuiltinExtensions(
  names: readonly McpBuiltinName[],
  mcp?: McpExtensionOptions,
): InlineExtension[] {
  return names.map((name) => FACTORIES[name](mcp));
}
