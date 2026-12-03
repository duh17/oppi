// swift-frontend commands from an xcodebuild log built with EMIT_FRONTEND_COMMAND_LINES=YES, the
// one-file variant hot-reload.ts recompiles, and the pure decisions of hot-reload.ts: which other
// sources make a reload stale, whether a recompiled object can stand in for the build's, and what
// `wait` answers from the event log.
export type FrontendCommand = { cwd: string; argv: string[] };

/** Splits one shell-quoted command line as xcodebuild prints it. */
export function shellWords(line: string): string[] {
  const words: string[] = [];
  let word = "";
  let inWord = false;
  let quote: "'" | '"' | undefined;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (quote) {
      if (c === quote) quote = undefined;
      else if (c === "\\" && quote === '"' && i + 1 < line.length) word += line[++i];
      else word += c;
    } else if (c === "'" || c === '"') {
      quote = c;
      inWord = true;
    } else if (c === "\\" && i + 1 < line.length) {
      word += line[++i];
      inWord = true;
    } else if (c === " " || c === "\t") {
      if (inWord) words.push(word);
      word = "";
      inWord = false;
    } else {
      word += c;
      inWord = true;
    }
  }
  if (inWord) words.push(word);
  return words;
}

/**
 * The frontend command of each Swift file compiled into `module`. A file only an extension
 * compiles has none: its code is not in the app, so a reload of it would replace nothing.
 */
export function frontendCommands(log: string, module = "Oppi"): Map<string, FrontendCommand> {
  const commands = new Map<string, FrontendCommand>();
  let cwd = "";
  for (const line of log.split("\n")) {
    const trimmed = line.trim();
    if (trimmed.startsWith("cd ")) {
      cwd = shellWords(trimmed)[1] ?? cwd;
      continue;
    }
    const at = trimmed.search(/\S*swift-frontend -frontend -c /);
    if (at < 0) continue;
    const argv = shellWords(trimmed.slice(at));
    if (argv[argv.indexOf("-module-name") + 1] !== module) continue;
    const command = { cwd, argv };
    for (let i = 0; i < argv.length; i++) {
      if (argv[i] === "-primary-file") commands.set(argv[i + 1], command);
    }
  }
  return commands;
}

/** The command map as JSON: each batch's command once, and each file's batch. */
export type CommandStore = { batches: FrontendCommand[]; files: Record<string, number> };

export function storeCommands(commands: ReadonlyMap<string, FrontendCommand>): CommandStore {
  const batches: FrontendCommand[] = [];
  const index = new Map<FrontendCommand, number>();
  const files: Record<string, number> = {};
  for (const [file, command] of commands) {
    let at = index.get(command);
    if (at === undefined) index.set(command, (at = batches.push(command) - 1));
    files[file] = at;
  }
  return { batches, files };
}

export function loadCommands(store: CommandStore): Map<string, FrontendCommand> {
  return new Map(Object.entries(store.files).map(([file, at]) => [file, store.batches[at]]));
}

// Options that name a per-primary output (or a file list of them) and their value count.
const OUTPUT_OPTIONS = new Set([
  "-o", "-supplementary-output-file-map", "-emit-dependencies-path", "-emit-reference-dependencies-path",
  "-serialize-diagnostics-path", "-emit-module-path", "-emit-module-doc-path", "-emit-module-source-info-path",
  "-emit-objc-header-path", "-emit-const-values-path", "-index-store-path", "-index-unit-output-path",
  "-output-filelist", "-emit-abi-descriptor-path", "-emit-api-descriptor-path", "-emit-module-summary-path",
  "-pch-output-dir",
]);
const DROPPED_FLAGS = new Set(["-index-system-modules", "-index-ignore-clang-modules", "-frontend-parseable-output"]);

/**
 * `command` with `file` as its only primary and one object output: the other primaries become
 * ordinary inputs (Xcode's `-filelist` already lists them), per-primary outputs go, and the
 * object goes to `object`.
 */
export function singleFileCommand(command: FrontendCommand, file: string, object: string): string[] {
  const argv = command.argv;
  const listed = argv.includes("-filelist");
  const out: string[] = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "-primary-file") {
      const input = argv[++i];
      if (input === file) out.push("-primary-file", input);
      else if (!listed) out.push(input);
    } else if (OUTPUT_OPTIONS.has(arg)) {
      i += 1;
    } else if (!DROPPED_FLAGS.has(arg)) {
      out.push(arg);
    }
  }
  out.push("-o", object);
  return out;
}

