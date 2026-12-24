/**
 * Pi's resource operations (`pi-resources.ts`), run where a wait cannot stop the server.
 *
 * A folder can hold anything where Pi expects a file, and Skill folders that lead back to
 * themselves. Code in a sandbox can also swap a file at any moment, so no check before Pi's read
 * holds until the read. The whole operation therefore runs in a child process, which is killed at
 * a time limit. A worker thread would not do: a thread that waits inside `open` cannot be ended,
 * and keeps the server from exiting.
 *
 * Starting the child takes a moment, so a folder that cannot surprise Pi is read in the server:
 * see `readsInServer`.
 */

import { fork, type ChildProcess } from "node:child_process";
import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import { homedir } from "node:os";
import { resolve as resolvePath } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

import { getAgentDir } from "@earendil-works/pi-coding-agent";

import { HttpStatusError } from "./shared/http-status-error.js";
import { BUN_FLAGS } from "./mcp-cli.js";
import type { PiResourceFolder } from "./pi-resource-folder.js";
import { piResourceOperations } from "./pi-resources.js";
import { projectTrustState, untrustedProjectSkippedResources } from "./project-trust.js";
import { endWithServer } from "./server-children.js";

type Operations = typeof piResourceOperations;
type Rest<K extends keyof Operations> =
  Parameters<Operations[K]> extends [string, ...infer R] ? R : never;

export type PiResourcesAnswer = { value?: unknown } | { status: number; message: string };

/** The child's first message: it has started, which can take seconds, and read nothing yet. */
export const CHILD_READY = "ready";

/** A request's whole time, with its wait for a child and that child's start: the app's is 15 s. */
const REQUEST_LIMIT_MS = 14_000;

/** For the operation alone, on a busy computer. */
const TIME_LIMIT_MS = 8_000;

/** Children that work at once. An ordinary operation takes milliseconds, so few requests wait. */
const MAX_WORKING = 4;

/** Long enough for someone looking through a workspace's Skills. */
const SPARE_MS = 60_000;

class PiResourcesProcessError extends HttpStatusError {}

/** Run `operation` for a folder in this process, or in a child when its files may make Pi wait. */
export function runPiResources<K extends keyof Operations>(
  folder: PiResourceFolder,
  operation: K,
  ...rest: Rest<K>
): ReturnType<Operations[K]> {
  const args = [folder.cwd, ...rest];
  const run = piResourceOperations[operation] as (...args: unknown[]) => Promise<unknown>;
  const result = readsInServer(folder) ? run(...args) : runInChild(operation, args);
  return result as ReturnType<Operations[K]>;
}

/**
 * A host folder in which Pi finds nothing of its own, so it reads only the user's files, or one
 * the person trusts to run code here. Looking whether files exist waits on no file's content, only
 * on a disk that does not answer. Nothing a sandbox can write stays as it was checked, and what a
 * sandbox writes inside a trusted folder is not what the person trusted.
 */
function readsInServer(folder: PiResourceFolder): boolean {
  if (folder.inSandbox) return false;
  if (untrustedProjectSkippedResources(folder.cwd).length === 0) return true;
  if (folder.holdsSandbox) return false;
  try {
    return projectTrustState(folder.cwd, getAgentDir(), folder.inheritedTrustCwd) === "trusted";
  } catch {
    // Pi's trust list cannot be read, so nothing in it says that the person trusts the folder.
    return false;
  }
}

/** A child that has answered, kept for the next operation: starting one is most of the time. */
let spare: { child: ChildProcess; environment: string; expiry: NodeJS.Timeout } | undefined;

/** The server's environment, with the one path in it that may follow the server's directory. */
function childEnvironment(): NodeJS.ProcessEnv {
  return { ...process.env, PI_CODING_AGENT_DIR: resolvePath(getAgentDir()) };
}

/** Starts in the home folder, as Pi's helper commands do: Bun and npm read settings from theirs. */
function startChild(env: NodeJS.ProcessEnv): ChildProcess {
  const { path, execArgv } = childProgram();
  const child = fork(path, [], {
    cwd: homedir(),
    env,
    execArgv: [...BUN_FLAGS, ...execArgv],
    stdio: ["ignore", "ignore", "ignore", "ipc"],
  });
  endWithServer(child);
  child.once("exit", () => {
    if (spare?.child === child) dropSpare();
  });
  return child;
}

function dropSpare(): ChildProcess | undefined {
  const child = spare?.child;
  clearTimeout(spare?.expiry);
  spare = undefined;
  child?.ref();
  child?.channel?.ref?.();
  return child;
}

