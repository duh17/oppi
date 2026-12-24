/**
 * Which plugin an uncaught error came from, and the note `oppi serve` leaves for its next start so
 * an owner plugin that crashed the server is not loaded again (`takeCrashNote`). Plugins run in
 * the server process, so this names a crash after the fact; it does not contain one.
 */
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { isPathWithinRoot } from "./shared/path-utils.js";
import { fitPushBody } from "./shared/push/envelope.js";
import type { PushNotification, PushSender } from "./shared/push/push-sender.js";
import type {
  CrashDisabledPluginRecord,
  DeviceRecord,
  DurableExtensionSwitches,
  ServerConfig,
} from "./types.js";

const log = createLogger({ base: { component: "plugin_crashes" } });

/** Where a plugin's code was imported from. */
export interface PluginLocation {
  readonly name: string;
  readonly source: "built-in" | "owner";
  /** The plugin's folder; for a single-file plugin, the folder that holds its file. */
  readonly dir: string;
  /** Its `server.ts`, or the single file itself (`<name>.server.ts`). */
  readonly facet?: string;
  /** Extension name contributed by this plugin, recorded once evaluated. */
  readonly extension?: string;
}

/**
 * Every plugin whose code this process imported, by facet or folder. Kept after a reload removes a
 * plugin: its timers and listeners can outlive it, so a later crash can still be its.
 */
const imported = new Map<string, PluginLocation>();

/** Record that `plugin`'s code is about to be imported (`PluginHost` calls it before each import). */
export function notePluginImport(plugin: PluginLocation): void {
  imported.set(plugin.facet ?? plugin.dir, plugin);
}

/** The file paths of a stack's frames, innermost first. */
export function stackPaths(stack: string): string[] {
  const paths: string[] = [];
  for (const line of stack.split("\n")) {
    const frame = /^\s*at (?:.*\()?(.+?):\d+:\d+\)?\s*$/.exec(line);
    if (!frame?.[1]) continue;
    let path = frame[1];
    if (path.startsWith("file://")) {
      try {
        path = fileURLToPath(path);
      } catch {
        continue;
      }
    }
    paths.push(path);
  }
  return paths;
}

const SINGLE_FILE = /\.server\.(?:ts|tsx|js|mjs)$/;

function owns(plugin: PluginLocation, path: string): boolean {
  if (plugin.facet !== undefined && path === plugin.facet) return true;
  // A single-file plugin's folder holds other plugins: only its own file is its code.
  if (plugin.facet !== undefined && SINGLE_FILE.test(basename(plugin.facet))) return false;
  return isPathWithinRoot(path, plugin.dir);
}

/**
 * The imported plugin whose code the innermost matching frame of `error`'s stack runs, or
 * undefined when no frame is a plugin's (a crash in Oppi itself, or an error without a stack).
 * Nested plugin folders pick the deepest.
 */
export function pluginForError(
  error: unknown,
  plugins: Iterable<PluginLocation> = imported.values(),
): PluginLocation | undefined {
  const stack = error instanceof Error && typeof error.stack === "string" ? error.stack : undefined;
  if (!stack) return undefined;
  const candidates = [...plugins];
  for (const path of stackPaths(stack)) {
    const matches = candidates.filter((plugin) => owns(plugin, path));
    if (matches.length > 0)
      return matches.reduce((deepest, plugin) =>
        plugin.dir.length > deepest.dir.length ? plugin : deepest,
      );
  }
  return undefined;
}

/** An error's stack frames without its first line, which `safeErrorMessage` already prints. */
export function stackFrames(error: unknown): string | undefined {
  const stack = error instanceof Error && typeof error.stack === "string" ? error.stack : undefined;
  const lines = stack?.split("\n").filter((line) => /^\s+at /.test(line));
  return lines && lines.length > 0 ? lines.join("\n") : undefined;
}

