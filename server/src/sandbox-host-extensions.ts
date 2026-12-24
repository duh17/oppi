import { readFile } from "node:fs/promises";
import { basename, join, resolve } from "node:path";

import {
  DefaultPackageManager,
  SettingsManager,
  type ResolvedPaths,
  type ResolvedResource,
} from "@earendil-works/pi-coding-agent";

import { BUILTIN_EXTENSION_PATH_PREFIX, type McpBuiltinName } from "./host-mcp-extensions.js";
import { createLogger } from "./logger.js";
import { canonicalRealPath, isPathWithinRoot } from "./shared/path-utils.js";
import { safeErrorMessage } from "./log-utils.js";
import { pluginRuntimes, type PluginRuntime } from "./plugin-runtimes.js";
import { piPackageRoot } from "./plugin-discovery.js";
import { canonicalResourceId, canonicalServerResourcePath } from "./server-resource-id.js";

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
 * Whether Pi loads the file at `path`, an absolute path, and not another one: it trims a path it
 * is handed and resolves `..` by name before it opens it.
 */
export function loadsAsNamed(path: string): boolean {
  return resolve(path.trim()) === path;
}

/** The same for an extension, whose loader also reads `\` as `/` and, on Bun, ends a path at `?`. */
export function extensionLoadsAsNamed(path: string): boolean {
  return loadsAsNamed(path) && !/[\\?]/.test(path);
}

/** The folder a sandbox mounts, as named and as resolved, case-folded (`inSandboxMount`). */
export function sandboxMountRoots(cwd: string): string[] {
  return [resolve(cwd), canonicalRealPath(cwd) ?? resolve(cwd)].map((root) => root.toLowerCase());
}

/**
 * Whether `path` is in the folder a sandbox mounts (`sandboxMountRoots`), by its own name or by where its symlinks lead. Everything there is
 * the guest's, the folders the mount hides (`.pi`) included: the mount checks a file operation
 * before it runs (`sandboxMountShadow`), which is no proof of who wrote a file. A path only
 * named through the folder counts too, since the guest can retarget a link in it after this
 * check. So does a path that does not resolve.
 */
export function inSandboxMount(path: string, mountRoots: readonly string[]): boolean {
  const real = canonicalRealPath(path);
  if (real === null) return true;
  return [resolve(path), real].some((place) =>
    mountRoots.some((root) => isPathWithinRoot(place.toLowerCase(), root)),
  );
}

/** Scopes whose extensions a sandbox may load: the owner's and the workspace's `.pi`. */
const SANDBOX_EXTENSION_SCOPES = new Set(["user", "project"]);

/**
 * What the person's own Pi settings and folders hold, the workspace's left out. Pi lists a
 * resource both name once, as the project's; it is still one the person chose.
 */
export function resolveOwnResources(cwd: string, agentDir: string): Promise<ResolvedPaths> {
  const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted: false });
  return new DefaultPackageManager({ cwd, agentDir, settingsManager }).resolve(async () => "skip");
}

interface SandboxExtension {
  readonly resource: ResolvedResource;
  /** The same file in the person's own Pi; undefined when only the workspace names it. */
  readonly own: ResolvedResource | undefined;
}

/** The extensions Pi finds for a sandbox's folder, with whose choice each is. */
export async function listSandboxExtensions(input: {
  cwd: string;
  agentDir: string;
  settingsManager: SettingsManager;
}): Promise<SandboxExtension[]> {
  const packageManager = new DefaultPackageManager(input);
  keepAutoDiscoveryOffHost(packageManager);
  const resolved = (await packageManager.resolve(async () => "skip")).extensions.filter(
    (resource) =>
      SANDBOX_EXTENSION_SCOPES.has(resource.metadata.scope) &&
      !resource.path.startsWith(BUILTIN_EXTENSION_PATH_PREFIX),
  );
  const own = new Map(
    resolved.some((resource) => resource.metadata.scope === "project")
      ? (await resolveOwnResources(input.cwd, input.agentDir)).extensions.map((resource) => [
          canonicalServerResourcePath(resource.path),
          resource,
        ])
      : [],
  );
  return resolved.map((resource) => ({
    resource,
    own:
      resource.metadata.scope === "user"
        ? resource
        : own.get(canonicalServerResourcePath(resource.path)),
  }));
}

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
 * Whether a sandbox session loads the classic extension `listed` without an opt-in. `listed` is
 * the person's own entry for it, or else (`byWorkspace`) the workspace's:
 *
 * - `sandbox`: yes, its package declares the `sandbox` runtime (`classicRuntimes`);
 * - `host`: no. A single-file extension has no package, so it is always this;
 * - `workspace`: no, although its package declares `sandbox`. Only the workspace names it,
 *   wherever it lies, or the package or its entry is in the sandbox's own folder
 *   (`inSandboxMount`), where the guest could have written the declaration and its own code.
 */
