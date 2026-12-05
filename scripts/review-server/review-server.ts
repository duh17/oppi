#!/usr/bin/env bun
/**
 * A second, isolated Oppi server for review and demos: its own data dir, Pi agent dir, HOME,
 * workspaces, port and logs, all under one root. Nothing is shared with the owner's own server:
 * no LaunchAgent or systemd user service, no ~/.config/oppi, no ~/.pi/agent. dev/review-server.md
 * documents the guarantees and the leaks that stay.
 *
 *   review-server.ts start|run|stop|status|reset|pair|env|oppi [--root <dir>] [options] [-- <args>]
 *
 * Root layout (HOME is <root>/home, so every Oppi and Pi path that defaults to the home directory
 * lands inside the root, not only the ones that read OPPI_DATA_DIR or PI_CODING_AGENT_DIR):
 *   review.json            seeds, auth-from-env specs, seededAt; marks the directory as a review root
 *   server.pid             the running server's pid
 *   logs/server.log        server stdout and stderr
 *   bin/oppi               launcher for this instance's CLI (also first on its sessions' PATH)
 *   home/.config/oppi      OPPI_DATA_DIR
 *   home/.pi/agent         PI_CODING_AGENT_DIR (sessions/ is OPPI_LOCAL_SESSIONS_ROOT)
 *   home/workspaces        where seeds create workspaces
 */
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { accessSync, chmodSync, closeSync, constants, existsSync, mkdirSync, openSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createConnection } from "node:net";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";

const DEFAULT_PORT = 7750;
const DEFAULT_SERVER = resolve(import.meta.dir, "../../server/dist/src/cli.js");
const HEALTH_TIMEOUT_MS = 60_000;
const STOP_TIMEOUT_MS = 30_000;
/** Parent variables a server needs to run; everything else (provider keys, OPPI_*, PI_*, SSH_AUTH_SOCK, XDG_*) stays out. */
const PASSED_ENV = ["PATH", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "TMPDIR", "TZ", "USER", "LOGNAME", "SHELL"];

type Command = "start" | "run" | "stop" | "status" | "reset" | "pair" | "env" | "oppi";
type Options = {
  root: string;
  port?: number;
  host?: string;
  seeds: string[];
  authFromEnv: string[];
  server: string;
  node: string;
  noStart: boolean;
  passthrough: string[];
};
type ReviewState = { seeds: string[]; authFromEnv: string[]; seededAt?: string };
type Paths = ReturnType<typeof pathsFor>;

const USAGE = `Usage: review-server.ts <command> [--root <dir>] [options] [-- <oppi args>]

Commands:
  start     Prepare the root, start the server in the background, run seeds on a fresh root
  run       Same, in the foreground (for systemd); stops the server on SIGTERM/SIGINT
  stop      Stop this root's server
  status    Show pid, port, health and paths; exit 1 when not healthy
  reset     Stop, delete the root, re-create it, start and re-seed (--no-start: only re-create)
  pair      oppi pair against this instance (e.g. pair -- "Reviewer" --ttl 1h --json)
  env       Print the exports that point oppi and Pi at this instance
  oppi      Run this instance's oppi CLI (e.g. oppi -- extensions list)

Options (flag, then environment, then default):
  --root <dir>              OPPI_REVIEW_ROOT, default ~/.local/share/oppi-review
  --port <n>                OPPI_REVIEW_PORT, default ${DEFAULT_PORT} (fresh root, or changes it)
  --host <addr>             OPPI_REVIEW_HOST, default 127.0.0.1; 0.0.0.0 serves the network
  --seed <path>             OPPI_REVIEW_SEEDS (comma-separated); repeatable; kept in review.json
  --auth-from-env <p>=<VAR> OPPI_REVIEW_AUTH_FROM_ENV (comma-separated); writes provider p's API key
                            from $VAR into the instance's auth.json (0600); kept in review.json
  --server <cli.js>         OPPI_REVIEW_SERVER, default this checkout's server/dist/src/cli.js
  OPPI_REVIEW_NODE          node binary, default the first node on PATH`;

function fail(message: string): never {
  console.error(`review-server: ${message}`);
  process.exit(1);
}

function listFromEnv(name: string): string[] {
  return (process.env[name] ?? "").split(",").map((entry) => entry.trim()).filter(Boolean);
}

