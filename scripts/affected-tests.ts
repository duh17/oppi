#!/usr/bin/env bun
// Test selection for .githooks/pre-push: prints shell assignments for pushed paths at --base/--tip.
// Named selectors arrive in OPPI_PRE_PUSH_NAMED_TESTS.
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { basename, join, posix, resolve } from "node:path";
import { scanTestTypes, TEST_SECONDS, unaccountedTestReason } from "../clients/apple/scripts/unit-shards";
import {
  APPLE_APP_DIRS,
  APPLE_BUILD_ONLY,
  APPLE_NO_UNIT_TESTS,
  guardForPath,
  isGateCodePath,
  isIosCriticalPath,
  isProtocolBoundaryPath,
  isServerSecuritySource,
  planForPaths,
  serverBasenameCandidate,
} from "./pre-push-plan";

export type IosTestFile = { path: string; text: string; types?: string[] };

const DECL = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final|open|nonisolated|indirect)\s+)*(struct|class|enum|actor|protocol|typealias|func|let|var|extension)\s+(\w+)/gm;
/** A direct member (one indent) of a column-0 declaration; deeper lines are locals, whose names match any test. */
const MEMBER = /^(?: {4}|\t)(?! |\t)(?:.*?\s)?(?:func|let|var)\s+(\w+)/gm;
const SUITE = /^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final|open|nonisolated|indirect)\s+)*(?:struct|class|enum|actor|extension)\s+(\w+)/gm;
const APP_TYPE = /^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|final|open|nonisolated|indirect)\s+)*(?:struct|class|enum|actor|protocol|typealias)\s+(\w+)/gm;

const unique = <T>(values: Iterable<T>) => [...new Set(values)];

export function topLevelDeclarations(text: string, appDeclaredTypes: ReadonlySet<string> = new Set()): string[] {
  const names: string[] = [];
  for (const { 1: kind, 2: name, index } of text.matchAll(DECL)) {
    if (kind !== "extension") names.push(name!);
    else if (appDeclaredTypes.has(name!)) names.push(name!);
    else {
      const end = text.indexOf("\n}", index);
      names.push(...[...text.slice(index, end < 0 ? undefined : end).matchAll(MEMBER)].map((match) => match[1]!));
    }
  }
  return unique(names);
}

function wordSet(text: string): Set<string> {
  return new Set(text.match(/[A-Za-z0-9_]+/g) ?? []);
}

function namesCandidate(candidate: string, text: string, words: Set<string>): boolean {
  if (/^[A-Za-z_][A-Za-z0-9_]*$/.test(candidate)) return words.has(candidate);
  const escaped = candidate.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`(?<![A-Za-z0-9_])${escaped}(?![A-Za-z0-9_])`).test(text);
}

const short = (path: string) => path.startsWith("clients/apple/") ? path.slice("clients/apple/".length) : path;

function declaredTypes(text: string, known: ReadonlySet<string>): string[] {
  return unique([...text.matchAll(SUITE)].map((match) => match[1]!).filter((name) => known.has(name)));
}

function appFolder(rel: string): string | undefined {
  return /^(?:Oppi\/(?:Core|Features)|OppiCore)\/(\w+)\//.exec(rel)?.[1];
}

function assetInfo(rel: string): { name?: string } | null {
  const parts = rel.split("/");
  const at = parts.findIndex((part) => part.endsWith(".xcassets") || part.endsWith(".icon"));
  if (at < 0) return null;
  const container = parts[at]!;
  if (container.endsWith(".icon")) return { name: container.slice(0, -".icon".length) };
  const next = parts[at + 1];
  if (!next || next === "Contents.json") return {};
  const dot = next.indexOf(".");
  return { name: dot > 0 ? next.slice(0, dot) : next };
}

/** Recorded test seconds the gate spends on app tests; the full run after the landing (app-run.ts) has the rest. */
export const IOS_BUDGET_SECONDS = 240;

/** `notes`: what runs and why, and what is left to the full run. */
export type IosSelection =
  | { kind: "none"; notes: string[] }
  | { kind: "affected"; suites: string[]; seconds: number; totalSeconds: number; notes: string[] };

/**
 * The suites the changed paths name, within `budget`: named suites always run, then changed test files, then the
 * suites a changed critical path or the protocol boundary points to, then the others. Within each of these, the
 * suites most changed paths point to come first, the cheapest first among equals. A path that no suite covers for sure
 * (a critical path, a helper, gate code) still runs the suites it names, and says the rest is left.
 */