/** What a crashed run leaves for the next start. */
export interface CrashNote {
  readonly at: string;
  readonly message: string;
  /** The owner plugin whose code threw: the next start turns it off. */
  readonly plugin?: {
    readonly name: string;
    readonly path: string;
    readonly extension?: string;
  };
}

/** An owner plugin turned off after crashing the server. */
export interface AutoDisabledPlugin {
  readonly name: string;
  readonly path: string;
  readonly crashedAt: string;
  readonly message: string;
  readonly extension?: string;
}

/** A server-level warning surfaced on `GET /server/info`. */
export interface ServerStatusWarning {
  readonly kind: "plugin_disabled" | "safe_mode";
  readonly plugin?: string;
  readonly at?: string;
  readonly message: string;
}

const CRASH_NOTE = "plugin-crash.json";

/** Write `note` for the next start; called from the uncaught-exception handler, so synchronous. */
export function leaveCrashNote(dataDir: string, note: CrashNote): void {
  writeFileSync(join(dataDir, CRASH_NOTE), `${JSON.stringify(note)}\n`, { mode: 0o600 });
}

/** The note the last run left, removed so it acts once; undefined when there is none or it is unreadable. */
export function takeCrashNote(dataDir: string): CrashNote | undefined {
  const path = join(dataDir, CRASH_NOTE);
  let text: string;
  try {
    text = readFileSync(path, "utf8");
  } catch {
    return undefined;
  }
  rmSync(path, { force: true });
  try {
    const note = JSON.parse(text) as Partial<CrashNote>;
    if (typeof note.at !== "string" || typeof note.message !== "string") return undefined;
    const plugin =
      note.plugin && typeof note.plugin.name === "string" && typeof note.plugin.path === "string"
        ? {
            name: note.plugin.name,
            path: note.plugin.path,
            ...(typeof note.plugin.extension === "string" && note.plugin.extension.length > 0
              ? { extension: note.plugin.extension }
              : {}),
          }
        : undefined;
    return {
      at: note.at,
      message: note.message,
      ...(plugin ? { plugin } : {}),
    };
  } catch {
    return undefined;
  }
}

/**
 * Why this run loads no owner plugin, or undefined: explicit `OPPI_SAFE_MODE=1` only.
 * Read by the plugin catalog at each load and reload.
 */
export function safeModeReason(): string | undefined {
  const env = process.env.OPPI_SAFE_MODE;
  if (env !== undefined && env !== "" && env !== "0")
    return "the server runs in safe mode (OPPI_SAFE_MODE), so owner plugins are not loaded";
  return undefined;
}

/** Human-readable status text naming a crash-disabled plugin and how to turn it back on. */
export function pluginDisabledMessage(disabled: AutoDisabledPlugin): string {
  return (
    `Plugin ${disabled.name} crashed the server at ${disabled.crashedAt} (${disabled.message}) ` +
    `and was turned off. Fix it, then run \`oppi extensions enable ${disabled.name}\`.`
  );
}

/**
 * Owner plugins currently held off in `ownerOff` because they crashed the server, read from the
 * persisted `crashDisabled` records so the status survives restarts until re-enabled. When
 * `installedOwnerPlugins` is given, plugins that have since been uninstalled are omitted.
 */
export function crashDisabledPlugins(
  switches?: Pick<DurableExtensionSwitches, "ownerOff" | "crashDisabled">,
  installedOwnerPlugins?: ReadonlySet<string>,
): AutoDisabledPlugin[] {
  const off = new Set(switches?.ownerOff ?? []);
  const records = switches?.crashDisabled;
  if (!records) return [];
  const disabled: AutoDisabledPlugin[] = [];
  for (const [name, record] of Object.entries(records)) {
    if (!off.has(name)) continue;
    if (installedOwnerPlugins && !installedOwnerPlugins.has(name)) continue;
    disabled.push({
      name,
      path: record.path ?? "",
      crashedAt: record.crashedAt,
      message: record.message,
      ...(record.extension ? { extension: record.extension } : {}),
    });
  }
  return disabled;
}

