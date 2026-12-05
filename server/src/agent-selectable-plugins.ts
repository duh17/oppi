/**
 * Which rows of the extension list a saved Agent may name as a plugin: a classic extension every
 * Agent may name, or a plugin only the durable engine can run. The v1 migration's catalog
 * (`agent-migration-catalogs.ts`) keeps to the classic rule, because a v1 Agent ran classic.
 */
import { AGENT_TOGGLE_TOOLS } from "./agent-capabilities.js";
import type { ServerExtensionSummary } from "./server-resource-service.js";

/** The tools a row brings, whichever facet of the plugin they come from. */
function rowTools(summary: ServerExtensionSummary): string[] {
  return [...new Set([...(summary.plugin?.tools ?? []), ...(summary.contributedTools ?? [])])];
}

/**
 * Marks a row a saved Agent may name, on every engine or on the durable one only. `classicRuns`
 * false (the durable-only profile): a Pi extension without a plugin is no choice, since no
 * session here loads it, and a package with both is a durable choice.
 */
export function withAgentSelectable(
  summary: ServerExtensionSummary,
  classicRuns = true,
): ServerExtensionSummary {
  // A toggle's package is the switch's (`ask`, `subagents`): naming it in an Agent would say the
  // same thing twice, and the migration leaves it to the toggle too.
  const togglePackages = new Set<string>(
    Object.values(AGENT_TOGGLE_TOOLS).map((toggle) => toggle.plugin as string),
  );
  // A built-in feature plugin is an Agent's to name: a bare Agent is plain Pi, so it reaches one
  // only by naming it. Not the core, or a call's voice.
  const builtInFeature =
    summary.source === "built-in" &&
    summary.plugin !== undefined &&
    !summary.plugin.required &&
    summary.name !== "oppi-live-voice";
  // An owner's classic package is selectable whether it brings tools or only hooks (a permission
  // gate): either is what an Agent may want. An owner plugin with no classic entry is selectable
  // on durable, which resolves a plugin by name; a classic session cannot load it, so the editor
  // offers it only to an Agent that requires durable. A built-in that brings no tool follows its
  // own switch for every session.
  const owner = summary.source !== "built-in";
  const classic = classicRuns && owner && summary.kinds.includes("pi-extension");
  const durableOnly = owner && summary.kinds.includes("plugin") && !classic;
  const selectable =
    ((builtInFeature && rowTools(summary).length > 0) || classic || durableOnly) &&
    !togglePackages.has(summary.name);
  if (!selectable) return summary;
  return durableOnly
    ? { ...summary, agentSelectableForDurable: true }
    : { ...summary, agentSelectable: true };
}

/**
 * `rows`, each marked by `withAgentSelectable`, with one choice per name: the owner's link of a
 * built-in (`background-jobs` linked into Pi) is that built-in, whose row is the one to choose.
 */
export function withAgentChoices(
  rows: readonly ServerExtensionSummary[],
  classicRuns = true,
): ServerExtensionSummary[] {
  const marked = rows.map((row) => withAgentSelectable(row, classicRuns));
  const builtIns = new Set(
    marked.filter((row) => row.source === "built-in" && row.agentSelectable).map((row) => row.name),
  );
  return marked.map(({ agentSelectable, agentSelectableForDurable, ...row }) => {
    if (
      (agentSelectable || agentSelectableForDurable) &&
      (row.source === "built-in" || !builtIns.has(row.name))
    ) {
      return {
        ...row,
        ...(agentSelectable ? { agentSelectable } : {}),
        ...(agentSelectableForDurable ? { agentSelectableForDurable } : {}),
      };
    }
    return row;
  });
}

/**
 * The extension list (Settings → Extensions), marked by `withAgentChoices`. `classicRuns` false
 * (the durable-only profile) leaves out a Pi extension with no plugin: no session here loads it.
 */
export function listedExtensions(
  rows: readonly ServerExtensionSummary[],
  classicRuns: boolean,
): ServerExtensionSummary[] {
  const runs = classicRuns
    ? rows
    : rows.filter((row) => row.source === "built-in" || row.kinds.includes("plugin"));
  return withAgentChoices(runs, classicRuns);
}
