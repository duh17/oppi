/**
 * `~/.pi/agent/live-browser.json` (or under `PI_CODING_AGENT_DIR`), read at each use so an edit
 * applies to the next tool call. A missing or unreadable file, or a missing key, is the default.
 *
 * ```json
 * {
 *   "endpoints": ["http://127.0.0.1:9333"],
 *   "tools": ["mcp__chrome_devtools__*"],
 *   "commands": ["agent-browser"],
 *   "agentBrowser": true
 * }
 * ```
 */
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

export interface LiveBrowserConfig {
  /** Browsers to watch: `http://host:port` of a `--remote-debugging-port`, or a browser `ws://` URL. */
  readonly endpoints: readonly string[];
  /** Tool names whose calls are browser work, `*` matching any run of characters. */
  readonly tools: readonly string[];
  /** Programs whose run in a call's `command` argument (a shell call) is browser work. */
  readonly commands: readonly string[];
  /**
   * Whether a call that runs `agent-browser` also adds that agent-browser session's own browser
   * (`agent-browser get cdp-url`) and follows its session tab (`~/.agent-browser/<session>.target`).
   * A path names the agent-browser to ask.
   */
  readonly agentBrowser: boolean | string;
}

export const DEFAULT_CONFIG: LiveBrowserConfig = {
  endpoints: ["http://127.0.0.1:9333"],
  tools: ["mcp__chrome_devtools__*"],
  commands: ["agent-browser"],
  agentBrowser: true,
};

/** Pi's agent directory: `PI_CODING_AGENT_DIR`, else `~/.pi/agent`. */
export function agentDir(env: NodeJS.ProcessEnv = process.env): string {
  const dir = env.PI_CODING_AGENT_DIR;
  if (!dir) return join(homedir(), ".pi", "agent");
  return dir === "~" || dir.startsWith("~/") ? join(homedir(), dir.slice(2)) : dir;
}

function strings(value: unknown, fallback: readonly string[]): readonly string[] {
  return Array.isArray(value) && value.every((item) => typeof item === "string")
    ? value.map((item: string) => item.trim()).filter(Boolean)
    : fallback;
}

export function readConfig(dir: string = agentDir()): LiveBrowserConfig {
  let parsed: Record<string, unknown>;
  try {
    const value: unknown = JSON.parse(readFileSync(join(dir, "live-browser.json"), "utf8"));
    if (!value || typeof value !== "object" || Array.isArray(value)) return DEFAULT_CONFIG;
    parsed = value as Record<string, unknown>;
  } catch {
    return DEFAULT_CONFIG;
  }
  const agentBrowser = parsed.agentBrowser;
  return {
    endpoints: strings(parsed.endpoints, DEFAULT_CONFIG.endpoints),
    tools: strings(parsed.tools, DEFAULT_CONFIG.tools),
    commands: strings(parsed.commands, DEFAULT_CONFIG.commands),
    agentBrowser:
      typeof agentBrowser === "boolean" || (typeof agentBrowser === "string" && agentBrowser)
        ? agentBrowser
        : DEFAULT_CONFIG.agentBrowser,
  };
}

function escape(text: string): string {
  return text.replace(/[.+?^${}()|[\]\\]/g, "\\$&");
}

/** Whether tool `name` matches `pattern`, whose `*` matches any run of characters. */
export function toolMatches(pattern: string, name: string): boolean {
  return new RegExp(`^${pattern.split("*").map(escape).join(".*")}$`).test(name);
}

/**
 * Where `program` runs in a shell `command`: the text after each place it starts a command word
 * (at the start, after a separator, a `(`, a backquote, or a path's `/`). Empty when it never runs.
 */
function runsOf(program: string, command: string): string[] {
  const pattern = new RegExp(`(?:^|[\\s;&|(\`/])${escape(program)}(?=$|[\\s;&|)\`])`, "g");
  const runs: string[] = [];
  for (const match of command.matchAll(pattern)) {
    const rest = command.slice(match.index + match[0].length);
    runs.push(rest.split(/[;&|\n]/, 1)[0] ?? "");
  }
  return runs;
}

/** What a call that is browser work tells about it. */
export interface BrowserCall {
  /** The agent-browser sessions it runs, when it runs agent-browser. */
  readonly agentBrowserSessions: readonly string[];
}

/**
 * Whether a call is browser work by `config`: its tool name matches `tools`, or its `command`
 * argument runs one of `commands`. Undefined for any other call.
 */
export function browserCall(
  config: LiveBrowserConfig,
  call: { readonly name: string; readonly arguments?: unknown },
  env: NodeJS.ProcessEnv = process.env,
): BrowserCall | undefined {
  const args = call.arguments as { command?: unknown } | undefined;
  const command = typeof args?.command === "string" ? args.command : undefined;
  const byName = config.tools.some((pattern) => toolMatches(pattern, call.name));
  const runs = command ? config.commands.flatMap((program) => runsOf(program, command)) : [];
  if (!byName && runs.length === 0) return undefined;
  const agentBrowser = command ? runsOf("agent-browser", command) : [];
  const fallback = sessionAssignment(command ?? "") ?? env.AGENT_BROWSER_SESSION ?? "default";
  return {
    agentBrowserSessions: [...new Set(agentBrowser.map((rest) => sessionFlag(rest) ?? fallback))],
  };
}

/** `--session <name>` or `--session=<name>` among an agent-browser run's arguments. */
function sessionFlag(rest: string): string | undefined {
  return /(?:^|\s)--session(?:=|\s+)([\p{L}\p{N}_-]+)/u.exec(rest)?.[1];
}

/** `AGENT_BROWSER_SESSION=<name>` set in the command. */
function sessionAssignment(command: string): string | undefined {
  return /(?:^|[\s;&|])(?:export\s+)?AGENT_BROWSER_SESSION=["']?([\p{L}\p{N}_-]+)/u.exec(
    command,
  )?.[1];
}