type SandboxFit = "sandbox" | "host" | "workspace";

async function sandboxFit(
  listed: ResolvedResource,
  byWorkspace: boolean,
  mountRoots: readonly string[],
): Promise<SandboxFit> {
  const root = piPackageRoot(listed.path, listed.metadata);
  if (!root || !(await classicRuntimes(root)).includes("sandbox")) return "host";
  return byWorkspace || inSandboxMount(root, mountRoots) || inSandboxMount(listed.path, mountRoots)
    ? "workspace"
    : "sandbox";
}

export interface SandboxExtensions {
  /** What the session's resource loader loads, as `additionalExtensionPaths` with `noExtensions`. */
  readonly paths: string[];
  /** Canonical paths of the loaded extensions whose tools run on the host. */
  readonly hostSide: ReadonlySet<string>;
  /** `hostExtensions` IDs that name no enabled extension, or one Pi would load another file for. */
  readonly unavailable: string[];
  /**
   * Enabled extensions left out although their package declares `sandbox`, because it is the
   * workspace's (`SandboxFit`): the package's folder name and the ID that opts it in.
   */
  readonly inWorkspace: { package: string; id: string }[];
}

/**
 * The extensions a classic sandbox session loads. Their code runs in the server process, so a
 * tool of theirs reaches the host past the VM and Allowed Hosts. Without an opt-in the session
 * loads only the MCP built-ins and enabled extensions whose package declares the `sandbox`
 * runtime (`classicRuntimes`). A saved Agent's exact selection (`selectedPaths`) is the opt-in
 * for its extensions; otherwise the workspace's `sandboxConfig.hostExtensions` IDs are, for
 * enabled extensions, and the only one for an extension that the workspace alone names
 * (`resolveAgentPluginPaths` leaves it out of an Agent's selection too). Every opted-in extension
 * that does not declare `sandbox`, or that is the workspace's, is host-side.
 */
export async function resolveSandboxExtensions(input: {
  cwd: string;
  agentDir: string;
  settingsManager: SettingsManager;
  selectedPaths: readonly string[] | undefined;
  hostExtensionIds: readonly string[];
  builtinNames: readonly McpBuiltinName[];
}): Promise<SandboxExtensions> {
  const extensions = await listSandboxExtensions(input);
  const hostSide = new Set<string>();
  const mountRoots = sandboxMountRoots(input.cwd);

  if (input.selectedPaths !== undefined) {
    const byPath = new Map(
      extensions.map((extension) => [
        canonicalServerResourcePath(extension.resource.path),
        extension,
      ]),
    );
    for (const path of input.selectedPaths) {
      if (path.startsWith(BUILTIN_EXTENSION_PATH_PREFIX)) continue;
      const canonical = canonicalServerResourcePath(path);
      const found = byPath.get(canonical);
      const listed = found?.own ?? found?.resource;
      if (!listed || (await sandboxFit(listed, !found?.own, mountRoots)) !== "sandbox")
        hostSide.add(canonical);
    }
    return { paths: [...input.selectedPaths], hostSide, unavailable: [], inWorkspace: [] };
  }

  const optedIn = new Set(input.hostExtensionIds);
  const found = new Set<string>();
  const paths = input.builtinNames.map((name) => `${BUILTIN_EXTENSION_PATH_PREFIX}${name}`);
  const inWorkspace: SandboxExtensions["inWorkspace"] = [];
  for (const { resource, own } of extensions) {
    if (!resource.enabled) continue;
    const canonical = canonicalServerResourcePath(resource.path);
    const id = canonicalResourceId("extension", canonical);
    // One the person turned off is on here only by the workspace's settings.
    const theirs = own?.enabled ? own : undefined;
    const listed = theirs ?? resource;
    const fit = await sandboxFit(listed, !theirs, mountRoots);
    // A path through the workspace can lead elsewhere at a reload. So one the ID admits loads from
    // the file the ID names, and one that needs no ID from the person's own path.
    if (fit === "sandbox") {
      if (optedIn.has(id)) found.add(id);
      paths.push(listed.path);
    } else if (optedIn.has(id)) {
      if (!extensionLoadsAsNamed(canonical)) continue;
      found.add(id);
      hostSide.add(canonical);
      paths.push(canonical);
    } else {
      const root = piPackageRoot(resource.path, resource.metadata);
      if (fit === "workspace" && root) inWorkspace.push({ package: basename(root), id });
    }
  }
  return {
    paths,
    hostSide,
    unavailable: [...optedIn].filter((id) => !found.has(id)),
    inWorkspace,
  };
}