/**
 * Why the build's object for a file (modified at `objectMtimeMs`, undefined when missing) cannot
 * stand for the running app, whose image was modified at `appImageMtimeMs`; undefined when it can.
 * A failed or interrupted `build` can rewrite the object without relinking the app.
 */
export function buildObjectRefusal(objectMtimeMs: number | undefined, appImageMtimeMs: number): string | undefined {
  if (objectMtimeMs === undefined) return "the hot-reload build has no object for this file: rebuild and relaunch";
  if (objectMtimeMs > appImageMtimeMs) return "the build's object for this file is newer than the running app: rebuild and relaunch";
  return undefined;
}

/** The object the build compiled `file` into: the `-o` paired with its `-primary-file`. */
export function buildObject(command: FrontendCommand, file: string): string | undefined {
  const primaries: string[] = [];
  const objects: string[] = [];
  command.argv.forEach((arg, i) => {
    if (arg === "-primary-file") primaries.push(command.argv[i + 1]);
    else if (arg === "-o") objects.push(command.argv[i + 1]);
  });
  const at = primaries.indexOf(file);
  return at >= 0 && primaries.length === objects.length ? objects[at] : undefined;
}

type DefinedSymbol = { section: string; linkage: string; name: string };

// A defined symbol's line of `nm -m`: address, (segment,section), linkage, attributes, name.
const NM_DEFINED = /^[0-9a-f]{16} \(([^)]*)\) (non-external|weak private external|private external|weak external|external)(?: \[[^\]]*\])* (.+)$/;

function definedSymbols(nm: string): DefinedSymbol[] {
  const symbols: DefinedSymbol[] = [];
  for (const line of nm.split("\n")) {
    const match = NM_DEFINED.exec(line);
    if (match) symbols.push({ section: match[1], linkage: match[2], name: match[3] });
  }
  return symbols;
}

const isSwift = (name: string) => name.startsWith("_$s");

/**
 * Why the recompiled object (`nm -m` output `fresh`) cannot stand in for the one the running app
 * was built from (`built`), one reason each; empty when it can. Linkage in an object file is exact:
 * - the exported (`external`) names must stay the same, or other files keep calling what the
 *   build exported: a removed or renamed function, an added override or overload;
 * - a private or local type (`non-external` descriptor) the build had would get a second copy
 *   only the new code uses; imported C types (`$sSo`) are uniqued by the runtime;
 * - stored statics and globals keep the app's storage, so a changed initial value never shows.
 * `readable` turns mangled names into display names.
 */
export function hostObjectRefusals(
  built: string,
  fresh: string,
  readable: (names: string[]) => string[] = (names) => names,
): string[] {
  const before = definedSymbols(built);
  const after = definedSymbols(fresh);
  const exported = (symbols: DefinedSymbol[]) =>
    new Set(symbols.filter((s) => s.linkage === "external" || s.linkage === "weak external").map((s) => s.name));
  const localTypes = (symbols: DefinedSymbol[]) => new Set(symbols
    .filter((s) => s.linkage === "non-external" && isSwift(s.name) && !s.name.startsWith("_$sSo") && /M[np]$/.test(s.name))
    .map((s) => s.name));
  const oldApi = exported(before);
  const newApi = exported(after);
  const added = [...newApi].filter((name) => !oldApi.has(name));
  const removed = [...oldApi].filter((name) => !newApi.has(name));
  const oldTypes = localTypes(before);
  const duplicated = [...localTypes(after)].filter((name) => oldTypes.has(name));
  const statics = [...new Set(after
    .filter((s) => s.section !== "__TEXT,__text" && isSwift(s.name) && /vpZ?$/.test(s.name))
    .map((s) => s.name))];

  const mangled = [...added, ...removed, ...duplicated, ...statics];
  const display = mangled.length ? readable(mangled) : [];
  const names = new Map(mangled.map((name, i) => [name, display[i] ?? name]));
  const list = (symbols: string[]) => {
    if (!symbols.length) return "none";
    const shown = [...new Set(symbols.map((name) => names.get(name) ?? name))];
    return shown.length <= 4 ? shown.join("; ") : `${shown.slice(0, 4).join("; ")}; ${shown.length - 4} more`;
  };
  const reasons: string[] = [];
  if (added.length || removed.length) {
    reasons.push(`interface changed (added: ${list(added)}; removed: ${list(removed)}): make new declarations private, or rebuild and relaunch`);
  }
  if (duplicated.length) reasons.push(`private or local types would get a second copy (${list(duplicated)}): rebuild and relaunch`);
  if (statics.length) reasons.push(`static or global stored values keep the value they had at launch (${list(statics)}): rebuild and relaunch`);
  return reasons;
}

