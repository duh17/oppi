#!/usr/bin/env bun
// Packs the Pi Roam plugins from a clean checkout of one commit, and refuses what must not
// be published. It uploads nothing: `npm publish` takes the tarballs it writes, never a plugin's
// folder, whose `.npmrc` turns `prepack` off and whose package.json has devDependencies.
//
// The output folder gets:
//   npm/<name>-<version>.tgz            what goes to npm
//   download/<name>-<version>.tgz       the same files, for a Pi Roam without npm: unpacks to <name>/
//   download/<name>-<version>.tgz.sha256
//   INSTALL.md                          the commands for both, for the release page
//   SHA256SUMS                          `shasum -a 256 -c SHA256SUMS` checks them all
import { createHash } from "node:crypto";
import {
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join, posix, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { findHomePathViolations } from "../../server/scripts/check-home-paths";

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const GITHUB = "https://github.com/duh17/oppi";
const ROAM = "node_modules/@earendil-works/pi-roam/dist/pi-roam.js";
export const ROAM_PLUGINS = ["oppi-roam", "oppi-schedule", "oppi-agents"] as const;
/** The oldest Pi Roam the plugins support. What `latest` names on npm must install there. */
export const ROAM_FLOOR = "1.10.0";
export const pluginFolder = (name: string): string => `pi-extensions/${name}`;

/** The three places that name a plugin's version; "" where there is none. */
export function versionsOf(read: (file: string) => string | undefined): Record<string, string> {
  const json = (file: string) =>
    (JSON.parse(read(file) ?? "{}") as { version?: string }).version ?? "";
  return {
    "package.json": json("package.json"),
    "plugin.json": json("plugin.json"),
    "CHANGELOG.md": /^## \[([^\]]+)\]/m.exec(read("CHANGELOG.md") ?? "")?.[1] ?? "",
  };
}

export function versionProblems(versions: Record<string, string>): string[] {
  const { "package.json": version = "", ...others } = versions;
  const problems = /^\d+\.\d+\.\d+$/.test(version) ? [] : [`package.json's version is "${version}"`];
  for (const [file, other] of Object.entries(others)) {
    if (other !== version) problems.push(`${file} says ${other || "no version"}, package.json ${version}`);
  }
  return problems;
}

/** The npm tag a package gets: a plain `npm:<name>` offers an older Pi Roam only what `latest` names. */
export function npmTag(manifest: { peerDependencies?: Record<string, string> }): "latest" | "next" {
  const range = manifest.peerDependencies?.["@earendil-works/pi-roam"];
  if (!range) throw new Error("package.json doesn't say which Pi Roam it needs");
  return Bun.semver.satisfies(ROAM_FLOOR, range) ? "latest" : "next";
}

/** The npm packages whose code is in a bundle: esbuild names each file it takes in a comment. */
export function bundledPackages(code: string): string[] {
  return [
    ...new Set(
      [...code.matchAll(/node_modules\/((?:@[\w.-]+\/)?[\w.-]+)\//g)].map((match) => match[1]!),
    ),
  ].sort();
}

/** The relative imports of a package's code that lead to none of its `files`. */
export function lostImports(files: ReadonlyMap<string, string>): string[] {
  const lost: string[] = [];
  for (const [file, text] of files) {
    if (!/(?<!\.d)\.[jt]sx?$/.test(file)) continue;
    const loader = file.endsWith("x") ? "tsx" : "ts";
    for (const { path } of new Bun.Transpiler({ loader }).scanImports(text.replace(/^#!.*/, ""))) {
      if (/^\.\.?\//.test(path) && !files.has(posix.join(posix.dirname(file), path))) lost.push(`${file} imports ${path}, which is not in the package`);
    }
  }
  return lost;
}

/** What keeps a package from being published. `files` by their path in it; `tracked`: those in the commit. */
export function packageProblems(input: {
  files: ReadonlyMap<string, string>;
  tracked: ReadonlySet<string>;
  /** Folders of this computer that no file may name. */
  folders: readonly string[];
}): string[] {
  const { files, tracked, folders } = input;
  const problems = versionProblems(versionsOf((file) => files.get(file)));
  const manifest = JSON.parse(files.get("package.json") ?? "{}") as { devDependencies?: object };
  if (manifest.devDependencies) problems.push("package.json has devDependencies");
  for (const file of ["README.md", "LICENSE"]) if (!files.has(file)) problems.push(`${file} is missing`);


  problems.push(...lostImports(files));

  const notices = files.get("THIRD_PARTY_NOTICES.md") ?? "";
  for (const [file, text] of files) {
    const built = /^core\/[\w-]+\.js$/.test(file);
    if (!built && !tracked.has(file)) problems.push(`${file} is not in the commit`);
    const home = findHomePathViolations(file, text)[0]?.text ?? /\/home\/[a-z][\w.-]*/.exec(text)?.[0];
    if (home) problems.push(`${file} has a full home path: ${home}`);
    else if (folders.some((folder) => text.includes(folder))) problems.push(`${file} names a folder of this computer`);
    if (!built) continue;
    for (const name of bundledPackages(text)) {
      if (!notices.includes(`\`${name}\``)) problems.push(`${file} has code of ${name}, which THIRD_PARTY_NOTICES.md doesn't name`);
    }
  }
  return problems;
}

/** What people type, for the release page. */
export function installText(version: string, plugins: readonly { name: string; title: string }[]): string {
  const block = (...lines: string[]) => ["```sh", ...lines, "```"].join("\n");
  const download = ({ name, title }: { name: string; title: string }) => {
    const file = `${name}-${version}.tgz`;
    const url = `${GITHUB}/releases/download/v${version}/${file}`;
    return `**${title}**

${block(
  // One chain: nothing is unpacked or installed after a step that failed.
  'cd "$(mktemp -d)" &&',
  `curl -fsSL -O ${url} -O ${url}.sha256 &&`,
  `(sha256sum -c ${file}.sha256 || shasum -a 256 -c ${file}.sha256) &&`,
  `mkdir -p ~/.local/share && rm -rf ~/.local/share/${name} && tar -xzf ${file} -C ~/.local/share &&`,
  `pi-roam plugin install ~/.local/share/${name}`,
)}`;
  };
  return `# Oppi's plugins for Pi Roam ${version}

They need Pi Roam ${ROAM_FLOOR.replace(/\.0$/, "")} or newer, running. Take the ones you want.

${block(...plugins.map(({ name }) => `pi-roam plugin install npm:${name}`))}

## When Pi Roam says "npm isn't available to this Pi"

Download the plugin, check it, unpack it and install the folder. Leave the folder where it is: Pi Roam runs the plugin from there.

${plugins.map(download).join("\n\n")}

Pi Roam doesn't look for updates of a folder. To update, remove the plugin and install the new version, with its commands above. What the plugin keeps, such as your schedules and paired phones, stays. To remove, for example:

${block(`pi-roam plugin remove ~/.local/share/${plugins[0]!.name}`, `rm -r ~/.local/share/${plugins[0]!.name}`)}
`;
}

// A user's npm config may hold back new releases (`before`, `min-release-age`), as in npm-published.ts.
function buildEnv(): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value === undefined || /^npm_config_(before|min_release_age)$/i.test(key)) continue;
    env[key] = value;
  }
  return env;
}

function run(cmd: string[], cwd: string): string {
  console.log(`+ ${cmd.join(" ")}`);
  const result = Bun.spawnSync(cmd, { cwd, env: buildEnv(), stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  const stdout = result.stdout.toString();
  if (result.exitCode !== 0) {
    throw new Error(`${cmd.join(" ")} exited ${result.exitCode}\n${`${stdout}${result.stderr}`.slice(-6000)}`);
  }
  return stdout;
}

const sha256 = (path: string): string => createHash("sha256").update(readFileSync(path)).digest("hex");

function filesIn(folder: string): Map<string, string> {
  const files = (readdirSync(folder, { recursive: true }) as string[]).filter((file) => statSync(join(folder, file)).isFile());
  return new Map(files.sort().map((file) => [file, readFileSync(join(folder, file), "utf8")]));
}

function refuse(name: string, problems: string[]): void {
  if (problems.length > 0) throw new Error(`${name} can't be published:\n${problems.map((each) => `- ${each}`).join("\n")}`);
}

function main(args: string[]): void {
  const usage = "Usage: bun scripts/release/roam-plugins.ts [<commit>] [--out <new folder>]";
  let ref = "";
  let out = "";
  for (let index = 0; index < args.length; index += 1) {
    const arg = args[index]!;
    if (arg === "--out") out = resolve(args[++index] ?? "");
    else if (arg.startsWith("-")) throw new Error(usage);
    else ref = arg;
  }
  // The example and no-watch.mts are packed nowhere: the plugins' tests need them.
  const sources = [...ROAM_PLUGINS.map(pluginFolder), "pi-extensions/example-recipes", "pi-extensions/no-watch.mts", "server", "protocol"];
  const uncommitted = ref ? "" : run(["git", "status", "--porcelain", "--", ...sources], ROOT);
  if (uncommitted) throw new Error(`Commit these first, or name the commit to pack:\n${uncommitted}`);
  const commit = run(["git", "rev-parse", "--verify", `${ref || "HEAD"}^{commit}`], ROOT).trim();
  const stamp = new Date().toISOString().replace(/[-:]|\..*/g, "").replace("T", "-");
  out ||= join(process.env.OPPI_ROOT ?? ROOT, ".pi/reports/roam-plugins", `${stamp}-${commit.slice(0, 9)}`);
  if (existsSync(out)) throw new Error(`${out} is there already`);

  const work = realpathSync(mkdtempSync(join(tmpdir(), "oppi-plugins-")));
  try {
    const checkout = join(work, "oppi");
    const made = join(work, "out");
    for (const folder of [checkout, join(made, "npm"), join(made, "download")]) mkdirSync(folder, { recursive: true });
    run(["git", "archive", "--output", join(work, "source.tar"), commit, ...sources], ROOT);
    run(["tar", "-xf", join(work, "source.tar"), "-C", checkout], work);

    // Known before anything is built. Its own files are all there are yet.
    const tracked = new Map(ROAM_PLUGINS.map((name) => [name, filesIn(join(checkout, pluginFolder(name)))]));
    for (const name of ROAM_PLUGINS) refuse(name, versionProblems(versionsOf((file) => tracked.get(name)!.get(file))));
    const versions = new Set(ROAM_PLUGINS.map((name) => versionsOf((file) => tracked.get(name)!.get(file))["package.json"]!));
    if (versions.size > 1) throw new Error(`The plugins have different versions: ${[...versions].join(", ")}`);
    const [version] = versions as Set<string>;

    const install = ["--ignore-scripts", "--no-audit", "--no-fund"];
    run(["npm", "ci", ...install], join(checkout, "server"));
    // All of them before the first is checked: one's tests use another's code.
    for (const name of ROAM_PLUGINS) run(["npm", "install", ...install], join(checkout, pluginFolder(name)));
    const plugins = ROAM_PLUGINS.map((name) => {
      const source = join(checkout, pluginFolder(name));
      const manifest = JSON.parse(readFileSync(join(source, "package.json"), "utf8")) as { devDependencies?: object; peerDependencies?: Record<string, string> };
      const tag = npmTag(manifest);
      // Pi Roam would read what each of them needs at every install, for nothing.
      delete manifest.devDependencies;
      writeFileSync(join(source, "package.json"), `${JSON.stringify(manifest, null, 2)}\n`);
      // `prepack` builds and runs the plugin's checks.
      run(["npm", "pack", "--ignore-scripts=false", "--pack-destination", join(made, "npm")], source);

      const file = `${name}-${version}`;
      run(["tar", "-xzf", join(made, "npm", `${file}.tgz`), "-C", work], work);
      const unpacked = join(work, name);
      cpSync(join(work, "package"), unpacked, { recursive: true });
      rmSync(join(work, "package"), { recursive: true });
      const files = filesIn(unpacked);
      refuse(name, packageProblems({ files, tracked: new Set(tracked.get(name)!.keys()), folders: [homedir(), work] }));
      run(["node", join(source, ROAM), "plugin", "check", unpacked], work);
      // From the tarball itself, so no name or time of this computer comes in.
      const download = join(made, "download", `${file}.tgz`);
      run(["bsdtar", "-czf", download, "-s", `,^package/,${name}/,`, `@${join(made, "npm", `${file}.tgz`)}`], work);
      writeFileSync(`${download}.sha256`, `${sha256(download)}  ${file}.tgz\n`);
      return { name, tag, title: (JSON.parse(files.get("plugin.json")!) as { title: string }).title };
    });

    writeFileSync(join(made, "INSTALL.md"), installText(version!, plugins));
    const sums = [...filesIn(made).keys()].map((file) => `${sha256(join(made, file))}  ${file}\n`);
    writeFileSync(join(made, "SHA256SUMS"), sums.join(""));
    cpSync(made, out, { recursive: true });
    const publish = plugins.map(({ name, tag }) => `npm publish ./npm/${name}-${version}.tgz --tag ${tag}`);
    console.log(`\n${sums.join("")}\nPacked ${version} from ${commit} into ${out}\nWith a yes for it, from there:\n${publish.join("\n")}`);
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
}

if (import.meta.main) {
  try {
    main(Bun.argv.slice(2));
  } catch (error) {
    console.error(`error: ${error instanceof Error ? error.message : String(error)}`);
    process.exit(1);
  }
}
