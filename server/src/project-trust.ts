import {
  DefaultPackageManager,
  DefaultResourceLoader,
  ProjectTrustStore,
  type ExtensionUIContext,
  type ProjectTrustContext,
  type ProjectTrustEventResult,
  SettingsManager,
} from "@earendil-works/pi-coding-agent";
import { existsSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, resolve as resolvePath } from "node:path";
import { BUILTIN_EXTENSION_PATH_PREFIX } from "./host-mcp-extensions.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import type { ProjectTrustState } from "./types.js";

const log = createLogger({ base: { component: "project_trust" } });

/**
 * Real path when it exists (symlinks followed), else the lexical path: two spellings of one
 * extension file must match, or an Agent's selected trust handler would not run.
 */
function canonicalPath(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return resolvePath(path);
  }
}

/**
 * Saved trust lookup for `cwd`. For an Oppi-managed worktree (`inheritedTrustCwd` set to its
 * workspace's main checkout), an explicit entry saved for the worktree itself still wins;
 * otherwise the main checkout's saved decision (or its ancestor's) applies before any ancestor
 * of the worktree path (such as `~` above `~/.config/oppi/worktrees`).
 */
function savedProjectTrust(
  store: Pick<ProjectTrustStore, "get" | "getEntry">,
  cwd: string,
  inheritedTrustCwd?: string,
): boolean | null {
  if (inheritedTrustCwd === undefined) return store.get(cwd);
  const direct = store.getEntry(cwd);
  if (direct && canonicalPath(direct.path) === canonicalPath(cwd)) {
    return direct.decision;
  }
  return store.get(inheritedTrustCwd) ?? direct?.decision ?? null;
}

function hasProjectAgentsSkills(cwd: string): boolean {
  const homeDir = canonicalPath(process.env.HOME || homedir());
  const userAgentsSkillsDir = canonicalPath(join(homeDir, ".agents", "skills"));
  let currentDir = cwd;
  for (;;) {
    const agentsSkillsDir = join(currentDir, ".agents", "skills");
    if (existsSync(agentsSkillsDir) && canonicalPath(agentsSkillsDir) !== userAgentsSkillsDir) {
      return true;
    }
    const parentDir = dirname(currentDir);
    if (parentDir === currentDir) return false;
    currentDir = parentDir;
  }
}

/**
 * Project-local resources present for `cwd` that Pi skips when the project is not trusted,
 * matching Pi's `hasTrustRequiringProjectResources` gate.
 */
export function untrustedProjectSkippedResources(cwd: string): string[] {
  const currentDir = canonicalPath(cwd);
  const configDir = join(currentDir, ".pi");
  const skipped: string[] = [];
  if (existsSync(join(configDir, "settings.json"))) skipped.push("project settings");
  if (existsSync(join(configDir, "mcp.json"))) skipped.push("MCP servers");
  if (existsSync(join(configDir, "extensions"))) skipped.push("extensions");
  // Pi looks above the path it was given, which differs from the real one below a link.
  if (
    existsSync(join(configDir, "skills")) ||
    hasProjectAgentsSkills(currentDir) ||
    hasProjectAgentsSkills(resolvePath(cwd))
  ) {
    skipped.push("skills");
  }
  if (existsSync(join(configDir, "prompts"))) skipped.push("prompts");
  if (existsSync(join(configDir, "themes"))) skipped.push("themes");
  if (existsSync(join(configDir, "SYSTEM.md")) || existsSync(join(configDir, "APPEND_SYSTEM.md"))) {
    skipped.push("system prompt");
  }
  return skipped;
}

const UNTRUSTED_PROJECT_WARNING_PREFIX = "This project is not trusted; did not load ";

/**
 * Session warning naming the project resources not loaded when project trust resolves to "no".
 */
export function untrustedProjectResourcesWarning(cwd: string): string | undefined {
  const skipped = untrustedProjectSkippedResources(cwd);
  if (skipped.length === 0) return undefined;
  return `${UNTRUSTED_PROJECT_WARNING_PREFIX}${skipped.join(", ")}.`;
}