/** A source's content hash when `build` finished; `null` when it changed while the build ran. */
export type SourceRecord = Record<string, { mtimeMs: number; size: number; hash: string | null }>;

/**
 * The sources other than `file` the running app was not built from: each one whose content
 * (`currentHash`, undefined once deleted) differs from the build's record, unless it has since
 * reloaded cleanly at that content (`reloaded`).
 */
export function staleSources(
  record: SourceRecord,
  file: string,
  currentHash: (path: string) => string | undefined,
  reloaded: ReadonlyMap<string, string>,
): string[] {
  const stale: string[] = [];
  for (const [path, built] of Object.entries(record)) {
    if (path === file) continue;
    const hash = currentHash(path);
    if (hash !== undefined && (hash === built.hash || hash === reloaded.get(path))) continue;
    stale.push(path);
  }
  return stale;
}

export type ReloadEvent = {
  event: string;
  ok?: boolean;
  file?: string;
  sourceMtimeMs?: number;
  refused?: boolean;
  error?: string;
  reasons?: string[];
  errors?: { file: string; line: number; column: number; message: string }[];
  saveToScreenMs?: number;
  /** SwiftUI hosting views on screen the engine could not make reevaluate. */
  swiftUIMissed?: number;
  /** Structs, enums and protocols the file defines: the new code reaches its own copy of each. */
  duplicatedTypes?: string[];
};

export type WaitVerdict =
  | { kind: "pending" }
  | { kind: "reloaded"; message: string }
  | { kind: "failed"; lines: string[] };

const REBUILD = "rebuild and relaunch (hot-reload.ts build, then hot-reload.ts launch)";

/**
 * What `wait` answers for `file` saved at `mtimeMs`: the last compile failure or load of that
 * save or a later one decides. A load of an older save never counts. `display` shortens paths.
 */
export function waitVerdict(
  events: readonly ReloadEvent[],
  file: string,
  mtimeMs: number,
  display: (path: string) => string = (path) => path,
): WaitVerdict {
  let last: ReloadEvent | undefined;
  for (const event of events) {
    if (event.file !== file || !((event.sourceMtimeMs ?? -1) >= mtimeMs)) continue;
    if (event.event === "load" || (event.event === "compile" && event.ok === false)) last = event;
  }
  if (!last) return { kind: "pending" };
  const name = display(file);
  if (last.event === "load" && last.ok) {
    const missed = last.swiftUIMissed
      ? `; ${last.swiftUIMissed} SwiftUI views on screen show the new code only on their next change`
      : "";
    const types = last.duplicatedTypes ?? [];
    const duplicated = types.length
      ? `\nduplicated types (to the new code these are second types: as?, is and AnyHashable against the app's values and conformances can fail): ${types.slice(0, 6).join(", ")}${types.length > 6 ? `, ${types.length - 6} more` : ""}`
      : "";
    return { kind: "reloaded", message: `reloaded ${name} (save to screen ${last.saveToScreenMs ?? "?"} ms${missed})${duplicated}` };
  }
  if (last.event === "compile") {
    const lines = (last.errors ?? []).map((error) =>
      `${display(error.file)}:${error.line}:${error.column}: error: ${error.message}`,
    );
    if (last.refused) lines.push(`${name}: ${REBUILD}`);
    return { kind: "failed", lines: lines.length ? lines : [`${name}:1:1: error: compile failed`] };
  }
  if (last.refused) {
    const reasons = last.reasons?.length ? last.reasons : [last.error ?? "refused"];
    return {
      kind: "failed",
      lines: [...reasons.map((reason) => `${name}:1:1: error: reload refused: ${reason}`), `${name}: ${REBUILD}`],
    };
  }
  return { kind: "failed", lines: [`${name}:1:1: error: reload failed: ${last.error ?? "unknown error"}`] };
}

/** `wait`'s arguments: FILE and `--timeout SECONDS`, in either order. */
export function parseWaitArgs(args: readonly string[]): { file?: string; timeoutSeconds: number } {
  let file: string | undefined;
  let timeoutSeconds = 30;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--timeout") timeoutSeconds = Number(args[++i]);
    else if (!args[i].startsWith("--")) file ??= args[i];
  }
  return { file, timeoutSeconds };
}
