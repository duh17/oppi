/**
 * Where an agent-browser session's browser and tab are, read without starting anything:
 * - its tab: `<socket dir>/<session>.target`, `{ "targetId": … }`, the tab the session is bound
 *   (or pinned) to, in the Chrome it attached to over CDP or in its own Chromium;
 * - its browser: `agent-browser --session <s> get cdp-url`, the browser's CDP WebSocket URL,
 *   asked only while the session's daemon runs (`<session>.pid` names a live process), since
 *   `get cdp-url` never launches a browser but would start a daemon.
 * The socket dir is `AGENT_BROWSER_SOCKET_DIR`, else `~/.agent-browser`.
 */
import { execFile } from "node:child_process";
import { accessSync, constants, readFileSync } from "node:fs";
import { homedir } from "node:os";
import { delimiter, join } from "node:path";

export interface AgentBrowserSession {
  /** The CDP URL of the session's browser; undefined while its daemon is not running. */
  endpoint(session: string): Promise<string | undefined>;
  /** The target id of the session's tab, if it has one. */
  tab(session: string): string | undefined;
}

function socketDir(env: NodeJS.ProcessEnv): string {
  return env.AGENT_BROWSER_SOCKET_DIR || join(homedir(), ".agent-browser");
}

/** `agent-browser` on the PATH, in `~/.local/bin`, or in Homebrew's folders. */
export function findAgentBrowser(env: NodeJS.ProcessEnv = process.env): string | undefined {
  const dirs = [
    ...(env.PATH ?? "").split(delimiter),
    join(homedir(), ".local", "bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
  ];
  for (const dir of dirs.filter(Boolean)) {
    const path = join(dir, "agent-browser");
    try {
      accessSync(path, constants.X_OK);
      return path;
    } catch {
      // next
    }
  }
  return undefined;
}

function daemonRuns(dir: string, session: string): boolean {
  try {
    const pid = Number(readFileSync(join(dir, `${session}.pid`), "utf8").trim());
    if (!Number.isInteger(pid) || pid <= 0) return false;
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

export function agentBrowserSession(
  binary: string | undefined,
  env: NodeJS.ProcessEnv = process.env,
): AgentBrowserSession {
  const dir = socketDir(env);
  return {
    tab(session) {
      try {
        const value = JSON.parse(readFileSync(join(dir, `${session}.target`), "utf8")) as {
          targetId?: unknown;
        };
        return typeof value.targetId === "string" ? value.targetId : undefined;
      } catch {
        return undefined;
      }
    },
    endpoint(session) {
      if (!binary || !daemonRuns(dir, session)) return Promise.resolve(undefined);
      return new Promise((resolve) => {
        execFile(
          binary,
          ["--session", session, "get", "cdp-url"],
          { timeout: 5_000, env },
          (error, stdout) => {
            const url = stdout.trim().split("\n").at(-1)?.trim();
            resolve(!error && url && /^wss?:\/\//.test(url) ? url : undefined);
          },
        );
      });
    },
  };
}
