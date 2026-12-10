/**
 * Harness adapters for `rex_start`: session-only launch hooks keyed by the `harness.ts` id of
 * `command[0]` (only when the command is the program itself, never a shell wrapper).
 *
 * Each change an adapter makes (and any flag left alone) is named in `changes`, and `rex_start`
 * surfaces them alongside the provider the brief goes to.
 */
import { accessSync, constants, readFileSync, statSync } from "node:fs";
import { basename, delimiter, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { shellText } from "./command.js";
import { harnessOf } from "./harness.js";
import {
  agyTurnReader,
  claudeTurnReader,
  isUuid,
  piTranscriptPath,
  piTurnReader,
  type TranscriptReaderOptions,
  type TurnAnswerResult,
  type TurnReader,
} from "./transcript.js";

/** Allow-listed data written by `agy-statusline.mjs`. */
export type SidecarData = {
  conversationId: string;
  model?: string;
  contextUsedPercent?: number;
};

export type AdaptInput = {
  argv: readonly string[];
  cwd: string;
  /** The pane's 0700 folder in tmpdir. */
  dir: string;
  /** Path to `brief.md` inside `dir`, when `rex_start` was given a `brief`. */
  briefPath?: string;
  /** Optional model override passed to `rex_start`. */
  model?: string;
  /** When true, opt in to the harness's unattended/trust flags. */
  unattended?: boolean;
  /** Runtime executable for the statusLine helper; defaults to `stableRuntimePath()`. */
  runtime?: string;
  /** Override path to `agy-statusline.mjs` (for tests). */
  scriptPath?: string;
  /** Override preset session UUID (for deterministic unit tests). */
  sessionId?: string;
};

export type AdaptResult = {
  argv: string[];
  /** Session-shaping flags (`--model`, unattended/trust) added by `adapt`, without plumbing. */
  sessionFlags: string[];
  /** Human-readable descriptions of every change (and every flag left alone). */
  changes: string[];
  /** Path to `sidecar.json`, when this launch configured a sidecar. */
  sidecarPath?: string;
  /** Preset or lead-supplied conversation UUID, when known at launch. */
  conversationId?: string;
};

export type HarnessAdapter = {
  readonly id: string;
  /** Where the brief goes (named in the `rex_start` tool result). */
  readonly provider: string;
  adapt(input: AdaptInput): AdaptResult;
  /** Arguments to resume a prior conversation id, keeping launch flags that shape the session. */
  resume(conversationId: string, launchArgv: readonly string[], cwd?: string): string[];
  /** Read-only transcript reader for result + Turns; absent when the harness has none. */
  transcript?: (
    conversationId: string,
    cwd?: string,
    options?: TranscriptReaderOptions,
  ) => TurnReader;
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

/** Finds the first matching option flag in `argv` before `--` (supporting `--flag=...` for long flags). */
function findOption(
  argv: readonly string[],
  flags: readonly string[],
  takesValue = false,
): { flag: string; value?: string } | undefined {
  for (let i = 1; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === undefined || arg === "--") break;
    for (const flag of flags) {
      if (arg === flag) {
        const next = takesValue ? argv[i + 1] : undefined;
        return { flag, ...(next !== undefined ? { value: next } : {}) };
      }
      if (takesValue && flag.startsWith("--") && arg.startsWith(`${flag}=`)) {
        return { flag, value: arg.slice(flag.length + 1) };
      }
    }
  }
  return undefined;
}

/** True when `argv` contains any of `flags` before `--`. */
function hasOption(argv: readonly string[], flags: readonly string[], takesValue = false): boolean {
  return findOption(argv, flags, takesValue) !== undefined;
}

/** Inserts option tokens before `--` when present, else appends to `argv`. */
function insertOptions(argv: string[], tokens: readonly string[]): void {
  if (tokens.length === 0) return;
  const dash = argv.indexOf("--", 1);
  if (dash >= 0) argv.splice(dash, 0, ...tokens);
  else argv.push(...tokens);
}

/**
 * Appends a positional launch prompt after `--` (adding `--` unless already present) so trailing
 * options with optional or variadic values (`claude -r`, `--add-dir`, etc.) cannot swallow it.
 */
function appendPositionalPrompt(argv: string[], prompt: string): void {
  if (argv.indexOf("--", 1) >= 0) argv.push(prompt);
  else argv.push("--", prompt);
}

type FlagSpec = {
  readonly names: readonly string[];
  readonly hasValue: boolean;
};

/**
 * Extracts allow-listed session-shaping flags from `launchArgv` (before `--`), skipping known
 * value-taking non-kept flags so their values cannot be misread as flags.
 */
function extractKeptFlags(
  launchArgv: readonly string[],
  kept: readonly FlagSpec[],
  skipWithValue: readonly string[],
): string[] {
  const out: string[] = [];
  for (let i = 1; i < launchArgv.length; i += 1) {
    const arg = launchArgv[i];
    if (arg === undefined || arg === "--") break;

    if (skipWithValue.includes(arg)) {
      i += 1;
      continue;
    }

    let matched = false;
    for (const spec of kept) {
      for (const name of spec.names) {
        if (arg === name) {
          out.push(arg);
          if (spec.hasValue && i + 1 < launchArgv.length) {
            const next = launchArgv[i + 1];
            if (next !== undefined) out.push(next);
            i += 1;
          }
          matched = true;
          break;
        }
        if (spec.hasValue && name.startsWith("--") && arg.startsWith(`${name}=`)) {
          out.push(arg);
          matched = true;
          break;
        }
      }
      if (matched) break;
    }
  }
  return out;
}

function briefLine(briefPath: string): string {
  return `Read ${briefPath} and do it.`;
}

// ─── agy ────────────────────────────────────────────────────────────────────────────────────────

const AGY_KEPT_FLAGS: readonly FlagSpec[] = [
  { names: ["--model"], hasValue: true },
  { names: ["--effort"], hasValue: true },
  { names: ["--dangerously-skip-permissions"], hasValue: false },
  { names: ["--mode"], hasValue: true },
  { names: ["--agent"], hasValue: true },
  { names: ["--add-dir"], hasValue: true },
  { names: ["--sandbox"], hasValue: false },
];

const AGY_SKIP_WITH_VALUE = [
  "--settings",
  "-i",
  "--prompt-interactive",
  "-r",
  "--resume",
  "--conversation",
  "-p",
  "--print",
  "--prompt",
  "--log-file",
  "--json-schema",
  "--input-format",
  "--output-format",
  "--print-timeout",
  "--project",
];

const agyAdapter: HarnessAdapter = {
  id: "agy",
  provider: "Google",
  adapt({
    argv: inputArgv,
    cwd,
    dir,
    briefPath,
    model,
    unattended,
    runtime = stableRuntimePath(),
    scriptPath,
  }): AdaptResult {
    const argv = [...inputArgv];
    const sessionFlags: string[] = [];
    const changes: string[] = [];
    let sidecarPath: string | undefined;
    const existingResume = findOption(argv, ["-r", "--resume", "--conversation"], true);
    const conversationId = isUuid(existingResume?.value) ? existingResume.value : undefined;

    if (model !== undefined) {
      if (hasOption(argv, ["--model"], true)) {
        changes.push("Kept existing --model unchanged.");
      } else {
        insertOptions(argv, ["--model", model]);
        sessionFlags.push("--model", model);
        changes.push(`Added --model ${model}.`);
      }
    }

    if (unattended === true) {
      if (hasOption(argv, ["--dangerously-skip-permissions"])) {
        changes.push("Kept existing --dangerously-skip-permissions unchanged.");
      } else {
        insertOptions(argv, ["--dangerously-skip-permissions"]);
        sessionFlags.push("--dangerously-skip-permissions");
        changes.push("Added --dangerously-skip-permissions (unattended mode).");
      }
    }

    if (hasOption(argv, ["--settings"], true)) {
      changes.push(
        "Kept existing --settings unchanged (did not add statusLine sidecar or trustedWorkspaces).",
      );
    } else {
      sidecarPath = join(dir, "sidecar.json");
      const helper = scriptPath ?? AGY_STATUSLINE_SCRIPT;
      const skipPermissions = hasOption(argv, ["--dangerously-skip-permissions"]);
      const settings: Record<string, unknown> = {
        statusLine: {
          type: "command",
          command: `${doubleQuote(runtime)} ${doubleQuote(helper)} ${doubleQuote(sidecarPath)}`,
          stack_with_default: true,
        },
        ...(skipPermissions ? { trustedWorkspaces: [cwd] } : {}),
      };
      insertOptions(argv, ["--settings", JSON.stringify(settings)]);
      changes.push(
        skipPermissions
          ? `Added --settings with statusLine sidecar and trustedWorkspaces for ${cwd}.`
          : "Added --settings with statusLine sidecar.",
      );
    }

    if (briefPath !== undefined) {
      const existingPrompt = findOption(argv, ["-i", "--prompt-interactive"], true);
      if (existingPrompt) {
        changes.push(
          `Kept existing ${existingPrompt.flag} unchanged (did not add launch brief flag).`,
        );
      } else {
        const prompt = briefLine(briefPath);
        insertOptions(argv, ["-i", prompt]);
        changes.push(`Added launch prompt (-i "${prompt}").`);
      }
    }

    return {
      argv,
      sessionFlags,
      changes,
      ...(sidecarPath ? { sidecarPath } : {}),
      ...(conversationId ? { conversationId } : {}),
    };
  },
  resume(conversationId: string, launchArgv: readonly string[]): string[] {
    return [
      "-r",
      conversationId,
      ...extractKeptFlags(launchArgv, AGY_KEPT_FLAGS, AGY_SKIP_WITH_VALUE),
    ];
  },
  transcript(conversationId: string, _cwd?: string, options?: TranscriptReaderOptions): TurnReader {
    return agyTurnReader(conversationId, options);
  },
};

// ─── claude ─────────────────────────────────────────────────────────────────────────────────────

const CLAUDE_KEPT_FLAGS: readonly FlagSpec[] = [
  { names: ["--model"], hasValue: true },
  { names: ["--effort"], hasValue: true },
  { names: ["--dangerously-skip-permissions"], hasValue: false },
  { names: ["--allow-dangerously-skip-permissions"], hasValue: false },
  { names: ["--permission-mode"], hasValue: true },
  { names: ["--agent"], hasValue: true },
  { names: ["--add-dir"], hasValue: true },
  { names: ["--bare"], hasValue: false },
  { names: ["--restricted"], hasValue: false },
  { names: ["--safe-mode"], hasValue: false },
];

const CLAUDE_SKIP_WITH_VALUE = [
  "--session-id",
  "--resume",
  "-r",
  "--settings",
  "--system-prompt",
  "--append-system-prompt",
  "-n",
  "--name",
];

const claudeAdapter: HarnessAdapter = {
  id: "claude",
  provider: "Anthropic",
  adapt({ argv: inputArgv, briefPath, model, unattended, sessionId }): AdaptResult {
    const argv = [...inputArgv];
    const sessionFlags: string[] = [];
    const changes: string[] = [];
    let conversationId: string | undefined;

    const existingSessionId = findOption(argv, ["--session-id"], true);
    const existingResume = findOption(argv, ["--resume", "-r"], true);
    const existingContinue = findOption(argv, ["--continue", "-c"], false);
    if (existingSessionId) {
      changes.push("Kept existing --session-id unchanged.");
      if (isUuid(existingSessionId.value)) conversationId = existingSessionId.value;
    } else if (existingResume) {
      changes.push(`Kept existing ${existingResume.flag} unchanged (did not preset --session-id).`);
      if (isUuid(existingResume.value)) conversationId = existingResume.value;
    } else if (existingContinue) {
      changes.push(
        `Kept existing ${existingContinue.flag} unchanged (did not preset --session-id).`,
      );
    } else {
      const id = sessionId ?? globalThis.crypto.randomUUID();
      insertOptions(argv, ["--session-id", id]);
      conversationId = id;
      changes.push(`Added --session-id ${id}.`);
    }

    if (model !== undefined) {
      if (hasOption(argv, ["--model"], true)) {
        changes.push("Kept existing --model unchanged.");
      } else {
        insertOptions(argv, ["--model", model]);
        sessionFlags.push("--model", model);
        changes.push(`Added --model ${model}.`);
      }
    }

    if (unattended === true) {
      if (hasOption(argv, ["--dangerously-skip-permissions"])) {
        changes.push("Kept existing --dangerously-skip-permissions unchanged.");
      } else {
        insertOptions(argv, ["--dangerously-skip-permissions"]);
        sessionFlags.push("--dangerously-skip-permissions");
        changes.push("Added --dangerously-skip-permissions (unattended mode).");
      }
    }

    if (briefPath !== undefined) {
      const prompt = briefLine(briefPath);
      appendPositionalPrompt(argv, prompt);
      changes.push(`Added positional launch prompt ("${prompt}").`);
    }

    return { argv, sessionFlags, changes, ...(conversationId ? { conversationId } : {}) };
  },
  resume(conversationId: string, launchArgv: readonly string[]): string[] {
    return [
      "--resume",
      conversationId,
      ...extractKeptFlags(launchArgv, CLAUDE_KEPT_FLAGS, CLAUDE_SKIP_WITH_VALUE),
    ];
  },
  transcript(conversationId: string, cwd?: string, options?: TranscriptReaderOptions): TurnReader {
    return claudeTurnReader(conversationId, cwd, options);
  },
};

// ─── pi ─────────────────────────────────────────────────────────────────────────────────────────

const PI_KEPT_FLAGS: readonly FlagSpec[] = [
  { names: ["--model"], hasValue: true },
  { names: ["--provider"], hasValue: true },
  { names: ["--thinking"], hasValue: true },
  { names: ["--approve", "-a"], hasValue: false },
  { names: ["--no-approve", "-na"], hasValue: false },
  { names: ["--tools", "-t"], hasValue: true },
  { names: ["--exclude-tools", "-xt"], hasValue: true },
  { names: ["--no-tools", "-nt"], hasValue: false },
  { names: ["--no-builtin-tools", "-nbt"], hasValue: false },
  { names: ["--session-dir"], hasValue: true },
  { names: ["--agent-dir"], hasValue: true },
  { names: ["--offline"], hasValue: false },
];

const PI_SKIP_WITH_VALUE = [
  "--session-id",
  "--session",
  "--fork",
  "--system-prompt",
  "--append-system-prompt",
  "-n",
  "--name",
];

function piOptionsFromArgv(
  cwd: string | undefined,
  argv: readonly string[] | undefined,
  options: TranscriptReaderOptions = {},
): TranscriptReaderOptions {
  const sessionDirFlag = argv ? findOption(argv, ["--session-dir"], true)?.value : undefined;
  const agentDirFlag = argv ? findOption(argv, ["--agent-dir"], true)?.value : undefined;
  return {
    ...options,
    ...(sessionDirFlag && !options.piSessionDir ? { piSessionDir: sessionDirFlag } : {}),
    ...(agentDirFlag && !options.piAgentDir
      ? { piAgentDir: cwd ? resolve(cwd, agentDirFlag) : resolve(agentDirFlag) }
      : {}),
  };
}

const piAdapter: HarnessAdapter = {
  id: "pi",
  provider: "the model pi runs",
  adapt({ argv: inputArgv, cwd, briefPath, model, unattended, sessionId }): AdaptResult {
    const argv = [...inputArgv];
    const sessionFlags: string[] = [];
    const changes: string[] = [];
    let conversationId: string | undefined;

    const existingSessionId = findOption(argv, ["--session-id"], true);
    const existingSession = findOption(argv, ["--session"], true);
    const existingResume =
      findOption(argv, ["--fork", "--resume", "-r"], true) ??
      findOption(argv, ["--continue", "-c", "--no-session"], false);
    if (existingSessionId) {
      changes.push("Kept existing --session-id unchanged (did not preset --session).");
      if (isUuid(existingSessionId.value)) conversationId = existingSessionId.value;
    } else if (existingSession) {
      changes.push("Kept existing --session unchanged.");
      if (isUuid(existingSession.value)) conversationId = existingSession.value;
    } else if (existingResume) {
      changes.push(`Kept existing ${existingResume.flag} unchanged (did not preset --session).`);
    } else {
      const id = sessionId ?? globalThis.crypto.randomUUID();
      const sessionFile = piTranscriptPath(id, cwd, piOptionsFromArgv(cwd, argv));
      if (sessionFile) {
        insertOptions(argv, ["--session", sessionFile]);
        conversationId = id;
        changes.push(`Added --session ${sessionFile}.`);
      }
    }

    if (model !== undefined) {
      if (hasOption(argv, ["--model"], true)) {
        changes.push("Kept existing --model unchanged.");
      } else {
        insertOptions(argv, ["--model", model]);
        sessionFlags.push("--model", model);
        changes.push(`Added --model ${model}.`);
      }
    }

    if (unattended === true) {
      const existingApprove = findOption(argv, ["--approve", "-a"]);
      const existingNoApprove = findOption(argv, ["--no-approve", "-na"]);
      if (existingApprove) {
        changes.push(`Kept existing ${existingApprove.flag} unchanged.`);
      } else if (existingNoApprove) {
        changes.push(`Kept existing ${existingNoApprove.flag} unchanged (did not add --approve).`);
      } else {
        insertOptions(argv, ["--approve"]);
        sessionFlags.push("--approve");
        changes.push("Added --approve (trusts project-local files for this run).");
      }
    }

    if (briefPath !== undefined) {
      const prompt = briefLine(briefPath);
      appendPositionalPrompt(argv, prompt);
      changes.push(`Added positional launch prompt ("${prompt}").`);
    }

    return { argv, sessionFlags, changes, ...(conversationId ? { conversationId } : {}) };
  },
  resume(conversationId: string, launchArgv: readonly string[], cwd?: string): string[] {
    const leadSessionId = findOption(launchArgv, ["--session-id"], true);
    const leadSession = findOption(launchArgv, ["--session"], true);
    const leadValue = leadSessionId ? leadSessionId.value : leadSession?.value;
    const byId =
      leadValue !== undefined && leadValue.toLowerCase() === conversationId.toLowerCase();
    const target = byId
      ? conversationId
      : (piTranscriptPath(conversationId, cwd, piOptionsFromArgv(cwd, launchArgv)) ??
        conversationId);
    return [
      "--session",
      target,
      ...extractKeptFlags(launchArgv, PI_KEPT_FLAGS, PI_SKIP_WITH_VALUE),
    ];
  },
  transcript(conversationId: string, cwd?: string, options?: TranscriptReaderOptions): TurnReader {
    return piTurnReader(conversationId, cwd, piOptionsFromArgv(cwd, options?.launchArgv, options));
  },
};

// ─── Registry & helpers ─────────────────────────────────────────────────────────────────────────

/** Single adapter table keyed by the `harness.ts` id (`agy`, `claude`, `pi`). */
const ADAPTERS: Readonly<Record<string, HarnessAdapter>> = {
  agy: agyAdapter,
  claude: claudeAdapter,
  pi: piAdapter,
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
 * Builds the clean command persisted on the pane for Details and Resume: the lead's original
 * `command` plus the session-shaping flags (`--model`, `--dangerously-skip-permissions`,
 * `--approve`) returned explicitly by `adapt`, without adapter plumbing (`--settings`,
 * `--session-id`, or launch brief).
 */
export function sessionCommand(
  command: readonly string[],
  sessionFlags: readonly string[],
): string[] {
  const out = [...command];
  insertOptions(out, sessionFlags);
  return out;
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
  if (!adapter) return undefined;
  const run = shellText([program, ...adapter.resume(conversationId, command, cwd)]);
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

export type PaneTranscriptRef = {
  readonly command: readonly string[];
  readonly cwd?: string;
  readonly conversationId?: string;
  readonly sidecar?: string;
};

/** Counts turns currently in `pane`'s transcript (before a follow-up send) or undefined if none. */
export function currentTurnCount(pane: PaneTranscriptRef): number | undefined {
  const adapter = adapterFor(pane.command);
  const id = pane.conversationId ?? readSidecar(pane.sidecar)?.conversationId;
  if (!adapter?.transcript || !id || !isUuid(id)) return undefined;
  return adapter.transcript(id, pane.cwd, { launchArgv: pane.command }).read()?.turns.length ?? 0;
}

/**
 * Builds a lazy stat-caching transcript-end checker for `pane`, used while no OSC 7501 record has
 * arrived in this turn. Calls `onMatch` when a terminal answer is found (so `wait` can return it).
 */
export function makeTranscriptEndChecker(
  pane: PaneTranscriptRef,
  priorTurnCount: number | undefined,
  onMatch?: (answer: TurnAnswerResult) => void,
): ((since: number) => boolean) | undefined {
  const adapter = adapterFor(pane.command);
  if (!adapter?.transcript) return undefined;
  let readerId: string | undefined;
  let reader: TurnReader | undefined;
  return (since: number): boolean => {
    const id = pane.conversationId ?? readSidecar(pane.sidecar)?.conversationId;
    if (!id || !isUuid(id)) return false;
    if (readerId !== id || !reader) {
      readerId = id;
      reader = adapter.transcript?.(id, pane.cwd, { launchArgv: pane.command });
    }
    const found = reader?.pollTerminalAnswer(since, {
      ...(priorTurnCount !== undefined ? { priorTurnCount } : {}),
    });
    if (found) onMatch?.(found);
    return found !== undefined;
  };
}
