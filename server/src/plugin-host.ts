import * as chord from "@earendil-works/chord";
import * as chordContext from "@earendil-works/chord/context";
import { BACKGROUND_CONTEXT } from "@earendil-works/chord/context";
import * as chordDelta from "@earendil-works/chord/delta";
import * as chordJson from "@earendil-works/chord/json";
import * as chordWatch from "@earendil-works/chord/watch";
import {
  createHost,
  defineFacet,
  type Facet,
  type FacetHost,
  type FacetSelf,
  type Host,
  type HostError,
  type PluginFacet,
  type RegistryTable,
} from "@earendil-works/chord";
import * as piAi from "@earendil-works/pi-ai";
import { DefaultPackageManager, SettingsManager } from "@earendil-works/pi-coding-agent";
import * as piDurable from "@earendil-works/pi-durable";
import {
  createRegistry,
  registryReader,
  type Extension,
  type Registry,
  type RegistryReader,
  type RegistrySnapshot,
} from "@earendil-works/pi-durable";
import * as piDurableEnv from "@earendil-works/pi-durable/env";
import * as piDurableEnvNode from "@earendil-works/pi-durable/env/node";
import * as piDurableTools from "@earendil-works/pi-durable/tools";
import * as piSchema from "@earendil-works/pi-schema";
import { createJiti } from "jiti";
import { homedir } from "node:os";
import { basename, join } from "node:path";
import {
  pluginToolDefinitions,
  promptSections,
  type ServerPromptSection,
  type ServerToolDefinition,
} from "./extension-definitions.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import * as oppiV1 from "./oppi-v1.js";
import { Extensions } from "./oppi-v1.js";
import {
  CHAT_INDEX,
  openViewObject,
  serveViewObjects,
  serveViews,
  viewProblem,
  Views,
  viewsReloaded,
  type HostedView,
  type View,
  type ViewHost,
} from "./plugin-views.js";
import { isPathWithinRoot } from "./path-utils.js";
import { facetImportProblem } from "./plugin-facet-imports.js";
import { notePluginImport } from "./plugin-crashes.js";
import { imageProblem, Images, type PluginImage } from "./plugin-images.js";
import {
  ownServerDoc,
  serverDocProblem,
  ServerDocs,
  type ServerDoc,
} from "./plugin-server-docs.js";
import {
  serveSources,
  sourceProblem,
  DataSources,
  type HostedSource,
  type DataSourceDefinition,
} from "./sources.js";
import { pluginRuntimes, type PluginRuntime } from "./plugin-runtimes.js";
import * as oppiV1Schema from "./oppi-v1-schema.js";
import {
  discoverPackage,
  discoverPiPackage,
  discoverRoot,
  piPackageRoot,
  type DiscoveredPlugin,
  type DiscoveryProblem,
} from "./plugin-discovery.js";
import { serverResourceId } from "./server-resource-id.js";

const log = createLogger({ base: { component: "plugins" } });

/**
 * Oppi's plugin host: durable extensions as plugins in upstream Chord's layout
 * (`plugin-discovery.ts`), each `server.ts` a facet that contributes one extension to `Extensions`
 * (`oppi/v1`), or only to Oppi's other registries (its views, `Views`): such a
 * plugin gives sessions nothing and is not an extension the lists show. A store-less Chord host (`createHost`) loads them; its core facet composes the
 * contributions with the server's own extensions into the registry snapshot the Harness reads
 * through pi-durable's `registryReader`. Per-session extensions (MCP) live in an overlay the host
 * owns, outside plugins.
 *
 * Roots, in precedence order: the built-in root (one package whose `chord.plugins` lists Oppi's
 * built-ins in prompt order), then the owner's: `<agentDir>/plugins/` and the enabled user-scope Pi
 * packages, resolved as Pi resolves classic extensions. Project-scope packages are never read: the
 * registry is shared by every session, and they need per-workspace trust.
 *
 * Clashes are decided before Chord sees the plugins. An owner plugin whose extension or a tool has
 * the name of a built-in's replaces that built-in: the user's own version wins, and the built-in is
 * not loaded. A required built-in (the core) is never replaced, and a clash with it is the owner
 * plugin's load error. Otherwise a plugin already loaded wins over a new one, then listing order.
 * The losing plugin is a load error and keeps its previous code if it had any; Chord's own conflict
 * rule (first by plugin name) would let a new plugin push out a loaded one. Owner plugins may not
 * take a tool of the server's own extensions; built-ins may (background-jobs replaces CodingTools'
 * `bash`). An owner plugin's views are checked with its names: a view Oppi would refuse to serve,
 * an id another plugin holds, an id under Oppi's own `oppi.` prefix, or a server-menu placement
 * (that menu stays Oppi's) is its load error. So is an owner facet that imports anything but
 * `oppi/v1`, Node, its own files and its declared packages (`plugin-facet-imports.ts`), checked
 * before it runs. An owner package named like a built-in is that built-in linked into Pi (a
 * checkout's `ask`): skipped before any check, and its classic IDs stand for the built-in. A built-in the owner removed (`removed`) is not
 * loaded either.
 */

export type PluginSource = "built-in" | "owner";

/** A plugin whose extension is installed. */
export interface LoadedPlugin {
  /** Its `package.json` name, or a single file's name. */
  readonly name: string;
  readonly source: PluginSource;
  readonly dir: string;
  /** Its `server` facet file. */
  readonly facet: string;
  /** A built-in the server cannot run without: never disabled, and fatal when it fails to load first. */
  readonly required: boolean;
  readonly extension: Extension;
  readonly runtimes: readonly PluginRuntime[];
  /** Server resource IDs of the classic extensions of its Pi package, as saved Agents select them. */
  readonly extensionIds: readonly string[];
}

export interface PluginIssue {
  /** The file or folder that failed. */
  readonly path: string;
  readonly message: string;
  /** The plugin, when the problem is one plugin's. */
  readonly plugin?: string;
}

/**
 * A plugin whose last load or reload failed. It may still be installed (`plugins`) with its
 * previous code; a plugin that never loaded is only here.
 */
interface PluginFailure {
  readonly name: string;
  readonly source: PluginSource;
  readonly dir: string;
  readonly facet: string | undefined;
  readonly required: boolean;
  readonly extensionIds: readonly string[];
  /** Every problem of that load, in order. */
  readonly message: string;
}

/** What a plugin's extension contributes, by name. */
export interface PluginContributions {
  readonly tools: string[];
  /** Hook handler names, grouped by the task they hook, in registration order. */
  readonly hooks: { task: string; handlers: string[] }[];
  /** Prompt section keys. */
  readonly sections: string[];
  /** The tool or section each wrap targets. */
  readonly wraps: ({ tool: string } | { section: string })[];
  readonly tasks: string[];
}

