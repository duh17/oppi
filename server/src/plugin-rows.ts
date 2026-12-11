/**
 * A plugin's own row on the extension list (one with no classic extension to share one with):
 * where it comes from, and turning an owner plugin's row off and on.
 */
import { join } from "node:path";
import { isPathWithinRoot } from "./path-utils.js";
import type { PluginCatalog, PluginListing } from "./plugin-host.js";
import { canonicalServerResourcePath as canonicalPath } from "./server-resource-id.js";

/** The plugin switches `switchOwnerPlugin` drives (the session manager's). */
interface OwnerPluginSwitches {
  listPlugins(): Promise<PluginCatalog>;
  setPluginEnabled(name: string, enabled: boolean): Promise<void>;
  setPluginRemoved(name: string, removed: boolean): Promise<void>;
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
 * Turns an owner plugin with a row of its own off or on. Off means its code does not run: its
 * name goes in `experimental.durableExtensions.removed` and the plugins reload, so it is not
 * imported now or at the next start (a timer its code already started runs until the server
 * restarts). On takes it out and reloads, then turns its extension on, by the name only its
 * loaded code tells.
 */
export async function switchOwnerPlugin(
  plugins: OwnerPluginSwitches,
  plugin: PluginListing,
  enabled: boolean,
): Promise<void> {
  if (!enabled) {
    if (plugin.extension !== undefined) await plugins.setPluginEnabled(plugin.extension, false);
    await plugins.setPluginRemoved(plugin.name, true);
    return;
  }
  await plugins.setPluginRemoved(plugin.name, false);
  const loaded = (await plugins.listPlugins()).plugins.find(
    (listing) =>
      listing.source === "owner" && listing.name === plugin.name && listing.dir === plugin.dir,
  );
  if (loaded?.extension !== undefined) await plugins.setPluginEnabled(loaded.extension, true);
}