/**
 * Server-level warnings for `/server/info`: any owner plugin that stays off in `ownerOff` because
 * of a crash (persisted in `crashDisabled`), plus explicit `OPPI_SAFE_MODE` when active. When
 * `installedOwnerPlugins` is given, crash-disabled plugins that were uninstalled are omitted.
 */
export function serverPluginStatusWarnings(
  switches?: Pick<DurableExtensionSwitches, "ownerOff" | "crashDisabled">,
  installedOwnerPlugins?: ReadonlySet<string>,
): ServerStatusWarning[] {
  const warnings: ServerStatusWarning[] = [];
  for (const disabled of crashDisabledPlugins(switches, installedOwnerPlugins)) {
    warnings.push({
      kind: "plugin_disabled",
      plugin: disabled.name,
      at: disabled.crashedAt,
      message: pluginDisabledMessage(disabled),
    });
  }
  const safeMode = safeModeReason();
  if (safeMode !== undefined) {
    warnings.push({
      kind: "safe_mode",
      message: `Safe mode is on: ${safeMode}.`,
    });
  }
  return warnings;
}

/**
 * Installed owner plugins currently held off in `ownerOff` because they crashed the server. Only
 * runs `discoverInstalled` when at least one crash-disabled plugin is currently held off. When
 * `discoverInstalled` resolves to `undefined` (discovery failed), existing entries are kept.
 */
export async function activeCrashDisabledPlugins(
  switches: Pick<DurableExtensionSwitches, "ownerOff" | "crashDisabled"> | undefined,
  discoverInstalled: () => Promise<ReadonlySet<string> | undefined>,
): Promise<AutoDisabledPlugin[]> {
  if (crashDisabledPlugins(switches).length === 0) return [];
  return crashDisabledPlugins(switches, await discoverInstalled());
}

/**
 * Server-level warnings for `/server/info`, omitting crash-disabled plugins that have since been
 * uninstalled (discovery-only, run only when a crash-disabled plugin is held off). When
 * `discoverInstalled` resolves to `undefined` (discovery failed), existing warnings are kept.
 */
export async function activeServerPluginStatusWarnings(
  switches: Pick<DurableExtensionSwitches, "ownerOff" | "crashDisabled"> | undefined,
  discoverInstalled: () => Promise<ReadonlySet<string> | undefined>,
): Promise<ServerStatusWarning[]> {
  const installed =
    crashDisabledPlugins(switches).length > 0 ? await discoverInstalled() : undefined;
  return serverPluginStatusWarnings(switches, installed);
}

export interface CrashPluginStatusReader {
  /** Synchronous `/server/info` warnings — never runs discovery or npm. */
  warnings(): ServerStatusWarning[];
  /** Startup crash-note check; seeds the pre-catalog snapshot when a crash note exists. */
  isInstalledOwner(name: string, corePlugin: string): Promise<boolean>;
  /** Startup notice list: uses the catalog if loaded, else runs discovery once when needed. */
  autoDisabled(): Promise<AutoDisabledPlugin[]>;
}

/**
 * Tracks installed owner plugin names for crash-disabled status without blocking `/server/info`:
 * reads the plugin catalog's last discovery once loaded, falling back to a one-shot startup
 * discovery snapshot only before the catalog has opened.
 */