/** A plugin as the extension list shows it: installed, failed, or both (its old code kept). */
export interface PluginListing extends PluginContributions {
  readonly name: string;
  /** Its installed extension's name, which sessions select it by; absent when it never loaded. */
  readonly extension?: string;
  readonly source: PluginSource;
  readonly dir: string;
  readonly facet: string | undefined;
  /** Server resource IDs of the classic extensions of its Pi package. */
  readonly extensionIds: readonly string[];
  readonly required: boolean;
  /** Whether workspace sessions select its extension; false when it has none installed. */
  readonly enabled: boolean;
  readonly runtimes: readonly PluginRuntime[];
  /** Why its last load or reload failed. */
  readonly loadError?: string;
  /**
   * Why it is not loaded on purpose: a built-in the owner removed or a plugin of theirs replaces,
   * or an owner plugin turned off or held by safe mode.
   */
  readonly unloaded?: string;
  /** A failed reload left its previous code installed. */
  readonly kept: boolean;
  /**
   * What its installed extension tells the model, read when asked: the trial renders run the
   * plugin's code, so only an extension's detail reads it. Empty when nothing is installed.
   */
  readonly definitions: () => PluginDefinitions;
}

/** A plugin's tool definitions and prompt sections, as its extension's detail shows them. */
export interface PluginDefinitions {
  readonly tools: ServerToolDefinition[];
  readonly sections: ServerPromptSection[];
}

/**
 * Each loaded extension's definitions, read once: the trial renders run plugin code, so a detail
 * opened again must not run it again. A load or reload installs a new extension value, which starts
 * without an entry.
 */
const loadedDefinitions = new WeakMap<Extension, PluginDefinitions>();

/** What `extension` tells the model (`extension-definitions.ts`), at most once per load. */
function definitionsOf(extension: Extension | undefined): PluginDefinitions {
  if (!extension) return { tools: [], sections: [] };
  let definitions = loadedDefinitions.get(extension);
  if (!definitions) {
    definitions = { tools: pluginToolDefinitions(extension), sections: promptSections(extension) };
    loadedDefinitions.set(extension, definitions);
  }
  return definitions;
}

/** What `extension` contributes, read from the extension value itself. */
function contributionsOf(extension: Extension | undefined): PluginContributions {
  const hooks: { task: string; handlers: string[] }[] = [];
  for (const registration of extension?.hooks ?? []) {
    let group = hooks.find((known) => known.task === registration.task);
    if (!group) hooks.push((group = { task: registration.task, handlers: [] }));
    for (const handler of Object.keys(registration.handlers))
      if (!group.handlers.includes(handler)) group.handlers.push(handler);
  }
  return {
    tools: (extension?.tools ?? []).map((tool) => tool.name),
    hooks,
    sections: (extension?.sections ?? []).map((section) => section.key),
    wraps: (extension?.wraps ?? []).map((wrap) =>
      "tool" in wrap ? { tool: wrap.tool } : { section: wrap.section },
    ),
    tasks: (extension?.tasks ?? []).map((task) => task.definition.name),
  };
}

/** What one load or reload did. */
export interface PluginReport {
  /** Installed from this load; a plugin installed before had its code replaced in place. */
  readonly loaded: readonly LoadedPlugin[];
  /** Failed to load this time; its previous code stays installed. */
  readonly kept: readonly LoadedPlugin[];
  /** Extension names installed before and provided by no plugin now: uninstalled. */
  readonly removed: readonly string[];
  /** Not loaded on purpose: an owner package that is one of Oppi's built-ins. */
  readonly skipped: readonly PluginIssue[];
  readonly errors: readonly PluginIssue[];
}

export interface PluginHostOptions {
  /** The built-in root: one package whose `chord.plugins` lists the built-ins in order. */
  readonly builtInDir: string;
  /** Pi's agent directory: `<agentDir>/plugins/` and its enabled packages are the owner's plugins. */
  readonly agentDir: string;
  /** Names of the built-in plugins the server cannot run without. */
  readonly required: ReadonlySet<string>;
  /**
   * Names of the plugins whose code must not load, read at each load and reload: built-ins the
   * owner removed (a required one loads anyway) and owner plugins the owner turned off. Their
   * code is not imported; one loaded before is uninstalled.
   */
  readonly removed?: () => ReadonlySet<string>;
  /**
   * Why no owner plugin loads now (safe mode), read at each load and reload, or undefined.
   */
  readonly ownerPluginsHeld?: () => string | undefined;
  /**
   * Whether the extension `name` is on, read at each use: its plugin's views follow it. Every
   * extension is on without it.
   */
  readonly enabled?: (name: string) => boolean;
  /** The server's own extensions: `first` before the built-ins, `afterBuiltIns` after them. */
  readonly core: {
    readonly first: readonly Extension[];
    readonly afterBuiltIns: readonly Extension[];
  };
  /**
   * Takes every loaded plugin's images after each load and reload, each asset once: what the icon
   * store keeps for them from then on. A throw is logged; the plugins stay loaded.
   */
  readonly images?: (images: readonly PluginImage[]) => void;
}

/** What Oppi knows of the classic extensions saved Agents select by ID. */
export interface ClassicPluginIndex {
  /** IDs of classic extensions whose plugin is one of Oppi's built-ins, so every session has it. */
  readonly bundled: ReadonlySet<string>;
  /** A readable name per ID. */
  readonly names: ReadonlyMap<string, string>;
  /** Each `bundled` ID's skipped issue: why its package's plugin is not loaded. */
  readonly linkedBuiltIns: ReadonlyMap<string, string>;
}

/** The extension list's view of the plugins (`DurableHarness.listPlugins`). */
export interface PluginCatalog {
  readonly plugins: readonly PluginListing[];
  /** Classic extension IDs of owner packages skipped as built-ins, with the skipped issue. */
  readonly linkedBuiltIns: ReadonlyMap<string, string>;
}

/** The core facet's plugin name; a plugin of this name is refused. */
const CORE_PLUGIN = "@oppi/core";

/** A plugin as the host holds it; one without an extension contributes to other registries only. */
type HostedPlugin = Omit<LoadedPlugin, "extension"> & {
  readonly extension?: Extension;
  /** What its setup contributes to `Views`, unchecked: the pre-check reads an owner plugin's. */
  readonly views: unknown;
};

const hasExtension = (
  plugin: HostedPlugin,
): plugin is HostedPlugin & { readonly extension: Extension } => plugin.extension !== undefined;

type Entry = { readonly loaded: HostedPlugin; readonly facet: Facet<chord.Principal> };
type Candidate = Entry & { readonly fresh: boolean };
type Found = DiscoveredPlugin & {
  readonly source: PluginSource;
  readonly extensionIds: readonly string[];
};