export function selectIos(input: {
  changedPaths: string[];
  candidatesByPath: ReadonlyMap<string, string[]>;
  testFiles: IosTestFile[];
  weights: Record<string, number>;
  unknownPaths?: readonly string[];
  namedSuites?: readonly string[];
  budget?: number;
}): IosSelection {
  const { changedPaths, candidatesByPath, weights, budget = IOS_BUDGET_SECONDS } = input;
  const unknown = new Set(input.unknownPaths ?? []);
  const named = new Set(input.namedSuites ?? []);
  const scanned = scanTestTypes(input.testFiles);
  const known = new Set(scanned.map((type) => type.name));
  const counts = new Map(scanned.map((type) => [type.name, type.tests]));
  const files = input.testFiles.map((file) => ({ ...file, types: file.types ?? declaredTypes(file.text, known), words: wordSet(file.text) }));
  const byPath = new Map(files.map((file) => [file.path, file]));
  const secondsOf = (name: string) => weights[name] ?? (counts.get(name) ?? 1) * TEST_SECONDS;
  const sum = (names: Iterable<string>) => Number([...names].reduce((total, name) => total + secondsOf(name), 0).toFixed(1));
  const totalSeconds = sum(known);
  /** Changed path -> the suites it selects. */
  const selected = new Map<string, Set<string>>();
  const changedTests = new Set<string>();
  const left: string[] = [];

  const add = (path: string, types: readonly string[]) => {
    const set = selected.get(path) ?? new Set<string>();
    for (const name of types) set.add(name);
    selected.set(path, set);
  };
  const addNaming = (path: string, candidates: readonly string[]) => {
    for (const file of files) if (candidates.some((candidate) => namesCandidate(candidate, file.text, file.words))) add(path, file.types);
  };

  for (const path of changedPaths) {
    const rel = path.startsWith("clients/apple/") ? path.slice("clients/apple/".length) : undefined;
    /** Selects what the path names; `reason`: why that is not all it may break. */
    const partly = (reason: string) => {
      left.push(`${short(path)} ${reason}`);
      addNaming(path, candidatesByPath.get(path) ?? [basename(path)]);
    };
    if (isProtocolBoundaryPath(path)) { partly("is the protocol boundary"); continue; }
    if (unknown.has(path)) { partly("is unknown to the planner"); continue; }
    if (isGateCodePath(path)) { partly("is gate code"); continue; }
    if (rel === undefined || rel.startsWith("scripts/")) continue;

    if (rel.startsWith("OppiTests/")) {
      if (rel.startsWith("OppiTests/Support/") || rel.startsWith("OppiTests/Fixtures/")) { partly("is in OppiTests/Support or Fixtures"); continue; }
      if (!path.endsWith(".swift")) { partly("is a non-Swift test input"); continue; }
      const file = byPath.get(path);
      if (!file) continue;
      add(path, file.types);
      for (const name of file.types) changedTests.add(name);
      const unaccounted = unaccountedTestReason(file.text);
      if (unaccounted) left.push(`${short(path)} has ${unaccounted}`);
      else if (file.types.length === 0) addNaming(path, candidatesByPath.get(path) ?? []);
      if (!unaccounted && !selected.get(path)?.size) left.push(`${short(path)} selects no test`);
      continue;
    }

    const buildOnly = APPLE_BUILD_ONLY.find((prefix) => rel.startsWith(prefix));
    if (rel.startsWith("OppiDebugHarness/") || buildOnly) {
      if ((buildOnly && APPLE_NO_UNIT_TESTS.includes(buildOnly)) || !path.endsWith(".swift")) continue;
      addNaming(path, candidatesByPath.get(path) ?? []);
      continue;
    }
    if (rel.endsWith(".md")) continue;

    const appPath = APPLE_APP_DIRS.some((prefix) => rel.startsWith(prefix))
      || rel === "project.yml" || rel === "Package.resolved" || /\.(xcconfig|entitlements|plist)$/.test(rel);
    if (!appPath) continue;
    const asset = assetInfo(rel);
    if (asset) {
      for (const file of files) if (file.path.startsWith("clients/apple/OppiTests/Icons/")) add(path, file.types);
      if (asset.name) addNaming(path, [asset.name]);
      continue;
    }
    if (!rel.endsWith(".swift")) { partly("is a non-Swift app input"); continue; }
    addNaming(path, candidatesByPath.get(path) ?? []);
    const folder = appFolder(rel);
    if (folder) for (const file of files) if (file.path.startsWith(`clients/apple/OppiTests/${folder}/`)) add(path, file.types);
    if (isIosCriticalPath(path)) left.push(`${short(path)} is a critical path`);
    else if (!selected.get(path)?.size) left.push(`${short(path)} selects no test`);
  }

  const pointedTo = new Map<string, number>();
  for (const name of named) pointedTo.set(name, 0);
  for (const set of selected.values()) for (const name of set) pointedTo.set(name, (pointedTo.get(name) ?? 0) + 1);
  const critical = new Set([...selected].flatMap(([path, set]) => (isIosCriticalPath(path) || isProtocolBoundaryPath(path) ? [...set] : [])));
  const rank = (name: string) => (named.has(name) ? 0 : changedTests.has(name) ? 1 : critical.has(name) ? 2 : 3);
  const ordered = [...pointedTo.keys()].sort((a, b) =>
    rank(a) - rank(b) || pointedTo.get(b)! - pointedTo.get(a)! || secondsOf(a) - secondsOf(b) || a.localeCompare(b));
  const suites: string[] = [];
  const over: string[] = [];
  let seconds = 0;
  for (const name of ordered) {
    if (!named.has(name) && seconds + secondsOf(name) > budget) { over.push(name); continue; }
    suites.push(name);
    seconds += secondsOf(name);
  }
  const notes: string[] = [];
  if (suites.length > 0) notes.push(`affected: ${plural(suites.length)}, ~${Math.round(seconds)} s of ${Math.round(totalSeconds)} s (budget ${budget} s)`);
  for (const [path, set] of selected) if (set.size > 0) notes.push(`affected: ${short(path)} -> ${plural(set.size)}`);
  if (over.length > 0) notes.push(`left to the full run, over the budget: ${plural(over.length)}, ~${Math.round(sum(over))} s: ${over.sort().join(", ")}`);
  if (left.length > 0) notes.push(`left to the full run, every other suite: ${unique(left).join("; ")}`);
  if (suites.length === 0) return { kind: "none", notes };
  return { kind: "affected", suites, seconds: sum(suites), totalSeconds, notes };
}

