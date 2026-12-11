/**
 * Which plugin an uncaught error came from, and the note `oppi serve` leaves for its next start so a
 * plugin that crashed the server is not loaded again (`takeCrashNote`). Plugins run in the server
 * process, so this names a crash after the fact; it does not contain one.
 */
import { readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { fileURLToPath } from "node:url";
import { isPathWithinRoot } from "./path-utils.js";

/** Where a plugin's code was imported from. */
export interface PluginLocation {
  readonly name: string;
  readonly source: "built-in" | "owner";
  /** The plugin's folder; for a single-file plugin, the folder that holds its file. */
  readonly dir: string;
  /** Its `server.ts`, or the single file itself (`<name>.server.ts`). */
  readonly facet?: string;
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

/**
 * Seconds after start within which a crash no plugin frame explains starts the next run in safe
 * mode: a crash that early, on every start, is a crash loop the owner cannot otherwise get out of.
 */
export const EARLY_CRASH_SECONDS = 60;

/** What a crashed run leaves for the next start. */
export interface CrashNote {
  readonly at: string;
  readonly message: string;
  /** The owner plugin whose code threw: the next start turns it off. */
  readonly plugin?: { readonly name: string; readonly path: string };
  /** No plugin frame, within `EARLY_CRASH_SECONDS` of start: the next start loads no owner plugin. */
  readonly safeMode?: true;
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
        ? { name: note.plugin.name, path: note.plugin.path }
        : undefined;
    return {
      at: note.at,
      message: note.message,
      ...(plugin ? { plugin } : {}),
      ...(note.safeMode === true ? { safeMode: true as const } : {}),
    };
  } catch {
    return undefined;
  }
}

let safeMode: string | undefined;

/**
 * Why this run loads no owner plugin, or undefined: `OPPI_SAFE_MODE=1`, or a crash note that asked
 * for safe mode (`startInSafeMode`). Read by the plugin catalog at each load and reload.
 */
export function safeModeReason(): string | undefined {
  if (safeMode !== undefined) return safeMode;
  const env = process.env.OPPI_SAFE_MODE;
  if (env !== undefined && env !== "" && env !== "0")
    return "the server runs in safe mode (OPPI_SAFE_MODE), so owner plugins are not loaded";
  return undefined;
}

/** Load no owner plugin for the rest of this process, for `reason`. */
export function startInSafeMode(reason: string): void {
  safeMode = reason;
}