export class PluginHost {
  private host?: Host;
  /** Installed plugins in install order: built-ins, then owner plugins. */
  private entries: Entry[] = [];
  /** The plugins the last load or reload failed, by name. */
  private failed: PluginFailure[] = [];
  /**
   * The plugins the last load or reload left out on purpose: built-ins removed or replaced, owner
   * plugins turned off or held by safe mode.
   */
  private unloaded: (Found & { readonly reason: string })[] = [];
  /** What the core facet's `compose` orders by: the plugin set Chord is committing or holds. */
  private composition: Composition = {
    order: new Map(),
    extensions: new Map(),
    runtimes: new Map(),
    builtIns: new Set(),
  };
  private classicIndex: ClassicPluginIndex = {
    bundled: new Set(),
    names: new Map(),
    linkedBuiltIns: new Map(),
  };
  private sync: Promise<unknown> = Promise.resolve();
  private reader?: RegistryReader;
  /** The composed views: the chat index, then the plugins', in install order. */
  private composedViews?: { readonly value: readonly HostedView[] };
  /** The composed sources, each with its plugin's extension name. */
  private composedSources?: { readonly value: readonly HostedSource[] };
  /** The composed images: every loaded plugin's, each asset once. */
  private composedImages?: { readonly value: readonly PluginImage[] };
  /**
   * The composed server documents. Read after each load and reload: composing gives each document
   * its plugin's folder, and Chord composes a registry only as it is read once its plugins changed.
   */
  private composedServerDocs?: { readonly value: readonly ServerDoc[] };
  /** The host's own extensions outside plugins: per-session MCP. */
  private readonly overlay: Registry = createRegistry();
  private readonly coreNames: ReadonlySet<string>;
  private readonly coreTools: ReadonlySet<string>;

  constructor(private readonly options: PluginHostOptions) {
    const core = [...options.core.first, ...options.core.afterBuiltIns];
    this.coreNames = new Set(core.map((extension) => extension.name));
    this.coreTools = new Set(
      core.flatMap((extension) => (extension.tools ?? []).map((t) => t.name)),
    );
  }

  /** Installed plugins with an extension, in install order: built-ins first. */
  get plugins(): readonly LoadedPlugin[] {
    return this.entries.map((entry) => entry.loaded).filter(hasExtension);
  }

  get classic(): ClassicPluginIndex {
    return this.classicIndex;
  }

  /**
   * Every plugin: the installed ones in install order (built-ins first), each with why its last
   * load failed if it did, then those that failed and have no code installed. `enabled` says
   * whether sessions select an installed extension, by its name.
   */
  listings(enabled: (extension: string) => boolean): PluginListing[] {
    const failures = new Map(this.failed.map((failure) => [failure.name, failure]));
    const listings: PluginListing[] = this.plugins.map((plugin) => {
      const failure = failures.get(plugin.name);
      failures.delete(plugin.name);
      return {
        name: plugin.name,
        extension: plugin.extension.name,
        source: plugin.source,
        dir: plugin.dir,
        facet: plugin.facet,
        extensionIds: plugin.extensionIds,
        required: plugin.required,
        enabled: enabled(plugin.extension.name),
        runtimes: plugin.runtimes,
        ...contributionsOf(plugin.extension),
        ...(failure ? { loadError: failure.message } : {}),
        kept: failure !== undefined,
        definitions: () => definitionsOf(plugin.extension),
      };
    });
    for (const failure of failures.values())
      listings.push({
        name: failure.name,
        source: failure.source,
        dir: failure.dir,
        facet: failure.facet,
        extensionIds: failure.extensionIds,
        required: failure.required,
        enabled: false,
        runtimes: [],
        ...contributionsOf(undefined),
        loadError: failure.message,
        kept: false,
        definitions: () => definitionsOf(undefined),
      });
    for (const left of this.unloaded)
      listings.push({
        name: left.name,
        source: left.source,
        dir: left.dir,
        facet: left.facet,
        extensionIds: left.extensionIds,
        required: false,
        enabled: false,
        runtimes: [],
        ...contributionsOf(undefined),
        unloaded: left.reason,
        kept: false,
        definitions: () => definitionsOf(undefined),
      });
    return listings;
  }

  /**
   * The first load. Throws when a required built-in fails (or the built-in root has a problem):
   * the server does not run without them. Any other plugin that fails is reported and left out.
   */
  load(): Promise<PluginReport> {
    if (this.host) throw new Error("Plugins are loaded already");
    return this.serialize(() => this.syncOnce(true));
  }

  /**
   * Discover and load every plugin again. A plugin loaded before has its code replaced in place:
   * running tool calls finish on the old code, the next request, task step, or call uses the new.
   * A plugin whose new code fails keeps its old code; a plugin that is gone is uninstalled, except
   * a required built-in, which keeps its code.
   */
  reload(): Promise<PluginReport> {
    if (!this.host) throw new Error("Plugins are not loaded");
    return this.serialize(() => this.syncOnce(false));
  }

  /** The registry the Harness reads: the composed plugins, then the overlay's extensions. */
  registry(): RegistryReader {
    if (!this.reader) throw new Error("Plugins are not loaded");
    return this.reader;
  }

  /** Install a host-owned extension outside plugins (a session's MCP), replacing one of its name. */
  install(extension: Extension): void {
    this.overlay.install(extension);
  }

  uninstall(extension: Extension): void {
    this.overlay.uninstall(extension);
  }

  /** The plugins' views and the object that serves each watched page (`screens-stream.ts`). */
  views(): ViewHost {
    return {
      views: () => this.composedViews?.value ?? [],
      extensionEnabled: (name) => this.options.enabled?.(name) ?? true,
      open: (view, params, context) => {
        if (!this.host) throw new Error("Plugins are not loaded");
        return openViewObject(this.host, view, params, context);
      },
    };
  }

  /** Every plugin's sources, enabled or not; `SessionManager.pluginSources` filters them. */
  sources(): readonly HostedSource[] {
    return this.composedSources?.value ?? [];
  }

  async close(): Promise<void> {
    await this.host?.close(BACKGROUND_CONTEXT);
  }

  private serialize<T>(run: () => Promise<T>): Promise<T> {
    const next = this.sync.then(run);
    this.sync = next.catch(() => undefined);
    return next;
  }

