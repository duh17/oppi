/**
 * Which coding-agent harness runs in a pane, matched the way Rex matches its pane icons: by the
 * program's name and by its command path, so a harness installed as a `node` or Python script
 * (`pi`, `codex`, `copilot`) still resolves. Nothing here reads a screen or a title. The Apple
 * app's Rex screen keeps its own copy of this table (`RexHarness.swift`); change both together.
 */

/** A process as Rex describes it (`rex block call process`, `process_changed`). */
export type ProcessFacts = {
  name?: string;
  /** The executable, symlinks resolved. */
  path?: string;
  /** The path it was started through, before symlinks were resolved. */
  invoked_path?: string;
  argv0?: string;
  /** For an interpreter such as node or python, the script it runs, as the user named it. */
  script?: string;
};

/** What is known about a pane, newest evidence first. */
export type HarnessEvidence = {
  /** The foreground process, then its ancestors, as Rex last reported them. */
  processes?: readonly ProcessFacts[];
  /**
   * The program's own OSC 7501 `app`. Rex keeps a record after the program that set it exits, so
   * it counts only while no process facts are known.
   */
  app?: string;
  /** The command the plugin started; empty for the login shell. */
  command: readonly string[];
};

export type Harness = {
  /** Stable id, the OSC 7501 `app` vocabulary where one exists. */
  id: string;
  /** Program names: an executable, script or `app` with one of these basenames. */
  names: readonly string[];
  /** Fragments of a script or executable path that only this harness has. */
  paths?: readonly string[];
};

/** The harnesses this plugin knows, in the order they are tried. */
export const HARNESSES: readonly Harness[] = [
  { id: "claude", names: ["claude", "claude-code"], paths: ["/@anthropic-ai/claude-code/"] },
  { id: "pi", names: ["pi"], paths: ["/pi-coding-agent/"] },
  { id: "codex", names: ["codex"], paths: ["/@openai/codex/"] },
  { id: "agy", names: ["agy", "antigravity", "antigravity-cli"] },
  { id: "cursor-agent", names: ["cursor-agent"] },
  { id: "herdr", names: ["herdr"] },
  { id: "gemini", names: ["gemini"], paths: ["/@google/gemini-cli/"] },
  { id: "opencode", names: ["opencode", "open-code"], paths: ["/opencode-ai/"] },
  { id: "amp", names: ["amp", "amp-local"], paths: ["/@sourcegraph/amp/"] },
  { id: "droid", names: ["droid"] },
  { id: "aider", names: ["aider"] },
  { id: "goose", names: ["goose"] },
  { id: "copilot", names: ["copilot"], paths: ["/@github/copilot/", "/copilot/npm-loader.js"] },
  { id: "kimi", names: ["kimi", "kimi-code"] },
  { id: "qwen", names: ["qwen", "qwen-code"], paths: ["/@qwen-code/qwen-code/"] },
  { id: "crush", names: ["crush"], paths: ["/@charmland/crush/"] },
  { id: "grok", names: ["grok"] },
  { id: "vibe", names: ["vibe"], paths: ["/vibe/_bin/vibe-rs"] },
  { id: "kilo", names: ["kilo", "kilo-code", "kilocode"], paths: ["/@kilocode/cli/"] },
];

/** Login and interactive shells: their pane is a plain terminal. */
const SHELLS: ReadonlySet<string> = new Set([
  "sh",
  "bash",
  "zsh",
  "fish",
  "dash",
  "ksh",
  "tcsh",
  "csh",
  "nu",
  "login",
]);

/** A path's or name's last part, lowercased, without a login shell's `-`. */
function base(value: string): string {
  const last = value.slice(value.lastIndexOf("/") + 1).toLowerCase();
  return last.startsWith("-") ? last.slice(1) : last;
}

/** The harness a name (`claude`, `/opt/homebrew/bin/pi`) or a path fragment names. */
function byWord(word: string | undefined): Harness | undefined {
  if (!word) return undefined;
  const name = base(word);
  return HARNESSES.find(
    (harness) => harness.names.includes(name) || harness.paths?.some((path) => word.includes(path)),
  );
}

/** The harness one process is: its script first (a `node` or `python` runs one), then itself. */
function byProcess(process: ProcessFacts): Harness | undefined {
  return (
    byWord(process.script) ??
    byWord(process.invoked_path) ??
    byWord(process.path) ??
    byWord(process.argv0) ??
    byWord(process.name)
  );
}

function isShell(process: ProcessFacts | undefined): boolean {
  const name = process?.name ?? process?.argv0;
  return name !== undefined && SHELLS.has(base(name));
}

/**
 * What runs in a pane: a harness's id, `"shell"` for a plain shell, or undefined when it is
 * neither or nothing is known. The running process and the programs above it come first, then the
 * command the pane was started with. Only while Rex has reported no process does the program's own
 * `app` count, before that command.
 */
export function harnessOf(evidence: HarnessEvidence): string | undefined {
  const processes = evidence.processes ?? [];
  for (const process of processes) {
    const found = byProcess(process);
    if (found) return found.id;
  }
  const started = byWord(evidence.command[0]);
  if (processes.length > 0) {
    if (started) return started.id;
    return isShell(processes[0]) ? "shell" : undefined;
  }
  const claimed = byWord(evidence.app) ?? started;
  if (claimed) return claimed.id;
  const program = evidence.command[0];
  return program === undefined || SHELLS.has(base(program)) ? "shell" : undefined;
}
