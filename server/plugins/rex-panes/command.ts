/**
 * What a pane's command runs, for its row: the program inside the wrappers an agent puts around
 * it (`bash -lc 'cd ~/repo && agy …'`, `sh -c`, `env`, `exec`), and the directory it runs in. It
 * reads the words `rex_start` was given and never runs them.
 */
import { homedir } from "node:os";
import { posix } from "node:path";

/** Shells whose `-c` script holds the real command. */
const SHELLS: ReadonlySet<string> = new Set(["sh", "bash", "zsh", "dash", "ksh", "fish"]);
/** Words that run the next word as the command. */
const PREFIXES: ReadonlySet<string> = new Set(["exec", "command", "nohup", "builtin"]);
/** Shell syntax a script may start with: the shell's own code, no single program to name. */
const SYNTAX: ReadonlySet<string> = new Set([
  "if",
  "for",
  "while",
  "until",
  "case",
  "select",
  "function",
  "time",
  "!",
  "{",
  "(",
  "[",
  "[[",
]);
/** Wrappers inside wrappers stop here. */
const MAX_DEPTH = 4;

/** A command's own program, its words, and the directory a `cd` before it moved to. */
export type Unwrapped = { argv: string[]; cwd?: string };

function base(word: string): string {
  return word.slice(word.lastIndexOf("/") + 1);
}

function assignment(word: string): boolean {
  return /^[A-Za-z_][A-Za-z0-9_]*=/.test(word);
}

/** Up to the `)` that closes the `$(` before `start`, kept as written. */
function substitution(script: string, start: number): number {
  let depth = 1;
  let at = start;
  while (at < script.length && depth > 0) {
    const char = script[at];
    if (char === "(") depth += 1;
    else if (char === ")") depth -= 1;
    at += 1;
  }
  return at;
}

/**
 * A shell script's simple commands, each its words with quotes removed. `&&`, `||`, `;`, `|`, `&`
 * and newlines separate commands; `$(…)` stays part of its word; a `#` word ends the script.
 */
export function commands(script: string): string[][] {
  const out: string[][] = [];
  let words: string[] = [];
  let word: string | undefined;
  const endWord = (): void => {
    if (word !== undefined) words.push(word);
    word = undefined;
  };
  const endCommand = (): void => {
    endWord();
    if (words.length > 0) out.push(words);
    words = [];
  };
  let at = 0;
  while (at < script.length) {
    const char = script[at] as string;
    if (char === " " || char === "\t") {
      endWord();
      at += 1;
    } else if (char === "\n" || char === ";" || char === "&" || char === "|") {
      endCommand();
      at += script[at + 1] === char ? 2 : 1;
    } else if (char === "#" && word === undefined) {
      break;
    } else if (char === "'") {
      const close = script.indexOf("'", at + 1);
      const end = close < 0 ? script.length : close;
      word = (word ?? "") + script.slice(at + 1, end);
      at = end + 1;
    } else if (char === '"') {
      word ??= "";
      at += 1;
      while (at < script.length && script[at] !== '"') {
        const next = script[at + 1];
        if (script[at] === "\\" && next !== undefined && '"\\$`'.includes(next)) {
          word += script[at + 1];
          at += 2;
        } else if (script.startsWith("$(", at)) {
          const end = substitution(script, at + 2);
          word += script.slice(at, end);
          at = end;
        } else {
          word += script[at];
          at += 1;
        }
      }
      at += 1;
    } else if (char === "\\") {
      word = (word ?? "") + (script[at + 1] ?? "");
      at += 2;
    } else if (script.startsWith("$(", at)) {
      const end = substitution(script, at + 2);
      word = (word ?? "") + script.slice(at, end);
      at = end;
    } else {
      word = (word ?? "") + char;
      at += 1;
    }
  }
  endCommand();
  return out;
}