  /** Composes the table: the core's `first`, built-ins, the core's `afterBuiltIns`, owner plugins. */
  private readonly core = defineFacet((host) => {
    host.serve(Extensions, {
      compose: (table, { report }) => this.compose(table, report),
    });
    // A view lives exactly while its plugin does; an id an earlier plugin in install order holds
    // is a conflict, and the core's chat index comes first. An owner plugin's view also keeps out
    // of what is Oppi's (`ownerViewProblem`); the pre-check made either its load error already.
    // Each view follows its plugin's extension switch.
    host.serve(Views, {
      compose: (table, { report }) => {
        const { order, builtIns, extensions, runtimes } = this.composition;
        const views: HostedView[] = [CHAT_INDEX];
        const sorted = [...table].sort(
          (a, b) => (order.get(a.plugin) ?? Infinity) - (order.get(b.plugin) ?? Infinity),
        );
        for (const { plugin, value } of sorted) {
          if (!Array.isArray(value)) {
            report({
              message: "Views: a plugin contributes its views as one list",
              plugins: [plugin],
            });
            continue;
          }
          for (const view of value as readonly View[]) {
            const problem =
              viewProblem(view) ??
              (builtIns.has(plugin) ? undefined : ownerViewProblem(view)) ??
              (views.some((hosted) => hosted.view.id === view.id) ? "its id is taken" : undefined);
            if (problem)
              report({
                message: `View ${JSON.stringify((view as Partial<View> | undefined)?.id)}: ${problem}`,
                plugins: [plugin],
              });
            else {
              const extension = extensions.get(plugin);
              views.push({
                view,
                plugin,
                ...(extension !== undefined ? { extension } : {}),
                runtimes: runtimes.get(plugin) ?? [],
              });
            }
          }
        }
        return views;
      },
    });
    // One object type serves every view's watched pages; it reads the views composed now, so a
    // page outlives a reload of its plugin.
    serveViewObjects(host, (id) =>
      this.composedViews?.value.find((hosted) => hosted.view.id === id),
    );
    // Any plugin may add a data source; it follows its plugin's extension switch, and a name another
    // plugin earlier in install order holds is a reported conflict.
    host.serve(DataSources, {
      compose: (table, { report }) => {
        const { order, extensions } = this.composition;
        const sources: HostedSource[] = [];
        const sorted = [...table].sort(
          (a, b) => (order.get(a.plugin) ?? Infinity) - (order.get(b.plugin) ?? Infinity),
        );
        for (const { plugin, value } of sorted) {
          const extension = extensions.get(plugin);
          if (!Array.isArray(value)) {
            report({
              message: "DataSources: a plugin contributes its data sources as one list",
              plugins: [plugin],
            });
            continue;
          }
          for (const definition of value) {
            const problem =
              sourceProblem(definition) ??
              (extension === undefined ? "its plugin contributes no extension" : undefined) ??
              (sources.some((source) => source.definition.name === definition.name)
                ? "its name is taken"
                : undefined);
            if (problem)
              report({
                message: `Data source ${JSON.stringify((definition as Partial<DataSourceDefinition>)?.name)}: ${problem}`,
                plugins: [plugin],
              });
            else sources.push({ definition, extension: extension as string });
          }
        }
        return sources;
      },
    });
    // A plugin's server documents live in its own folder: each is given its plugin as it composes.
    // A document of a kind its plugin already has, or one another plugin contributed, is refused.
    host.serve(ServerDocs, {
      compose: (table, { report }) => {
        const docs: ServerDoc[] = [];
        const owner = new Map<ServerDoc, string>();
        for (const { plugin, value } of table) {
          if (!Array.isArray(value)) {
            report({
              message: "ServerDocs: a plugin contributes its server documents as one list",
              plugins: [plugin],
            });
            continue;
          }
          const kinds = new Set<string>();
          for (const doc of value as readonly ServerDoc[]) {
            const problem =
              serverDocProblem(doc) ??
              (kinds.has(doc.kind) ? "its plugin has a document of this kind" : undefined) ??
              (owner.has(doc) && owner.get(doc) !== plugin
                ? `plugin ${owner.get(doc)} contributes it`
                : undefined);
            if (problem) {
              report({
                message: `Server document ${JSON.stringify((doc as Partial<ServerDoc> | undefined)?.kind)}: ${problem}`,
                plugins: [plugin],
              });
              continue;
            }
            kinds.add(doc.kind);
            owner.set(doc, plugin);
            ownServerDoc(doc, plugin);
            docs.push(doc);
          }
        }
        return docs;
      },
    });
    // Any plugin may ship images; two plugins may ship the same file, kept once.
    host.serve(Images, {
      compose: (table, { report }) => {
        const images = new Map<string, PluginImage>();
        for (const { plugin, value } of table) {
          if (!Array.isArray(value)) {
            report({
              message: "Images: a plugin contributes its images as one list",
              plugins: [plugin],
            });
            continue;
          }
          for (const image of value as readonly unknown[]) {
            const problem = imageProblem(image);
            if (problem) report({ message: `Image: ${problem}`, plugins: [plugin] });
            else images.set((image as PluginImage).icon.assetId, image as PluginImage);
          }
        }
        return [...images.values()];
      },
    });
  });

  private compose(
    table: RegistryTable<Extension>,
    report: (conflict: { message: string; plugins: string[] }) => void,
  ): RegistrySnapshot {
    const registry = createRegistry();
    const names = new Set<string>();
    const install = (extension: Extension, plugin?: string): void => {
      // pi-durable replaces an extension of an installed name silently; the pre-check refused
      // that for facets, so this is a contribution from a plugin's object.
      if (names.has(extension.name)) {
        report({
          message: `Extension "${extension.name}" is installed already`,
          plugins: [plugin ?? ""],
        });
        return;
      }
      try {
        registry.install(extension);
        names.add(extension.name);
      } catch (error) {
        report({ message: safeErrorMessage(error), plugins: [plugin ?? ""] });
      }
    };
    for (const extension of this.options.core.first) install(extension);
    const { order, builtIns } = this.composition;
    const sorted = [...table].sort(
      (a, b) => (order.get(a.plugin) ?? Infinity) - (order.get(b.plugin) ?? Infinity),
    );
    const builtIn = (plugin: string): boolean => builtIns.has(plugin);
    for (const { plugin, value } of sorted) if (builtIn(plugin)) install(value, plugin);
    for (const extension of this.options.core.afterBuiltIns) install(extension);
    for (const { plugin, value } of sorted) if (!builtIn(plugin)) install(value, plugin);
    return registry.snapshot();
  }