function keepSpare(child: ChildProcess, environment: string): void {
  // The newer one: the older may have been started with an environment that has changed since.
  dropSpare()?.kill("SIGKILL");
  const expiry = setTimeout(() => dropSpare()?.kill("SIGKILL"), SPARE_MS);
  // Alone it does not keep the server from ending. Bun's channel has no `unref`, and needs none.
  expiry.unref();
  child.unref();
  child.channel?.unref?.();
  spare = { child, environment, expiry };
}

let working = 0;
const waiting: (() => void)[] = [];

/** Resolves when fewer than `MAX_WORKING` children work. Every call needs one `leave` after it. */
function enter(limitMs: number): Promise<void> {
  if (working < MAX_WORKING) {
    working += 1;
    return Promise.resolve();
  }
  return new Promise((resolve, reject) => {
    const admit = (): void => {
      clearTimeout(timer);
      resolve();
    };
    const timer = setTimeout(() => {
      waiting.splice(waiting.indexOf(admit), 1);
      reject(
        new PiResourcesProcessError(
          503,
          "The server is still reading the Pi files of other folders. Try again in a few seconds.",
        ),
      );
    }, limitMs);
    waiting.push(admit);
  });
}

function leave(): void {
  const next = waiting.shift();
  if (next) next();
  else working -= 1;
}

/** Each child has one operation at a time, so one that waits holds up no other. */
async function runInChild(operation: string, args: unknown[]): Promise<unknown> {
  const deadline = Date.now() + REQUEST_LIMIT_MS;
  await enter(REQUEST_LIMIT_MS);
  const env = childEnvironment();
  const environment = JSON.stringify(env);
  const ready = spare?.environment === environment ? dropSpare() : undefined;
  let child: ChildProcess;
  try {
    child = ready ?? startChild(env);
  } catch (error) {
    leave();
    throw error;
  }

  return new Promise<unknown>((resolve, reject) => {
    let timer = setTimeout(
      () =>
        fail(
          new PiResourcesProcessError(
            504,
            "The process that reads this folder's Pi files did not start in time. The computer may be busy.",
          ),
        ),
      deadline - Date.now(),
    );
    const settle = (finish: () => void): void => {
      clearTimeout(timer);
      child.off("message", onMessage).off("error", onError).off("exit", onExit);
      finish();
    };
    const fail = (error: Error, ended = child.pid === undefined): void =>
      settle(() => {
        // A failed `send` or `kill` may still report itself.
        child.on("error", () => {});
        child.kill("SIGKILL");
        // Its place is free when it has ended.
        if (ended) leave();
        else child.once("exit", leave);
        reject(error);
      });
    const begin = (): void => {
      clearTimeout(timer);
      timer = setTimeout(
        () =>
          fail(
            new PiResourcesProcessError(
              504,
              "Reading this folder's Pi files took too long. Check .pi and .agents/skills for folders that lead back to themselves.",
            ),
          ),
        Math.min(TIME_LIMIT_MS, deadline - Date.now()),
      );
      child.send([operation, args]);
    };
    const onMessage = (message: unknown): void => {
      if (message === CHILD_READY) {
        begin();
        return;
      }
      settle(() => {
        keepSpare(child, environment);
        leave();
        const answer = JSON.parse(message as string) as PiResourcesAnswer;
        if ("status" in answer) {
          reject(new PiResourcesProcessError(answer.status, answer.message));
        } else {
          resolve(answer.value);
        }
      });
    };
    const onError = (error: Error): void => fail(error);
    const onExit = (): void =>
      fail(
        new PiResourcesProcessError(
          500,
          "Reading this folder's Pi files ended without an answer. Check .pi and .agents/skills for large ignore files and folders that lead back to themselves.",
        ),
        true,
      );
    child.on("message", onMessage).on("error", onError).on("exit", onExit);
    if (ready) begin();
  });
}

function childProgram(): { path: string; execArgv: string[] } {
  const compiled = fileURLToPath(new URL("./pi-resources-child.js", import.meta.url));
  if (existsSync(compiled)) return { path: compiled, execArgv: [] };

  // From TypeScript source (tests, `npm run dev`): Bun runs it as it is, Node through tsx.
  const source = fileURLToPath(new URL("./pi-resources-child.ts", import.meta.url));
  if (process.versions.bun) return { path: source, execArgv: [] };
  const tsx = pathToFileURL(createRequire(import.meta.url).resolve("tsx")).href;
  return { path: source, execArgv: ["--import", tsx] };
}
