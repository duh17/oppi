/**
 * Discovery of the owner's durable plugins (`<agentDir>/plugins/` and enabled user-scope Pi
 * packages). Uses manifest/filesystem discovery only, so no plugin code is imported or executed.
 */
import { DefaultPackageManager, SettingsManager } from "@earendil-works/pi-coding-agent";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import { safeErrorMessage } from "./log-utils.js";
import {
  discoverPackage,
  discoverPiPackage,
  discoverRoot,
  piPackageRoot,
  type DiscoveredPlugin,
  type DiscoveryProblem,
} from "./plugin-discovery.js";
import { serverResourceId } from "./server-resource-id.js";

/** Reserved core plugin name that no owner plugin may take. */
export const CORE_PLUGIN = "@oppi/core";

export type DiscoveredOwnerPlugin = DiscoveredPlugin & {
  readonly source: "owner";
  readonly extensionIds: readonly string[];
};

/**
 * The owner's plugins: `<agentDir>/plugins/`, then the plugins of each enabled user-scope Pi
 * package, resolved exactly as Pi resolves classic extensions (`<agentDir>/extensions`, packages
 * from settings, the same enable and disable settings). A plugin found in a Pi package carries the
 * IDs of that package's classic extensions.
 */
export async function discoverOwnerPlugins(agentDir: string): Promise<{
  plugins: DiscoveredOwnerPlugin[];
  problems: DiscoveryProblem[];
  /** A readable name per classic extension ID Pi resolved, plugin or not. */
  names: Map<string, string>;
}> {
  const root = await discoverRoot(join(agentDir, "plugins"));
  const problems = [...root.problems];
  const plugins: DiscoveredOwnerPlugin[] = root.plugins.map((plugin) => ({
    ...plugin,
    source: "owner",
    extensionIds: [],
  }));
  const settingsManager = SettingsManager.create(homedir(), agentDir, { projectTrusted: false });
  const resolved = await new DefaultPackageManager({
    cwd: homedir(),
    agentDir,
    settingsManager,
  }).resolve(async () => "skip");
  for (const entry of settingsManager.drainErrors())
    problems.push({
      path: agentDir,
      error: `Pi settings (${entry.scope}): ${entry.error.message}`,
    });
  const names = new Map<string, string>();
  const packages = new Map<string, string[]>();
  for (const resource of resolved.extensions) {
    const id = serverResourceId("extension", resource.path);
    const packageDir = piPackageRoot(resource.path, resource.metadata);
    names.set(id, basename(packageDir ?? resource.path).replace(/\.[cm]?[jt]s$/, ""));
    if (!resource.enabled || !packageDir) continue;
    const ids = packages.get(packageDir) ?? [];
    if (!ids.includes(id)) ids.push(id);
    packages.set(packageDir, ids);
  }
  for (const [packageDir, extensionIds] of packages) {
    let found: Awaited<ReturnType<typeof discoverPiPackage>>;
    try {
      found = await discoverPiPackage(packageDir);
    } catch (error) {
      problems.push({ path: packageDir, error: safeErrorMessage(error) });
      continue;
    }
    problems.push(...found.problems);
    for (const plugin of found.plugins) {
      const other = plugins.find((known) => known.name === plugin.name);
      if (!other) plugins.push({ ...plugin, source: "owner", extensionIds });
      else if (other.dir === plugin.dir) {
        // One plugin linked twice (the plugin root and a Pi package): one plugin, both IDs.
        plugins[plugins.indexOf(other)] = {
          ...other,
          extensionIds: [...new Set([...other.extensionIds, ...extensionIds])],
        };
      } else
        problems.push({
          path: plugin.dir,
          error: `plugin "${plugin.name}" is in ${other.dir} already`,
        });
    }
  }
  return { plugins, problems, names };
}

/**
 * Names of all currently installed owner plugins (excluding Oppi's built-ins and the core name).
 * Uses discovery only, so no plugin code is imported or executed. Returns `undefined` when
 * discovery fails so callers keep existing crash-disabled warnings instead of treating every
 * plugin as uninstalled.
 */
export async function discoveredOwnerPluginNames(
  agentDir: string,
  builtInDir: string,
): Promise<ReadonlySet<string> | undefined> {
  try {
    const [builtIns, owners] = await Promise.all([
      discoverPackage(builtInDir),
      discoverOwnerPlugins(agentDir),
    ]);
    const builtInNames = new Set(builtIns.plugins.map((plugin) => plugin.name));
    return new Set(
      owners.plugins
        .map((plugin) => plugin.name)
        .filter((name) => name !== CORE_PLUGIN && !builtInNames.has(name)),
    );
  } catch {
    return undefined;
  }
}

/**
 * Whether `name` is an installed owner plugin (and not one of Oppi's built-ins or the core name).
 * Uses discovery only, so no plugin code is imported or executed.
 */
export async function isInstalledOwnerPlugin(
  name: string,
  agentDir: string,
  builtInDir: string,
): Promise<boolean> {
  if (name === CORE_PLUGIN) return false;
  return (await discoveredOwnerPluginNames(agentDir, builtInDir))?.has(name) ?? false;
}
