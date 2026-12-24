/**
 * A plugin's own row on the extension list (one with no classic extension to share one with):
 * where it comes from, and turning an owner plugin off and on.
 */
import { basename, join } from "node:path";
import { isPathWithinRoot } from "./shared/path-utils.js";
import type { PluginCatalog, PluginListing } from "./plugin-host.js";
import type { ServerExtensionSummary, ServerPluginSummary } from "./server-resource-service.js";
import { canonicalServerResourcePath as canonicalPath } from "./server-resource-id.js";

/** The plugin switches `switchOwnerPlugin` drives (the session manager's). */
interface OwnerPluginSwitches {
  listPlugins(): Promise<PluginCatalog>;
  setPluginEnabled(name: string, enabled: boolean): Promise<void>;
  setOwnerPluginOff(name: string, off: boolean): Promise<void>;
}

/** Where a plugin row says it comes from: Oppi, the owner's plugin or extension folder, Pi. */
export function pluginProvenance(
  plugin: PluginListing,
  agentDir: string,
): { kind: "builtIn" | "piAgent" | "userSettings"; label: string } {
  const within = (root: string): boolean =>
    isPathWithinRoot(canonicalPath(plugin.dir), canonicalPath(join(agentDir, root)));
  if (plugin.source === "built-in") return { kind: "builtIn", label: "Oppi" };
  if (within("plugins")) return { kind: "piAgent", label: "~/.pi/agent/plugins" };
  if (within("extensions")) return { kind: "piAgent", label: "~/.pi/agent/extensions" };
  return { kind: "userSettings", label: "Pi user settings" };
}

/**
 * Turns an owner plugin off or on. Off means its code does not run: its name goes in
 * `experimental.durableExtensions.ownerOff` (separate from built-ins' `removed`) and the plugins
 * reload, so it is not imported now or at the next start (a timer its code already started runs
 * until the server restarts). On removes it from `ownerOff` (and any legacy `disabled` entry),
 * reloads, and if its loaded extension still had a legacy `disabled` switch under a different
 * extension name, turns that on too.
 */
export async function switchOwnerPlugin(
  plugins: OwnerPluginSwitches,
  plugin: PluginListing,
  enabled: boolean,
): Promise<void> {
  if (!enabled) {
    await plugins.setOwnerPluginOff(plugin.name, true);
    return;
  }
  await plugins.setOwnerPluginOff(plugin.name, false);
  const loaded = (await plugins.listPlugins()).plugins.find(
    (listing) =>
      listing.source === "owner" && listing.name === plugin.name && listing.dir === plugin.dir,
  );
  if (loaded?.extension !== undefined && !loaded.enabled) {
    await plugins.setPluginEnabled(loaded.extension, true);
  }
}

/** The row of a plugin with no classic extension to share one with. */
export function pluginRow(
  id: string,
  plugin: PluginListing,
  agentDir: string,
  bound: (value: string) => string,
): ServerExtensionSummary {
  const loadError = plugin.loadError === undefined ? undefined : bound(plugin.loadError);
  const singleFile = plugin.facet !== undefined && !basename(plugin.facet).startsWith("server.");
  return {
    id,
    name: bound(plugin.name),
    kind: plugin.source === "built-in" ? "builtIn" : singleFile ? "file" : "directory",
    provenance: pluginProvenance(plugin, agentDir),
    path: canonicalPath(plugin.facet ?? plugin.dir),
    state: loadError ? "error" : plugin.enabled ? "on" : "off",
    ...(loadError ? { loadError } : {}),
    warnings: plugin.unloaded === undefined ? [] : [bound(plugin.unloaded)],
    isRemovable: false,
    kinds: ["plugin"],
    source: plugin.source,
    plugin: pluginSummary(plugin, bound),
  };
}

export function pluginSummary(
  plugin: PluginListing,
  bound: (value: string) => string,
): ServerPluginSummary {
  return {
    ...(plugin.extension === undefined ? {} : { extension: plugin.extension }),
    ...(plugin.knownExtension === undefined ? {} : { knownExtension: plugin.knownExtension }),
    required: plugin.required,
    enabled: plugin.enabled,
    runtimes: [...plugin.runtimes],
    tools: [...plugin.tools],
    hooks: plugin.hooks.map((hook) => ({ task: hook.task, handlers: [...hook.handlers] })),
    sections: [...plugin.sections],
    wraps: plugin.wraps.map((wrap) => ({ ...wrap })),
    tasks: [...plugin.tasks],
    ...(plugin.loadError === undefined ? {} : { loadError: bound(plugin.loadError) }),
    kept: plugin.kept,
  };
}
