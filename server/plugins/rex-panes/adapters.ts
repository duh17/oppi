/**
 * Harness adapters for `rex_start`: session-only launch hooks keyed by the `harness.ts` id of
 * `command[0]` (only when the command is the program itself, never a shell wrapper).
 *
 * Each change an adapter makes is named in the tool result, and the final argv is saved on the
 * pane so the drawer's command detail shows exactly what ran.
 */
import { accessSync, constants, readFileSync, statSync } from "node:fs";
import { basename, delimiter, join } from "node:path";
import { fileURLToPath } from "node:url";

import { shellText } from "./command.js";
import { harnessOf } from "./harness.js";
import { isUuid } from "./transcript.js";

/** Allow-listed data written by `agy-statusline.mjs`. */
export type SidecarData = {
  conversationId: string;
  model?: string;
  contextUsedPercent?: number;
};

export type AdaptInput = {
  command: readonly string[];
  cwd: string;
  /** The pane's 0700 folder in tmpdir. */
  dir: string;
  /** Path to `brief.md` inside `dir`, when `rex_start` was given a `brief`. */
  briefPath?: string;
  /** Runtime executable for the statusLine helper; defaults to `stableRuntimePath()`. */
  runtime?: string;
  /** Override path to `agy-statusline.mjs` (for tests). */
  scriptPath?: string;
};

export type AdaptResult = {
  argv: string[];
  /** Human-readable descriptions of every change (or why something was left alone). */
  changes: string[];
  /** Path to `sidecar.json`, when this launch configured a sidecar. */
  sidecarPath?: string;
};

export type HarnessAdapter = {
  readonly id: string;
  /** Whether this adapter supports a launch `brief` file. */
  readonly hasLaunchPrompt: boolean;
  adapt(input: AdaptInput): AdaptResult;
  /** Arguments to resume a prior conversation id, when supported by this harness. */
  resume?(conversationId: string): string[];
};

/** Path to the shipped `agy-statusline.mjs` helper beside this module. */
export const AGY_STATUSLINE_SCRIPT = fileURLToPath(
  new URL("./agy-statusline.mjs", import.meta.url),
);

/**
 * Resolves the runtime executable name (e.g. `bun` or `node`) on `PATH` without following
 * symlinks, so a Homebrew symlink such as `/opt/homebrew/bin/bun` survives `brew upgrade bun`
 * instead of pinning a versioned Cellar path. Falls back to `execPath` when not found on `PATH`.
 */
export function stableRuntimePath(
  execPath = process.execPath,
  envPath = process.env.PATH ?? "",
): string {
  const name = basename(execPath);
  if (name) {
    for (const dir of envPath.split(delimiter)) {
      if (!dir) continue;
      const candidate = join(dir, name);
      try {
        accessSync(candidate, constants.X_OK);
        if (statSync(candidate).isFile()) return candidate;
      } catch {
        // Try next PATH directory.
      }
    }
  }
  return execPath;
}

/** Quote one argument for a POSIX shell command string using double quotes. */
function doubleQuote(value: string): string {
  return `"${value.replace(/[\\"$`]/g, "\\$&")}"`;
}

/** True when `argv` contains `flag` (or `flag=...` when `prefixMatch` is true) before `--`. */
function hasOption(argv: readonly string[], flag: string, prefixMatch = false): boolean {
  for (let i = 1; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--") break;
    if (arg === flag || (prefixMatch && arg?.startsWith(`${flag}=`))) return true;
  }
  return false;
}

const agyAdapter: HarnessAdapter = {
  id: "agy",
  hasLaunchPrompt: true,
  adapt({ command, cwd, dir, briefPath, runtime = stableRuntimePath(), scriptPath }): AdaptResult {
    const argv = [...command];
    const changes: string[] = [];
    let sidecarPath: string | undefined;

    if (hasOption(command, "--settings", true)) {
      changes.push(
        "Kept existing --settings unchanged (did not add statusLine sidecar or trustedWorkspaces).",
      );
    } else {
      sidecarPath = join(dir, "sidecar.json");
      const helper = scriptPath ?? AGY_STATUSLINE_SCRIPT;
      const skipPermissions = hasOption(command, "--dangerously-skip-permissions");
      const settings: Record<string, unknown> = {
        statusLine: {
          type: "command",
          command: `${doubleQuote(runtime)} ${doubleQuote(helper)} ${doubleQuote(sidecarPath)}`,
          stack_with_default: true,
        },
        ...(skipPermissions ? { trustedWorkspaces: [cwd] } : {}),
      };
      argv.push("--settings", JSON.stringify(settings));
      changes.push(
        skipPermissions
          ? `Added --settings with statusLine sidecar and trustedWorkspaces for ${cwd}.`
          : "Added --settings with statusLine sidecar.",
      );
    }

    if (briefPath !== undefined) {
      const prompt = `Read ${briefPath} and do it.`;
      argv.push("-i", prompt);
      changes.push(`Added launch prompt (-i "${prompt}").`);
    }

    return { argv, changes, ...(sidecarPath ? { sidecarPath } : {}) };
  },
  resume(conversationId: string): string[] {
    return ["-r", conversationId];
  },
};

const ADAPTERS: Readonly<Record<string, HarnessAdapter>> = {
  agy: agyAdapter,
};

/**
 * The adapter for `command`, looked up by the `harness.ts` id of `command[0]` directly.
 * Shell-wrapped commands (`bash -lc '… agy …'`) match `"shell"`, not an adapter.
 */
export function adapterFor(command: readonly string[]): HarnessAdapter | undefined {
  const first = command[0];
  if (!first) return undefined;
  const id = harnessOf({ command: [first] });
  return id ? ADAPTERS[id] : undefined;
}

/**
 * Shell-quoted command to resume `conversationId` for a pane started with `command` (in `cwd`
 * when known), or undefined when the harness has no resume adapter or `conversationId` is not
 * a valid UUID.
 */
export function resumeCommand(
  command: readonly string[],
  conversationId: string | undefined,
  cwd?: string,
): string | undefined {
  if (!conversationId || !isUuid(conversationId)) return undefined;
  const program = command[0];
  if (!program) return undefined;
  const adapter = adapterFor(command);
  if (!adapter?.resume) return undefined;
  const run = shellText([program, ...adapter.resume(conversationId)]);
  return cwd ? `cd ${shellText([cwd])} && ${run}` : run;
}

/**
 * Reads and validates a pane's sidecar JSON file. Returns undefined when missing, unreadable,
 * malformed, or carrying a non-UUID conversation id.
 */
export function readSidecar(path: string | undefined): SidecarData | undefined {
  if (!path) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    return undefined;
  }
  if (!parsed || typeof parsed !== "object") return undefined;
  const { conversationId, model, contextUsedPercent } = parsed as Record<string, unknown>;
  if (!isUuid(conversationId)) return undefined;
  const cleanModel = typeof model === "string" && model.trim() ? model.trim() : undefined;
  const cleanPct =
    typeof contextUsedPercent === "number" &&
    Number.isFinite(contextUsedPercent) &&
    contextUsedPercent >= 0 &&
    contextUsedPercent <= 100
      ? contextUsedPercent
      : undefined;
  return {
    conversationId,
    ...(cleanModel !== undefined ? { model: cleanModel } : {}),
    ...(cleanPct !== undefined ? { contextUsedPercent: cleanPct } : {}),
  };
}
