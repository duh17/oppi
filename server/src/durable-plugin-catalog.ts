/**
 * The durable plugin catalog: the `PluginHost` that loads Oppi's built-in and the owner's
 * plugins into the one extension registry, and the policy that decides which of them a session
 * selects (required, off by default, the owner's switches, a saved Agent's choice). `DurableHarness`
 * owns one and exposes it to the session backends.
 */
import { fileURLToPath } from "node:url";
import type { AnyTask, Extension, RegistryReader } from "@earendil-works/pi-durable";
import { CodingTools, FitImages } from "./coding-tools.js";
import { pluginAllowedIn } from "./durable-agent.js";
import type { PluginImage, PluginRuntime } from "./oppi-v1.js";
import {
  PluginHost,
  type LoadedPlugin,
  type PluginCatalog,
  type PluginIssue,
  type PluginReport,
} from "./plugin-host.js";
import { LIVE_VOICE_EXTENSION } from "../plugins/live-voice/contract.js";
import { NOTIFY_EXTENSION } from "../plugins/notify/contract.js";
import type { DurableExtensionSwitches } from "./types.js";
import { safeModeReason } from "./plugin-crashes.js";

/** A plugin's durable extension, by its extension name. */
export interface DurableExtensionSummary {
  /** The plugin's name, as its row on the extension list has it. */
  name: string;
  /** The plugin's facet file. */
  entry: string;
  runtimes: readonly PluginRuntime[];
  tools: string[];
  /** One of Oppi's built-in plugins rather than one of the owner's. */
  builtIn: boolean;
  /** A built-in the server cannot run without: it cannot be disabled. */
  required: boolean;
}

/** A plugin, folder, or file that failed to load, or was left out on purpose. */
export interface DurableExtensionIssue {
  /** The file or folder that failed. */
  entry: string;
  message: string;
  /** The plugin's name, when the issue is one plugin's. */
  plugin?: string;
}

/** What one load of the plugins did to the registry. */
export interface DurableExtensionReport {
  /** Installed from this load; a name that was already installed was replaced in place. */
  loaded: DurableExtensionSummary[];
  /** Failed to load this time; the previously loaded code stays installed. */
  kept: DurableExtensionSummary[];
  /** Installed before, and no longer provided by any plugin: uninstalled. */
  removed: string[];
  skipped: DurableExtensionIssue[];
  errors: DurableExtensionIssue[];
}

function summarize(loaded: LoadedPlugin): DurableExtensionSummary {
  return {
    name: loaded.name,
    entry: loaded.facet,
    runtimes: loaded.runtimes,
    tools: (loaded.extension.tools ?? []).map((tool) => tool.name),
    builtIn: loaded.source === "built-in",
    required: loaded.required,
  };
}

function issueOf(issue: PluginIssue): DurableExtensionIssue {
  return {
    entry: issue.path,
    message: issue.message,
    ...(issue.plugin ? { plugin: issue.plugin } : {}),
  };
}

function extensionReport(report: PluginReport): DurableExtensionReport {
  return {
    loaded: report.loaded.map(summarize),
    kept: report.kept.map(summarize),
    removed: [...report.removed],
    skipped: report.skipped.map(issueOf),
    errors: report.errors.map(issueOf),
  };
}

/** Oppi's built-in plugins (`server/plugins`), next to `src/` in the source tree and the build. */
export const BUILT_IN_PLUGINS_DIR = fileURLToPath(new URL("../plugins/", import.meta.url));

/**
 * The core: the built-in plugins a durable session needs to match plain Pi (`ls`, `find`, `grep`;
 * AGENTS.md, Skills and Oppi's appends). They load first or the runtime does not open, are always
 * on, and cannot be removed or replaced. Every other built-in is a feature: the code that names
 * one (`subagent`, `speak`) works without it, and the owner may turn it
 * off, remove it, or replace it with a plugin of their own.
 */
const REQUIRED_PLUGINS: ReadonlySet<string> = new Set(["oppi-file-tools", "oppi-project-context"]);

