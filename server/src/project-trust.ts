import {
  DefaultPackageManager,
  DefaultResourceLoader,
  ProjectTrustStore,
  type ExtensionUIContext,
  type ProjectTrustContext,
  type ProjectTrustEventResult,
  SettingsManager,
} from "@earendil-works/pi-coding-agent";
import { realpathSync } from "node:fs";
import { resolve as resolvePath } from "node:path";
import { BUILTIN_EXTENSION_PATH_PREFIX } from "./host-mcp-extensions.js";
import type { ProjectTrustState } from "./types.js";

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
 * The decision `resolveManagedProjectTrust` would reach for `cwd` without asking: Pi's saved
 * decision, else the global `defaultProjectTrust`, else `ask`. The one trust answer every
 * workspace resource list shows. A project_trust extension handler can still decide first
 * when a session starts; that is runtime code this read cannot predict.
 */
export function projectTrustState(cwd: string, agentDir: string): ProjectTrustState {
  // defaultProjectTrust is a global setting; never read the untrusted project's settings.
  return decidedTrust(
    new ProjectTrustStore(agentDir).get(cwd),
    SettingsManager.create(cwd, agentDir, { projectTrusted: false }).getDefaultProjectTrust(),
  );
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

/**
 * Bounds phone startup dialogs. An unanswered dialog is a no, as in Pi: project MCP servers and
 * extensions can run host processes, so they wait for someone to say yes.
 */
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
  const decided = decidedTrust(store.get(cwd), settingsManager.getDefaultProjectTrust());
  if (decided !== "ask") return decided === "trusted";
  // Nobody can be asked (a scheduled start, a resume, `oppi session create`): no, as in Pi.
  if (!context.hasUI) return false;
  const selected = await context.ui.select(
    `Trust project folder?\n${cwd}\n\nTrust allows Pi to load project settings, MCP servers, extensions, skills, prompts, themes and system prompts, and install project packages. Project extensions and MCP servers can run host processes.\n\nNo answer within 15 seconds does not trust this session and remembers nothing.`,
    PROJECT_TRUST_OPTIONS,
    { timeout: PROJECT_TRUST_TIMEOUT_MS },
  );
  if (selected === PROJECT_TRUST_OPTIONS[0]) {
    store.set(cwd, true);
    return true;
  }
  if (selected === PROJECT_TRUST_OPTIONS[2]) store.set(cwd, false);
  // "Trust this session" is a yes for this session; a timeout or a dismissal is a no that is not
  // remembered, so the next session asks again.
  return selected === PROJECT_TRUST_OPTIONS[1];
}
