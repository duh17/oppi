import { readFile } from "node:fs/promises";
import { basename, join, resolve } from "node:path";

import { DefaultPackageManager, type SettingsManager } from "@earendil-works/pi-coding-agent";

import { BUILTIN_EXTENSION_PATH_PREFIX, type McpBuiltinName } from "./host-mcp-extensions.js";
import { createLogger } from "./logger.js";
import { canonicalRealPath, isPathWithinRoot } from "./shared/path-utils.js";
import { safeErrorMessage } from "./log-utils.js";
import { pluginRuntimes, type PluginRuntime } from "./plugin-runtimes.js";
import { piPackageRoot } from "./plugin-discovery.js";
import { canonicalServerResourcePath, serverResourceId } from "./server-resource-id.js";

const log = createLogger({ base: { component: "sandbox_host_extensions" } });

type PiAutoDiscovery = { cwd: string; addAutoDiscoveredResources: (...args: unknown[]) => void };

/**
 * Keep a Pi package manager from walking a workspace's `.agents/skills` on the host: a
 * sandbox's, or one that resolves only extensions, which that walk never adds. On every resolve
 * it walks `.agents/skills` from its cwd up to the git root
 * (`addAutoDiscoveredResources`, synchronously, with no cycle guard), so two `loop -> .` links
 * block the server. That walk is the method's only use of `cwd`, so it runs from `/`, which no
 * guest can write; project `.pi` resources keep the workspace's base dir. Throws if Pi no longer
 * has this shape, rather than walk silently.
 */
export function keepAutoDiscoveryOffHost(packageManager: unknown): void {
  const manager = packageManager as Partial<PiAutoDiscovery> | undefined;
  const discover = manager?.addAutoDiscoveredResources;
  if (typeof discover !== "function" || typeof manager?.cwd !== "string")
    throw new Error("Cannot keep sandbox Skill discovery off the host with this Pi version");
  const shaped = manager as PiAutoDiscovery;
  shaped.addAutoDiscoveredResources = (...args) => {
    const cwd = shaped.cwd;
    shaped.cwd = "/";
    try {
      discover.apply(shaped, args);
    } finally {
      shaped.cwd = cwd;
    }
  };
}

/**
 * Whether `path` is in the folder a sandbox mounts (`mountRoots`: the folder as named and as
 * resolved, case-folded), by its own name or by where its symlinks lead. Everything there is
 * the guest's, the folders the mount hides (`.pi`) included: the mount checks a file operation
 * before it runs (`sandboxMountShadow`), which is no proof of who wrote a file. A path only
 * named through the folder counts too, since the guest can retarget a link in it after this
 * check. So does a path that does not resolve.
 */
function inSandboxMount(path: string, mountRoots: readonly string[]): boolean {
  const real = canonicalRealPath(path);
  if (real === null) return true;
  return [resolve(path), real].some((place) =>
    mountRoots.some((root) => isPathWithinRoot(place.toLowerCase(), root)),
  );
}

/** Scopes whose extensions a sandbox may load: the owner's and the workspace's `.pi`. */
const SANDBOX_EXTENSION_SCOPES = new Set(["user", "project"]);

/**
 * The runtimes the Pi package at `root` declares its classic extensions are safe in: its
 * `package.json` `"oppi": { "classicRuntimes": [...] }`, read like a durable extension's
 * `runtimes`. Absent means `["host"]`. A package adds `"sandbox"` only when its classic tools
 * act on nothing of the host (no host commands, files, or network), such as a tool that only
 * asks the user.
 */
async function classicRuntimes(root: string): Promise<readonly PluginRuntime[]> {
  let manifest: unknown;
  try {
    manifest = JSON.parse(await readFile(join(root, "package.json"), "utf8"));
  } catch {
    return ["host"];
  }
  const declared = (manifest as { oppi?: { classicRuntimes?: unknown } } | null)?.oppi
    ?.classicRuntimes;
  try {
    return pluginRuntimes(declared);
  } catch (error) {
    log.warn("sandbox_extensions.bad_classic_runtimes", {
      path: root,
      error: safeErrorMessage(error),
    });
    return ["host"];
  }
}

/**
 * Whether a sandbox session loads a classic extension, of the package at `root`
 * (`piPackageRoot`), without an opt-in:
 *
 * - `sandbox`: yes, its package declares the `sandbox` runtime (`classicRuntimes`);
 * - `host`: no. A single-file extension has no package, so it is always this;
 * - `workspace`: no, although its package declares `sandbox`. The package or its entry is in
 *   the sandbox's own folder (`inSandboxMount`), where the guest could have written the
 *   declaration and its own code.
 */