export function isUntrustedProjectResourcesWarning(warning: string): boolean {
  return warning.startsWith(UNTRUSTED_PROJECT_WARNING_PREFIX);
}

/**
 * Replace any earlier untrusted-project warning on `session` with `warning`, or drop it when
 * `warning` is undefined (trust resolved to yes, or no trust-requiring resources remain).
 * Returns true when `warning` is newly recorded.
 */
export function syncUntrustedProjectWarning(
  session: { warnings?: string[] },
  warning: string | undefined,
): boolean {
  const previous = session.warnings ?? [];
  const hadExact = warning !== undefined && previous.includes(warning);
  const kept = previous.filter((entry) => !isUntrustedProjectResourcesWarning(entry));
  const next = warning ? [...kept, warning] : kept;
  session.warnings = next.length > 0 ? next : undefined;
  return warning !== undefined && !hadExact;
}

/**
 * The decision `resolveManagedProjectTrust` would reach for `cwd` without asking: Pi's saved
 * decision (inheriting the workspace's main checkout for an Oppi-managed worktree), else the
 * global `defaultProjectTrust`, else `ask`. The one trust answer every workspace resource list
 * shows. A project_trust extension handler can still decide first when a session starts; that
 * is runtime code this read cannot predict.
 */
export function projectTrustState(
  cwd: string,
  agentDir: string,
  inheritedTrustCwd?: string,
): ProjectTrustState {
  // defaultProjectTrust is a global setting; never read the untrusted project's settings.
  return decidedTrust(
    savedProjectTrust(new ProjectTrustStore(agentDir), cwd, inheritedTrustCwd),
    SettingsManager.create(cwd, agentDir, { projectTrusted: false }).getDefaultProjectTrust(),
  );
}

/**
 * Whether the person's answer for `cwd` is no, for a folder nobody is asked about because it has
 * nothing to protect. An answer that cannot be read counts as no; it does not stop the session.
 */
export function markedNotTrusted(
  cwd: string,
  agentDir: string,
  inheritedTrustCwd?: string,
): boolean {
  try {
    return projectTrustState(cwd, agentDir, inheritedTrustCwd) === "distrusted";
  } catch (error) {
    log.warn("project_trust.unreadable", { cwd, error: safeErrorMessage(error) });
    return true;
  }
}

function decidedTrust(
  saved: boolean | null,
  defaultTrust: ReturnType<SettingsManager["getDefaultProjectTrust"]>,
): ProjectTrustState {
  if (saved !== null) return saved ? "trusted" : "distrusted";
  if (defaultTrust === "always") return "trusted";
  if (defaultTrust === "never") return "distrusted";
  return "ask";
}

/** Bounds phone startup dialogs; unanswered decisions deliberately preserve default allow. */
export const PROJECT_TRUST_TIMEOUT_MS = 15_000;
export const PROJECT_TRUST_OPTIONS = [
  "Trust (remember)",
  "Trust this session",
  "Don't trust (remember)",
];

/**
 * The trust context of a managed session start. Every phone dialog is bounded so an
 * unanswered phone cannot hold startup (and the workspace lock) forever; timeouts <= 0
 * mean "no timeout" upstream. Without a phone attached, dialogs resolve immediately like
 * Pi's CLI context instead of holding startup for the bound.
 */
export function managedProjectTrustContext(
  cwd: string,
  hasUI: boolean,
  ui: Pick<ExtensionUIContext, "select" | "confirm" | "input" | "notify">,
): ProjectTrustContext {
  const bound = <T extends { timeout?: number }>(opts: T | undefined): T =>
    ({
      ...opts,
      timeout: Math.min(
        opts?.timeout && opts.timeout > 0 ? opts.timeout : PROJECT_TRUST_TIMEOUT_MS,
        PROJECT_TRUST_TIMEOUT_MS,
      ),
    }) as T;
  return {
    cwd,
    mode: "rpc",
    hasUI,
    ui: hasUI
      ? {
          select: (title, choices, opts) => ui.select(title, choices, bound(opts)),
          confirm: (title, message, opts) => ui.confirm(title, message, bound(opts)),
          input: (title, placeholder, opts) => ui.input(title, placeholder, bound(opts)),
          notify: ui.notify,
        }
      : {
          select: async () => undefined,
          confirm: async () => false,
          input: async () => undefined,
          notify: ui.notify,
        },
  };
}