export function createCrashPluginStatusReader(options: {
  getSwitches: () => DurableExtensionSwitches | undefined;
  catalogOwners: () => ReadonlySet<string> | undefined | null;
  discoverOwners: () => Promise<ReadonlySet<string> | undefined>;
}): CrashPluginStatusReader {
  let startupOwners: ReadonlySet<string> | undefined;
  const discover = async (): Promise<ReadonlySet<string> | undefined> => {
    startupOwners = await options.discoverOwners();
    return startupOwners;
  };
  return {
    /** Synchronous `/server/info` warnings — never runs discovery or npm. */
    warnings(): ServerStatusWarning[] {
      const catalog = options.catalogOwners();
      return serverPluginStatusWarnings(
        options.getSwitches(),
        catalog === null ? startupOwners : catalog,
      );
    },
    /** Startup crash-note check; seeds the pre-catalog snapshot when a crash note exists. */
    async isInstalledOwner(name: string, corePlugin: string): Promise<boolean> {
      if (name === corePlugin) return false;
      return (await discover())?.has(name) ?? false;
    },
    /** Startup notice list: uses the catalog if loaded, else runs discovery once when needed. */
    autoDisabled(): Promise<AutoDisabledPlugin[]> {
      const switches = options.getSwitches();
      const catalog = options.catalogOwners();
      if (catalog !== null) return Promise.resolve(crashDisabledPlugins(switches, catalog));
      return activeCrashDisabledPlugins(switches, discover);
    },
  };
}

/**
 * Resolves `key` to a tracked `ownerOff` / `crashDisabled` plugin name (matching by plugin name,
 * or unambiguously by its recorded extension name), or undefined when nothing matches.
 */
export function findTrackedOwnerPluginOff(
  switches:
    Pick<DurableExtensionSwitches, "ownerOff" | "crashDisabled" | "pluginExtensions"> | undefined,
  key: string,
): string | undefined {
  const ownerOff = switches?.ownerOff ?? [];
  const crashDisabled = switches?.crashDisabled ?? {};
  const pluginExtensions = switches?.pluginExtensions ?? {};
  const tracked = new Set([...ownerOff, ...Object.keys(crashDisabled)]);
  if (tracked.has(key)) return key;
  const byExtension = [...tracked].filter(
    (name) => crashDisabled[name]?.extension === key || pluginExtensions[name] === key,
  );
  return byExtension.length === 1 ? byExtension[0] : undefined;
}

/**
 * Clears a persisted `ownerOff` / `crashDisabled` entry (matching by plugin name, or unambiguously
 * by its recorded extension name) along with its `pluginExtensions` and matching `disabled`
 * entries. Used when `oppi extensions enable <name>` targets a plugin whose files are gone.
 */
export function clearStaleOwnerPluginOff(
  storage: Pick<CrashNoteStorage, "mutateConfig"> & { getConfig(): ServerConfig },
  key: string,
): string | undefined {
  const switches = storage.getConfig().experimental?.durableExtensions;
  const crashDisabled = switches?.crashDisabled ?? {};
  const pluginExtensions = switches?.pluginExtensions ?? {};
  const pluginName = findTrackedOwnerPluginOff(switches, key);
  if (!pluginName) return undefined;

  const target = pluginName;
  const recordedExtension = crashDisabled[target]?.extension ?? pluginExtensions[target];
  storage.mutateConfig((latest) => {
    const experimental = latest.experimental ?? {};
    const current = experimental.durableExtensions ?? {};
    const nextSwitches = { ...current };
    if (nextSwitches.ownerOff?.includes(target)) {
      nextSwitches.ownerOff = nextSwitches.ownerOff.filter((other) => other !== target);
    }
    if (nextSwitches.disabled?.length) {
      const drop = new Set([target, ...(recordedExtension ? [recordedExtension] : [])]);
      const filtered = nextSwitches.disabled.filter((other) => !drop.has(other));
      if (filtered.length !== nextSwitches.disabled.length) nextSwitches.disabled = filtered;
    }
    if (nextSwitches.crashDisabled && target in nextSwitches.crashDisabled) {
      const remaining = { ...nextSwitches.crashDisabled };
      delete remaining[target];
      if (Object.keys(remaining).length > 0) nextSwitches.crashDisabled = remaining;
      else delete nextSwitches.crashDisabled;
    }
    if (nextSwitches.pluginExtensions && target in nextSwitches.pluginExtensions) {
      const remaining = { ...nextSwitches.pluginExtensions };
      delete remaining[target];
      if (Object.keys(remaining).length > 0) nextSwitches.pluginExtensions = remaining;
      else delete nextSwitches.pluginExtensions;
    }
    return {
      experimental: {
        ...experimental,
        durableExtensions: nextSwitches,
      },
    };
  });
  return target;
}