/**
 * Built-in plugins that ship off, by plugin name: a bare session is plain Pi, so every feature that
 * adds a tool or prompt text is opted into: `ask`, background jobs (without it `bash` is Pi's),
 * `subagent`, the SQL explorer, `rex-panes` (it needs Rex), the examples plugin authors copy,
 * `cached-compaction`, which changes how compactions are summarized, `composer-suggestions`,
 * which spends a model call on every reply, and `fresh-start`, a tool only a standing agent needs. Without a saved Agent a session selects one only while
 * `experimental.durableExtensions.enabled` lists its extension; `disabled` is for every other
 * plugin. A saved Agent selects the feature plugins it names (`agentBuiltIns`). `oppi-notify` is not
 * one: it follows push, on for a top-level session while a device takes agent messages. A
 * config.json from before these shipped off keeps the ones it had on (`storage/config-validation.ts`).
 */
const OFF_BY_DEFAULT_PLUGINS: ReadonlySet<string> = new Set([
  "ask",
  "background-jobs",
  "subagents",
  "oppi-sql-explorer",
  "oppi-cached-compaction",
  "oppi-example-board",
  "oppi-example-bookmarks",
  "oppi-example-datasource",
  "oppi-example-release-notes",
  "oppi-example-shelf",
  "rex-panes",
  "composer-suggestions",
  "fresh-start",
]);

/** Offers `subagent`; a session selects it only when it may spawn. */
const SESSIONS_EXTENSION = "oppi.sessions";
/** Offers `ask`. */
const ASK_EXTENSION = "ask";
/**
 * Built-ins no default selection carries: `oppi.live-voice`, which `DurableBackend` enrolls only
 * while a Live Voice call is attached.
 */
const NEVER_DEFAULT = new Set([LIVE_VOICE_EXTENSION]);

/**
 * Built-in plugins whose extension name differs from their plugin name. Kept in sync with
 * `server/plugins` so a removed built-in named by its extension name (e.g. `sql-explorer` for
 * `oppi-sql-explorer`) is still recognized as held back even before its code is ever evaluated.
 */
export const BUILT_IN_EXTENSION_NAMES: Readonly<Record<string, string>> = {
  "oppi-file-tools": "oppi.file-tools",
  "oppi-working-words": "working-words",
  subagents: SESSIONS_EXTENSION,
  "oppi-live-streams": "live-streams",
  "oppi-project-context": "project-context",
  "oppi-sql-explorer": "sql-explorer",
  "oppi-notify": NOTIFY_EXTENSION,
  "oppi-live-voice": LIVE_VOICE_EXTENSION,
  "oppi-server-telemetry": "server-telemetry",
  "oppi-server-usage": "server-usage",
  "oppi-cached-compaction": "cached-compaction",
  "oppi-example-bookmarks": "example-bookmarks",
  "oppi-example-board": "example-board",
  "oppi-example-shelf": "example-shelf",
  "oppi-example-datasource": "example-datasource",
  "oppi-example-release-notes": "example-release-notes",
};

export class DurablePluginCatalog {
  /** The plugin host; set when the runtime opens. */
  private host?: PluginHost;

  /**
   * @param switches The server config's durable extension switches, read at each use.
   * @param codemode The one `codemode` extension every default selection ends with.
   * @param images Takes the loaded plugins' images after each load and reload.
   */
  constructor(
    private readonly switches: () => DurableExtensionSwitches,
    private readonly codemode: Extension,
    private readonly images: (images: readonly PluginImage[]) => void,
    private readonly onMigrateOwnerOff?: (name: string, extension?: string) => void,
    private readonly onKnownExtension?: (name: string, extension: string) => void,
  ) {}

