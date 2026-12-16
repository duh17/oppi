#!/usr/bin/env bun
// Simulator-only Swift hot reload for the Oppi Debug app. Guide: dev/testing/hot-reload.md.
//
//   hot-reload.ts build                 hot-reload Debug build + engine dylib (.build/hot-reload)
//   hot-reload.ts launch [options]      claim a simulator, install, launch with the engine, start the watcher
//       --udid UDID                     use this simulator instead of claiming one
//       --screen NAME                   launch a screenshot preview (--screenshot-preview, SCREENSHOT_SCREEN)
//       --env KEY=VALUE                 extra app environment (repeatable)
//       --warm FILE                     file the warm-up reload recompiles unchanged (default: a small UIKit file)
//       --no-warm                       skip the warm-up reload
//   hot-reload.ts wait FILE [--timeout S]  0: the new code of FILE's last write is in place; 1: it failed
//                                       or was refused (file:line errors on stderr), or the app exited;
//                                       2: timeout or no session
//   hot-reload.ts stop                  stop the watcher and the app; release the claimed simulator
//   hot-reload.ts watch                 the watcher itself (launch starts it in the background)
//
// Hot-reload builds only: the app is linked with `-Xlinker -interposable`, the build log carries
// each swift-frontend command (EMIT_FRONTEND_COMMAND_LINES=YES) and the compilation cache is off.
// The flags go on the xcodebuild command line into their own DerivedData (.build/hot-reload/dd),
// so project.yml and every normal Debug, beta and Release build stay as they are. The engine
// (hot-reload-engine.m) is a separate dylib injected with SIMCTL_CHILD_DYLD_INSERT_LIBRARIES.
//
// On save of a Swift file in this checkout, the watcher reruns that file's frontend command with
// only that file as primary, links the object into a dylib, and drops a numbered request in the
// inbox the engine watches. It refuses instead when the reload could not be trusted: another
// source differs from what the running app was built from, a newer build exists, or an earlier
// reload of this launch was refused. A new object whose exported names, private types or stored
// statics differ from the build's object for the file fails like a compile error (hostObjectRefusals). Events go to .build/hot-reload/events.jsonl, one JSON line
// each: `compile` (watcher) and `load` (engine). The app's stdout and stderr go to app.log there.
import { spawn, spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import {
  appendFileSync, closeSync, existsSync, mkdirSync, openSync, readdirSync, readFileSync, renameSync, rmSync, statSync, watch,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { basename, join, relative, resolve } from "node:path";
import {
  buildObject, buildObjectRefusal, type CommandStore, type FrontendCommand, frontendCommands, hostObjectRefusals, loadCommands, parseWaitArgs,
  type ReloadEvent, singleFileCommand, type SourceRecord, staleSources, storeCommands, waitVerdict,
} from "./hot-reload-commands";
import { ensureBuildLink } from "./build-root";
import { compilationCache, packagesResolvedMarker } from "./sim-pool-build";
import { APP_BUNDLE_ID } from "./sim-pool-ops";
import { applyXcodeToolchain } from "./xcode-toolchain";

const script = import.meta.filename;
const appleDir = resolve(import.meta.dirname, "..");
const repoRoot = resolve(appleDir, "..", "..");
const stateDir = join(appleDir, ".build", "hot-reload");
const derivedData = join(stateDir, "dd");
const buildLog = join(stateDir, "build.log");
/** Every app file's frontend command, merged across builds: an incremental build logs only what it recompiled. */
const commandsFile = join(stateDir, "commands.json");
const sourcesFile = join(stateDir, "sources.json");
const engineSource = join(import.meta.dirname, "hot-reload-engine.m");
const engineDylib = join(stateDir, "HotReloadEngine.dylib");
const inbox = join(stateDir, "inbox");
const outDir = join(stateDir, "out");
const eventsLog = join(stateDir, "events.jsonl");
const sessionFile = join(stateDir, "session.json");
const appLog = join(stateDir, "app.log");
const appPath = join(derivedData, "Build", "Products", "Debug-iphonesimulator", "Oppi.app");
/** The image the engine patches; its mtime says which build the running app is. */
const appImage = join(appPath, "Oppi.debug.dylib");
const watchRoots = ["Oppi", "OppiCore", "Shared", "OppiDebugHarness"].map((dir) => join(appleDir, dir));
const defaultWarmFile = join(appleDir, "Oppi", "Core", "Views", "SystemVerticalBar.swift");

type Session = {
  udid: string;
  claimed: boolean;
  nonce: string;
  launchedAt: number;
  watcherPid?: number;
  appPid?: number;
  /** mtime of the installed app image; a later build makes this launch stale. */
  appImageMtimeMs?: number;
};

/** Build settings that make a build hot-reloadable. Command-line only; never in project.yml. */
const HOT_RELOAD_SETTINGS = [
  "EMIT_FRONTEND_COMMAND_LINES=YES",
  "COMPILATION_CACHE_ENABLE_CACHING=NO",
  "OTHER_LDFLAGS=$(inherited) -Xlinker -interposable",
  "COMPILER_INDEX_STORE_ENABLE=NO",
  "ARCHS=arm64",
  "ONLY_ACTIVE_ARCH=YES",
];

/** Cleanup `die` runs first: the stop logic, once a launch holds a claim or a session. */
let onDie: (() => void) | undefined;

function die(message: string, code = 2): never {
  process.stderr.write(`hot-reload: ${message}\n`);
  const cleanup = onDie;
  onDie = undefined;
  cleanup?.();
  process.exit(code);
}

function run(command: string, args: string[], options: { cwd?: string; quiet?: boolean } = {}): { status: number; stdout: string; stderr: string } {
  const result = spawnSync(command, args, { cwd: options.cwd ?? appleDir, encoding: "utf8", maxBuffer: 256 * 1024 * 1024 });
  if (!options.quiet && result.status !== 0) process.stderr.write(result.stderr ?? "");
  return { status: result.status ?? 1, stdout: result.stdout ?? "", stderr: result.stderr ?? "" };
}

function sdkPath(): string {
  return run("xcrun", ["--sdk", "iphonesimulator", "--show-sdk-path"]).stdout.trim();
}

/** The app's iOS deployment target, from project.yml. */
function deploymentTarget(): string {
  const match = /deploymentTarget:\s*\n\s*iOS:\s*"?([\d.]+)/.exec(readFileSync(join(appleDir, "project.yml"), "utf8"));
  if (!match) die("no options.deploymentTarget.iOS in project.yml");
  return match[1];
}

function appendEvent(event: Record<string, unknown>): void {
  appendFileSync(eventsLog, `${JSON.stringify({ ts: Date.now(), ...event })}\n`);
}

function readEvents(): ReloadEvent[] {
  if (!existsSync(eventsLog)) return [];
  return readFileSync(eventsLog, "utf8").split("\n").filter(Boolean).flatMap((line) => {
    try {
      return [JSON.parse(line)];
    } catch {
      return [];
    }
  });
}

function readSession(file = sessionFile): Session | undefined {
  try {
    return JSON.parse(readFileSync(file, "utf8")) as Session;
  } catch {
    return undefined;
  }
}

function writeSession(session: Session): void {
  writeFileSync(sessionFile, JSON.stringify(session));
}

function alive(pid: number | undefined): boolean {
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

/** True when `pid` is a hot-reload watcher of the checkout whose script is `script`. */
function isWatcher(pid: number | undefined, watcherScript = script): boolean {
  if (!alive(pid)) return false;
  const command = run("ps", ["-o", "command=", "-p", String(pid)], { quiet: true }).stdout;
  return command.includes(`${watcherScript} watch`);
}

function sleepSync(ms: number): void {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
}

/**
 * Stops this checkout's watcher `pid` and waits until it is gone (SIGKILL after 3 s). Gone means
 * no longer a watcher: one this process started stays a zombie until the process exits.
 */
function stopWatcher(pid: number | undefined): void {
  if (!isWatcher(pid)) return;
  process.kill(pid!, "SIGTERM");
  for (const [signal, ms] of [["SIGKILL", 3000], [undefined, 2000]] as const) {
    const deadline = Date.now() + ms;
    while (isWatcher(pid) && Date.now() < deadline) sleepSync(50);
    if (!isWatcher(pid)) return;
    if (signal) process.kill(pid!, signal);
  }
  die(`watcher ${pid} did not exit`, 1);
}

function mtimeMs(path: string): number | undefined {
  try {
    return statSync(path).mtimeMs;
  } catch {
    return undefined;
  }
}

function hashFile(path: string): string | undefined {
  try {
    return createHash("sha1").update(readFileSync(path)).digest("hex");
  } catch {
    return undefined;
  }
}

function readCommands(): Map<string, FrontendCommand> | undefined {
  try {
    return loadCommands(JSON.parse(readFileSync(commandsFile, "utf8")) as CommandStore);
  } catch {
    return undefined;
  }
}

function swiftSources(): string[] {
  return watchRoots.flatMap((root) =>
    readdirSync(root, { recursive: true, encoding: "utf8" }).filter((name) => name.endsWith(".swift")).map((name) => join(root, name)),
  );
}

// MARK: build

function buildEngine(): void {
  const result = run("xcrun", [
    "--sdk", "iphonesimulator", "clang", "-target", `arm64-apple-ios${deploymentTarget()}-simulator`,
    "-dynamiclib", "-fobjc-arc", "-O1", "-Wall", "-framework", "Foundation", "-framework", "UIKit",
    "-install_name", "@rpath/HotReloadEngine.dylib", "-o", engineDylib, engineSource,
  ]);
  if (result.status !== 0) die("engine build failed", 1);
  process.stderr.write(result.stderr);
}

function commandBuild(): void {
  // Link .build before writing: a later simulator claim migrates a real .build folder and drops its contents.
  ensureBuildLink(appleDir);
  mkdirSync(stateDir, { recursive: true });
  for (const step of ["generate-project.sh", "ensure-prebuilt-frameworks.sh"]) {
    if (run("/bin/bash", [join(appleDir, "scripts", step)]).status !== 0) die(`${step} failed`, 1);
  }
  // The app's architecture-check phase runs server/ tooling, so a fresh worktree needs server/node_modules (as sim-pool does).
  if (run("node", [join(repoRoot, "server", "scripts", "ensure-installed-deps.mjs")]).status !== 0) die("server dependencies could not be installed", 1);
  buildEngine();
  // The shared SwiftPM checkout sim-pool resolved, when there is one; never its compilation cache.
  const cache = compilationCache(process.env, appleDir, derivedData, []);
  const packageArgs = cache?.packages && existsSync(packagesResolvedMarker(cache.packages)) ? cache.args : [];
  // Without a command map from an earlier build, only a full build logs every file's command.
  const previousCommands = readCommands();
  const argv = [
    join(repoRoot, "scripts", "heavy.sh"), "xcode-build", "--",
    "xcodebuild", "-project", "Oppi.xcodeproj", "-scheme", "Oppi", "-configuration", "Debug",
    "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", derivedData,
    ...packageArgs, ...HOT_RELOAD_SETTINGS, ...(previousCommands ? [] : ["clean"]), "build",
  ];
  const before = new Map(swiftSources().map((path) => [path, hashFile(path)]));
  const started = Date.now();
  const log = openSync(buildLog, "w");
  const result = spawnSync(argv[0], argv.slice(1), { cwd: appleDir, stdio: ["ignore", log, log] });
  closeSync(log);
  const seconds = ((Date.now() - started) / 1000).toFixed(1);
  if (result.status !== 0) {
    // The app may be half rebuilt: nothing may launch or reload against it until a build succeeds.
    rmSync(sourcesFile, { force: true });
    const tail = readFileSync(buildLog, "utf8").split("\n").filter((line) => /error:|BUILD FAILED/.test(line)).slice(-20);
    die(`build failed after ${seconds}s (log ${buildLog})\n${tail.join("\n")}`, 1);
  }
  // What the app was built from. A source that changed while the build ran is unknown (null):
  // it stays stale until it reloads cleanly.
  const commands = new Map([...(previousCommands ?? []), ...frontendCommands(readFileSync(buildLog, "utf8"))]);
  for (const file of commands.keys()) if (!existsSync(file)) commands.delete(file);
  writeFileSync(commandsFile, JSON.stringify(storeCommands(commands)));
  const record: SourceRecord = {};
  const changedDuringBuild: string[] = [];
  for (const path of commands.keys()) {
    // Generated sources (asset symbols) change only with a build; the watcher sees none of them.
    if (!watchRoots.some((root) => path.startsWith(`${root}/`))) continue;
    const hash = hashFile(path);
    const stat = statSync(path, { throwIfNoEntry: false });
    if (!hash || !stat) continue;
    const unchanged = before.get(path) === hash;
    if (!unchanged) changedDuringBuild.push(relative(appleDir, path));
    record[path] = { mtimeMs: stat.mtimeMs, size: stat.size, hash: unchanged ? hash : null };
  }
  writeFileSync(sourcesFile, JSON.stringify(record));
  console.log(`hot-reload: built in ${seconds}s; ${commands.size} Swift files compile into the app (log ${buildLog})`);
  if (changedDuringBuild.length) {
    console.log(`hot-reload: changed during the build, so stale until they reload: ${changedDuringBuild.join(", ")}`);
  }
}

// MARK: launch / stop

function claimSimulator(): string {
  const result = run(join(appleDir, "scripts", "sim-pool.sh"), ["claim", "--device-profile", "iphone"]);
  const udid = result.stdout.trim().split("\n").pop()?.trim();
  if (result.status !== 0 || !udid) die("sim-pool claim failed", 1);
  return udid;
}

/** Another checkout whose live hot-reload session runs on `udid`. */
function otherCheckoutOn(udid: string): string | undefined {
  const list = run("git", ["worktree", "list", "--porcelain"], { cwd: repoRoot, quiet: true }).stdout;
  for (const line of list.split("\n")) {
    if (!line.startsWith("worktree ")) continue;
    const checkout = line.slice("worktree ".length);
    if (resolve(checkout) === repoRoot) continue;
    const other = readSession(join(checkout, "clients", "apple", ".build", "hot-reload", "session.json"));
    if (other?.udid === udid && isWatcher(other.watcherPid, join(checkout, "clients", "apple", "scripts", "hot-reload.ts"))) {
      return checkout;
    }
  }
  return undefined;
}

/**
 * Stops `session`: its watcher, the app, and the claim. Keeps session.json and returns false when
 * the release failed, so `stop` can be run again.
 */
function stopSession(session: Session): boolean {
  stopWatcher(session.watcherPid);
  run("xcrun", ["simctl", "terminate", session.udid, APP_BUNDLE_ID], { quiet: true });
  if (session.claimed && run(join(appleDir, "scripts", "sim-pool.sh"), ["release", session.udid]).status !== 0) {
    writeSession({ ...session, watcherPid: undefined, appPid: undefined });
    process.stderr.write(`hot-reload: releasing ${session.udid} failed; session kept, run hot-reload.ts stop again\n`);
    return false;
  }
  rmSync(sessionFile, { force: true });
  return true;
}

function loadSourceRecord(): SourceRecord {
  try {
    return JSON.parse(readFileSync(sourcesFile, "utf8")) as SourceRecord;
  } catch {
    return die("no source record of the hot-reload build; run `hot-reload.ts build`");
  }
}

/** Hashes of sources, reading a file only when its mtime or size moved off the build's record. */
function sourceHasher(record: SourceRecord): (path: string) => string | undefined {
  const cache = new Map<string, { key: string; hash: string | undefined }>();
  return (path) => {
    const stat = statSync(path, { throwIfNoEntry: false });
    if (!stat) return undefined;
    const built = record[path];
    if (built?.hash && built.mtimeMs === stat.mtimeMs && built.size === stat.size) return built.hash;
    const key = `${stat.mtimeMs}:${stat.size}`;
    const cached = cache.get(path);
    if (cached?.key === key) return cached.hash;
    const hash = hashFile(path);
    cache.set(path, { key, hash });
    return hash;
  };
}

async function commandLaunch(args: string[]): Promise<void> {
  let udid: string | undefined;
  let screen: string | undefined;
  let warm: string | undefined = defaultWarmFile;
  const env: string[] = [];
  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (arg === "--udid") udid = args[++i];
    else if (arg === "--screen") screen = args[++i];
    else if (arg === "--env") env.push(args[++i]);
    else if (arg === "--warm") warm = resolve(args[++i]);
    else if (arg === "--no-warm") warm = undefined;
    else die(`unknown launch option ${arg}`);
  }
  for (const pair of env) if (pair.indexOf("=") < 1) die(`--env wants KEY=VALUE, got ${pair}`);
  // From here a signal stops what the launch holds. JavaScript runs the handler at the launch's
  // first wait, after a claim in flight returned and session.json named it.
  for (const signal of ["SIGINT", "SIGTERM"] as const) {
    process.on(signal, () => die(`${signal} during launch; stopped`, signal === "SIGINT" ? 130 : 143));
  }
  if (!existsSync(appImage)) die("no hot-reload build; run `hot-reload.ts build` first");
  const record = loadSourceRecord();
  const stale = staleSources(record, "", sourceHasher(record), new Map());
  if (stale.length) {
    die(`${stale.length} sources differ from the hot-reload build (${stale.slice(0, 5).map((path) => relative(appleDir, path)).join(", ")}); run \`hot-reload.ts build\``);
  }
  if (!existsSync(engineDylib) || statSync(engineDylib).mtimeMs < statSync(engineSource).mtimeMs) buildEngine();
  // A relaunch: the old watcher must be gone before the inbox is reset, or it writes into the new one.
  const previous = readSession();
  stopWatcher(previous?.watcherPid);
  const claimed = !udid;
  // A session that holds a claim gets the same simulator back.
  udid ??= claimSimulator();
  if (previous?.claimed && previous.udid !== udid) run(join(appleDir, "scripts", "sim-pool.sh"), ["release", previous.udid], { quiet: true });
  const other = otherCheckoutOn(udid);
  if (other) die(`${other} runs a hot-reload session on ${udid}; one hot-reload session per Oppi session (stop it there first)`);

  const session: Session = { udid, claimed, nonce: randomBytes(8).toString("hex"), launchedAt: Date.now() };
  writeSession(session);
  onDie = () => stopSession(session);
  rmSync(inbox, { recursive: true, force: true });
  rmSync(outDir, { recursive: true, force: true });
  mkdirSync(inbox, { recursive: true });
  writeFileSync(eventsLog, "");

  const started = Date.now();
  run("xcrun", ["simctl", "terminate", udid, APP_BUNDLE_ID], { quiet: true });
  session.appImageMtimeMs = mtimeMs(appImage);
  writeSession(session);
  if (run("xcrun", ["simctl", "install", udid, appPath]).status !== 0) die("simctl install failed", 1);
  const installed = Date.now();
  const childEnv: Record<string, string> = {
    ...process.env as Record<string, string>,
    SIMCTL_CHILD_DYLD_INSERT_LIBRARIES: engineDylib,
    SIMCTL_CHILD_OPPI_HOT_RELOAD_INBOX: inbox,
    SIMCTL_CHILD_OPPI_HOT_RELOAD_EVENTS: eventsLog,
    SIMCTL_CHILD_OPPI_HOT_RELOAD_NONCE: session.nonce,
  };
  if (screen) childEnv.SIMCTL_CHILD_SCREENSHOT_SCREEN = screen;
  for (const pair of env) {
    const eq = pair.indexOf("=");
    childEnv[`SIMCTL_CHILD_${pair.slice(0, eq)}`] = pair.slice(eq + 1);
  }
  const launch = spawnSync("xcrun", [
    "simctl", "launch", `--stdout=${appLog}`, `--stderr=${appLog}`, udid, APP_BUNDLE_ID, ...(screen ? ["--screenshot-preview"] : []),
  ], { env: childEnv, encoding: "utf8" });
  if (launch.status !== 0) die(`simctl launch failed: ${launch.stderr}`, 1);
  session.appPid = Number(launch.stdout.trim().split(":").pop());
  writeSession(session);

  const watcherLog = openSync(join(stateDir, "watcher.log"), "w");
  const watcher = spawn(process.execPath, [
    script, "watch", "--nonce", session.nonce, "--app-pid", String(session.appPid),
    "--app-image-mtime", String(session.appImageMtimeMs), ...(warm ? ["--warm", warm] : []),
  ], { detached: true, stdio: ["ignore", watcherLog, watcherLog], cwd: appleDir });
  watcher.unref();
  session.watcherPid = watcher.pid;
  writeSession(session);
  // Ready once the engine announced itself and the warm-up reload (if any) went through.
  const deadline = Date.now() + 60_000;
  while (Date.now() < deadline) {
    if (!alive(session.appPid)) die(`the app exited during launch; see ${appLog}`, 1);
    const events = readEvents() as (ReloadEvent & { warmup?: boolean; ts?: number })[];
    const engine = events.find((event) => event.event === "engine");
    const warmed = events.find((event) => event.event === "load" && event.warmup);
    const failed = events.find((event) => event.warmup && event.ok === false);
    if (failed) {
      die(`the warm-up reload failed: ${failed.error ?? failed.errors?.[0]?.message ?? "see events.jsonl"}`, 1);
    }
    if (warmed || (!warm && engine)) {
      onDie = undefined;
      console.log(JSON.stringify({
        udid, appPid: session.appPid, watcherPid: watcher.pid, installMs: installed - started,
        launchMs: (engine?.ts ?? Date.now()) - installed, warmup: warmed, events: eventsLog,
      }));
      return;
    }
    // Asleep on the event loop, so a SIGINT or SIGTERM handler can run the stop logic.
    await new Promise((done) => setTimeout(done, 100));
  }
  die(`no engine or warm-up reload within 60s; see ${join(stateDir, "watcher.log")} and ${eventsLog}`, 1);
}

function commandStop(): void {
  const session = readSession();
  if (!session) die("no hot-reload session");
  if (!stopSession(session)) process.exit(1);
  console.log(`hot-reload: stopped (simulator ${session.udid}${session.claimed ? " released" : ""})`);
}

// MARK: watch

type Diagnostic = { file: string; line: number; column: number; message: string };

function parseDiagnostics(stderr: string): Diagnostic[] {
  const diagnostics: Diagnostic[] = [];
  for (const match of stderr.matchAll(/^(\/[^:\n]+):(\d+):(\d+): error: (.*)$/gm)) {
    diagnostics.push({ file: match[1], line: Number(match[2]), column: Number(match[3]), message: match[4] });
  }
  return diagnostics;
}

function option(args: string[], name: string): string | undefined {
  const index = args.indexOf(name);
  return index >= 0 ? args[index + 1] : undefined;
}

function commandWatch(args: string[]): void {
  const warmFile = option(args, "--warm");
  const nonce = option(args, "--nonce") ?? die("watch needs --nonce");
  const appPid = Number(option(args, "--app-pid"));
  const appImageMtime = Number(option(args, "--app-image-mtime"));
  const commands = readCommands() ?? die("no command map; run `hot-reload.ts build`");
  const record = loadSourceRecord();
  const hashOf = sourceHasher(record);
  const sdk = sdkPath();
  const clang = run("xcrun", ["--sdk", "iphonesimulator", "-f", "clang"]).stdout.trim();
  const nm = run("xcrun", ["-f", "nm"]).stdout.trim();
  const swiftDemangle = run("xcrun", ["-f", "swift-demangle"]).stdout.trim();
  const symbolTable = (object: string) => run(nm, ["-m", object], { quiet: true }).stdout;
  const readable = (names: string[]) =>
    spawnSync(swiftDemangle, ["--simplified", "--compact"], { input: names.join("\n"), encoding: "utf8" }).stdout
      .split("\n").map((name) => name.replace(/^(nominal type|protocol) descriptor for /, ""));
  const toolchainSwiftLib = join(process.env.DEVELOPER_DIR!, "Toolchains", "XcodeDefault.xctoolchain", "usr", "lib", "swift", "iphonesimulator");
  mkdirSync(outDir, { recursive: true });
  let seq = 0;
  const lastCompiled = new Map<string, number>();
  const queue: { file: string; warmup: boolean }[] = [];
  let busy = false;

  const request = (body: Record<string, unknown>) => {
    const path = join(inbox, `${body.seq}.json`);
    writeFileSync(`${path}.tmp`, JSON.stringify({ ...body, nonce }));
    renameSync(`${path}.tmp`, path);
  };

  /** Why no reload of `file` can be trusted now, or undefined. */
  const refusal = (file: string): string | undefined => {
    const events = readEvents();
    const refused = events.find((event) => event.refused);
    if (refused) {
      const reason = refused.error ?? refused.errors?.[0]?.message ?? "refused";
      return `this launch is tainted: the reload of ${relative(appleDir, refused.file ?? "?")} was refused (${reason})`;
    }
    if (mtimeMs(appImage) !== appImageMtime) return "a hot-reload build finished after this launch, so the running app is older than its sources";
    const reloaded = new Map<string, string>();
    for (const event of events as (ReloadEvent & { sourceHash?: string })[]) {
      if (event.event === "load" && event.ok && event.file && event.sourceHash) reloaded.set(event.file, event.sourceHash);
    }
    const stale = staleSources(record, file, hashOf, reloaded);
    if (!stale.length) return undefined;
    const names = stale.slice(0, 4).map((path) => relative(appleDir, path)).join(", ");
    return `${stale.length} other source${stale.length === 1 ? "" : "s"} changed since the build and did not reload (${names})`;
  };

  const compile = (file: string, warmup: boolean) => {
    seq += 1;
    const mtime = statSync(file).mtimeMs;
    lastCompiled.set(file, mtime);
    const base = { seq, file, sourceMtimeMs: mtime, sourceHash: hashFile(file), ...(warmup ? { warmup: true } : {}) };
    const command = commands.get(file);
    if (!command) {
      const message = `${relative(repoRoot, file)} is not compiled into the app's hot-reload build; a new file needs a rebuild (hot-reload.ts build)`;
      appendEvent({ event: "compile", ok: false, ...base, errors: [{ file, line: 1, column: 1, message }] });
      request({ ...base, error: message });
      return;
    }
    const refused = refusal(file);
    if (refused) {
      appendEvent({ event: "compile", ok: false, refused: true, ...base, errors: [{ file, line: 1, column: 1, message: `reload refused: ${refused}` }] });
      request({ ...base, error: refused, refused: true });
      return;
    }
    const object = join(outDir, `${seq}.o`);
    const dylib = join(outDir, `${seq}.dylib`);
    const started = performance.now();
    const argv = singleFileCommand(command, file, object);
    const frontend = spawnSync(argv[0], argv.slice(1), { cwd: command.cwd, encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
    const compileMs = Math.round(performance.now() - started);
    if (frontend.status !== 0) {
      const errors = parseDiagnostics(frontend.stderr ?? "");
      if (!errors.length) errors.push({ file, line: 1, column: 1, message: (frontend.stderr || "swift-frontend failed").trim().split("\n")[0] });
      appendEvent({ event: "compile", ok: false, ...base, compileMs, errors });
      const first = errors[0];
      request({ ...base, error: `${basename(first.file)}:${first.line}: ${first.message}` });
      return;
    }
    // Nothing is loaded yet, so this fails like a compile error and taints nothing; the file stays
    // stale for other reloads until it reloads cleanly.
    const built = buildObject(command, file);
    const stale = buildObjectRefusal(built ? mtimeMs(built) : undefined, appImageMtime);
    const hostReasons = stale ? [stale] : hostObjectRefusals(symbolTable(built!), symbolTable(object), readable);
    if (hostReasons.length) {
      const errors = hostReasons.map((reason) => ({ file, line: 1, column: 1, message: `reload refused: ${reason}` }));
      appendEvent({ event: "compile", ok: false, ...base, compileMs, errors });
      request({ ...base, error: errors.map((error) => error.message).join("\n") });
      return;
    }
    const linkStarted = performance.now();
    const target = command.argv[command.argv.indexOf("-target") + 1];
    const link = spawnSync(clang, [
      "-target", target, "-isysroot", sdk, "-dynamiclib",
      "-L", join(sdk, "usr", "lib", "swift"), "-L", toolchainSwiftLib,
      "-Xlinker", "-interposable", "-undefined", "dynamic_lookup", "-Xlinker", "-no_warn_duplicate_libraries",
      "-install_name", dylib, "-o", dylib, object,
    ], { encoding: "utf8" });
    const linkMs = Math.round(performance.now() - linkStarted);
    if (link.status !== 0) {
      const message = (link.stderr || "link failed").trim().split("\n").slice(0, 3).join(" ");
      appendEvent({ event: "compile", ok: false, ...base, compileMs, linkMs, errors: [{ file, line: 1, column: 1, message }] });
      request({ ...base, error: message });
      return;
    }
    appendEvent({ event: "compile", ok: true, ...base, compileMs, linkMs });
    request({ ...base, dylib, savedAtMs: warmup ? 0 : mtime });
  };

  const pump = () => {
    if (busy) return;
    busy = true;
    while (queue.length) {
      const next = queue.shift()!;
      try {
        compile(next.file, next.warmup);
      } catch (error) {
        appendEvent({ event: "compile", ok: false, file: next.file, errors: [{ file: next.file, line: 1, column: 1, message: String(error) }] });
      }
    }
    busy = false;
  };

  const timers = new Map<string, ReturnType<typeof setTimeout>>();
  for (const root of watchRoots) {
    watch(root, { recursive: true }, (_event, name) => {
      if (!name || !String(name).endsWith(".swift")) return;
      const file = join(root, String(name));
      clearTimeout(timers.get(file));
      timers.set(file, setTimeout(() => {
        timers.delete(file);
        if (!existsSync(file)) return;
        // Editors write more than once per save; one compile per new mtime.
        if (lastCompiled.get(file) === statSync(file).mtimeMs) return;
        if (!queue.some((item) => item.file === file)) queue.push({ file, warmup: false });
        pump();
      }, 15));
    });
  }
  // The watcher lives as long as the app: a session that ends without `stop` does not leave it compiling.
  setInterval(() => {
    if (alive(appPid)) return;
    appendEvent({ event: "watcher", ok: false, error: `app ${appPid} exited; watcher stopped` });
    process.exit(0);
  }, 1000);
  appendEvent({ event: "watcher", ok: true, pid: process.pid, files: commands.size, roots: watchRoots.map((r) => relative(repoRoot, r)) });
  if (warmFile) {
    // The engine skips requests older than its launch: warm up once it is listening.
    const started = Date.now();
    const warmWhenReady = () => {
      if (!readEvents().some((event) => event.event === "engine") && Date.now() - started < 60_000) {
        setTimeout(warmWhenReady, 50);
        return;
      }
      queue.push({ file: resolve(warmFile), warmup: true });
      pump();
    };
    warmWhenReady();
  }
  process.on("SIGTERM", () => process.exit(0));
}

// MARK: wait

/** The newest crash report of the app since `since`, if the host wrote one. */
function crashReport(since: number): string | undefined {
  const dir = join(homedir(), "Library", "Logs", "DiagnosticReports");
  let names: string[] = [];
  try {
    names = readdirSync(dir).filter((name) => /^Oppi-\d{4}-.*\.ips$/.test(name));
  } catch {
    return undefined;
  }
  return names
    .map((name) => ({ path: join(dir, name), mtime: mtimeMs(join(dir, name)) ?? 0 }))
    .filter((report) => report.mtime >= since)
    .sort((a, b) => b.mtime - a.mtime)[0]?.path;
}

function appExited(session: Session): never {
  // The host writes the report a few seconds after the crash.
  let report: string | undefined;
  for (const deadline = Date.now() + 10_000; !report && Date.now() < deadline; sleepSync(250)) report = crashReport(session.launchedAt);
  die(`the app (pid ${session.appPid}) exited; see ${appLog}${report ? ` and ${report}` : ""}`, 1);
}

function commandWait(args: string[]): void {
  const { file: fileArg, timeoutSeconds } = parseWaitArgs(args);
  if (!fileArg || !(timeoutSeconds > 0)) die("usage: hot-reload.ts wait FILE [--timeout SECONDS]");
  const file = resolve(fileArg);
  if (!existsSync(file)) die(`no such file ${file}`);
  const session = readSession();
  if (!session?.watcherPid) die("no hot-reload session; run `hot-reload.ts launch`");
  const display = (path: string) => relative(process.cwd(), path);
  const mtime = statSync(file).mtimeMs;
  const deadline = Date.now() + timeoutSeconds * 1000;
  while (Date.now() < deadline) {
    const verdict = waitVerdict(readEvents(), file, mtime, display);
    if (verdict.kind === "reloaded") {
      // A crash in the layout pass right after the refresh still counts against this reload.
      sleepSync(300);
      if (!alive(session.appPid)) appExited(session);
      console.log(verdict.message);
      process.exit(0);
    }
    if (verdict.kind === "failed") {
      process.stderr.write(`${verdict.lines.join("\n")}\n`);
      process.exit(1);
    }
    if (!alive(session.appPid)) appExited(session);
    if (!alive(session.watcherPid)) die(`the watcher exited; see ${join(stateDir, "watcher.log")}`);
    sleepSync(50);
  }
  die(`no reload of ${display(file)} within ${timeoutSeconds}s`);
}

if (import.meta.main) {
  applyXcodeToolchain(process.env);
  const [command, ...rest] = process.argv.slice(2);
  switch (command) {
    case "build": commandBuild(); break;
    case "launch": await commandLaunch(rest); break;
    case "watch": commandWatch(rest); break;
    case "wait": commandWait(rest); break;
    case "stop": commandStop(); break;
    default: die("usage: hot-reload.ts build | launch [--udid U] [--screen NAME] [--env K=V] [--warm FILE | --no-warm] | wait FILE [--timeout S] | stop");
  }
}