function parseArgs(argv: string[]): { command: Command; options: Options } {
  const [command, ...rest] = argv;
  const commands: Command[] = ["start", "run", "stop", "status", "reset", "pair", "env", "oppi"];
  if (!command || !commands.includes(command as Command)) {
    console.error(USAGE);
    process.exit(command === "help" || command === "--help" ? 0 : 1);
  }
  const lifecycle = command === "start" || command === "run" || command === "reset";
  const options: Options = {
    root: process.env.OPPI_REVIEW_ROOT || join(homedir(), ".local", "share", "oppi-review"),
    port: process.env.OPPI_REVIEW_PORT ? Number(process.env.OPPI_REVIEW_PORT) : undefined,
    host: process.env.OPPI_REVIEW_HOST || undefined,
    seeds: listFromEnv("OPPI_REVIEW_SEEDS"),
    authFromEnv: listFromEnv("OPPI_REVIEW_AUTH_FROM_ENV"),
    server: process.env.OPPI_REVIEW_SERVER || DEFAULT_SERVER,
    node: process.env.OPPI_REVIEW_NODE || Bun.which("node") || "",
    noStart: false,
    passthrough: [],
  };
  for (let index = 0; index < rest.length; index++) {
    const arg = rest[index]!;
    if (arg === "--") {
      options.passthrough.push(...rest.slice(index + 1));
      break;
    }
    const value = () => rest[++index] ?? fail(`${arg} needs a value`);
    if (arg === "--root") options.root = value();
    else if (arg === "--server") options.server = value();
    else if (lifecycle && arg === "--port") options.port = Number(value());
    else if (lifecycle && arg === "--host") options.host = value();
    else if (lifecycle && arg === "--seed") options.seeds.push(value());
    else if (lifecycle && arg === "--auth-from-env") options.authFromEnv.push(value());
    else if (command === "reset" && arg === "--no-start") options.noStart = true;
    else if (command === "pair" || command === "oppi") options.passthrough.push(arg);
    else fail(`unknown option for ${command}: ${arg}`);
  }
  if (options.port !== undefined && !(Number.isInteger(options.port) && options.port > 0 && options.port < 65536)) {
    fail("--port must be a TCP port number");
  }
  options.root = resolve(options.root);
  options.server = resolve(options.server);
  options.seeds = options.seeds.map((seed) => resolve(seed));
  return { command: command as Command, options };
}

function pathsFor(root: string) {
  const home = join(root, "home");
  const agentDir = join(home, ".pi", "agent");
  return {
    root,
    home,
    dataDir: join(home, ".config", "oppi"),
    agentDir,
    sessionsDir: join(agentDir, "sessions"),
    workspaces: join(home, "workspaces"),
    bin: join(root, "bin"),
    logs: join(root, "logs"),
    log: join(root, "logs", "server.log"),
    pidFile: join(root, "server.pid"),
    state: join(root, "review.json"),
  };
}

/** The variables that make Oppi, Pi and the oppi CLI use this instance. Sessions get them through runtimeEnv too. */
function instanceVars(paths: Paths): Record<string, string> {
  return {
    HOME: paths.home,
    OPPI_DATA_DIR: paths.dataDir,
    PI_CODING_AGENT_DIR: paths.agentDir,
    OPPI_LOCAL_SESSIONS_ROOT: paths.sessionsDir,
  };
}

function toolDirs(options: Options): string[] {
  return [dirname(options.node), dirname(process.execPath)];
}

function instanceEnv(paths: Paths, options: Options): Record<string, string> {
  const env: Record<string, string> = {};
  for (const name of PASSED_ENV) if (process.env[name]) env[name] = process.env[name]!;
  const path = [paths.bin, ...toolDirs(options), ...(env.PATH ?? "").split(":")].filter(Boolean);
  return {
    ...env,
    ...instanceVars(paths),
    PATH: [...new Set(path)].join(":"),
    // Bonjour would advertise this instance on the LAN next to the owner's own server.
    OPPI_BONJOUR: "0",
  };
}

function readState(paths: Paths): ReviewState {
  if (!existsSync(paths.state)) return { seeds: [], authFromEnv: [] };
  return JSON.parse(readFileSync(paths.state, "utf8")) as ReviewState;
}

function writeState(paths: Paths, state: ReviewState): void {
  writeFileSync(paths.state, `${JSON.stringify(state, null, 2)}\n`);
}

function readConfig(paths: Paths): { port: number; host?: string; tls?: { mode?: string }; token?: string } {
  return JSON.parse(readFileSync(join(paths.dataDir, "config.json"), "utf8"));
}