  private async syncOnce(first: boolean): Promise<PluginReport> {
    const previous = new Map(this.entries.map((entry) => [entry.loaded.name, entry]));
    const errors: PluginIssue[] = [];
    const skipped: PluginIssue[] = [];

    // Discovery. A root that cannot be read changes nothing of its plugins.
    let builtIns: Found[] | undefined;
    try {
      const found = await discoverPackage(this.options.builtInDir);
      errors.push(...found.problems.map(issueOf));
      builtIns = found.plugins.map((plugin) => ({
        ...plugin,
        source: "built-in",
        extensionIds: [],
      }));
    } catch (error) {
      errors.push({
        path: this.options.builtInDir,
        message: `Discovery failed: ${safeErrorMessage(error)}`,
      });
    }
    if (first && (!builtIns || errors.length > 0)) throw fatal(errors);
    const builtInNames = new Set([
      ...(builtIns ?? []).map((plugin) => plugin.name),
      ...this.entries
        .filter((entry) => entry.loaded.source === "built-in")
        .map((entry) => entry.loaded.name),
    ]);
    let owners: Found[] | undefined;
    try {
      const found = await discoverOwnerPlugins(this.options.agentDir);
      errors.push(...found.problems.map(issueOf));
      const linkedBuiltIns = new Map<string, string>();
      owners = [];
      for (const plugin of found.plugins) {
        if (plugin.name === CORE_PLUGIN) {
          errors.push({
            path: plugin.dir,
            plugin: plugin.name,
            message: `"${CORE_PLUGIN}" is reserved`,
          });
        } else if (builtInNames.has(plugin.name)) {
          const issue = {
            path: plugin.dir,
            plugin: plugin.name,
            message: `"${plugin.name}" is built into Oppi`,
          };
          skipped.push(issue);
          for (const id of plugin.extensionIds) linkedBuiltIns.set(id, issue.message);
        } else owners.push(plugin);
      }
      this.classicIndex = {
        bundled: new Set(linkedBuiltIns.keys()),
        names: found.names,
        linkedBuiltIns,
      };
    } catch (error) {
      errors.push({
        path: this.options.agentDir,
        message: `Package discovery failed: ${safeErrorMessage(error)}`,
      });
    }

    // Evaluation. A plugin whose new code fails keeps its previous code, if any. A built-in the
    // owner removed, an owner plugin turned off, and every owner plugin in safe mode are not
    // evaluated, so none of their code runs; one loaded before is uninstalled below.
    const removed = this.options.removed?.() ?? new Set<string>();
    const held = this.options.ownerPluginsHeld?.();
    const unloaded: (Found & { reason: string })[] = [];
    const candidates: Candidate[] = [];
    const seen = new Set<string>();
    for (const found of [...(builtIns ?? []), ...(owners ?? [])]) {
      if (!found.facet) continue;
      const reason =
        found.source === "built-in"
          ? removed.has(found.name) && !this.options.required.has(found.name)
            ? `"${found.name}" is removed; \`oppi extensions restore ${found.name}\` loads it again`
            : undefined
          : held !== undefined
            ? `"${found.name}" is not loaded: ${held}`
            : removed.has(found.name)
              ? `"${found.name}" is off, so its code is not loaded; \`oppi extensions enable ${found.name}\` loads it again`
              : undefined;
      if (reason !== undefined) {
        skipped.push({ path: found.dir, plugin: found.name, message: reason });
        unloaded.push({ ...found, reason });
        continue;
      }
      seen.add(found.name);
      const old = previous.get(found.name);
      try {
        if (found.source === "owner") {
          const problem = await facetImportProblem(found.facet, found.dir);
          if (problem) throw new Error(problem);
        }
        notePluginImport({
          name: found.name,
          source: found.source,
          dir: found.dir,
          facet: found.facet,
        });
        const facet = await evaluateFacet(found.facet);
        const { extension, runtimes, views } = contributionOf(facet);
        candidates.push({
          fresh: true,
          facet,
          loaded: {
            name: found.name,
            source: found.source,
            dir: found.dir,
            facet: found.facet,
            required: found.source === "built-in" && this.options.required.has(found.name),
            ...(extension ? { extension } : {}),
            runtimes,
            extensionIds: found.extensionIds,
            views,
          },
        });
      } catch (error) {
        errors.push({ path: found.facet, plugin: found.name, message: safeErrorMessage(error) });
        if (old) candidates.push({ ...old, fresh: false });
      }
    }
    // Plugins not found again: a required built-in, any plugin of a root that could not be read,
    // and a plugin whose folder has a problem now (a broken package.json: still on disk) keep their
    // code; the others are uninstalled.
    const problemPaths = errors.map((issue) => issue.path);
    for (const old of previous.values()) {
      if (seen.has(old.loaded.name)) continue;
      const unread =
        (old.loaded.source === "built-in" ? !builtIns : !owners) ||
        problemPaths.some((path) => isPathWithinRoot(old.loaded.dir, path));
      if (unread || old.loaded.required) {
        if (!unread)
          errors.push({
            path: old.loaded.dir,
            plugin: old.loaded.name,
            message: "The required built-in plugin is missing",
          });
        candidates.push({ ...old, fresh: false });
      }
    }

    // An owner plugin that offers a built-in's extension or one of its tools replaces it: the
    // built-in is left out, so the owner's version takes its names. The core is never replaced,
    // and an owner plugin that could not load next to the server's own extensions replaces
    // nothing.
    const core = this.takenByCore();
    const replacements = candidates.filter(
      (candidate) =>
        candidate.loaded.source === "owner" &&
        candidate.loaded.extension !== undefined &&
        this.clashOf(candidate.loaded, core) === undefined,
    );
    const replaced = new Map<Candidate, Candidate>();
    for (const candidate of candidates) {
      const { extension, source, required } = candidate.loaded;
      if (source !== "built-in" || required || !extension) continue;
      const builtInTools = new Set((extension.tools ?? []).map((tool) => tool.name));
      const by = replacements.find(
        (owner) =>
          owner.loaded.extension?.name === extension.name ||
          (owner.loaded.extension?.tools ?? []).some((tool) => builtInTools.has(tool.name)),
      );
      if (by) replaced.set(candidate, by);
    }

    // The pre-check: built-ins first, then plugins loaded before, then new ones, in found order.
    const rank = (candidate: Candidate): number =>
      candidate.loaded.source === "built-in" ? 0 : previous.has(candidate.loaded.name) ? 1 : 2;
    const precheck = (
      list: readonly Candidate[],
    ): { accepted: Candidate[]; issues: PluginIssue[] } => {
      const taken = this.takenByCore();
      const issues: PluginIssue[] = [];
      const accepted: Candidate[] = [];
      const ordered = list
        .map((candidate, index) => ({ candidate, index }))
        .sort((a, b) => rank(a.candidate) - rank(b.candidate) || a.index - b.index)
        .map(({ candidate }) => candidate);
      for (const candidate of ordered) {
        let chosen: Candidate | undefined = candidate;
        const clash = this.clashOf(candidate.loaded, taken);
        if (clash) {
          issues.push({
            path: candidate.loaded.facet,
            plugin: candidate.loaded.name,
            message: clash,
          });
          const old = previous.get(candidate.loaded.name);
          chosen =
            candidate.fresh && old && !this.clashOf(old.loaded, taken)
              ? { ...old, fresh: false }
              : undefined;
        }
        if (!chosen) continue;
        accepted.push(chosen);
        take(taken, chosen.loaded);
      }
      return { accepted, issues };
    };
    // A replacement holds only once its owner plugin is accepted: one that loses a clash with
    // another owner plugin gives its built-in back, and the pre-check runs again without it.
    let checked = precheck(candidates.filter((candidate) => !replaced.has(candidate)));
    for (;;) {
      const lost = [...replaced].filter(
        ([, owner]) =>
          !checked.accepted.some((accepted) => accepted.loaded.name === owner.loaded.name),
      );
      if (lost.length === 0) break;
      for (const [builtIn] of lost) replaced.delete(builtIn);
      checked = precheck(candidates.filter((candidate) => !replaced.has(candidate)));
    }
    const { accepted } = checked;
    errors.push(...checked.issues);
    for (const [builtIn, owner] of replaced) {
      const { name, dir } = builtIn.loaded;
      const reason = `"${name}" is replaced by plugin "${owner.loaded.name}"`;
      skipped.push({ path: dir, plugin: name, message: reason });
      const found = (builtIns ?? []).find((plugin) => plugin.name === name);
      if (found) unloaded.push({ ...found, reason });
    }
    if (first) {
      const missing = [...this.options.required].filter(
        (name) => !accepted.some((candidate) => candidate.fresh && candidate.loaded.name === name),
      );
      if (missing.length > 0)
        throw fatal([
          ...errors,
          ...missing.map((name) => ({
            path: this.options.builtInDir,
            plugin: name,
            message: "The required built-in plugin did not load",
          })),
        ]);
    }

    // Commit on the Chord host: one batch replaces every changed plugin's contribution.
    const facets: PluginFacet<chord.Principal>[] = [
      { name: CORE_PLUGIN, facet: this.core },
      ...accepted.map((entry) => ({ name: entry.loaded.name, facet: entry.facet })),
    ];
    // `compose` runs inside Chord's commit, so it orders by the set being committed; the plugin
    // list itself changes only once Chord took it, and a load or reload that rejects (before its
    // commit) leaves both as they were.
    this.composition = compositionOf(arranged(accepted));
    let result = accepted;
    try {
      if (!this.host) {
        const host = createHost({ onError: reportHostError });
        const report = await host.load(facets, BACKGROUND_CONTEXT);
        this.host = host;
        if (report.failed.length > 0) {
          const failed = new Set(report.failed.map((failure) => failure.plugin));
          for (const failure of report.failed)
            errors.push({
              path: this.options.builtInDir,
              plugin: failure.plugin,
              message: safeErrorMessage(failure.error),
            });
          if ([...failed].some((name) => this.options.required.has(name))) throw fatal(errors);
          result = accepted.filter((entry) => !failed.has(entry.loaded.name));
        }
        const value = await host.registry(Extensions, BACKGROUND_CONTEXT);
        this.reader = withOverlay(registryReader(value, BACKGROUND_CONTEXT), this.overlay);
        this.composedViews = await host.registry(Views, BACKGROUND_CONTEXT);
        this.composedSources = await host.registry(DataSources, BACKGROUND_CONTEXT);
        this.composedImages = await host.registry(Images, BACKGROUND_CONTEXT);
        this.composedServerDocs = await host.registry(ServerDocs, BACKGROUND_CONTEXT);
        serveSources(() => this.sources());
        serveViews(this.views());
      } else {
        const failed = accepted
          .filter((entry) => !entry.fresh)
          .map((entry) => ({
            plugin: entry.loaded.name,
            error: new Error("Its new code failed to load"),
          }));
        const report = await this.host.reload(facets, BACKGROUND_CONTEXT, { failed });
        // Chord kept the old code of a plugin whose setup failed in its staging.
        const known = new Set(failed.map((failure) => failure.plugin));
        const chordFailed = report.failed.filter((failure) => !known.has(failure.plugin));
        if (chordFailed.length > 0) {
          result = accepted.flatMap((entry) => {
            if (!chordFailed.some((failure) => failure.plugin === entry.loaded.name))
              return [entry];
            const old = previous.get(entry.loaded.name);
            return old ? [{ ...old, fresh: false }] : [];
          });
          for (const failure of chordFailed)
            errors.push({
              path: this.options.builtInDir,
              plugin: failure.plugin,
              message: safeErrorMessage(failure.error),
            });
        }
      }
    } catch (error) {
      this.composition = compositionOf(this.entries);
      throw error;
    }
    this.entries = arranged(result);
    this.composition = compositionOf(this.entries);
    this.failed = this.failuresOf(errors, [...(builtIns ?? []), ...(owners ?? [])], previous);
    this.unloaded = unloaded;
    // A reloaded plugin's new documents get their folder before its pages draw again.
    void this.composedServerDocs?.value;
    // Watched pages run their view's new code, or end when it is gone.
    if (!first) viewsReloaded();
    try {
      this.options.images?.(this.composedImages?.value ?? []);
    } catch (error) {
      log.error("plugins.images_failed", { message: safeErrorMessage(error) });
    }

    const extensionName = (entry: Entry): string[] =>
      entry.loaded.extension ? [entry.loaded.extension.name] : [];
    const names = new Set(result.flatMap(extensionName));
    const pluginReport: PluginReport = {
      loaded: result
        .filter((entry) => entry.fresh)
        .map((entry) => entry.loaded)
        .filter(hasExtension),
      kept: result
        .filter((entry) => !entry.fresh)
        .map((entry) => entry.loaded)
        .filter(hasExtension),
      removed: [...previous.values()].flatMap(extensionName).filter((name) => !names.has(name)),
      skipped,
      errors,
    };
    logReport(pluginReport);
    return pluginReport;
  }