export async function resolveManagedProjectTrust(
  cwd: string,
  agentDir: string,
  settingsManager: SettingsManager,
  context: ProjectTrustContext,
  onError: (extensionPath: string, error: unknown) => void,
  /** The Agent's resolved plugin paths: a project-trust handler of a user plugin runs first. */
  selectedExtensionPaths?: readonly string[],
  /**
   * For an Oppi-managed worktree, its workspace's main checkout path: its saved trust decision
   * applies to the worktree unless the worktree itself has an explicit saved decision.
   */
  inheritedTrustCwd?: string,
): Promise<boolean> {
  // Resolve exact selections while untrusted: selected project extensions cannot
  // participate before trust, and excluded user factories must not execute.
  let selectedPaths: string[] | undefined;
  if (selectedExtensionPaths !== undefined) {
    settingsManager.setProjectTrusted(false);
    await settingsManager.reload();
    const resolved = await new DefaultPackageManager({ cwd, agentDir, settingsManager }).resolve(
      async () => "skip",
    );
    const selected = new Set(
      selectedExtensionPaths
        .filter((path) => !path.startsWith(BUILTIN_EXTENSION_PATH_PREFIX))
        .map(canonicalPath),
    );
    selectedPaths = resolved.extensions
      .filter(
        (resource) =>
          resource.metadata.scope === "user" && selected.has(canonicalPath(resource.path)),
      )
      .map((resource) => resource.path);
  }
  const bootstrap = new DefaultResourceLoader({
    cwd,
    agentDir,
    settingsManager,
    ...(selectedPaths !== undefined
      ? { noExtensions: true, additionalExtensionPaths: selectedPaths }
      : {}),
  });
  const extensions = await bootstrap.loadProjectTrustExtensions();
  const store = new ProjectTrustStore(agentDir);
  // Pi's emitter is not publicly exported. Use the public Extension handler map,
  // preserving Pi's ordering, snapshot semantics, undecided fallthrough and errors.
  const handlers = extensions.extensions.map((extension) => ({
    extension,
    handlers: extension.handlers.get("project_trust")?.slice() ?? [],
  }));
  for (const entry of handlers) {
    for (const handler of entry.handlers) {
      let result: ProjectTrustEventResult;
      try {
        result = (await handler(
          { type: "project_trust", cwd },
          context,
        )) as ProjectTrustEventResult;
        if (result.trusted === "undecided") continue;
      } catch (error) {
        onError(entry.extension.path, error);
        continue;
      }
      const trusted = result.trusted === "yes";
      // Like Pi, a failed remember is a startup error, not an undecided answer.
      if (result.remember === true) store.set(cwd, trusted);
      return trusted;
    }
  }
  const decided = decidedTrust(
    savedProjectTrust(store, cwd, inheritedTrustCwd),
    settingsManager.getDefaultProjectTrust(),
  );
  if (decided !== "ask") return decided === "trusted";
  if (!context.hasUI) return true;
  const selected = await context.ui.select(
    `Trust project folder?\n${cwd}\n\nTrust allows Pi to load project settings, MCP servers, extensions, skills, prompts, themes and system prompts, and install project packages. Project extensions and MCP servers can run host processes.\n\nNo answer within 15 seconds allows this session without remembering a decision.`,
    PROJECT_TRUST_OPTIONS,
    { timeout: PROJECT_TRUST_TIMEOUT_MS },
  );
  if (selected === PROJECT_TRUST_OPTIONS[0]) store.set(cwd, true);
  if (selected === PROJECT_TRUST_OPTIONS[2]) {
    store.set(cwd, false);
    return false;
  }
  return true;
}
