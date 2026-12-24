/**
 * The Pi files of a sandbox's workspace that are read on the host: `.pi/settings.json`,
 * `.pi/APPEND_SYSTEM.md`, and prompt templates. The VM hides `.pi`, so they cannot come through
 * it as Skills and context files do. A path that leads out of the workspace folder, or to a file
 * the VM hides, is not read: its text is not the workspace's to show the model. Pi reads prompt
 * templates itself, so what it loaded is held against what was checked here (`keepConfined`).
 */
import { existsSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import {
  parseFrontmatter,
  type DefaultPackageManager,
  type DefaultResourceLoader,
  type ResolvedPaths,
  type ResolvedResource,
  type SettingsManager,
} from "@earendil-works/pi-coding-agent";

import { openVerifiedFile } from "./current-file.js";
import { protectedRoots } from "./file-edit-owner.js";
import { sandboxMountShadow } from "./gondolin-manager.js";
import { SANDBOX_RESOURCE_MAX_BYTES } from "./gondolin-ops.js";
import { useGlobalNpmCommand } from "./installed-pi-resources.js";
import { piBaseSystemPrompt } from "./pi-global-config.js";
import {
  inSandboxMount,
  keepAutoDiscoveryOffHost,
  loadsAsNamed,
  resolveOwnResources,
  sandboxMountRoots,
} from "./sandbox-host-extensions.js";
import { canonicalServerResourcePath } from "./server-resource-id.js";
import { isCredentialPath } from "./shared/credential-paths.js";
import { canonicalRealPath, isPathWithinRoot } from "./shared/path-utils.js";

type LoadedPrompts = ReturnType<DefaultResourceLoader["getPrompts"]>;
type LoadedPrompt = LoadedPrompts["prompts"][number];
type ProjectStorage = {
  withLock(scope: "global" | "project", fn: (current: string | undefined) => unknown): void;
};

/** Paths a warning names before it only counts the rest. */
const MAX_NAMED = 5;

export class SandboxProjectFiles {
  /** What Pi's `APPEND_SYSTEM.md` adds: the workspace's, else the person's own. */
  append: string[] = [];
  private settingsText: string | undefined;
  /** The prompt templates Pi may load, by path; with the text read here for the workspace's. */
  private readonly allowed = new Map<string, string | undefined>();
  /** Files and folders of prompt templates that a loaded extension supplied. */
  private readonly supplied = new Set<string>();
  private readonly refused = new Set<string>();

  constructor(private readonly where: { cwd: string; agentDir: string; dataDir: string }) {}

  /** Read the settings and `APPEND_SYSTEM.md` again, before the session's start and each reload. */
  async refresh(): Promise<void> {
    this.refused.clear();
    this.settingsText = await this.read(join(this.where.cwd, ".pi", "settings.json"));
    const append =
      (await this.read(join(this.where.cwd, ".pi", "APPEND_SYSTEM.md")))?.replace(/^\uFEFF/, "") ??
      piBaseSystemPrompt({ ...this.where, projectTrusted: false, sandbox: true, tools: [] }).append;
    this.append = append ? [append] : [];
  }

  /**
   * Give `settings`, made without the project's, those read here, now and at each of its reloads
   * after a `refresh`. A sandbox never asks for trust, so they name no command for the host.
   */
  async provideSettings(settings: SettingsManager): Promise<void> {
    await this.refresh();
    useGlobalNpmCommand(settings);
    const { storage } = settings as unknown as { storage: ProjectStorage };
    const withLock = storage.withLock.bind(storage);
    storage.withLock = (scope, fn) => {
      if (scope === "project") fn(this.settingsText);
      else withLock(scope, fn);
    };
    settings.setProjectTrusted(true);
  }

  /** The enabled `prompts` without those that may not be read. Reads the workspace's. */
  async confinePrompts(prompts: ResolvedPaths["prompts"]): Promise<ResolvedPaths["prompts"]> {
    const { cwd, agentDir } = this.where;
    const mountRoots = sandboxMountRoots(cwd);
    this.allowed.clear();
    this.supplied.clear();
    const kept: ResolvedPaths["prompts"] = [];
    let own: Map<string, ResolvedResource> | undefined;
    // One outside the folder that the workspace names and the person's own Pi has too is theirs.
    const findOwn = async (path: string): Promise<ResolvedResource | undefined> => {
      own ??= new Map(
        (await resolveOwnResources(cwd, agentDir)).prompts
          .filter((resource) => resource.enabled)
          .map((resource) => [canonicalServerResourcePath(resource.path), resource]),
      );
      return own.get(canonicalServerResourcePath(path));
    };
    for (const prompt of prompts) {
      if (!prompt.enabled) continue;
      if (!loadsAsNamed(prompt.path)) {
        this.refused.add(prompt.path);
        continue;
      }
      let listed: ResolvedResource | undefined;
      if (!inSandboxMount(prompt.path, mountRoots))
        listed = prompt.metadata.scope === "project" ? await findOwn(prompt.path) : prompt;
      let text: string | undefined;
      if (!listed) {
        text = await this.read(prompt.path);
        if (text === undefined) continue;
        listed = prompt;
      }
      this.allowed.set(listed.path, text);
      kept.push(listed);
    }
    return kept;
  }

  /** Allow the templates of `path`, a file or folder an extension supplied, resolved as Pi does. */
  allowSupplied(path: string): void {
    this.supplied.add(path);
  }

  /** Of the templates Pi loaded, those from an allowed path; the workspace's only as read here. */
  readonly keepConfined = (loaded: LoadedPrompts): LoadedPrompts => ({
    ...loaded,
    prompts: loaded.prompts.filter((prompt) => {
      const { filePath } = prompt;
      const text = this.allowed.get(filePath);
      const keep =
        text === undefined
          ? this.allowed.has(filePath) ||
            this.supplied.has(filePath) ||
            this.supplied.has(dirname(filePath))
          : isPromptOf(text, prompt);
      if (!keep) this.refused.add(filePath);
      return keep;
    }),
  });

  /** Which files were not read, for the session's warnings. */
  warning(): string | undefined {
    if (this.refused.size === 0) return undefined;
    const named = [...this.refused]
      .slice(0, MAX_NAMED)
      .map((path) => relative(this.where.cwd, path));
    const more = this.refused.size > MAX_NAMED ? ` and ${this.refused.size - MAX_NAMED} more` : "";
    return `This sandbox did not load Pi files that lead out of its workspace folder or to a file hidden from it, are over 1 MB, or have a name that ends in a space: ${named.join(", ")}${more}. To use one, put a copy in the folder.`;
  }

  /** The real path of `path` when it is one the workspace may show, else undefined. */
  private readable(path: string): string | undefined {
    const real = canonicalRealPath(path);
    const root = canonicalRealPath(this.where.cwd);
    const roots = protectedRoots({
      dataDir: this.where.dataDir,
      agentDir: () => this.where.agentDir,
    });
    if (!real || !root || !roots) return undefined;
    if (!isPathWithinRoot(real, root) || isCredentialPath(real, roots)) return undefined;
    // The VM hides every `.pi` and the folders of Oppi and Pi. A file there counts by its own
    // name, or through a link within the workspace's `.pi`, which no guest can make.
    const pi = join(this.where.cwd, ".pi");
    const named =
      real === join(root, relative(this.where.cwd, path)) ||
      (isPathWithinRoot(path, pi) && isPathWithinRoot(real, join(root, ".pi")));
    return named || !sandboxMountShadow(root)({ path: relative(root, real) }) ? real : undefined;
  }

  /** A file's text; undefined when nothing is there, or when it is refused. */
  private async read(path: string): Promise<string | undefined> {
    if (!existsSync(path)) return undefined;
    const real = this.readable(path);
    if (real) {
      // The path may change after the checks above; this proves which file was opened.
      const opened = await openVerifiedFile(real);
      if (opened.kind === "ok") {
        const { handle, size } = opened;
        try {
          if (size <= SANDBOX_RESOURCE_MAX_BYTES) {
            const { buffer, bytesRead } = await handle.read(Buffer.alloc(size || 1), 0, size, 0);
            return buffer.toString("utf8", 0, bytesRead);
          }
        } finally {
          await handle.close();
        }
      }
    }
    this.refused.add(path);
    return undefined;
  }
}

/** Whether all that `prompt` shows, its description too, comes from `text`. */
function isPromptOf(text: string, prompt: LoadedPrompt): boolean {
  const { frontmatter, body } = parseFrontmatter(text);
  const { description } = frontmatter;
  return (
    body === prompt.content &&
    (prompt.argumentHint === undefined || prompt.argumentHint === frontmatter["argument-hint"]) &&
    // Without one Pi shows the start of the body, cut off with dots.
    (typeof description === "string" && description !== ""
      ? prompt.description === description
      : body.includes(prompt.description.replace(/\.{3}$/, "")))
  );
}

/**
 * Keep a classic sandbox loader's Pi to what its session may load from the host:
 *
 * - It walks no `.agents/skills` of the guest's. `noSkills` stops Pi loading Skills, not
 *   discovering them: its package manager still walks (`keepAutoDiscoveryOffHost`).
 *   Extension-provided Skill paths are dropped for the same reason.
 * - It does not install the packages the workspace's `.pi/settings.json` lists, since Pi installs
 *   on the host. Installed ones load as before, and the user's own missing packages still install.
 * - Of the prompts it finds, it gets those `projectFiles` may read, read again at each reload.
 *
 * `onWarning` is told what was left out.
 */
export function confineSandboxLoader(
  loader: DefaultResourceLoader,
  settings: SettingsManager,
  projectFiles: SandboxProjectFiles,
  onWarning: (text: string) => void,
): void {
  const warnRefused = (): void => {
    const text = projectFiles.warning();
    if (text) onWarning(text);
  };
  const { packageManager } = loader as unknown as { packageManager: DefaultPackageManager };
  const pi = loader as unknown as { resolveResourcePath(path: string): string };
  keepAutoDiscoveryOffHost(packageManager);
  const extendResources = loader.extendResources.bind(loader);
  loader.extendResources = (paths) => {
    for (const { path } of paths.promptPaths ?? [])
      projectFiles.allowSupplied(pi.resolveResourcePath(path));
    extendResources({ ...paths, skillPaths: [] });
    warnRefused();
  };
  const reload = loader.reload.bind(loader);
  loader.reload = async (options) => {
    await projectFiles.refresh();
    await reload(options);
    warnRefused();
  };
  const resolve = packageManager.resolve.bind(packageManager);
  packageManager.resolve = async () => {
    const listed = new Set(
      settings
        .getProjectSettings()
        .packages?.map((entry) => (typeof entry === "string" ? entry : entry.source)),
    );
    const skipped: string[] = [];
    const resolved = await resolve(async (source) => {
      if (!listed.has(source)) return "install";
      skipped.push(source);
      return "skip";
    });
    if (skipped.length > 0)
      onWarning(
        `This sandbox did not load packages its workspace's .pi/settings.json lists, because they are not installed and installing runs on the server, outside the sandbox: ${skipped.join(", ")}.`,
      );
    return { ...resolved, prompts: await projectFiles.confinePrompts(resolved.prompts) };
  };
}