  /**
   * The plugins `errors` name, each with every message of its own. A folder's problem names no
   * plugin: it belongs to the plugins installed from that folder that it hid this time, which keep
   * their code.
   */
  private failuresOf(
    errors: readonly PluginIssue[],
    found: readonly Found[],
    previous: ReadonlyMap<string, Entry>,
  ): PluginFailure[] {
    type Known = Pick<PluginFailure, "name" | "source" | "dir" | "facet" | "extensionIds">;
    const failures = new Map<string, { known: Known; messages: string[] }>();
    const add = (known: Known, message: string): void => {
      const failure = failures.get(known.name) ?? { known, messages: [] };
      failure.messages.push(message);
      failures.set(known.name, failure);
    };
    for (const issue of errors) {
      if (issue.plugin !== undefined) {
        const known =
          found.find((plugin) => plugin.name === issue.plugin) ??
          previous.get(issue.plugin)?.loaded;
        if (known) add(known, issue.message);
        continue;
      }
      for (const old of previous.values())
        if (
          !found.some((plugin) => plugin.name === old.loaded.name) &&
          isPathWithinRoot(old.loaded.dir, issue.path)
        )
          add(old.loaded, issue.message);
    }
    return [...failures.values()].map(({ known, messages }) => ({
      name: known.name,
      source: known.source,
      dir: known.dir,
      facet: known.facet,
      required: known.source === "built-in" && this.options.required.has(known.name),
      extensionIds: known.extensionIds,
      message: messages.join("; "),
    }));
  }

