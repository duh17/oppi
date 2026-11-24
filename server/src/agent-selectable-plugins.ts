/**
 * Which rows of the extension list a saved Agent may name as a plugin. One rule for the server's
 * list and the v1 migration's catalog (`agent-migration-catalogs.ts`), so an Agent the app offers
 * is one that launches.
 */
import { AGENT_TOGGLE_TOOLS } from "./agent-capabilities.js";
import type { ServerExtensionSummary } from "./server-resource-service.js";

/** The tools a row brings, whichever facet of the plugin they come from. */
function rowTools(summary: ServerExtensionSummary): string[] {
  return [...new Set([...(summary.plugin?.tools ?? []), ...(summary.contributedTools ?? [])])];
}

/** Marks a row a saved Agent may name. */
export function withAgentSelectable(summary: ServerExtensionSummary): ServerExtensionSummary {
  // A toggle's package is the switch's (`ask`, `subagents`): naming it in an Agent would say the
  // same thing twice, and the migration leaves it to the toggle too.
  const togglePackages = new Set<string>(
    Object.values(AGENT_TOGGLE_TOOLS).map((toggle) => toggle.plugin as string),
  );
  // A built-in feature plugin is an Agent's to name: a bare Agent is plain Pi, so it reaches one
  // only by naming it. Not the core, a call's voice, or Oppi Control's.
  const builtInFeature =
    summary.source === "built-in" &&
    summary.plugin !== undefined &&
    !summary.plugin.required &&
    summary.name !== "oppi-live-voice" &&
    summary.name !== "oppi-control";
  // An owner's Pi package is selectable whether it brings tools or only hooks (a permission
  // gate): either is what an Agent may want. A built-in that brings no tool follows its own
  // switch for every session.
  const selectable =
    ((builtInFeature && rowTools(summary).length > 0) ||
      (summary.source !== "built-in" && summary.kinds.includes("pi-extension"))) &&
    !togglePackages.has(summary.name);
  return selectable ? { ...summary, agentSelectable: true } : summary;
}

/**
 * `rows`, each marked by `withAgentSelectable`, with one choice per name: the owner's link of a
 * built-in (`background-jobs` linked into Pi) is that built-in, whose row is the one to choose.
 */
export function withAgentChoices(
  rows: readonly ServerExtensionSummary[],
): ServerExtensionSummary[] {
  const marked = rows.map(withAgentSelectable);
  const builtIns = new Set(
    marked.filter((row) => row.source === "built-in" && row.agentSelectable).map((row) => row.name),
  );
  return marked.map(({ agentSelectable, ...row }) =>
    agentSelectable && (row.source === "built-in" || !builtIns.has(row.name))
      ? { ...row, agentSelectable }
      : row,
  );
}