  /** Load every plugin, built-ins first; the catalog serves them once this resolves. */
  async load(builtInDir: string, agentDir: string): Promise<RegistryReader> {
    const plugins = new PluginHost({
      builtInDir,
      agentDir,
      required: REQUIRED_PLUGINS,
      removed: () => new Set(this.switches().removed ?? []),
      ownerOff: () => new Set(this.switches().ownerOff ?? []),
      legacyDisabled: () => new Set(this.switches().disabled ?? []),
      knownExtensions: () => {
        const switches = this.switches();
        const merged: Record<string, string> = {
          ...BUILT_IN_EXTENSION_NAMES,
          ...(switches.pluginExtensions ?? {}),
        };
        for (const [name, record] of Object.entries(switches.crashDisabled ?? {})) {
          if (record.extension) merged[name] = record.extension;
        }
        return merged;
      },
      ...(this.onMigrateOwnerOff ? { onMigrateOwnerOff: this.onMigrateOwnerOff } : {}),
      ...(this.onKnownExtension ? { onKnownExtension: this.onKnownExtension } : {}),
      ownerPluginsHeld: safeModeReason,
      // A plugin's views follow its extension's switch, as its data sources do.
      enabled: (name) => this.isExtensionEnabled(name),
      // Built-ins may offer a tool CodingTools has, as background-jobs does with `bash`.
      // `fit-images` goes first, so a later extension's `afterTool` hook would see fitted images.
      core: { first: [FitImages, CodingTools], afterBuiltIns: [this.codemode] },
      images: this.images,
    });
    await plugins.load();
    this.host = plugins;
    return plugins.registry();
  }

  /** `PluginHost.reload`, as the report the extensions route and CLI show. */
  async reload(options?: { enablingOwner?: string }): Promise<DurableExtensionReport> {
    if (!this.host) throw new Error("Server durable runtime is not open");
    return extensionReport(await this.host.reload(options));
  }

  /**
   * Installed built-in plugins, in install order, with `project-context` first: pi-durable lays
   * out sections in extension order, so the base prompt, AGENTS files, Agent text, Skills, and
   * Oppi's appends open every durable session before other extensions' guidelines.
   */
  private get bundled(): readonly LoadedPlugin[] {
    const all = (this.host?.plugins ?? []).filter((plugin) => plugin.source === "built-in");
    const base = all.find((plugin) => plugin.extension.name === "project-context");
    return base ? [base, ...all.filter((plugin) => plugin !== base)] : all;
  }

  /** Installed owner plugins, in install order. */
  get packageExtensions(): readonly LoadedPlugin[] {
    return (this.host?.plugins ?? []).filter((plugin) => plugin.source === "owner");
  }

  /**
   * The installed extension `name`: a built-in's, or the owner plugin's that replaces it. None
   * while the owner removed it or its plugin fails to load.
   */
  private installed(name: string): Extension | undefined {
    return this.host?.plugins.find((plugin) => plugin.extension.name === name)?.extension;
  }

  /** The installed `oppi.sessions`, which offers `subagent`; none while it is removed. */
  get sessionsExtension(): Extension | undefined {
    return this.installed(SESSIONS_EXTENSION);
  }

  /** The installed `oppi.notify`, which offers `notify`; none while its plugin fails to load. */
  get notifyExtension(): Extension | undefined {
    return this.installed(NOTIFY_EXTENSION);
  }

  /** The installed `ask`, which a saved Agent's `ask` switch selects; none while it is removed. */
  get askExtension(): Extension | undefined {
    return this.installed(ASK_EXTENSION);
  }

  /** The installed `oppi.live-voice`, which offers `speak`; none while it is removed. */
  get liveVoiceExtension(): Extension | undefined {
    return this.installed(LIVE_VOICE_EXTENSION);
  }

  /**
   * The Harness default selection: CodingTools, `fit-images`, every enabled built-in but live
   * voice that every runtime allows, in install order, and codemode.
   * A conversation whose stored selection is an `{ add }` edit starts from it, so it never picks
   * up another session's MCP extension from the registry. Host and sandbox conversations share
   * it, so a built-in only one runtime allows joins through that runtime's `attachedBuiltIns`.
   */
  get defaultExtensions(): Extension[] {
    return [
      CodingTools,
      FitImages,
      ...this.bundled
        .filter(
          (builtIn) =>
            builtIn.selection !== "named" &&
            builtIn.runtimes.includes("host") &&
            builtIn.runtimes.includes("sandbox") &&
            !NEVER_DEFAULT.has(builtIn.extension.name) &&
            this.isExtensionEnabled(builtIn.extension.name),
        )
        .map((builtIn) => builtIn.extension),
      this.codemode,
    ];
  }