  private takenByCore(): Taken {
    const taken: Taken = { names: new Map(), tools: new Map(), tasks: new Map(), views: new Map() };
    for (const name of this.coreNames) taken.names.set(name, "Oppi");
    for (const task of createRegistry().snapshot().tasks())
      taken.tasks.set(task.definition.name, "pi-durable");
    for (const extension of [...this.options.core.first, ...this.options.core.afterBuiltIns])
      for (const task of extension.tasks ?? []) taken.tasks.set(task.definition.name, "Oppi");
    return taken;
  }

  /**
   * Why `plugin`'s extension cannot be installed next to `taken`; undefined when it can. Checks
   * what pi-durable's `install` would throw on, and what it would allow but Oppi refuses: a name or
   * tool another plugin has.
   */
  private clashOf(plugin: HostedPlugin, taken: Taken): string | undefined {
    if (plugin.source === "owner") {
      const problem = ownerViewsProblem(plugin.views, taken);
      if (problem) return problem;
    }
    const { extension } = plugin;
    if (!extension) return undefined;
    const holder = taken.names.get(extension.name);
    if (holder) return `Extension "${extension.name}" is taken by ${holder}`;
    const tools = new Set<string>();
    for (const tool of extension.tools ?? []) {
      if (tools.has(tool.name))
        return `Extension "${extension.name}" has two tools named "${tool.name}"`;
      tools.add(tool.name);
      const by = taken.tools.get(tool.name);
      if (by) return `Tool "${tool.name}" is taken by ${by}`;
      if (plugin.source === "owner" && this.coreTools.has(tool.name))
        return `Tool "${tool.name}" is built into Oppi`;
    }
    const sections = new Set<string>();
    for (const { key } of extension.sections ?? []) {
      if (typeof key !== "string" || !SECTION_KEY.test(key))
        return `Section key ${JSON.stringify(key)} must match ${SECTION_KEY}`;
      if (key === INSTRUCTIONS_KEY)
        return `Section key "${key}" is reserved for the agent's instructions`;
      if (sections.has(key))
        return `Extension "${extension.name}" has two sections with key "${key}"`;
      sections.add(key);
    }
    const tasks = new Set<string>();
    for (const task of extension.tasks ?? []) {
      const name = task.definition.name;
      if (tasks.has(name)) return `Extension "${extension.name}" has two tasks named "${name}"`;
      tasks.add(name);
      const by = taken.tasks.get(name);
      if (by) return `Task "${name}" is taken by ${by}`;
    }
    return undefined;
  }
}

/** pi-durable's rule for a section key (`registry.ts`), and the key it keeps for instructions. */
const SECTION_KEY = /^[a-z][a-z0-9_-]*$/;
const INSTRUCTIONS_KEY = "instructions";

/** Extension names, tool names, task names and view ids, each with who holds it. */
type Taken = {
  names: Map<string, string>;
  tools: Map<string, string>;
  tasks: Map<string, string>;
  views: Map<string, string>;
};

function take(taken: Taken, plugin: HostedPlugin): void {
  const holder = `plugin "${plugin.name}"`;
  for (const id of viewIds(plugin.views)) if (!taken.views.has(id)) taken.views.set(id, holder);
  if (!hasExtension(plugin)) return;
  taken.names.set(plugin.extension.name, holder);
  for (const tool of plugin.extension.tools ?? []) taken.tools.set(tool.name, holder);
  for (const task of plugin.extension.tasks ?? []) taken.tasks.set(task.definition.name, holder);
}

/** The ids of the views a plugin contributed, as far as they are ids. */
function viewIds(views: unknown): string[] {
  if (!Array.isArray(views)) return [];
  return views.flatMap((view: unknown) => {
    const id = (view as Partial<View> | null)?.id;
    return typeof id === "string" ? [id] : [];
  });
}

/**
 * Why an owner plugin's view may not be served though a built-in's could: Oppi keeps the `oppi.`
 * prefix (the chat index, its own views), the server menu, which lists Oppi's own pages, the
 * app's own places, whose screens are Oppi's, and `placement.feature`, since the feature switches
 * are Oppi's own server behaviour.
 */
function ownerViewProblem(view: View): string | undefined {
  if (view.id.startsWith("oppi.")) return 'ids that start with "oppi." are Oppi\'s own';
  if (view.placement?.at === "serverMenu")
    return "only Oppi's built-in plugins add views to the server menu";
  if (view.placement?.at === "place")
    return "only Oppi's built-in plugins give an app place its screen";
  if (view.placement && "feature" in view.placement && view.placement.feature !== undefined)
    return "only Oppi's built-in plugins name a feature switch";
  return undefined;
}

/**
 * Why an owner plugin's views, as its setup contributed them, make it a load error: one the
 * views registry would refuse, or an id another plugin before it holds. Undefined when it
 * contributes none.
 */
function ownerViewsProblem(views: unknown, taken: Taken): string | undefined {
  if (views === undefined) return undefined;
  if (!Array.isArray(views)) return "Views: a plugin contributes its views as one list";
  const ids = new Set<string>();
  for (const view of views as unknown[]) {
    const id = (view as Partial<View> | null)?.id;
    const holder = typeof id === "string" ? taken.views.get(id) : undefined;
    const problem =
      viewProblem(view) ??
      ownerViewProblem(view as View) ??
      (ids.has(id as string) ? "it is listed twice" : undefined) ??
      (holder ? `its id is taken by ${holder}` : undefined);
    if (problem) return `View ${JSON.stringify(id)}: ${problem}`;
    ids.add(id as string);
  }
  return undefined;
}

/** `list` in install order, built-ins first. */
function arranged(list: readonly Entry[]): Entry[] {
  return [
    ...list.filter((entry) => entry.loaded.source === "built-in"),
    ...list.filter((entry) => entry.loaded.source === "owner"),
  ].map(({ loaded, facet }) => ({ loaded, facet }));
}

/** What `compose` orders by: each plugin's place, which are built-ins, and their extensions. */
function compositionOf(entries: readonly Entry[]): Composition {
  return {
    order: new Map(entries.map((entry, index) => [entry.loaded.name, index])),
    extensions: new Map(
      entries.flatMap((entry) =>
        entry.loaded.extension ? [[entry.loaded.name, entry.loaded.extension.name] as const] : [],
      ),
    ),
    runtimes: new Map(entries.map((entry) => [entry.loaded.name, entry.loaded.runtimes])),
    builtIns: new Set(
      entries.filter((entry) => entry.loaded.source === "built-in").map((e) => e.loaded.name),
    ),
  };
}

type Composition = {
  readonly order: ReadonlyMap<string, number>;
  /** Each plugin's extension name; a plugin without one adds no source, and its views no switch. */
  readonly extensions: ReadonlyMap<string, string>;
  /** The runtimes each plugin's extension allows: where its chat views are offered. */
  readonly runtimes: ReadonlyMap<string, readonly PluginRuntime[]>;
  readonly builtIns: ReadonlySet<string>;
};

