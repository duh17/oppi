#!/usr/bin/env bun
// Gives a Pi Roam somebody works with a new version of this plugin: a copy built from a commit and tried out first, never
// the working folder. The Pi loads the plugin by a link in its own plugin folder, and only that link changes.
const HELP = `Usage: bun scripts/live-copy.ts <command> [options]

  make <git ref>   Builds the commit into <root>/versions/<sha>, tries it on a Pi Roam of its own, of the installed
                   version, and writes what it saw into the copy's checked.json. Touches no Pi. Keeps three versions
  use <sha>        Puts a checked version to use. Goes back by itself when it doesn't look right
  back             Puts the version before to use
  status           What is in use, and what there is

  --root <folder>  Where the versions are; not needed once the Pi uses one of them
  --pi <name>      The Pi of that name; "default" without it
  --dir <folder>   A Pi in any folder, as with \`pi-roam --dir\`
  --roam <file>    The \`pi-roam\` command; the one on the PATH without it`;

import { createHash } from "node:crypto";
import { closeSync, existsSync, lstatSync, mkdirSync, mkdtempSync, openSync, readdirSync, readFileSync, readlinkSync, readSync, realpathSync, renameSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import { parseArgs } from "node:util";

const NAME = "oppi.mobile";
const PLUGIN = "pi-extensions/oppi-roam";
const KEPT = 3;
/** A session that wrote this lately may still be at work. */
const QUIET_MS = 2 * 60_000;

class Stop extends Error {}
const stop = (why: string): never => {
  throw new Stop(why);
};

const string = { type: "string" } as const;
const { values: flags, positionals } = parseArgs({ allowPositionals: true, options: { root: string, pi: string, dir: string, roam: string, help: { type: "boolean", short: "h" } } });
const [command, what] = positionals;

type Run = { readonly cwd?: string; readonly env?: Record<string, string | undefined>; readonly ms?: number };
function run(words: string[], { cwd, env, ms = 5 * 60_000 }: Run = {}) {
  const { exitCode, stdout, stderr } = Bun.spawnSync(words, { cwd, env: env ?? process.env, timeout: ms, stdin: "ignore" });
  return { ok: exitCode === 0, out: stdout.toString().trim(), all: `${stdout}${stderr}`.trim() };
}
const must = (words: string[], how?: Run) => {
  const { ok, out, all } = run(words, how);
  return ok ? out : stop(`\`${words.slice(0, 3).join(" ")}\` failed:\n${all.slice(-2000)}`);
};

// The installed Pi Roam, and the Pi.
/** Its build: the folder with its `node`, its packages and `bin/pi-roam`. */
const build = join(dirname(realpathSync(flags.roam ?? Bun.which("pi-roam") ?? stop("There is no `pi-roam` on the PATH: name it with --roam."))), "..");
const node = join(build, "node/bin/node");
const which = flags.dir ? ["--dir", resolve(flags.dir)] : flags.pi ? ["--pi", flags.pi] : [];
const roam = (...words: string[]) => run([node, join(build, "node_modules/@earendil-works/pi-roam/dist/pi-roam.js"), ...words, ...which]);
const roamVersion = roam("--version").out;
const paths = JSON.parse(roam("paths", "--json").out) as { readonly config: string; readonly data: string; readonly plugins: string[] };

const parsed = (text: () => string) => {
  try {
    return JSON.parse(text());
  } catch {
    return undefined;
  }
};
const json = (file: string) => parsed(() => readFileSync(file, "utf8"));
/** Where the Pi's plugin folders have this plugin; undefined: it comes from elsewhere, or not at all. */
const link = paths.plugins
  .flatMap((folder) => (existsSync(folder) ? readdirSync(folder).map((name) => join(folder, name)) : []))
  .find((at) => json(join(at, "plugin.json"))?.name === NAME);
/** What the link names now. */
const target = () => (link !== undefined && lstatSync(link).isSymbolicLink() ? resolve(dirname(link), readlinkSync(link)) : undefined);
const now = target();
const root = flags.root ? resolve(flags.root) : now !== undefined && basename(dirname(now)) === "versions" ? dirname(dirname(now)) : stop("Say where the versions are: --root <folder>.");
const versions = join(root, "versions");
const versionOf = (sha: string) => join(versions, sha);

// The copies.
type Checked = { readonly commit: string; readonly roam: string; readonly at: string; readonly digest: string; readonly saw: string[] };
const CHECKED = "checked.json";
const checkedOf = (folder: string): Checked | undefined => json(join(folder, CHECKED));
/** What is in `folder`, but for the note of its check. */
function digestOf(folder: string): string {
  const hash = createHash("sha256");
  for (const file of (readdirSync(folder, { recursive: true }) as string[]).sort())
    if (file !== CHECKED && statSync(join(folder, file)).isFile()) hash.update(`${file}\0`).update(readFileSync(join(folder, file))).update("\0");
  return hash.digest("hex");
}

const USED = join(root, "used.json");
/** What the link named before. Noted before the link changes, so `back` knows it after a crash too. */
const before: string | undefined = json(USED)?.before;
const note = (before: string | undefined) => writeFileSync(USED, `${JSON.stringify({ before })}\n`);

// make
async function make(ref: string): Promise<void> {
  const repository = join(import.meta.dir, "../../..");
  const commit = must(["git", "-C", repository, "rev-parse", "--verify", `${ref}^{commit}`]);
  const folder = versionOf(commit.slice(0, 9));
  const work = mkdtempSync(join(tmpdir(), "oppi-live-"));
  const home = join(work, "home");
  mkdirSync(home);
  // A home of its own: nothing here is to read or change what is this computer's owner's.
  const env = {
    ...Object.fromEntries(Object.entries(process.env).filter(([name]) => !/^(XDG_|OPPI_|NOTEBOOK_DIR$)/.test(name))),
    HOME: home,
    npm_config_cache: must(["npm", "config", "get", "cache"]),
  };
  const source = join(work, PLUGIN);
  const making = `${folder}.new`;
  try {
    console.log(`${ref} is ${commit}`);
    must(["git", "-C", repository, "archive", "--output", join(work, "source.tar"), commit, PLUGIN, "server", "protocol"]);
    must(["tar", "-xf", join(work, "source.tar"), "-C", work]);
    // The tests' Pi Roam is the installed one.
    symlinkSync(join(build, "node_modules"), join(source, "node_modules"));
    if (!existsSync(folder)) {
      console.log("Building…");
      must(["npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund", "--prefer-offline"], { cwd: join(work, "server"), env });
      must(["npm", "run", "build"], { cwd: source, env });
      must(["npm", "pack", "--ignore-scripts", "--pack-destination", work], { cwd: source, env });
      rmSync(making, { recursive: true, force: true });
      mkdirSync(making, { recursive: true });
      const packed = readdirSync(work).find((name) => name.endsWith(".tgz"))!;
      must(["tar", "-xzf", join(work, packed), "-C", making, "--strip-components", "1"]);
    }
    const copy = existsSync(folder) ? folder : making;
    rmSync(join(copy, CHECKED), { force: true });
    const digest = digestOf(copy);
    console.log(`Trying it on a Pi Roam ${roamVersion} of its own…`);
    const saw = [await phoneWorks(copy, source, work, env)];
    if (digestOf(copy) !== digest) stop("The copy changed while it was tried.");
    writeFileSync(join(copy, CHECKED), `${JSON.stringify({ commit, roam: roamVersion, at: new Date().toISOString(), digest, saw } satisfies Checked, null, 2)}\n`);
    if (copy === making) renameSync(making, folder);
    for (const line of saw) console.log(`ok    ${line}`);
    prune(folder);
    console.log(`\nChecked: ${basename(folder)}. To use it: live-copy.ts use ${basename(folder)}`);
  } finally {
    rmSync(making, { recursive: true, force: true });
    rmSync(work, { recursive: true, force: true });
  }
}

const freePort = () =>
  new Promise<number>((done) => {
    const server = createServer().listen(0, "127.0.0.1", () => {
      const { port } = server.address() as { port: number };
      server.close(() => done(port));
    });
  });

/** A scripted phone pairs, lists and chats with a Pi Roam that runs `copy`: the commit's own `dev-roam.ts` and `dev-client.ts`. */
async function phoneWorks(copy: string, source: string, work: string, env: Record<string, string | undefined>): Promise<string> {
  const dir = join(work, "roam");
  const ports = [await freePort(), await freePort(), await freePort(), await freePort()];
  const its = { ...env, OPPI_ROAM_DEV_DIR: dir, OPPI_ROAM_DEV_PORTS: ports.join(), OPPI_ROAM_DEV_RELEASE: build, OPPI_ROAM_DEV_PLUGIN: copy };
  const log = join(work, "roam.log");
  const server = Bun.spawn([process.execPath, join(source, "scripts/dev-roam.ts")], { env: its, stdin: "ignore", stdout: Bun.file(log), stderr: Bun.file(`${log}.errors`) });
  const end = async () => {
    server.kill("SIGTERM");
    await server.exited;
    run([node, join(build, "node_modules/@earendil-works/pi-roam/dist/pi-roam.js"), "stop", "--dir", join(dir, "pi")], { env });
  };
  const interrupted = () => void end().then(() => process.exit(130));
  process.once("SIGINT", interrupted);
  try {
    const said = () => (existsSync(log) ? readFileSync(log, "utf8") : "");
    for (const late = Date.now() + 2 * 60_000; !/^invite: /m.test(said()); await Bun.sleep(200))
      if (server.exitCode !== null || Date.now() > late) stop(`It didn't start:\n${said().slice(-1000)}${readFileSync(`${log}.errors`, "utf8").slice(-1000)}`);
    const { ok, all } = run([process.execPath, join(source, "scripts/dev-client.ts")], { env: its });
    const lines = all.split("\n");
    if (!ok) stop(`The scripted phone found something wrong:\n${lines.filter((line) => !line.startsWith("ok")).join("\n").slice(-2000)}`);
    return `A scripted phone paired, listed its sessions and opened a chat: ${lines.filter((line) => line.startsWith("ok")).length} checks`;
  } finally {
    process.off("SIGINT", interrupted);
    await end();
  }
}

/** Keeps `made`, what is in use, what was before it, and else the newest: `KEPT` in all. */
function prune(made: string): void {
  const all = readdirSync(versions).map((name) => join(versions, name)).filter((folder) => statSync(folder).isDirectory());
  const newest = all.toSorted((a, b) => (checkedOf(b)?.at ?? "").localeCompare(checkedOf(a)?.at ?? ""));
  const keep = [...new Set([made, now, before, ...newest])].filter((folder) => folder !== undefined && all.includes(folder)).slice(0, KEPT);
  for (const folder of all) if (!keep.includes(folder)) rmSync(folder, { recursive: true });
}

// use, back
/** Refuses an install a changed link would not reach. */
function linked(): string {
  if (now !== undefined) return link!;
  if (link !== undefined) stop(`${link} is a folder, not a link: move it elsewhere and link it there.`);
  const sources = (JSON.parse(roam("plugin", "sources", "--json").out || "{}") as { sources?: { label: string; plugins: string[]; running: { path?: string } | null }[] }).sources ?? [];
  const from = sources.find(({ plugins }) => plugins.includes(NAME));
  const at = join(paths.plugins[0]!, "oppi-roam");
  const command = ["pi-roam", ...which].join(" ");
  return stop(
    from === undefined
      ? `This Pi's plugin folder has no ${NAME}. Link a version there first: ln -s <version> "${at}" && ${command} apply`
      : `This Pi has ${NAME} as a plugin source, by its real folder: a changed link would not reach it. Once, move it into the plugin folder (its data stays):
  ${command} plugin remove "${from.label}"
  mkdir -p "${dirname(at)}" && ln -s "${from.running?.path ?? from.label}" "${at}"
  ${command} apply`,
  );
}

/** Refuses while the Mac keeps the Pi's files closed: a server part that starts anew then could not read them. */
function opens(): void {
  const stores = workerStores().toSorted((a, b) => b.at - a.at).slice(0, 1);
  for (const file of [join(paths.data, "oppi.mobile/devices.json"), ...stores.map(({ file }) => file)]) {
    if (!existsSync(file)) continue;
    try {
      const open = openSync(file, "r");
      readSync(open, new Uint8Array(1));
      closeSync(open);
    } catch {
      stop("Roam's files can't be opened: unlock this Mac's screen first. Nothing was changed.");
    }
  }
}

const workerStores = () => {
  const folder = join(paths.data, "workers");
  if (!existsSync(folder)) return [];
  return (readdirSync(folder, { recursive: true }) as string[])
    .filter((name) => /^store\.sqlite/.test(basename(name)))
    .flatMap((name) => {
      const at = statSync(join(folder, name), { throwIfNoEntry: false })?.mtimeMs;
      return at === undefined ? [] : [{ file: join(folder, name), at }];
    });
};

/** Refuses while a session works: one that wrote lately, or whose worker runs a command, which may be silent for long. */
function quiet(status: string): void {
  const again = "Try again once none works. Nothing was changed.";
  const last = Math.max(0, ...workerStores().map(({ at }) => at));
  if (Date.now() - last < QUIET_MS) stop(`A Roam session was at work in the last two minutes. ${again}`);
  const workers = /^\s*workers\s+(.*)$/m.exec(status)?.[1]?.match(/\d+/g) ?? [];
  const running = must(["ps", "-axo", "ppid=,command="])
    .split("\n")
    .some((line) => {
      const [, parent, program] = /^\s*(\d+)\s+(.*)$/.exec(line) ?? [];
      return workers.includes(parent!) && /^\S*sh -\w*c\b/.test(program!);
    });
  if (running) stop(`A Roam session runs a command. ${again}`);
}

/** Lets the link name `folder`, in one step. */
function point(at: string, folder: string): void {
  const next = join(dirname(at), `.${basename(at)}.new`);
  rmSync(next, { force: true });
  symlinkSync(folder, next);
  renameSync(next, at);
}

/** Lets the running Pi take what the link names; what is wrong with it then, nothing when all looks right. */
async function applied(): Promise<string[]> {
  const { ok, all } = roam("apply");
  // It exits 0 also when a part failed, and says "applied" also of a worker part that wasn't built.
  if (!ok || /failed:|needs install/.test(all)) return [`Roam didn't take it:\n${all.slice(-1500)}`];
  /** What is still wrong after a while. */
  const lasting = async (what: () => string | undefined | Promise<string | undefined>) => {
    let trouble = await what();
    for (const late = Date.now() + 15_000; trouble !== undefined && Date.now() < late; trouble = await what()) await Bun.sleep(1000);
    return trouble;
  };
  const loads = () => {
    const plugins = (JSON.parse(roam("plugin", "list", "--json").out || "{}") as { plugins?: { name: string; state: string; switch: { on: boolean } }[] }).plugins ?? [];
    const mine = plugins.find(({ name }) => name === NAME);
    if (mine === undefined || !mine.switch.on) return "The plugin is not on.";
    return mine.state === "loaded" ? undefined : `Not all of the plugin runs: Roam says "${mine.state}".`;
  };
  // "changed" is a worker part that wasn't built: no session starts. Or a mark such a one
  // left behind, which goes with the next apply.
  const loaded = (await lasting(loads)) && (roam("apply"), await lasting(loads));
  const settings = join(paths.config, `${NAME}.json`);
  const port = (existsSync(settings) ? (Bun.JSONC.parse(readFileSync(settings, "utf8")) as { port?: number }) : {}).port ?? 8798;
  const answers = await lasting(async () => {
    const answer = await fetch(`http://127.0.0.1:${port}/x/${NAME}/health`, { signal: AbortSignal.timeout(5000) }).then(({ status }) => status, () => "nothing");
    return answer === 401 ? undefined : `The phone's address answers ${answer}, not 401.`;
  });
  return [loaded, answers].filter((each) => each !== undefined);
}

const nameOf = (folder: string) => (dirname(folder) === versions ? basename(folder) : folder);

async function use(sha: string): Promise<void> {
  const at = linked();
  const folder = versionOf(sha);
  const checked = /^[0-9a-f]+$/.test(sha) ? checkedOf(folder) : undefined;
  if (checked === undefined) stop(`${sha} is not a checked version. \`status\` lists them; \`make <git ref>\` makes one.`);
  if (checked!.roam !== roamVersion) stop(`${sha} was checked with Pi Roam ${checked!.roam}, and ${roamVersion} is installed. Check it again: live-copy.ts make ${sha}`);
  if (checked!.digest !== digestOf(folder)) stop(`${sha} is not what was checked: its files changed. Remove ${folder}, then make it again.`);
  if (now === folder) stop(`${sha} is in use already.`);
  const { out: status } = roam("status");
  if (!/^running/m.test(status)) stop("Roam doesn't run. Start it first. Nothing was changed.");
  opens();
  quiet(status);

  note(now);
  point(at, folder);
  console.log(`Switched from ${nameOf(now!)} to ${sha}. Applying…`);
  const wrong = await applied();
  if (wrong.length === 0) return console.log(`${sha} is in use, and looks right.`);
  console.log(`It doesn't look right:\n${wrong.join("\n")}\nGoing back to ${nameOf(now!)}…`);
  point(at, now!);
  note(before);
  const still = await applied();
  stop(still.length === 0 ? `${sha} is not in use. ${nameOf(now!)} is again, and looks right.` : `${nameOf(now!)} is linked again, but doesn't look right either:\n${still.join("\n")}\nTry \`pi-roam restart\`.`);
}

async function back(): Promise<void> {
  const at = linked();
  if (before === undefined) return stop("There is no version before. `status` lists what there is.");
  if (!existsSync(before)) stop(`${before} is gone.`);
  opens();
  point(at, before);
  note(undefined);
  if (!/^running/m.test(roam("status").out)) return console.log(`${nameOf(before)} is linked again. Roam doesn't run: it starts with it.`);
  console.log(`Switched from ${nameOf(now!)} back to ${nameOf(before)}. Applying…`);
  const wrong = await applied();
  if (wrong.length > 0) stop(`${nameOf(before)} is linked, but doesn't look right:\n${wrong.join("\n")}\nTry \`pi-roam restart\`.`);
  console.log(`${nameOf(before)} is in use, and looks right.`);
}

function status(): void {
  console.log(`Pi Roam ${roamVersion}`);
  if (now === undefined) {
    try {
      linked();
    } catch (error) {
      console.log((error as Error).message);
    }
  } else console.log(`in use  ${nameOf(now)}\nbefore  ${before === undefined ? "none" : nameOf(before)}`);
  for (const name of existsSync(versions) ? readdirSync(versions).sort() : []) {
    const checked = checkedOf(versionOf(name));
    console.log(`${name}  ${checked === undefined ? "not checked" : `checked ${checked.at.slice(0, 16)}Z with Pi Roam ${checked.roam}${checked.roam === roamVersion ? "" : ": make it again to use it"}`}`);
  }
}

if (flags.help || command === undefined) console.log(HELP);
else
  try {
    if (command === "make" && what) await make(what);
    else if (command === "use" && what) await use(what);
    else if (command === "back") await back();
    else if (command === "status") status();
    else stop(HELP);
  } catch (error) {
    if (!(error instanceof Stop)) throw error;
    console.error(error.message);
    process.exitCode = 1;
  }