/** A directory that is not empty and has no review.json was not made by this tool: never start in it or delete it. */
function assertReviewRoot(paths: Paths): void {
  if (existsSync(paths.root) && readdirSync(paths.root).length > 0 && !existsSync(paths.state)) {
    fail(`${paths.root} is not empty and has no review.json; refusing to use it as a review root`);
  }
}

function assertServerBuilt(options: Options): void {
  if (!options.node) fail("no node on PATH; set OPPI_REVIEW_NODE");
  if (!existsSync(options.server)) fail(`no server at ${options.server}; run \`npm run build\` in server/ or pass --server`);
}

function shellQuote(value: string): string {
  return `'${value.replaceAll("'", `'\\''`)}'`;
}

function oppi(paths: Paths, options: Options, args: string[], stdio: "inherit" | "pipe" = "pipe"): string {
  const result = spawnSync(join(paths.bin, "oppi"), args, { env: instanceEnv(paths, options), encoding: "utf8", stdio });
  if (result.status !== 0) fail(`oppi ${args.join(" ")} exited ${result.status}: ${result.stderr ?? ""}`);
  return result.stdout ?? "";
}

/** Creates the root's directories, launcher and fresh config; applies port/host and API keys. Idempotent. */
function prepare(paths: Paths, options: Options): void {
  assertReviewRoot(paths);
  assertServerBuilt(options);
  for (const dir of [paths.dataDir, paths.sessionsDir, paths.workspaces, paths.bin, paths.logs]) mkdirSync(dir, { recursive: true });
  const state = readState(paths);
  state.seeds = [...new Set([...state.seeds, ...options.seeds])];
  state.authFromEnv = [...new Set([...state.authFromEnv, ...options.authFromEnv])];
  writeState(paths, state);

  // The launcher sets the instance variables itself, so running it from any shell never reaches the owner's server.
  const exports = Object.entries(instanceVars(paths)).map(([key, value]) => `export ${key}=${shellQuote(value)}`);
  writeFileSync(join(paths.bin, "oppi"), `#!/bin/sh\n${exports.join("\n")}\nexec ${shellQuote(options.node)} ${shellQuote(options.server)} "$@"\n`, { mode: 0o755 });
  // Sessions find `rex` on PATH before /Applications/Rex.app (server/e2e/harness.ts keepOffHostRex).
  writeFileSync(join(paths.bin, "rex"), '#!/bin/sh\necho "rex: the review server does not reach the host\'s Rex" >&2\nexit 1\n', { mode: 0o755 });

  const fresh = !existsSync(join(paths.dataDir, "config.json"));
  const settings: [string, string][] = [];
  if (fresh) {
    settings.push(
      ["port", String(options.port ?? DEFAULT_PORT)],
      ["host", options.host ?? "127.0.0.1"],
      ["tls", '{"mode":"self-signed"}'],
      // 0 picks a free port: the owner's server holds the default 1935.
      ["liveStreams.rtmpPort", "0"],
      ["push.mode", "off"],
      ["fileEditing.hostFiles", "false"],
      // Plugins reach only durable sessions.
      ["experimental.serverDurable", "true"],
      ["runtimeEnv", JSON.stringify(instanceVars(paths))],
      ["runtimePathEntries", JSON.stringify([...new Set([paths.bin, ...toolDirs(options), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"])])],
    );
  } else {
    if (options.port !== undefined) settings.push(["port", String(options.port)]);
    if (options.host !== undefined) settings.push(["host", options.host]);
  }
  for (const [key, value] of settings) oppi(paths, options, ["config", "set", key, value]);

  writeAuth(paths, state.authFromEnv);
  warnAncestorContext(paths);
}

/** Copies one API key per `provider=VAR` from the environment into the instance's auth.json. Never prints a key. */
function writeAuth(paths: Paths, specs: string[]): void {
  if (specs.length === 0) return;
  const authPath = join(paths.agentDir, "auth.json");
  const auth = existsSync(authPath) ? (JSON.parse(readFileSync(authPath, "utf8")) as Record<string, unknown>) : {};
  for (const spec of specs) {
    const [provider, variable] = spec.split("=");
    if (!provider || !variable) fail(`--auth-from-env takes <provider>=<ENV_VAR>, got ${spec}`);
    const key = process.env[variable]?.trim();
    if (key) {
      auth[provider] = { type: "api_key", key };
      console.log(`review-server: ${provider} API key from $${variable} written to the instance's auth.json`);
    } else if (!auth[provider]) {
      console.warn(`review-server: $${variable} is unset and auth.json has no ${provider} key; sessions cannot use ${provider}`);
    }
  }
  writeFileSync(authPath, `${JSON.stringify(auth, null, 2)}\n`, { mode: 0o600 });
  chmodSync(authPath, 0o600);
}

/**
 * Pi reads AGENTS.md/CLAUDE.md in every ancestor of a session's cwd, and a trusted workspace also
 * reads `.agents/skills` in each ancestor up to the git root. HOME cannot hide those: name them.
 */
function warnAncestorContext(paths: Paths): void {
  const found: string[] = [];
  for (let dir = dirname(paths.workspaces); ; dir = dirname(dir)) {
    for (const entry of ["AGENTS.md", "CLAUDE.md", join(".agents", "skills"), ".git"]) {
      const path = join(dir, entry);
      if (path !== join(paths.home, ".agents", "skills") && existsSync(path)) found.push(path);
    }
    if (dirname(dir) === dir) break;
  }
  if (found.length > 0) {
    console.warn(`review-server: workspaces under ${paths.workspaces} can see context from outside the root:\n  ${found.join("\n  ")}\n  Pick a --root with no such ancestors (dev/review-server.md).`);
  }
}

function runningPid(paths: Paths): number | undefined {
  if (!existsSync(paths.pidFile)) return undefined;
  const pid = Number(readFileSync(paths.pidFile, "utf8").trim());
  if (!Number.isInteger(pid) || pid <= 0) return undefined;
  // A pid is ours only while it is still this root's `serve --data-dir`: a stale file may name a reused pid.
  const ps = spawnSync("ps", ["-p", String(pid), "-o", "args="], { encoding: "utf8" });
  return ps.status === 0 && ps.stdout.includes(`serve --data-dir ${paths.dataDir}`) ? pid : undefined;
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function portAnswers(port: number): Promise<boolean> {
  return new Promise((ok) => {
    const socket = createConnection({ host: "127.0.0.1", port }, () => {
      socket.destroy();
      ok(true);
    });
    socket.once("error", () => ok(false));
  });
}

function healthURL(paths: Paths): string {
  const config = readConfig(paths);
  const host = !config.host || config.host === "0.0.0.0" || config.host === "::" ? "127.0.0.1" : config.host;
  const scheme = config.tls?.mode && config.tls.mode !== "disabled" ? "https" : "http";
  return `${scheme}://${host.includes(":") ? `[${host}]` : host}:${config.port}/health`;
}

async function healthy(paths: Paths): Promise<boolean> {
  try {
    // The instance's own self-signed certificate; /health is unauthenticated and only proves the listener.
    const response = await fetch(healthURL(paths), { signal: AbortSignal.timeout(2_000), tls: { rejectUnauthorized: false } });
    return response.ok;
  } catch {
    return false;
  }
}

async function launch(paths: Paths, options: Options, detached: boolean): Promise<ChildProcess | undefined> {
  const existing = runningPid(paths);
  if (existing) {
    console.log(`review-server: already running (pid ${existing}) at ${healthURL(paths)}`);
    return undefined;
  }
  prepare(paths, options);
  const { port } = readConfig(paths);
  if (await portAnswers(port)) fail(`port ${port} is already in use; pass --port`);

  const logFD = openSync(paths.log, "a");
  const child = spawn(options.node, [options.server, "serve", "--data-dir", paths.dataDir], {
    cwd: paths.home,
    env: instanceEnv(paths, options),
    stdio: ["ignore", logFD, logFD],
    detached,
  });
  closeSync(logFD);
  if (!child.pid) fail(`could not start ${options.node}`);
  writeFileSync(paths.pidFile, `${child.pid}\n`);
  if (detached) child.unref();

  const deadline = Date.now() + HEALTH_TIMEOUT_MS;
  while (!(await healthy(paths))) {
    if (!alive(child.pid)) fail(`server exited during startup; log: ${paths.log}`);
    if (Date.now() > deadline) fail(`server not healthy after ${HEALTH_TIMEOUT_MS / 1000}s; log: ${paths.log}`);
    await Bun.sleep(500);
  }
  console.log(`review-server: running (pid ${child.pid}) at ${healthURL(paths)}`);
  runSeeds(paths, options);
  return child;
}

/** Runs each seed once per fresh root, after the server is healthy. A failed seed leaves seededAt unset, so the next start retries. */
function runSeeds(paths: Paths, options: Options): void {
  const state = readState(paths);
  if (state.seededAt || state.seeds.length === 0) return;
  const { port } = readConfig(paths);
  for (const seed of state.seeds) {
    try {
      accessSync(seed, constants.X_OK);
    } catch {
      fail(`seed ${seed} is missing or not executable`);
    }
    console.log(`review-server: seeding ${seed}`);
    const result = spawnSync(seed, [], {
      cwd: dirname(seed),
      stdio: "inherit",
      env: { ...instanceEnv(paths, options), OPPI_REVIEW_ROOT: paths.root, OPPI_REVIEW_PORT: String(port), OPPI_REVIEW_WORKSPACES: paths.workspaces },
    });
    if (result.status !== 0) fail(`seed ${seed} exited ${result.status}; the next start runs the seeds again`);
  }
  writeState(paths, { ...state, seededAt: new Date().toISOString() });
}

async function stop(paths: Paths): Promise<void> {
  const pid = runningPid(paths);
  if (!pid) {
    rmSync(paths.pidFile, { force: true });
    console.log("review-server: not running");
    return;
  }
  process.kill(pid, "SIGTERM");
  const deadline = Date.now() + STOP_TIMEOUT_MS;
  while (alive(pid) && Date.now() < deadline) await Bun.sleep(200);
  if (alive(pid)) process.kill(pid, "SIGKILL");
  rmSync(paths.pidFile, { force: true });
  console.log(`review-server: stopped (pid ${pid})`);
}

async function status(paths: Paths): Promise<void> {
  const pid = runningPid(paths);
  const ok = pid !== undefined && (await healthy(paths));
  console.log(`root:      ${paths.root}`);
  console.log(`data dir:  ${paths.dataDir}`);
  console.log(`agent dir: ${paths.agentDir}`);
  console.log(`log:       ${paths.log}`);
  if (existsSync(join(paths.dataDir, "config.json"))) console.log(`url:       ${healthURL(paths).replace(/\/health$/, "")}`);
  console.log(`pid:       ${pid ?? "none"}`);
  console.log(`health:    ${ok ? "healthy" : "not healthy"}`);
  if (!ok) process.exitCode = 1;
}

function printEnv(paths: Paths): void {
  console.log(`# Points oppi and Pi at the review instance at ${paths.root}. HOME moves too: use a subshell.`);
  for (const [key, value] of Object.entries(instanceVars(paths))) console.log(`export ${key}=${shellQuote(value)}`);
  console.log(`export PATH=${shellQuote(paths.bin)}:"$PATH"`);
}

const { command, options } = parseArgs(process.argv.slice(2));
const paths = pathsFor(options.root);

switch (command) {
  case "start":
    await launch(paths, options, true);
    break;
  case "run": {
    const child = await launch(paths, options, false);
    if (!child) process.exit(1);
    for (const signal of ["SIGTERM", "SIGINT"] as const) process.on(signal, () => child.kill("SIGTERM"));
    const code = await new Promise<number>((ok) => child.once("exit", (exitCode, signal) => ok(exitCode ?? (signal === "SIGTERM" ? 0 : 1))));
    rmSync(paths.pidFile, { force: true });
    process.exit(code);
  }
  case "stop":
    await stop(paths);
    break;
  case "status":
    await status(paths);
    break;
  case "reset": {
    assertReviewRoot(paths);
    await stop(paths);
    const state = readState(paths);
    rmSync(paths.root, { recursive: true, force: true });
    mkdirSync(paths.root, { recursive: true });
    writeState(paths, { seeds: state.seeds, authFromEnv: state.authFromEnv });
    if (options.noStart) prepare(paths, options);
    else await launch(paths, options, true);
    break;
  }
  case "pair":
  case "oppi": {
    if (!existsSync(join(paths.bin, "oppi"))) fail(`${paths.root} has no instance yet; run start first`);
    const args = command === "pair" ? ["pair", ...options.passthrough] : options.passthrough;
    const result = spawnSync(join(paths.bin, "oppi"), args, { env: instanceEnv(paths, options), stdio: "inherit" });
    process.exit(result.status ?? 1);
  }
  case "env":
    printEnv(paths);
    break;
}