interface CrashNoteStorage {
  getDataDir(): string;
  mutateConfig(mutator: (latest: ServerConfig) => Partial<ServerConfig>): ServerConfig;
}

/**
 * Consumes the crash note from the previous run, if any. Notes that do not name an installed owner
 * plugin (such as a built-in or an unknown name) are ignored; valid notes turn the owner plugin
 * off in `experimental.durableExtensions.ownerOff`, persist the crash reason in `crashDisabled`,
 * and record its extension name (when different) before plugins load.
 */
export async function applyPluginCrashNote(
  storage: CrashNoteStorage,
  isOwnerPlugin: (name: string) => Promise<boolean>,
): Promise<AutoDisabledPlugin | undefined> {
  const note = takeCrashNote(storage.getDataDir());
  if (!note?.plugin) return undefined;
  const { name, path, extension } = note.plugin;
  if (!(await isOwnerPlugin(name))) {
    log.warn("server.crash_note_ignored", { plugin: name, path, crashedAt: note.at });
    return undefined;
  }
  storage.mutateConfig((latest) => {
    const experimental = latest.experimental ?? {};
    const switches = experimental.durableExtensions ?? {};
    const ownerOff = (switches.ownerOff ?? []).filter((other) => other !== name);
    const crashRecord: CrashDisabledPluginRecord = {
      crashedAt: note.at,
      message: note.message,
      ...(path ? { path } : {}),
      ...(extension ? { extension } : {}),
    };
    const crashDisabled = { ...(switches.crashDisabled ?? {}), [name]: crashRecord };
    const pluginExtensions =
      extension && extension !== name
        ? { ...(switches.pluginExtensions ?? {}), [name]: extension }
        : switches.pluginExtensions;
    return {
      experimental: {
        ...experimental,
        durableExtensions: {
          ...switches,
          ownerOff: [...ownerOff, name],
          crashDisabled,
          ...(pluginExtensions ? { pluginExtensions } : {}),
        },
      },
    };
  });
  log.warn("server.crashed_plugin_turned_off", {
    plugin: name,
    path,
    crashedAt: note.at,
    error: note.message,
  });
  return {
    name,
    path,
    crashedAt: note.at,
    message: note.message,
    ...(extension ? { extension } : {}),
  };
}

interface PluginDisablePushStorage {
  listDevices(): DeviceRecord[];
}

/**
 * Sends a sealed `plugin_disabled` push alert to every active paired device registered for it,
 * naming the plugin that crashed and how to turn it back on. Exception text stays in logs and
 * `/server/info` and is never included in the push body. Never rejects.
 */
export async function notifyPluginAutoDisabled(
  push: Pick<PushSender, "registrations" | "send">,
  storage: PluginDisablePushStorage,
  disabled: AutoDisabledPlugin,
): Promise<void> {
  const active = new Set(
    storage
      .listDevices()
      .filter((device) => device.revokedAt === undefined)
      .map((device) => device.id),
  );
  const registrations = push
    .registrations("plugin_disabled")
    .filter((entry) => active.has(entry.deviceId));
  if (registrations.length === 0) return;

  const subject = {
    event: "plugin_disabled" as const,
    plugin: disabled.name,
    title: "Plugin Disabled",
  };
  const body = fitPushBody(
    subject,
    `${disabled.name} crashed the server and was turned off. Fix it, then run oppi extensions enable ${disabled.name}.`,
    "",
  );
  const notification: PushNotification = { ...subject, body };

  await Promise.all(
    registrations.map((registration) =>
      push.send(registration, notification).catch((error: unknown) => {
        log.warn("push.plugin_disabled_failed", {
          plugin: disabled.name,
          device: registration.deviceId,
          error: safeErrorMessage(error),
        });
      }),
    ),
  );
}
