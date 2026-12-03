/**
 * The `rex` command-line tool, as this plugin runs it: found on PATH or in Rex.app, given its
 * arguments as a list (no shell reads them), and its JSON and "not found" exits read.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { accessSync, constants } from "node:fs";
import { delimiter, join } from "node:path";

/** Where Rex.app keeps its command-line tool, for a Mac without `rex` on PATH. */
const BUNDLED_REX = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex";
/** Rex's own limit on each request, and ours on the whole command a little after it. */
const REX_TIMEOUT_S = 5;
/** The most of a command's output kept: its last bytes. A capture prints the whole scrollback. */
const KEPT_BYTES = 1 << 20;
/** Rex's exit code when a session, window or block it was asked for does not exist. */
const NOT_FOUND = 3;

function executable(path: string): boolean {
  try {
    accessSync(path, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/** `rex` on PATH, else the one in Rex.app. */
function rexCommand(): string {
  for (const dir of (process.env.PATH ?? "").split(delimiter)) {
    if (dir && executable(join(dir, "rex"))) return join(dir, "rex");
  }
  if (executable(BUNDLED_REX)) return BUNDLED_REX;
  throw new Error(
    "Rex is not installed: there is no `rex` on PATH and no Rex.app in /Applications.",
  );
}

/** `cut`: stdout was longer than this plugin keeps, and is its end. */
export type RexResult = { code: number; stdout: string; stderr: string; cut: boolean };

/**
 * Runs `rex` with `args` as a list, never through a shell. `autostart` lets Rex start its local
 * server; reads leave it off, so drawing the drawer never starts one.
 */
export function rex(args: string[], options: { autostart?: boolean } = {}): Promise<RexResult> {
  const command = rexCommand();
  const global = [`--autostart=${options.autostart ?? false}`, "--timeout", `${REX_TIMEOUT_S}s`];
  return new Promise((resolve, reject) => {
    const child = spawn(command, [...global, ...args], { stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    let cut = false;
    child.stdout.setEncoding("utf8").on("data", (chunk: string) => {
      stdout += chunk;
      if (stdout.length > KEPT_BYTES) {
        stdout = stdout.slice(-KEPT_BYTES);
        cut = true;
      }
    });
    child.stderr.setEncoding("utf8").on("data", (chunk: string) => {
      stderr = (stderr + chunk).slice(-4096);
    });
    const timer = setTimeout(() => child.kill(), (REX_TIMEOUT_S + 5) * 1000);
    child.once("error", (error) => {
      clearTimeout(timer);
      reject(error);
    });
    child.once("close", (code) => {
      clearTimeout(timer);
      resolve({ code: code ?? -1, stdout, stderr: stderr.trim(), cut });
    });
  });
}

/**
 * Runs its arguments as a command and kills it when its stdin closes: when this process ends its
 * pipe, or dies, even by SIGKILL. `rex events` has no such option of its own, and would otherwise
 * live on until its session's next event hit the closed stdout. The arguments stay a list (`"$@"`);
 * `3<&0` keeps the pipe, as a background job's stdin is /dev/null; the watcher writes nowhere, so
 * it never holds the output open.
 */
const KILLED_ON_EOF =
  'exec 3<&0; "$@" 3<&- & p=$!; (read _ <&3; kill $p 2>/dev/null) >/dev/null 2>&1 & exec 3<&-; wait $p';

/**
 * A long-lived `rex events -s <session> --json`: one JSON event per stdout line. It never starts
 * Rex's server, and Rex's `--timeout` limits only its connecting. Ending its stdin ends it.
 */
export function rexEvents(session: string): ChildProcess {
  const args = ["--autostart=false", "--timeout", `${REX_TIMEOUT_S}s`, "events", "-s", session];
  return spawn("/bin/sh", ["-c", KILLED_ON_EOF, "sh", rexCommand(), ...args, "--json"], {
    stdio: ["pipe", "pipe", "pipe"],
  });
}

/** Rex no longer has the session or block a command named. */
export function gone(result: RexResult): boolean {
  return result.code === NOT_FOUND && /not found/i.test(result.stderr);
}

export function failure(what: string, result: RexResult): Error {
  return new Error(`${what} failed: ${result.stderr || `rex exited with ${result.code}`}`);
}

export function parsed<T>(what: string, result: RexResult): T {
  if (result.code !== 0) throw failure(what, result);
  return JSON.parse(result.stdout) as T;
}

/**
 * A label Rex reads as a word: one line, short, and never starting with `-`, which its command
 * line would take for an option.
 */
export function label(text: string, fallback: string): string {
  const cleaned = text
    .replace(/[\p{Cc}\s]+/gu, " ")
    .replace(/^[\s-]+/, "")
    .trim()
    .slice(0, 60);
  return cleaned || fallback;
}