type SandboxFit = "sandbox" | "host" | "workspace";

async function sandboxFit(
  path: string,
  root: string | undefined,
  mountRoots: readonly string[],
): Promise<SandboxFit> {
  if (!root || !(await classicRuntimes(root)).includes("sandbox")) return "host";
  return inSandboxMount(root, mountRoots) || inSandboxMount(path, mountRoots)
    ? "workspace"
    : "sandbox";
}

export interface SandboxExtensions {
  /** What the session's resource loader loads, as `additionalExtensionPaths` with `noExtensions`. */
  readonly paths: string[];
  /** Canonical paths of the loaded extensions whose tools run on the host. */
  readonly hostSide: ReadonlySet<string>;
  /** `hostExtensions` IDs that name no enabled extension. */
  readonly unavailable: string[];
  /**
   * Enabled extensions left out although their package declares `sandbox`, because it is in
   * the workspace folder: the package's folder name and the ID that opts it in.
   */
  readonly inWorkspace: { package: string; id: string }[];
}

/**
 * The extensions a classic sandbox session loads. Their code runs in the server process, so a
 * tool of theirs reaches the host past the VM and Allowed Hosts. Without an opt-in the session
 * loads only the MCP built-ins and enabled extensions whose package declares the `sandbox`
 * runtime (`classicRuntimes`). A saved Agent's exact selection (`selectedPaths`) is the opt-in
 * for its extensions; otherwise the workspace's `sandboxConfig.hostExtensions` IDs are, for
 * enabled extensions. Every opted-in extension that does not declare `sandbox`, or declares it
 * from the workspace folder, is host-side.
 */
export async function resolveSandboxExtensions(input: {
  cwd: string;
  agentDir: string;
  settingsManager: SettingsManager;
  selectedPaths: readonly string[] | undefined;
  hostExtensionIds: readonly string[];
  builtinNames: readonly McpBuiltinName[];
}): Promise<SandboxExtensions> {
  const packageManager = new DefaultPackageManager({
    cwd: input.cwd,
    agentDir: input.agentDir,
    settingsManager: input.settingsManager,
  });
  keepAutoDiscoveryOffHost(packageManager);
  const resolved = (await packageManager.resolve(async () => "skip")).extensions.filter(
    (resource) =>
      SANDBOX_EXTENSION_SCOPES.has(resource.metadata.scope) &&
      !resource.path.startsWith(BUILTIN_EXTENSION_PATH_PREFIX),
  );
  const hostSide = new Set<string>();
  const mountRoots = [resolve(input.cwd), canonicalRealPath(input.cwd) ?? resolve(input.cwd)].map(
    (root) => root.toLowerCase(),
  );

  if (input.selectedPaths !== undefined) {
    const byPath = new Map(
      resolved.map((resource) => [canonicalServerResourcePath(resource.path), resource]),
    );
    for (const path of input.selectedPaths) {
      if (path.startsWith(BUILTIN_EXTENSION_PATH_PREFIX)) continue;
      const canonical = canonicalServerResourcePath(path);
      const resource = byPath.get(canonical);
      const root = resource && piPackageRoot(resource.path, resource.metadata);
      if (!resource || (await sandboxFit(resource.path, root, mountRoots)) !== "sandbox")
        hostSide.add(canonical);
    }
    return { paths: [...input.selectedPaths], hostSide, unavailable: [], inWorkspace: [] };
  }

  const optedIn = new Set(input.hostExtensionIds);
  const found = new Set<string>();
  const paths = input.builtinNames.map((name) => `${BUILTIN_EXTENSION_PATH_PREFIX}${name}`);
  const inWorkspace: SandboxExtensions["inWorkspace"] = [];
  for (const resource of resolved) {
    if (!resource.enabled) continue;
    const id = serverResourceId("extension", resource.path);
    const root = piPackageRoot(resource.path, resource.metadata);
    const fit = await sandboxFit(resource.path, root, mountRoots);
    if (optedIn.has(id)) {
      found.add(id);
      if (fit !== "sandbox") hostSide.add(canonicalServerResourcePath(resource.path));
    } else if (fit !== "sandbox") {
      if (fit === "workspace" && root) inWorkspace.push({ package: basename(root), id });
      continue;
    }
    paths.push(resource.path);
  }
  return {
    paths,
    hostSide,
    unavailable: [...optedIn].filter((id) => !found.has(id)),
    inWorkspace,
  };
}
