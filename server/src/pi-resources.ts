/**
 * Skills, extensions and prompt templates as Pi resolves them for a folder, and the switch that
 * turns one on or off.
 *
 * Pi reads the folder's files (`.pi/settings.json`, `package.json`, ignore files, `SKILL.md`,
 * prompts) by path and synchronously, after only an existence check. A caller therefore reaches
 * these through `runPiResources`, which keeps that work off the server where it may wait.
 */

import { lstatSync, realpathSync, statSync, readdirSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path";

import {
  CONFIG_DIR_NAME,
  DefaultResourceLoader,
  SettingsManager,
  getAgentDir,
  loadSkills,
  type PackageSource,
  type PromptTemplate,
  type ResolvedResource,
  type Skill,
} from "@earendil-works/pi-coding-agent";

import {
  isShippedAutoNameSource,
  offerShippedAutoName,
  withShippedAutoNameEnabled,
} from "./auto-name-package.js";
import { listConfiguredHostExtensionResources } from "./extension-loader.js";
import { resolveInstalledPiResources } from "./installed-pi-resources.js";
import { readPlainFile } from "./shared/plain-file.js";
import { SandboxProjectFiles } from "./sandbox-project-files.js";
import { serverResourceId } from "./server-resource-id.js";
import {
  PiResourceNotFoundError,
  PiSettingsOperationError,
} from "./settings/pi-resource-errors.js";
import { expandHome, isPathWithinRoot } from "./shared/path-utils.js";

const MAX_SKILL_FILE_BYTES = 1024 * 1024;
const MAX_SKILL_LISTED_FILES = 500;

interface SkillRouteInfo {
  name: string;
  description: string;
  path: string;
  /** The server catalog's id for this Skill, from its `SKILL.md` path. */
  id?: string;
  builtIn: boolean;
  enabled: boolean;
}

export type PiResourceType = "skills" | "extensions";
type PiResourceScope = "user" | "project";

export function resolveResourceCwd(cwd: string | undefined): string {
  const raw = cwd?.trim();
  if (!raw) return homedir();
  return resolve(expandHome(raw));
}

function sdkSkillToInfo(skill: Skill, resource?: ResolvedResource): SkillRouteInfo {
  return {
    name: skill.name,
    description: skill.description,
    path: skill.baseDir,
    // The same id the catalog publishes, so a client can match the Skill it
    // listed against the detail it reads even when the directory is a symlink.
    id: serverResourceId("skill", skill.filePath),
    builtIn: false,
    enabled: resource?.enabled ?? true,
  };
}

function skillMatchesResource(skill: Skill, resource: ResolvedResource): boolean {
  return (
    isPathWithinRoot(skill.filePath, resource.path) ||
    resource.path === skill.baseDir ||
    (resource.path.endsWith("/SKILL.md") && dirname(resource.path) === skill.baseDir)
  );
}

async function resolvePiResources(
  cwd: string,
  projectTrusted = true,
): Promise<{
  agentDir: string;
  settingsManager: SettingsManager;
  resolved: Awaited<ReturnType<typeof resolveInstalledPiResources>>;
}> {
  const agentDir = getAgentDir();
  const settingsManager = SettingsManager.create(cwd, agentDir, { projectTrusted });
  throwIfPiSettingsErrors(settingsManager, "load");
  const resolved = await resolveInstalledPiResources({
    cwd,
    agentDir,
    settingsManager: offerShippedAutoName(settingsManager, agentDir),
  });
  throwIfPiSettingsErrors(settingsManager, "resolve");
  return { agentDir, settingsManager, resolved };
}

function throwIfPiSettingsErrors(settingsManager: SettingsManager, operation: string): void {
  const errors = settingsManager.drainErrors();
  if (errors.length === 0) return;
  const detail = errors
    .slice(0, 5)
    .map((entry) => `${entry.scope}: ${entry.error.message}`)
    .join("; ");
  throw new PiSettingsOperationError(operation, detail);
}

async function listConfiguredHostSkills(
  cwd: string,
  projectTrusted = true,
): Promise<SkillRouteInfo[]> {
  const { agentDir, resolved } = await resolvePiResources(cwd, projectTrusted);
  const skillPaths = resolved.skills.map((resource) => resource.path);
  const result = loadSkills({
    cwd,
    agentDir,
    skillPaths,
    includeDefaults: false,
  });

  // Pi resolves project-scoped entries first, and a toggle writes one, so its
  // order moves a toggled skill. Precedence is already applied; sort by name
  // so the list a client shows stays put.
  return result.skills
    .map((skill) =>
      sdkSkillToInfo(
        skill,
        resolved.skills.find((resource) => skillMatchesResource(skill, resource)),
      ),
    )
    .sort((a, b) => a.name.localeCompare(b.name));
}

function safeRealSkillBase(skillPath: string): string | undefined {
  try {
    const realBase = realpathSync(skillPath);
    if (!statSync(realBase).isDirectory()) {
      return undefined;
    }
    return realBase;
  } catch {
    return undefined;
  }
}

function listFilesRecursive(
  baseDir: string,
  prefix = "",
  realBase = safeRealSkillBase(baseDir),
  count = { value: 0 },
): string[] {
  if (!realBase || count.value >= MAX_SKILL_LISTED_FILES) return [];

  const skipDirs = new Set([
    "__pycache__",
    "node_modules",
    ".git",
    ".venv",
    ".mypy_cache",
    ".pytest_cache",
    ".ruff_cache",
    "__pypackages__",
  ]);
  const skipExts = new Set([".pyc", ".pyo", ".o", ".so", ".dylib"]);
  const dir = prefix ? join(baseDir, prefix) : baseDir;
  let entries: string[];
  try {
    entries = readdirSync(dir);
  } catch {
    return [];
  }

  const results: string[] = [];
  for (const entry of entries.sort()) {
    if (count.value >= MAX_SKILL_LISTED_FILES) break;

    const rel = prefix ? `${prefix}/${entry}` : entry;
    const full = join(dir, entry);
    try {
      const stat = lstatSync(full);
      if (stat.isSymbolicLink()) {
        continue;
      }

      const real = realpathSync(full);
      if (!isPathWithinRoot(real, realBase)) {
        continue;
      }

      if (stat.isDirectory()) {
        if (!skipDirs.has(entry)) {
          results.push(...listFilesRecursive(baseDir, rel, realBase, count));
        }
      } else if (stat.isFile()) {
        const ext = entry.includes(".") ? entry.substring(entry.lastIndexOf(".")) : "";
        if (!skipExts.has(ext)) {
          results.push(rel);
          count.value += 1;
        }
      }
    } catch {
      // Ignore unreadable entries.
    }
  }
  return results;
}

function resolveSkillFilePath(skillPath: string, relPath: string): string | undefined {
  const realBase = safeRealSkillBase(skillPath);
  if (!realBase) return undefined;

  const requested = resolve(skillPath, relPath);
  try {
    if (lstatSync(requested).isSymbolicLink()) {
      return undefined;
    }
    const resolved = realpathSync(requested);
    if (!isPathWithinRoot(resolved, realBase)) {
      return undefined;
    }

    return resolved;
  } catch {
    return undefined;
  }
}

function readSkillFileContent(skillPath: string, relPath: string): string | undefined {
  const target = resolveSkillFilePath(skillPath, relPath);
  return target ? (readPlainFile(target, MAX_SKILL_FILE_BYTES) ?? undefined) : undefined;
}

function toPosixPath(path: string): string {
  return path.split(sep).join("/");
}

function stripPatternPrefix(pattern: string): string {
  return pattern.startsWith("!") || pattern.startsWith("+") || pattern.startsWith("-")
    ? pattern.slice(1)
    : pattern;
}

function projectSettingsBaseDir(cwd: string): string {
  return join(cwd, CONFIG_DIR_NAME);
}

function settingsBaseDir(scope: PiResourceScope, cwd: string, agentDir: string): string {
  return scope === "project" ? projectSettingsBaseDir(cwd) : agentDir;
}

function topLevelBaseDir(resource: ResolvedResource, cwd: string, agentDir: string): string {
  if (resource.metadata.baseDir) return resource.metadata.baseDir;
  return resource.metadata.scope === "project" ? projectSettingsBaseDir(cwd) : agentDir;
}

function topLevelSettingsBaseDir(
  targetScope: PiResourceScope,
  resource: ResolvedResource,
  cwd: string,
  agentDir: string,
): string {
  if (targetScope === "project") return projectSettingsBaseDir(cwd);
  return resource.metadata.baseDir ?? agentDir;
}

function resourcePattern(resource: ResolvedResource, cwd: string, agentDir: string): string {
  const baseDir =
    resource.metadata.origin === "package"
      ? (resource.metadata.baseDir ?? dirname(resource.path))
      : topLevelBaseDir(resource, cwd, agentDir);
  return toPosixPath(relative(baseDir, resource.path));
}

function isLocalPackageSource(source: string): boolean {
  const trimmed = source.trim();
  return !(
    trimmed.startsWith("npm:") ||
    trimmed.startsWith("git:") ||
    trimmed.startsWith("github:") ||
    trimmed.startsWith("http:") ||
    trimmed.startsWith("https:") ||
    trimmed.startsWith("ssh:")
  );
}

function packageSourcesMatch(
  leftSource: string,
  leftScope: PiResourceScope,
  rightSource: string,
  rightScope: PiResourceScope,
  cwd: string,
  agentDir: string,
): boolean {
  if (leftSource === rightSource) return true;
  if (!isLocalPackageSource(leftSource) || !isLocalPackageSource(rightSource)) {
    return false;
  }
  return (
    resolveSettingsPath(leftSource, settingsBaseDir(leftScope, cwd, agentDir)) ===
    resolveSettingsPath(rightSource, settingsBaseDir(rightScope, cwd, agentDir))
  );
}

function packageSourceForSettingsScope(
  resource: ResolvedResource,
  targetScope: PiResourceScope,
  cwd: string,
  agentDir: string,
): string {
  if (targetScope === resource.metadata.scope) {
    return resource.metadata.source;
  }

  const source = resource.metadata.source;
  if (!isLocalPackageSource(source)) {
    return source;
  }

  if (resource.metadata.scope !== "user" && resource.metadata.scope !== "project") {
    return source;
  }

  // Pi TUI project deltas store local package sources relative to <cwd>/.pi.
  const resolvedSource = resolveSettingsPath(
    source,
    settingsBaseDir(resource.metadata.scope, cwd, agentDir),
  );
  if (targetScope === "project") {
    return toPosixPath(relative(projectSettingsBaseDir(cwd), resolvedSource)) || ".";
  }

  return resolvedSource;
}

function topLevelResourcePattern(
  resource: ResolvedResource,
  targetScope: PiResourceScope,
  cwd: string,
  agentDir: string,
): string {
  return toPosixPath(
    relative(topLevelSettingsBaseDir(targetScope, resource, cwd, agentDir), resource.path),
  );
}

function expandSettingsPathPattern(pattern: string): string {
  return expandHome(pattern);
}

function resolveSettingsPath(path: string, baseDir: string): string {
  const expanded = expandSettingsPathPattern(path);
  return resolve(isAbsolute(expanded) ? expanded : join(baseDir, expanded)).replace(/\/+$/, "");
}

function resolveSettingsEntryPath(entry: string, baseDir: string): string {
  return resolveSettingsPath(stripPatternPrefix(entry), baseDir);
}

function settingsEntryMatchesResource(
  resourceType: PiResourceType,
  entry: string,
  resource: ResolvedResource,
  baseDir: string,
): boolean {
  const entryPath = resolveSettingsEntryPath(entry, baseDir);
  const resourcePath = resolve(resource.path).replace(/\/+$/, "");
  if (entryPath === resourcePath) return true;

  if (resourceType === "skills") {
    return basename(resourcePath) === "SKILL.md" && dirname(resourcePath) === entryPath;
  }

  return (
    (basename(resourcePath) === "index.ts" || basename(resourcePath) === "index.js") &&
    dirname(resourcePath) === entryPath
  );
}

function writeTopLevelResourceSettings(
  settingsManager: SettingsManager,
  resource: ResolvedResource,
  resourceType: PiResourceType,
  cwd: string,
  agentDir: string,
  enabled: boolean,
  targetScope: PiResourceScope,
  keepResourceEntry: boolean,
): void {
  const settings =
    targetScope === "project"
      ? settingsManager.getProjectSettings()
      : settingsManager.getGlobalSettings();
  const baseDir = topLevelSettingsBaseDir(targetScope, resource, cwd, agentDir);
  const pattern = topLevelResourcePattern(resource, targetScope, cwd, agentDir);
  const updated = ([...(settings[resourceType] ?? [])] as string[]).filter(
    (entry) => !settingsEntryMatchesResource(resourceType, entry, resource, baseDir),
  );
  if (keepResourceEntry) {
    updated.push(pattern);
  }
  updated.push(`${enabled ? "+" : "-"}${pattern}`);

  if (targetScope === "project") {
    if (resourceType === "extensions") {
      settingsManager.setProjectExtensionPaths(updated);
    } else {
      settingsManager.setProjectSkillPaths(updated);
    }
  } else if (resourceType === "extensions") {
    settingsManager.setExtensionPaths(updated);
  } else {
    settingsManager.setSkillPaths(updated);
  }
}

function writeResourceSettings(
  settingsManager: SettingsManager,
  resource: ResolvedResource,
  resourceType: PiResourceType,
  cwd: string,
  agentDir: string,
  enabled: boolean,
  targetScope: PiResourceScope = resource.metadata.scope as PiResourceScope,
): void {
  if (targetScope !== "user" && targetScope !== "project") {
    throw new Error("Temporary resources cannot be edited from Oppi");
  }

  // Pi force-enable/disable patterns apply only to resources already present in
  // that settings scope. When a workspace overrides a user/global resource, add
  // the resource path to project settings before the +/- override so project
  // precedence can shadow the global auto-discovered entry.
  const keepResourceEntry =
    targetScope !== resource.metadata.scope || resource.metadata.source === "local";
  writeTopLevelResourceSettings(
    settingsManager,
    resource,
    resourceType,
    cwd,
    agentDir,
    enabled,
    targetScope,
    keepResourceEntry,
  );
}

function writePackageResourceSettings(
  settingsManager: SettingsManager,
  resource: ResolvedResource,
  resourceType: PiResourceType,
  cwd: string,
  agentDir: string,
  enabled: boolean,
  targetScope: PiResourceScope = resource.metadata.scope as PiResourceScope,
): void {
  if (targetScope !== "user" && targetScope !== "project") {
    throw new Error("Temporary resources cannot be edited from Oppi");
  }

  const settings =
    targetScope === "project"
      ? settingsManager.getProjectSettings()
      : settingsManager.getGlobalSettings();
  const packages = [...(settings.packages ?? [])] as PackageSource[];
  if (targetScope === "user" && isShippedAutoNameSource(resource.metadata.source)) {
    settingsManager.setPackages(
      withShippedAutoNameEnabled(packages, resource.metadata.source, enabled),
    );
    return;
  }
  const packageSource = packageSourceForSettingsScope(resource, targetScope, cwd, agentDir);
  const resourceScope =
    resource.metadata.scope === "project" || resource.metadata.scope === "user"
      ? resource.metadata.scope
      : targetScope;
  let packageIndex = packages.findIndex((pkg) => {
    const source = typeof pkg === "string" ? pkg : pkg.source;
    return (
      packageSourcesMatch(source, targetScope, packageSource, targetScope, cwd, agentDir) ||
      packageSourcesMatch(
        source,
        targetScope,
        resource.metadata.source,
        resourceScope,
        cwd,
        agentDir,
      )
    );
  });

  // Cross-scope project overrides must be Pi TUI-shaped package deltas
  // (`autoload: false`) so they layer over the global package instead of
  // replacing it and dropping unrelated package resources.
  const isProjectOverride = targetScope === "project" && targetScope !== resource.metadata.scope;

  if (packageIndex < 0) {
    if (targetScope === resource.metadata.scope) {
      throw new Error(`Package source missing from ${targetScope} settings`);
    }
    packages.push(
      isProjectOverride ? { source: packageSource, autoload: false } : { source: packageSource },
    );
    packageIndex = packages.length - 1;
  }

  let pkg = packages[packageIndex];
  if (typeof pkg === "string") {
    pkg = isProjectOverride ? { source: pkg, autoload: false } : { source: pkg };
    packages[packageIndex] = pkg;
  } else if (isProjectOverride && pkg.autoload !== false) {
    pkg = { ...pkg, autoload: false };
    packages[packageIndex] = pkg;
  }

  // Toggle always writes a +/- filter entry, so the package object retains filters.
  const pattern = resourcePattern(resource, cwd, agentDir);
  const current = [...(pkg[resourceType] ?? [])];
  pkg[resourceType] = current
    .filter((entry) => stripPatternPrefix(entry) !== pattern)
    .concat(`${enabled ? "+" : "-"}${pattern}`);

  if (targetScope === "project") {
    settingsManager.setProjectPackages(packages);
  } else {
    settingsManager.setPackages(packages);
  }
}

function normalizeClientResourcePath(path: string): string {
  const trimmed = path.trim().replace(/\/+$/, "");
  return resolve(expandHome(trimmed));
}

function resourceMatchesClientPath(
  type: PiResourceType,
  resource: ResolvedResource,
  requestedPath: string,
): boolean {
  const resourcePath = resolve(resource.path).replace(/\/+$/, "");
  if (resourcePath === requestedPath) {
    return true;
  }

  if (type === "skills") {
    return basename(resourcePath) === "SKILL.md" && dirname(resourcePath) === requestedPath;
  }

  return (
    (basename(resourcePath) === "index.ts" || basename(resourcePath) === "index.js") &&
    dirname(resourcePath) === requestedPath
  );
}

async function setPiResourceEnabled(
  cwd: string,
  options: {
    type: PiResourceType;
    path: string;
    enabled: boolean;
    preferProjectScope?: boolean;
  },
): Promise<void> {
  const { agentDir, settingsManager, resolved } = await resolvePiResources(cwd);
  const resources = resolved[options.type];
  const requestedPath = normalizeClientResourcePath(options.path);
  const resource = resources.find((item) =>
    resourceMatchesClientPath(options.type, item, requestedPath),
  );
  if (!resource) {
    throw new PiResourceNotFoundError();
  }

  const targetScope = options.preferProjectScope ? "project" : resource.metadata.scope;
  if (targetScope !== "user" && targetScope !== "project") {
    throw new Error("Temporary resources cannot be edited from Oppi");
  }

  if (resource.metadata.origin === "package") {
    writePackageResourceSettings(
      settingsManager,
      resource,
      options.type,
      cwd,
      agentDir,
      options.enabled,
      targetScope,
    );
  } else {
    writeResourceSettings(
      settingsManager,
      resource,
      options.type,
      cwd,
      agentDir,
      options.enabled,
      targetScope,
    );
  }

  await finishPiSettingsWrite(settingsManager);
}

async function finishPiSettingsWrite(settingsManager: SettingsManager): Promise<void> {
  await settingsManager.flush();
  throwIfPiSettingsErrors(settingsManager, "write");
}

async function findConfiguredSkill(cwd: string, name: string): Promise<SkillRouteInfo | undefined> {
  return (await listConfiguredHostSkills(cwd)).find((item) => item.name === name);
}

/**
 * Every operation takes the folder's absolute path first, and takes and returns plain JSON values,
 * so it can run in another process.
 */
export const piResourceOperations = {
  listSkills: listConfiguredHostSkills,

  async skillDetail(
    cwd: string,
    name: string,
  ): Promise<{ skill: SkillRouteInfo; content: string; files: string[] } | undefined> {
    const skill = await findConfiguredSkill(cwd, name);
    if (!skill) return undefined;
    const content = readSkillFileContent(skill.path, "SKILL.md") ?? "";
    return { skill, content, files: listFilesRecursive(skill.path) };
  },

  async skillFile(cwd: string, name: string, filePath: string): Promise<string | undefined> {
    const skill = await findConfiguredSkill(cwd, name);
    return skill ? readSkillFileContent(skill.path, filePath) : undefined;
  },

  listExtensions: (cwd: string, projectTrusted: boolean) =>
    listConfiguredHostExtensionResources({ cwd, agentDir: getAgentDir(), projectTrusted }),

  setEnabled: setPiResourceEnabled,

  /** `sandboxDataDir`: Oppi's data folder, for a sandbox, whose files must stay in its folder. */
  async promptTemplates(cwd: string, sandboxDataDir?: string): Promise<PromptTemplate[]> {
    const agentDir = getAgentDir();
    const sandboxFiles =
      sandboxDataDir === undefined
        ? undefined
        : new SandboxProjectFiles({ cwd, agentDir, dataDir: sandboxDataDir });
    const settingsManager = SettingsManager.create(cwd, agentDir, {
      projectTrusted: !sandboxFiles,
    });
    await sandboxFiles?.provideSettings(settingsManager);
    const { prompts } = await resolveInstalledPiResources({ cwd, agentDir, settingsManager });
    const scopes = new Map(
      ((await sandboxFiles?.confinePrompts(prompts)) ?? prompts)
        .filter((resource) => resource.enabled)
        .map((resource) => [resource.path, resource.metadata.scope]),
    );
    // The loader resolves packages too, and installs missing ones, so it gets no settings: it only
    // reads the prompt files found above, whose scope it then cannot know.
    const loader = new DefaultResourceLoader({
      cwd,
      agentDir,
      settingsManager: SettingsManager.inMemory({}, { projectTrusted: false }),
      additionalPromptTemplatePaths: [...scopes.keys()],
      noExtensions: true,
      noSkills: true,
      noPromptTemplates: true,
      noThemes: true,
      noContextFiles: true,
      ...(sandboxFiles ? { promptsOverride: sandboxFiles.keepConfined } : {}),
    });
    await loader.reload();
    return loader.getPrompts().prompts.map((prompt) => ({
      ...prompt,
      sourceInfo: {
        ...prompt.sourceInfo,
        scope: scopes.get(prompt.filePath) ?? prompt.sourceInfo.scope,
      },
    }));
  },
};