  /**
   * What a new session of `runtime` starts from: CodingTools, `fit-images`, the enabled built-ins
   * it allows, and codemode. Which of their Pi tools it offers is the Pi Tools setting's (`toolAllowed`).
   */
  builtInsFor(runtime: PluginRuntime): Extension[] {
    return [
      CodingTools,
      FitImages,
      ...this.bundled
        .filter(
          (builtIn) =>
            builtIn.selection !== "named" &&
            builtIn.runtimes.includes(runtime) &&
            !NEVER_DEFAULT.has(builtIn.extension.name) &&
            this.isExtensionEnabled(builtIn.extension.name),
        )
        .map((builtIn) => builtIn.extension),
      this.codemode,
    ];
  }

  /**
   * Whether workspace sessions select the durable extension `name`, built-in or from a Pi package
   * (`experimental.durableExtensions.disabled`, read at each use). A disabled extension stays
   * installed, so its pending tasks still find their definition; new sessions leave it out and a
   * bound one drops it at its next attach or `/reload`. A required built-in is always on; one that ships off is on only while `enabled` lists it.
   */
  isExtensionEnabled(name: string): boolean {
    const builtIn = this.bundled.find((plugin) => plugin.extension.name === name);
    if (builtIn?.required) return true;
    const switches = this.switches();
    if (builtIn && OFF_BY_DEFAULT_PLUGINS.has(builtIn.name))
      return switches.enabled?.includes(name) ?? false;
    return !(switches.disabled ?? []).includes(name);
  }

  /**
   * Whether a saved Agent that names the extension `name` gets it. A built-in that ships off has
   * one switch, `enabled`, for sessions without an Agent; an Agent gets it while it is installed
   * (only `removed` takes it away). Any other extension: unless `disabled` names it.
   */
  isExtensionAllowed(name: string): boolean {
    const builtIn = this.bundled.find((plugin) => plugin.extension.name === name);
    if (builtIn?.required || (builtIn && OFF_BY_DEFAULT_PLUGINS.has(builtIn.name))) return true;
    return !(this.switches().disabled ?? []).includes(name);
  }

  /**
   * The built-in feature plugins: every installed built-in that offers a tool, but the core and
   * Live Voice's (a call's, not an Agent's). A saved Agent selects exactly the
   * ones it names (`resolveDurableAgent`).
   */
  get featureBuiltIns(): readonly LoadedPlugin[] {
    return this.bundled.filter(
      (plugin) =>
        !plugin.required &&
        !NEVER_DEFAULT.has(plugin.extension.name) &&
        (plugin.extension.tools?.length ?? 0) > 0,
    );
  }

  /**
   * Whether `name` is the extension of a built-in that ships off (`OFF_BY_DEFAULT_PLUGINS`):
   * `experimental.durableExtensions.enabled` turns it on, where `disabled` turns others off.
   */
  offByDefault(name: string): boolean {
    return this.bundled.some(
      (plugin) => plugin.extension.name === name && OFF_BY_DEFAULT_PLUGINS.has(plugin.name),
    );
  }

  /**
   * Every plugin: the installed ones in install order (built-ins first), each with why its last
   * load failed if it did, then those that failed and have no code installed. With them, the
   * classic extensions whose package was skipped as one of the built-ins.
   */
  listPlugins(): PluginCatalog {
    return {
      plugins: this.host?.listings((name) => this.isExtensionEnabled(name)) ?? [],
      linkedBuiltIns: this.host?.classic.linkedBuiltIns ?? new Map(),
    };
  }

  /**
   * Owner plugin names from the last load or reload (including held-off and failed ones). Returns
   * `null` before the catalog has loaded, and `undefined` when the last owner discovery failed.
   */
  discoveredOwnerPlugins(): ReadonlySet<string> | undefined | null {
    if (!this.host) return null;
    return this.host.discoveredOwnerPlugins();
  }