const plural = (count: number) => `${count} suite${count === 1 ? "" : "s"}`;

const HOST_BOOT_SUITE = /bootDurablePlugins|installDurableSessionsHooks|installServerDurableHooks|new DurableHarness\(/;

export type ServerFile = { path: string; text: string };

/** Vitest's tests: not the E2E and proxy suites, nor the plugins' own that run in `bun test`. */
const VITEST_FILE = /^server\/(?:tests|src|scripts|plugins\/(?!background-jobs\/|subagents\/|rex-panes\/)[^/]+)\/.*\.test\.ts$/;
const TYPE_IMPORT = /^\s*(?:import|export)\s+type\s[^;"']*from\s*["'][^"']+["']/gm;
const RELATIVE_LITERAL = /["'`](\.{1,2}\/[^"'`\n$]+)["'`]/g;
const PLUGIN_API: Record<string, string> = { "oppi/v1": "server/src/oppi-v1.ts", "oppi/v1/schema": "server/src/oppi-v1-schema.ts" };

/** The files of `known` that `file` loads: imports that are more than types, workers and fixtures by relative path. */
function loadedFiles(file: ServerFile, known: ReadonlySet<string>): string[] {
  const text = file.text.replace(TYPE_IMPORT, "");
  const found: string[] = [];
  for (const { 1: literal } of text.matchAll(RELATIVE_LITERAL)) {
    const path = posix.join(posix.dirname(file.path), literal!);
    const hit = [path, path.replace(/\.js$/, ".ts"), `${path}.ts`, `${path}/index.ts`].find((candidate) => known.has(candidate));
    if (hit) found.push(hit);
  }
  for (const [name, path] of Object.entries(PLUGIN_API)) if (text.includes(`"${name}"`)) found.push(path);
  return unique(found);
}

/** A test runs when it loads a changed file (1) or a file that loads one (2). The nightly suite has the rest. */
const SERVER_STEPS = 2;

export function selectServer(input: {
  changedPaths: string[];
  /** The code in server/: sources, plugins, scripts, tests and their helpers. */
  serverFiles: ServerFile[];
  pluginPackageNames?: ReadonlyMap<string, string>;
  namedServerFiles?: readonly string[];
}): { extra: string[]; notes: string[] } {
  const known = new Set([...input.serverFiles.map((file) => file.path), ...input.changedPaths]);
  const loadedBy = new Map<string, string[]>();
  for (const file of input.serverFiles) {
    for (const path of loadedFiles(file, known)) loadedBy.set(path, [...(loadedBy.get(path) ?? []), file.path]);
  }
  const present = new Set(input.serverFiles.map((file) => file.path));
  const isTest = (path: string) => present.has(path) && VITEST_FILE.test(path);
  const inTests = input.serverFiles.filter((file) => file.path.startsWith("server/tests/")).map((file) => ({ ...file, words: wordSet(file.text) }));
  const naming = (candidates: readonly string[]) =>
    inTests.filter((file) => candidates.some((candidate) => namesCandidate(candidate, file.text, file.words))).map((file) => file.path);
  const hostSuites = inTests.filter((file) => HOST_BOOT_SUITE.test(file.text)).map((file) => file.path).filter(isTest);

  const extra = new Set<string>();
  const notes: string[] = [];
  const without: string[] = [];
  const pluginIds = new Set<string>();
  for (const path of input.changedPaths) {
    const plugin = /^server\/plugins\/([^/]+)\//.exec(path)?.[1];
    if (plugin) pluginIds.add(plugin);
    const base = path.startsWith("server/scripts/") ? basename(path) : serverBasenameCandidate(path);
    const names = [...(base ? [base] : []), ...(path.startsWith("docs/oppi/") ? ["oppi-docs"] : [])];
    const reached = new Set([path]);
    let last = [path];
    const steps = isServerSecuritySource(path) ? Infinity : SERVER_STEPS;
    for (let step = 1; step <= steps && last.length > 0; step += 1) {
      const next = last.flatMap((file) => loadedBy.get(file) ?? []);
      if (step === 1 && names.length > 0) next.push(...naming(names));
      last = unique(next).filter((file) => !reached.has(file));
      for (const file of last) reached.add(file);
    }
    const tests = [...reached].filter(isTest);
    for (const file of tests) extra.add(file);
    if (tests.length > 0) notes.push(`changed: ${short(path)} -> ${tests.length} test file${tests.length === 1 ? "" : "s"}`);
    else if (path.startsWith("server/") && !plugin && !path.endsWith(".md")) without.push(path);
  }
  for (const id of pluginIds) {
    const pkg = input.pluginPackageNames?.get(id);
    const named = naming([`plugins/${id}`, `"${id}"`, `'${id}'`, ...(pkg && pkg !== id ? [`"${pkg}"`, `'${pkg}'`] : [])]).filter(isTest);
    for (const file of [...named, ...hostSuites]) extra.add(file);
    notes.push(`changed: plugin ${id} -> ${named.length} naming it, ${hostSuites.length} host-boot suite${hostSuites.length === 1 ? "" : "s"}`);
  }
  if (without.length > 0) notes.push(`no test near, left to the nightly suite: ${without.join(", ")}`);
  const named = (input.namedServerFiles ?? []).map((file) => file.replace(/^server\//, ""));
  if (named.length > 0) notes.push(`named server tests: ${named.join(", ")}`);
  return { extra: unique([...[...extra].map((file) => file.replace(/^server\//, "")), ...named]).sort(), notes };
}

export type HarnessTestFile = { path: string; text: string };

const SCRIPT_FILE = (path: string) =>
  path.startsWith("scripts/") || path.startsWith("clients/apple/scripts/") || path.startsWith(".githooks/");

export function selectHarness(input: {
  changedPaths: string[];
  harnessTests: HarnessTestFile[];
}): { tests: string[]; notes: string[]; fixtures: boolean; tsc: boolean; guards: string[] } {
  const changed = new Set(input.changedPaths);
  const tests = input.harnessTests
    .filter((file) => !changed.has(file.path))
    .map((file) => ({ ...file, words: wordSet(file.text) }));
  const selected = new Set<string>();
  const notes: string[] = [];
  const guards = new Set<string>();
  let fixtures = false;
  let tsc = false;
  for (const path of input.changedPaths) {
    if (path === ".githooks/pre-push" || path === "scripts/heavy.sh") fixtures = true;
    if (path.startsWith("clients/apple/scripts/")) tsc = true;
    const guard = guardForPath(path);
    if (guard) guards.add(guard);
    if (!SCRIPT_FILE(path)) continue;
    const base = basename(path);
    const candidates = [base];
    const fake = /^(.+)\.fake-[^/]+\.sh$/.exec(base)?.[1];
    if (fake) candidates.push(fake);
    if (/^clients\/apple\/scripts\/sim-pool[^/]*\.ts$/.test(path) && !path.endsWith(".test.ts")) {
      candidates.push("sim-pool.sh", "sim-pool.ts");
    }
    const hits = tests.filter((file) => candidates.some((candidate) => namesCandidate(candidate, file.text, file.words))).map((file) => file.path);
    if (hits.length === 0) continue;
    for (const file of hits) selected.add(file);
    notes.push(`basename: ${path} -> ${hits.length} test${hits.length === 1 ? "" : "s"}`);
  }
  return { tests: [...selected].sort(), notes, fixtures, tsc, guards: [...guards].sort() };
}

function git(root: string, args: string[], input?: Buffer | string): Buffer {
  const run = spawnSync("git", ["-C", root, ...args], { input, maxBuffer: 512 * 1024 * 1024 });
  if (run.status !== 0) throw new Error(`git ${args.join(" ")} failed: ${run.stderr?.toString() ?? ""}`);
  return run.stdout;
}

function appDeclaredTypes(root: string, tip: string): Set<string> {
  const run = spawnSync("git", [
    "-C", root, "grep", "-h", "-E",
    "(^|[^A-Za-z0-9_])(struct|class|enum|actor|protocol|typealias)[[:space:]]+[A-Za-z_]",
    tip, "--", "clients/apple/Oppi", "clients/apple/OppiCore", "clients/apple/Shared",
  ], { maxBuffer: 512 * 1024 * 1024 });
  if (run.status !== 0 && run.status !== 1) throw new Error(`git grep failed: ${run.stderr?.toString() ?? ""}`);
  return new Set([...run.stdout.toString("utf8").matchAll(APP_TYPE)].map((match) => match[1]!));
}

function readObjects(root: string, specs: string[]): Map<string, string | undefined> {
  const map = new Map<string, string | undefined>();
  const uniqueSpecs = unique(specs);
  const output = git(root, ["cat-file", "--batch"], `${uniqueSpecs.join("\n")}\n`);
  let pos = 0;
  for (const spec of uniqueSpecs) {
    const newline = output.indexOf(10, pos);
    if (newline < 0) break;
    const header = output.subarray(pos, newline).toString("utf8");
    pos = newline + 1;
    if (header.endsWith(" missing")) {
      map.set(spec, undefined);
      continue;
    }
    const size = Number(header.split(" ")[2]);
    map.set(spec, output.subarray(pos, pos + size).toString("utf8"));
    pos += size + 1;
  }
  return map;
}

function lsTree(root: string, tip: string, paths: string[]): string[] {
  return git(root, ["ls-tree", "-r", "--name-only", tip, "--", ...paths]).toString("utf8").split("\n").filter(Boolean);
}

function namedTestsFromEnv(): string[] {
  return (process.env.OPPI_PRE_PUSH_NAMED_TESTS ?? "").split(/\r?\n|\s+/).map((line) => line.trim()).filter(Boolean);
}

function weightsPathFor(root: string): string {
  const common = git(root, ["rev-parse", "--git-common-dir"]).toString("utf8").trim();
  const local = join(resolve(root, common), "oppi", "unit-shard-seconds.json");
  if (existsSync(local)) return local;
  return join(root, "clients/apple/scripts/unit-shard-seconds.json");
}

function candidatesFor(path: string, before: string | undefined, after: string | undefined, appTypes: ReadonlySet<string>): string[] {
  const base = basename(path);
  const stem = base.replace(/\.[^.]+$/, "");
  return unique([
    ...(before ? topLevelDeclarations(before, appTypes) : []),
    ...(after ? topLevelDeclarations(after, appTypes) : []),
    stem,
    ...(base !== stem ? [base] : []),
  ]);
}

if (import.meta.main) {
  const argv = process.argv.slice(2);
  const at = (flag: string) => {
    const index = argv.indexOf(flag);
    return index >= 0 ? argv[index + 1] : undefined;
  };
  const pathsFile = at("--paths0-file");
  const base = at("--base");
  const tip = at("--tip");
  if (!pathsFile || !base || !tip) {
    console.error("usage: bun scripts/affected-tests.ts --paths0-file <file> --base <rev> --tip <rev>");
    process.exit(2);
  }
  const root = process.cwd();
  const changedPaths = readFileSync(pathsFile, "utf8").split("\0").filter(Boolean);
  const plan = planForPaths(changedPaths);
  const named = namedTestsFromEnv();
  const namedIos = named.filter((selector) => selector.startsWith("OppiTests/"));
  const namedServer = named.filter((selector) => selector.startsWith("server/tests/") || selector.startsWith("tests/"));
  const namedSuites = namedIos.map((selector) => selector.split("/")[1]!).filter(Boolean);

  const changedSwift = changedPaths.filter((path) => path.startsWith("clients/apple/") && path.endsWith(".swift") && !path.startsWith("clients/apple/scripts/"));
  const changedPluginIds = unique(changedPaths.map((path) => /^server\/plugins\/([^/]+)\//.exec(path)?.[1]).filter((id): id is string => id !== undefined));
  const needIos = plan.apple !== "none" || namedIos.length > 0;
  const needServerScan = plan.server !== "none" || namedServer.length > 0
    || changedPaths.some((path) => serverBasenameCandidate(path) !== null);
  const needHarness = plan.harness;

  const iosPaths = needIos ? lsTree(root, tip, ["clients/apple/OppiTests"]).filter((path) => path.endsWith(".swift")) : [];
  const serverPaths = needServerScan ? lsTree(root, tip, ["server"]).filter((path) => /\.(?:ts|mjs|js)$/.test(path)) : [];
  const harnessTestPaths = needHarness
    ? lsTree(root, tip, ["scripts", "clients/apple/scripts"]).filter((path) => path.endsWith(".test.ts"))
    : [];
  const specs = [
    ...changedSwift.flatMap((path) => [`${base}:${path}`, `${tip}:${path}`]),
    ...changedPluginIds.map((id) => `${tip}:server/plugins/${id}/package.json`),
    ...iosPaths.map((path) => `${tip}:${path}`),
    ...serverPaths.map((path) => `${tip}:${path}`),
    ...harnessTestPaths.map((path) => `${tip}:${path}`),
  ];
  const objects = readObjects(root, specs);
  const emit = (key: string, values: readonly string[]) => {
    for (const value of values) console.log(`${key}=${value}`);
  };
  const fileText = (path: string, revision = tip) => objects.get(`${revision}:${path}`);
  const appTypes = changedSwift.length > 0 ? appDeclaredTypes(root, tip) : new Set<string>();

  console.log("ios_kind=none");
  if (needIos) {
    const candidatesByPath = new Map<string, string[]>();
    for (const path of changedSwift) {
      candidatesByPath.set(path, candidatesFor(path, fileText(path, base), fileText(path, tip), appTypes));
    }
    const weights = JSON.parse(readFileSync(weightsPathFor(root), "utf8")) as Record<string, number>;
    const iosFiles = iosPaths.map((path) => ({ path, text: fileText(path) ?? "" }));
    const selection = selectIos({
      changedPaths,
      candidatesByPath,
      testFiles: iosFiles,
      weights,
      unknownPaths: plan.unknownPaths,
      namedSuites,
    });
    console.log(`ios_kind=${selection.kind}`);
    emit("ios_note", selection.notes);
    if (selection.kind === "affected") emit("ios_suite", selection.suites);
  }

  if (needServerScan) {
    const pluginPackageNames = new Map<string, string>();
    for (const id of changedPluginIds) {
      const pkg = objects.get(`${tip}:server/plugins/${id}/package.json`);
      if (!pkg) continue;
      try {
        const name = (JSON.parse(pkg) as { name?: string }).name;
        if (name) pluginPackageNames.set(id, name);
      } catch {}
    }
    const serverFiles = serverPaths.map((path) => ({ path, text: fileText(path) ?? "" }));
    const extras = selectServer({
      changedPaths,
      serverFiles,
      pluginPackageNames,
      namedServerFiles: namedServer,
    });
    emit("server_note", extras.notes);
    emit("server_extra", extras.extra);
  }

  if (needHarness) {
    const harnessFiles = harnessTestPaths.map((path) => ({ path, text: fileText(path) ?? "" }));
    const selection = selectHarness({ changedPaths, harnessTests: harnessFiles });
    emit("harness_note", selection.notes);
    emit("harness_test", selection.tests);
    emit("harness_guard", selection.guards);
    console.log(`harness_fixtures=${selection.fixtures ? 1 : 0}`);
    console.log(`harness_tsc=${selection.tsc ? 1 : 0}`);
  } else {
    console.log("harness_fixtures=0");
    console.log("harness_tsc=0");
  }
}