/** `cd <dir>` from `cwd`: `~` and `$HOME` read as home, a relative dir joined to where it was. */
function changed(cwd: string | undefined, dir: string | undefined): string | undefined {
  if (dir === undefined || dir === "" || dir === "~") return "~";
  if (dir === "-") return cwd;
  const home = dir.replace(/^(\$HOME|\$\{HOME\})(?=\/|$)/, "~");
  if (home.startsWith("/") || home.startsWith("~/")) return posix.normalize(home);
  return cwd === undefined ? home : posix.join(cwd, home);
}

/** `words` without the `env`, `exec` and `NAME=value` in front of the program. */
function stripped(words: string[]): string[] {
  let at = 0;
  while (at < words.length) {
    const word = words[at] as string;
    if (assignment(word) || PREFIXES.has(word)) at += 1;
    else if (base(word) === "env") {
      at += 1;
      const option = (word: string | undefined): boolean =>
        word !== undefined && (word.startsWith("-") || assignment(word));
      while (option(words[at])) at += 1;
    } else break;
  }
  return words.slice(at);
}

/** The `-c` script a shell runs, when `argv` is a shell given one. */
function scriptOf(argv: string[]): string | undefined {
  if (!SHELLS.has(base(argv[0] ?? "").replace(/^-/, ""))) return undefined;
  for (let at = 1; at < argv.length; at += 1) {
    const word = argv[at] as string;
    if (!word.startsWith("-") || word === "-" || word === "--") return undefined;
    // `-c`, and flags folded with it: `-lc`, `-lic`.
    if (/^-[a-z]*c[a-z]*$/.test(word)) return argv[at + 1];
  }
  return undefined;
}

/**
 * The program `command` runs and the directory a `cd` in front of it moved to, from `cwd`. A shell
 * script that starts with its own syntax (`while …`), or holds only `cd`s, runs the shell.
 */
export function unwrap(command: readonly string[], cwd?: string): Unwrapped {
  let argv = stripped([...command]);
  let dir = cwd;
  for (let depth = 0; depth < MAX_DEPTH; depth += 1) {
    const script = scriptOf(argv);
    if (script === undefined) break;
    let inner: string[] | undefined;
    let moved = dir;
    for (const words of commands(script)) {
      const program = stripped(words);
      if (program[0] === "cd") moved = changed(moved, program[1]);
      else if (program.length > 0) {
        inner = program;
        break;
      }
    }
    if (!inner || SYNTAX.has(inner[0] as string)) break;
    argv = inner;
    dir = moved;
  }
  return { argv, ...(dir !== undefined ? { cwd: dir } : {}) };
}

/** `dir` with the home directory as `~`. */
export function tilde(dir: string, home = homedir()): string {
  if (home && (dir === home || dir.startsWith(`${home}/`))) return `~${dir.slice(home.length)}`;
  return dir;
}

/** The most of a directory a row's subtitle shows, and of a program's name. */
const DIR_CHARS = 40;
const PROGRAM_CHARS = 24;

/** `dir` cut to fit a subtitle: its root, then as many of its last parts as fit (`~/…/a/b`). */
export function shortDir(dir: string, max = DIR_CHARS): string {
  if (dir.length <= max) return dir;
  const parts = dir.split("/");
  const root = parts[0] === "~" ? "~/" : "/";
  let tail = parts.at(-1) ?? "";
  for (let at = parts.length - 2; at > 0; at -= 1) {
    const longer = `${parts[at]}/${tail}`;
    if (root.length + 2 + longer.length > max) break;
    tail = longer;
  }
  const shown = `${root}…/${tail}`;
  return shown.length <= max ? shown : `…${dir.slice(-(max - 1))}`;
}

/** A word cut to `max` characters, its end replaced by `…`. */
export function shortWord(word: string, max = PROGRAM_CHARS): string {
  return word.length <= max ? word : `${word.slice(0, max - 1)}…`;
}

/** `command` as a person would type it: each word quoted only when a shell needs it. */
export function shellText(command: readonly string[]): string {
  return command
    .map((word) => (/^[\w@%+=:,./~-]+$/.test(word) ? word : `'${word.replaceAll("'", `'\\''`)}'`))
    .join(" ");
}