  /**
   * The plugin names from `named` that a saved Agent cannot load because they are held back:
   * turned off (`ownerOff` / `disabled`), auto-disabled after a crash, removed (`removed`), or
   * held by `OPPI_SAFE_MODE`. Classic-only extensions with no durable plugin (such as `secret`)
   * and built-ins replaced by a loaded owner plugin are not held back.
   */
  heldBackPlugins(named: readonly string[]): string[] {
    if (named.length === 0) return [];
    const switches = this.switches();
    const ownerOff = new Set(switches.ownerOff ?? []);
    const removed = new Set(switches.removed ?? []);
    const offSwitches = new Set([...ownerOff, ...(switches.disabled ?? []), ...removed]);
    // Extension names known to belong to held-back plugins (ownerOff or removed), even before the
    // plugin has ever been evaluated in this process.
    const heldExtensions = new Set<string>();
    const persistedExtensions = switches.pluginExtensions ?? {};
    for (const pluginName of ownerOff) {
      const ext =
        switches.crashDisabled?.[pluginName]?.extension ?? persistedExtensions[pluginName];
      if (ext) heldExtensions.add(ext);
    }
    for (const pluginName of removed) {
      const ext = persistedExtensions[pluginName] ?? BUILT_IN_EXTENSION_NAMES[pluginName];
      if (ext) heldExtensions.add(ext);
    }
    const listings = this.listPlugins().plugins;
    const held: string[] = [];
    for (const name of named) {
      const loaded = listings.find(
        (listing) =>
          listing.extension !== undefined && (listing.name === name || listing.extension === name),
      );
      if (loaded?.extension !== undefined) {
        if (!this.isExtensionAllowed(loaded.extension)) held.push(name);
        continue;
      }
      const unloaded = listings.find(
        (listing) =>
          listing.unloaded !== undefined &&
          listing.unloadedKind !== "replaced" &&
          (listing.name === name || listing.knownExtension === name),
      );
      if (unloaded || offSwitches.has(name) || heldExtensions.has(name)) {
        held.push(name);
      }
    }
    return held;
  }

  /**
   * The built-ins a bound conversation's `{ add }` edit enrolls on every attach, in install order:
   * those `runtime` allows, with `oppi.sessions` only when the session may spawn and
   * `oppi.notify` only when it is offered. A saved Agent's session gets of the feature built-ins
   * exactly those it chose (`chosen`, its `oppi.agent` document's `builtIns`). One launched before
   * Agents chose built-ins (`"allowed"`) keeps what it had then: every one the owner left on.
   */
  attachedBuiltIns(
    runtime: PluginRuntime,
    spawn: boolean,
    notifies: boolean,
    chosen?: readonly string[] | "allowed",
  ): Extension[] {
    const features = new Set(this.featureBuiltIns);
    const selected = (builtIn: LoadedPlugin): boolean => {
      const name = builtIn.extension.name;
      if (builtIn.selection === "named")
        return Array.isArray(chosen) && chosen.includes(name) && this.isExtensionEnabled(name);
      if (!chosen || !features.has(builtIn)) return this.isExtensionEnabled(name);
      return (chosen === "allowed" || chosen.includes(name)) && this.isExtensionAllowed(name);
    };
    return this.bundled
      .filter(
        (builtIn) =>
          builtIn.runtimes.includes(runtime) &&
          builtIn.extension.name !== LIVE_VOICE_EXTENSION &&
          selected(builtIn) &&
          (spawn || builtIn.extension.name !== SESSIONS_EXTENSION) &&
          (notifies || builtIn.extension.name !== NOTIFY_EXTENSION),
      )
      .map((builtIn) => builtIn.extension);
  }

  /**
   * Extensions loaded from Pi packages that a session of this runtime selects next to the
   * built-ins: those allowed in it (`pluginAllowedIn`), with a sandbox workspace's opted-in
   * `hostExtensions`.
   */
  packageExtensionsFor(runtime: PluginRuntime, hostExtensionIds: readonly string[]): Extension[] {
    return this.packageExtensions
      .filter(
        (loaded) =>
          loaded.selection !== "named" &&
          pluginAllowedIn(loaded, runtime, hostExtensionIds) &&
          this.isExtensionEnabled(loaded.extension.name),
      )
      .map((loaded) => loaded.extension);
  }

  /** The installed definition of task `name`; pi-durable resolves tasks by name, so the current code. */
  installedTask(name: string): AnyTask {
    const task = this.host?.registry().snapshot().task(name);
    if (!task) throw new Error(`Durable task ${name} is not installed`);
    return task;
  }

  /** Install a session's own extension (its MCP) next to the plugins, outside them. */
  install(extension: Extension): void {
    if (!this.host) throw new Error("Server durable runtime is not open");
    this.host.install(extension);
  }

  uninstall(extension: Extension): void {
    this.host?.uninstall(extension);
  }

  async close(): Promise<void> {
    await this.host?.close();
  }
}