function issueOf(problem: DiscoveryProblem): PluginIssue {
  return { path: problem.path, message: problem.error };
}

function fatal(errors: readonly PluginIssue[]): Error {
  return new Error(
    `Oppi's built-in plugins failed to load: ${errors
      .map((issue) => `${issue.plugin ? `${issue.plugin} ` : ""}(${issue.path}): ${issue.message}`)
      .join("; ")}`,
  );
}

function reportHostError(error: HostError): void {
  if (error.kind === "registry_conflict")
    log.warn("plugins.conflict", { message: error.message, plugins: error.plugins.join(",") });
  else log.error("plugins.host_error", { kind: error.kind });
}

function logReport(report: PluginReport): void {
  if (report.loaded.length || report.removed.length)
    log.info("plugins.loaded", {
      loaded: report.loaded.map((plugin) => plugin.name),
      removed: [...report.removed],
    });
  for (const issue of report.errors)
    log.error("plugins.load_failed", {
      path: issue.path,
      ...(issue.plugin ? { plugin: issue.plugin } : {}),
      message: issue.message,
    });
}

/** `base` with `overlay`'s extensions after its own; a snapshot is rebuilt only when either changed. */
function withOverlay(base: RegistryReader, overlay: Registry): RegistryReader {
  let cache:
    { base: RegistrySnapshot; overlay: RegistrySnapshot; merged: RegistrySnapshot } | undefined;
  return {
    snapshot() {
      const b = base.snapshot();
      const o = overlay.snapshot();
      if (cache?.base === b && cache.overlay === o) return cache.merged;
      let merged = b;
      if (o.installed().length > 0) {
        const registry = createRegistry();
        for (const extension of b.installed()) registry.install(extension);
        for (const extension of o.installed()) registry.install(extension);
        merged = registry.snapshot();
      }
      cache = { base: b, overlay: o, merged };
      return merged;
    },
    subscribe(listener) {
      const fromBase = base.subscribe(listener);
      const fromOverlay = overlay.subscribe(listener);
      return () => {
        fromBase();
        fromOverlay();
      };
    },
  };
}

// ---------------------------------------------------------------------------------------------
// Evaluation
// ---------------------------------------------------------------------------------------------

/**
 * The modules plugin code shares with the server, one instance each (upstream's host packages):
 * a second pi-durable would make a plugin's documents and tasks unknown to the Harness.
 */
const HOST_MODULES: Record<string, unknown> = {
  "oppi/v1": oppiV1,
  "oppi/v1/schema": oppiV1Schema,
  "@earendil-works/pi-durable": piDurable,
  "@earendil-works/pi-durable/env": piDurableEnv,
  "@earendil-works/pi-durable/env/node": piDurableEnvNode,
  "@earendil-works/pi-durable/tools": piDurableTools,
  "@earendil-works/chord": chord,
  "@earendil-works/chord/context": chordContext,
  "@earendil-works/chord/delta": chordDelta,
  "@earendil-works/chord/json": chordJson,
  "@earendil-works/chord/watch": chordWatch,
  "@earendil-works/pi-ai": piAi,
  "@earendil-works/pi-schema": piSchema,
};

/**
 * Import a facet with a fresh jiti (no module cache, so a reload re-reads the facet and every file
 * it imports) and check its default export is a facet.
 */
async function evaluateFacet(file: string): Promise<Facet<chord.Principal>> {
  const jiti = createJiti(import.meta.url, {
    moduleCache: false,
    tryNative: false,
    virtualModules: HOST_MODULES,
  });
  const facet: unknown = await jiti.import(file, { default: true });
  if (
    typeof facet !== "object" ||
    facet === null ||
    typeof (facet as Facet<chord.Principal>).setup !== "function"
  )
    throw new Error("The default export must be definePlugin(…) or defineFacet(…) from oppi/v1");
  return facet as Facet<chord.Principal>;
}

/**
 * The extension a facet contributes to `Extensions`, and its views as contributed, from running
 * its setup against a recorder (Chord runs it again when it loads the plugin; a setup only
 * declares). A facet may contribute to other registries only (its views); it then has no
 * extension. Throws when the setup throws, contributes nothing, or contributes an invalid
 * extension.
 */
function contributionOf(facet: Facet<chord.Principal>): {
  extension?: Extension;
  runtimes: readonly PluginRuntime[];
  views: unknown;
} {
  let contributed: unknown;
  let views: unknown;
  let contributes = false;
  let contributesSource = false;
  const host: FacetHost = {
    serve: () => undefined,
    references: () => ({
      value: [],
      watch: () => Promise.reject(new Error("Not available while recording")),
    }),
    principalKey: () => {
      throw new Error("Not available while recording");
    },
  };
  const self: FacetSelf = {
    contribute: (registry, value) => {
      contributes = true;
      if (registry.name === Extensions.name) contributed = value;
      if (registry.name === DataSources.name) contributesSource = true;
      if (registry.name === Views.name) views = value;
    },
  };
  facet.setup(host, self);
  if (contributed === undefined) {
    if (!contributes) throw new Error("The facet contributes nothing");
    // A data source follows its extension's switch: without one it could never be turned off.
    if (contributesSource)
      throw new Error(
        "A plugin that contributes a data source must contribute its extension too (defineExtension), so it can be turned off",
      );
    return { runtimes: [], views };
  }
  const problem = notAnExtension(contributed);
  if (problem)
    throw new Error(`Its contribution is not a durable extension (defineExtension): ${problem}`);
  const extension = contributed as Extension & { runtimes?: unknown };
  return { extension, runtimes: pluginRuntimes(extension.runtimes), views };
}

function notAnExtension(value: unknown): string | undefined {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return "not an object";
  const record = value as Record<string, unknown>;
  if (typeof record.name !== "string" || !record.name.trim()) return "it has no name";
  for (const key of ["tools", "sections", "hooks", "wraps", "tasks", "surfaces"] as const)
    if (record[key] !== undefined && !Array.isArray(record[key]))
      return `its \`${key}\` is not an array`;
  return undefined;
}

// ---------------------------------------------------------------------------------------------
// The owner's plugins
// ---------------------------------------------------------------------------------------------

/**
 * The owner's plugins: `<agentDir>/plugins/`, then the plugins of each enabled user-scope Pi
 * package, resolved exactly as Pi resolves classic extensions (`<agentDir>/extensions`, packages
 * from settings, the same enable and disable settings). A plugin found in a Pi package carries the
 * IDs of that package's classic extensions.
 */
async function discoverOwnerPlugins(agentDir: string): Promise<{
  plugins: Found[];
  problems: DiscoveryProblem[];
  /** A readable name per classic extension ID Pi resolved, plugin or not. */
  names: Map<string, string>;
}> {
  const root = await discoverRoot(join(agentDir, "plugins"));
  const problems = [...root.problems];
  const plugins: Found[] = root.plugins.map((plugin) => ({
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
