/**
 * The one-time rewrite that keeps every saved Agent doing what it did when a bare Agent became
 * plain Pi. Before, an omitted switch meant on, an omitted list meant every one, and an Agent that
 * could edit files had every built-in feature plugin whether it named it or not; now each means
 * none. Each Agent stored at that moment gets what it had written in: `ask`, `notify`,
 * `subagent` and `context.sessionHistory` true, the plugins it had, the built-in feature plugins it
 * had without naming them, and every MCP server.
 *
 * Background jobs is the one exception, on every server: it ships off, so an Agent keeps it only
 * when it already named it.
 */
import { AGENT_TOGGLE_TOOLS } from "./agent-capabilities.js";
import { isRecord } from "./json-shape.js";
import type { ServerExtensionSummary } from "./server-resource-service.js";

/** What omission gave an Agent on this server, read from what is installed at that moment. */
export interface AgentCapabilityDefaults {
  /** The built-in feature plugins that are on, which an Agent that can edit files had. */
  readonly builtIns: readonly string[];
  /** For an Agent that may also run classic: the plugins a classic session can name too. */
  readonly plugins: readonly string[];
  /** For a durable-only Agent: those, with the owner's plugins that have no classic extension. */
  readonly durablePlugins: readonly string[];
  /** Every configured MCP server's name, user scope and each workspace's. */
  readonly mcpServers: readonly string[];
}

/** The built-in plugins that stay off for an Agent that did not name them. */
const NOT_KEPT_BUILT_INS: ReadonlySet<string> = new Set([
  "background-jobs",
  // Each is the switch's (`ask`, `notify`, `subagent`), which the rewrite turns on instead.
  ...Object.values(AGENT_TOGGLE_TOOLS).map((toggle) => toggle.plugin as string),
]);

/**
 * The plugins an Agent with no `plugins` had, from the extension list: every owner plugin and Pi
 * extension that is on, with tools or only hooks (a permission gate), and Oppi's built-in feature
 * plugins that are on, but not background jobs and not a switch's package. A Pi package's row
 * counts once, by its name. An Agent that may run classic gets the rows a classic session can
 * name (Pi extensions); a durable-only one gets the rows that are plugins.
 */
export function agentCapabilityDefaults(
  extensions: readonly ServerExtensionSummary[],
  mcpServers: readonly string[],
): AgentCapabilityDefaults {
  const builtIns: string[] = [];
  const plugins: string[] = [];
  const durablePlugins: string[] = [];
  for (const row of extensions) {
    // The owner's link of a built-in (`background-jobs` in `~/.pi/agent/extensions`) is that
    // built-in, so it stays off too.
    if (row.state !== "on" || NOT_KEPT_BUILT_INS.has(row.name)) continue;
    if (row.source === "built-in") {
      // A built-in feature: one with tools, not the core, a call's, or Oppi Control's. Every other
      // built-in follows its own switch for every session.
      const feature =
        row.plugin !== undefined &&
        row.plugin.tools.length > 0 &&
        !row.plugin.required &&
        row.name !== "oppi-live-voice" &&
        row.name !== "oppi-control";
      if (!feature) continue;
      builtIns.push(row.name);
      plugins.push(row.name);
      durablePlugins.push(row.name);
      continue;
    }
    // A project's own extensions are that project's: naming one would fail elsewhere.
    if (row.source !== "owner") continue;
    if (row.kinds.includes("pi-extension")) plugins.push(row.name);
    if (row.kinds.includes("plugin")) durablePlugins.push(row.name);
  }
  return {
    builtIns: [...new Set(builtIns)].sort(),
    plugins: [...new Set(plugins)].sort(),
    durablePlugins: [...new Set(durablePlugins)].sort(),
    mcpServers: [...new Set(mcpServers)].sort(),
  };
}

/**
 * `definition` with what omission gave it written in, or undefined when it states all of it
 * already (or is not a definition this rewrite reads). An absent key is written; a stated value,
 * `false` and `[]` included, is the owner's choice and stays, but for the built-in feature plugins
 * an Agent that can edit files had without naming them, which join its list.
 */
export function withExplicitCapabilities(
  definition: unknown,
  defaults: AgentCapabilityDefaults,
): Record<string, unknown> | undefined {
  if (!isRecord(definition)) return undefined;
  const capabilities = isRecord(definition.capabilities) ? { ...definition.capabilities } : {};
  const context = isRecord(definition.context) ? { ...definition.context } : {};
  let changed = false;
  for (const key of ["ask", "notify", "subagent"] as const) {
    if (key in capabilities) continue;
    capabilities[key] = true;
    changed = true;
  }
  if (!("plugins" in capabilities)) {
    const durableOnly =
      isRecord(definition.launchConstraints) &&
      definition.launchConstraints.requiredEngine === "durable";
    capabilities.plugins = [...(durableOnly ? defaults.durablePlugins : defaults.plugins)];
    changed = true;
  } else if (Array.isArray(capabilities.plugins) && canEditFiles(capabilities.tools)) {
    const named: unknown[] = capabilities.plugins;
    const added = defaults.builtIns.filter((name) => !named.includes(name));
    if (added.length > 0) {
      capabilities.plugins = [...named, ...added];
      changed = true;
    }
  }
  if (!("mcp" in capabilities)) {
    capabilities.mcp = Object.fromEntries(defaults.mcpServers.map((name) => [name, "all"]));
    changed = true;
  }
  if (!("sessionHistory" in context)) {
    context.sessionHistory = true;
    changed = true;
  }
  return changed ? { ...definition, capabilities, context } : undefined;
}

/** Whether a stored tool set can change files: none stated (the Pi Tools setting), or `edit` or `write` in it. */
function canEditFiles(tools: unknown): boolean {
  return !Array.isArray(tools) || tools.includes("edit") || tools.includes("write");
}
