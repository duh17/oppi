/**
 * The runtimes an extension declares it is safe in, shared by durable plugins (`runtimes`) and
 * classic Pi packages (`oppi.classicRuntimes`). A leaf module: the classic path reads it without
 * loading `oppi/v1`, which re-exports pi-durable.
 */

/** Where a session runs its tools: on the server's host, or in a workspace's sandbox VM. */
export type PluginRuntime = "host" | "sandbox";

/**
 * Which durable sessions select an extension while it is enabled:
 * - `"default"`: every durable session whose runtime it allows, plus saved Agents that name it.
 * - `"named"`: only sessions whose saved Agent names it in `capabilities.plugins` (never plain
 *   sessions, and never child sessions without a saved Agent that copy their parent).
 */
export type PluginExtensionSelection = "default" | "named";

const RUNTIMES: readonly PluginRuntime[] = ["host", "sandbox"];
const SELECTIONS: readonly PluginExtensionSelection[] = ["default", "named"];

/** `runtimes` checked, `["host"]` when unset. Throws for an empty, unknown, or repeated runtime. */
export function pluginRuntimes(runtimes: unknown): readonly PluginRuntime[] {
  if (runtimes === undefined) return ["host"];
  if (
    !Array.isArray(runtimes) ||
    runtimes.length === 0 ||
    runtimes.some((runtime) => !RUNTIMES.includes(runtime as PluginRuntime)) ||
    new Set(runtimes).size !== runtimes.length
  )
    throw new Error('`runtimes` must list "host", "sandbox", or both, once each');
  return runtimes as PluginRuntime[];
}

/** `selection` checked, `"default"` when unset. Throws for any value other than `"default"` or `"named"`. */
export function pluginSelection(selection: unknown): PluginExtensionSelection {
  if (selection === undefined) return "default";
  if (typeof selection !== "string" || !SELECTIONS.includes(selection as PluginExtensionSelection))
    throw new Error('`selection` must be "default" or "named"');
  return selection as PluginExtensionSelection;
}
