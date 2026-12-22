#!/usr/bin/env bun
// Test selection for .githooks/pre-push: prints shell assignments for pushed paths at --base/--tip.
// Named selectors arrive in OPPI_PRE_PUSH_NAMED_TESTS.
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { basename, join, relative, resolve } from "node:path";
import { scanTestTypes, TEST_SECONDS, unaccountedTestReason } from "../clients/apple/scripts/unit-shards";
import {
  APPLE_APP_DIRS,
  APPLE_BUILD_ONLY,
  APPLE_NO_UNIT_TESTS,
  guardForPath,
  isGateCodePath,
  isIosCriticalPath,
  isProtocolBoundaryPath,
  planForPaths,
  serverBasenameCandidate,
  serverFullReason,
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

export type IosSelection =
  | { kind: "full"; reasons: string[] }
  | { kind: "none" }
  | { kind: "affected"; suites: string[]; seconds: number; totalSeconds: number; notes: string[] };

export function selectIos(input: {
  changedPaths: string[];
  candidatesByPath: ReadonlyMap<string, string[]>;
  testFiles: IosTestFile[];
  weights: Record<string, number>;
  unknownPaths?: readonly string[];
  namedSuites?: readonly string[];
}): IosSelection {
  const { changedPaths, candidatesByPath, weights } = input;
  const unknown = new Set(input.unknownPaths ?? []);
  const namedSuites = input.namedSuites ?? [];
  const scanned = scanTestTypes(input.testFiles);
  const known = new Set(scanned.map((type) => type.name));
  const counts = new Map(scanned.map((type) => [type.name, type.tests]));
  const files = input.testFiles.map((file) => {
    const types = file.types ?? declaredTypes(file.text, known);
    return { ...file, types, words: wordSet(file.text) };
  });
  const byPath = new Map(files.map((file) => [file.path, file]));
  const selected = new Map<string, Set<string>>();
  const fullReasons: string[] = [];
  const totalSeconds = Number(scanned.reduce((sum, type) => sum + (weights[type.name] ?? type.tests * TEST_SECONDS), 0).toFixed(1));

  const addTypes = (typeNames: Iterable<string>, reason: string) => {
    const set = selected.get(reason) ?? new Set<string>();
    for (const name of typeNames) set.add(name);
    selected.set(reason, set);
  };
  const addFile = (file: { types: string[] }, reason: string) => addTypes(file.types, reason);
  const selectByName = (candidates: readonly string[], reason: string) => {
    let hits = 0;
    for (const file of files) {
      if (candidates.some((candidate) => namesCandidate(candidate, file.text, file.words))) {
        addFile(file, reason);
        hits += file.types.length;
      }
    }
    return hits;
  };
  const selectFileCandidates = (path: string) => {
    const candidates = candidatesByPath.get(path) ?? [];
    return candidates.length > 0 ? selectByName(candidates, short(path)) : 0;
  };

  for (const path of changedPaths) {
    const boundary = isProtocolBoundaryPath(path);
    if (boundary || unknown.has(path)) {
      fullReasons.push(`${short(path)} ${boundary ? "is the protocol boundary" : "is unknown to the planner"}`);
      continue;
    }
    if (isGateCodePath(path)) {
      fullReasons.push(`${short(path)} is gate code`);
      continue;
    }
    if (!path.startsWith("clients/apple/")) continue;
    const rel = path.slice("clients/apple/".length);
    const full = (reason: string) => fullReasons.push(`${short(path)} ${reason}`);
    if (rel.startsWith("scripts/")) continue;

    if (rel.startsWith("OppiTests/")) {
      if (rel.startsWith("OppiTests/Support/") || rel.startsWith("OppiTests/Fixtures/")) {
        full("is in OppiTests/Support or Fixtures");
        continue;
      }
      if (!path.endsWith(".swift")) {
        full("is a non-Swift test input");
        continue;
      }
      const file = byPath.get(path);
      if (!file) continue;
      const unaccounted = unaccountedTestReason(file.text);
      if (unaccounted) {
        full(`has ${unaccounted}`);
        continue;
      }
      if (file.types.length > 0) {
        addFile(file, short(path));
        continue;
      }
      if (selectFileCandidates(path) === 0) full("selects no test");
      continue;
    }

    const buildOnly = APPLE_BUILD_ONLY.find((prefix) => rel.startsWith(prefix));
    if (rel.startsWith("OppiDebugHarness/") || buildOnly) {
      if ((buildOnly && APPLE_NO_UNIT_TESTS.includes(buildOnly)) || !path.endsWith(".swift")) continue;
      selectFileCandidates(path);
      continue;
    }
    if (rel.endsWith(".md")) continue;

    const appPath = APPLE_APP_DIRS.some((prefix) => rel.startsWith(prefix))
      || rel === "project.yml" || rel === "Package.resolved" || /\.(xcconfig|entitlements|plist)$/.test(rel);
    if (!appPath) continue;
    if (isIosCriticalPath(path)) {
      full("is a critical path");
      continue;
    }
    const asset = assetInfo(rel);
    if (asset) {
      for (const file of files) {
        if (file.path.startsWith("clients/apple/OppiTests/Icons/")) addFile(file, short(path));
      }
      if (asset.name) selectByName([asset.name], short(path));
      continue;
    }
    if (rel.endsWith(".swift")) {
      let hits = selectFileCandidates(path);
      const folder = appFolder(rel);
      if (folder) {
        for (const file of files) {
          if (!file.path.startsWith(`clients/apple/OppiTests/${folder}/`)) continue;
          addFile(file, short(path));
          hits += file.types.length;
        }
      }
      if (hits === 0) full("selects no test");
      continue;
    }
    full("is a non-Swift app input");
  }

  if (namedSuites.length > 0) addTypes(namedSuites, "named tests");
  const reasons = unique(fullReasons);
  if (reasons.length > 0) return { kind: "full", reasons };

  const suites = unique([...selected.values()].flatMap((set) => [...set]));
  if (suites.length === 0) return { kind: "none" };
  const seconds = Number(suites.reduce((sum, name) => sum + (weights[name] ?? (counts.get(name) ?? 1) * TEST_SECONDS), 0).toFixed(1));
  if (totalSeconds > 0 && seconds > totalSeconds * 0.6) {
    return { kind: "full", reasons: [`selection weighs ~${Math.round(seconds)} s of ${Math.round(totalSeconds)} s (> 60% of the suite)`] };
  }
  const notes = [`affected: ${suites.length} suites, ~${Math.round(seconds)} s of ${Math.round(totalSeconds)} s`];
  for (const [reason, set] of selected) {
    if (set.size > 0) notes.push(`affected: ${reason} -> ${set.size} suite${set.size === 1 ? "" : "s"}`);
  }
  return { kind: "affected", suites, seconds, totalSeconds, notes };
}

const HOST_BOOT_SUITE = /bootDurablePlugins|installDurableSessionsHooks|installServerDurableHooks|new DurableHarness\(/;

export type ServerTestFile = { path: string; text: string };

export function selectServerExtras(input: {
  changedPaths: string[];
  serverTests: ServerTestFile[];
  pluginPackageNames?: ReadonlyMap<string, string>;
  namedServerFiles?: readonly string[];
}): { extra: string[]; notes: string[] } {
  const tests = input.serverTests.map((file) => ({ ...file, words: wordSet(file.text) }));
  const extra = new Set<string>();
  const notes: string[] = [];
  const add = (files: string[]) => { for (const file of files) extra.add(file); };
  const selectByName = (candidates: readonly string[]): string[] =>
    tests
      .filter((file) => candidates.some((candidate) => namesCandidate(candidate, file.text, file.words)))
      .map((file) => file.path.replace(/^server\//, ""));

  const hostSuites = tests.filter((file) => HOST_BOOT_SUITE.test(file.text)).map((file) => file.path.replace(/^server\//, ""));
  const pluginIds = new Set<string>();
  for (const path of input.changedPaths) {
    const plugin = /^server\/plugins\/([^/]+)\//.exec(path)?.[1];
    if (plugin) {
      pluginIds.add(plugin);
      continue;
    }
    const script = /^server\/scripts\/([^/]+)$/.exec(path)?.[1];
    const base = serverBasenameCandidate(path);
    const oppiDocs = path.startsWith("docs/oppi/");
    const candidates = [
      ...(script ? [script, script.replace(/\.[^.]+$/, "")] : []),
      ...(base ? [base] : []),
      ...(oppiDocs ? ["oppi-docs"] : []),
    ];
    if (candidates.length === 0) continue;
    const hits = selectByName(candidates);
    add(hits);
    if (hits.length > 0) notes.push(`changed: ${short(path)} -> ${hits.length} test${hits.length === 1 ? "" : "s"} naming it`);
  }
  for (const id of pluginIds) {
    const pkg = input.pluginPackageNames?.get(id);
    const named = selectByName([
      `plugins/${id}`,
      `"${id}"`,
      `'${id}'`,
      ...(pkg && pkg !== id ? [`"${pkg}"`, `'${pkg}'`] : []),
    ]);
    add(named);
    add(hostSuites);
    notes.push(`changed: plugin ${id} -> ${named.length} naming it, ${hostSuites.length} host-boot suite${hostSuites.length === 1 ? "" : "s"}`);
  }
  const named = (input.namedServerFiles ?? []).map((file) => file.replace(/^server\//, ""));
  add(named);
  if (named.length > 0) notes.push(`named server tests: ${named.join(", ")}`);
  return { extra: [...extra].sort(), notes: unique(notes) };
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

export function parseVitestList(root: string, text: string): string[] {
  let data: unknown;
  try {
    data = JSON.parse(text);
  } catch (error) {
    throw new Error(`vitest list output is not JSON: ${(error as Error).message}`);
  }
  if (!Array.isArray(data)) throw new Error("vitest list output is not an array");
  return data.map((row) => {
    const file = typeof row === "string" ? row : (row as { file?: unknown } | null)?.file;
    if (typeof file !== "string" || file === "") throw new Error("vitest list row has no file");
    return relative(root, file).replace(/\\/g, "/");
  });
}

if (import.meta.main) {
  const argv = process.argv.slice(2);
  if (argv[0] === "--parse-vitest-list") {
    if (!argv[1]) {
      console.error("usage: affected-tests.ts --parse-vitest-list <server-root>");
      process.exit(2);
    }
    try {
      for (const file of parseVitestList(argv[1], readFileSync(0, "utf8"))) console.log(file);
    } catch (error) {
      console.error(error instanceof Error ? error.message : String(error));
      process.exit(1);
    }
    process.exit(0);
  }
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
  const needServerScan = plan.server !== "full" && (changedPluginIds.length > 0
    || changedPaths.some((path) => path.startsWith("server/scripts/"))
    || changedPaths.some((path) => serverBasenameCandidate(path) !== null || path.startsWith("docs/oppi/"))
    || namedServer.length > 0);
  const needHarness = plan.harness;

  const iosPaths = needIos ? lsTree(root, tip, ["clients/apple/OppiTests"]).filter((path) => path.endsWith(".swift")) : [];
  const serverTestPaths = needServerScan ? lsTree(root, tip, ["server/tests"]).filter((path) => path.endsWith(".test.ts")) : [];
  const harnessTestPaths = needHarness
    ? lsTree(root, tip, ["scripts", "clients/apple/scripts"]).filter((path) => path.endsWith(".test.ts"))
    : [];
  const specs = [
    ...changedSwift.flatMap((path) => [`${base}:${path}`, `${tip}:${path}`]),
    ...changedPluginIds.map((id) => `${tip}:server/plugins/${id}/package.json`),
    ...iosPaths.map((path) => `${tip}:${path}`),
    ...serverTestPaths.map((path) => `${tip}:${path}`),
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
    if (selection.kind === "full") emit("ios_note", selection.reasons.map((reason) => `full: ${reason}`));
    else if (selection.kind === "affected") {
      emit("ios_note", selection.notes);
      emit("ios_suite", selection.suites);
    }
  }

  if (plan.server === "full") {
    const reasons = unique(changedPaths.map((path) => serverFullReason(path)).filter((reason): reason is string => reason !== null));
    emit("server_note", [...reasons.map((reason) => `full: ${reason}`), ...plan.unknownPaths.map((path) => `full: ${path} is unknown to the planner`)]);
    if (reasons.length === 0 && plan.unknownPaths.length === 0) console.log("server_note=full: the change requires the whole suite");
  } else if (needServerScan) {
    const pluginPackageNames = new Map<string, string>();
    for (const id of changedPluginIds) {
      const pkg = objects.get(`${tip}:server/plugins/${id}/package.json`);
      if (!pkg) continue;
      try {
        const name = (JSON.parse(pkg) as { name?: string }).name;
        if (name) pluginPackageNames.set(id, name);
      } catch {}
    }
    const serverTests = serverTestPaths.map((path) => ({ path, text: fileText(path) ?? "" }));
    const extras = selectServerExtras({
      changedPaths,
      serverTests,
      pluginPackageNames,
      namedServerFiles: namedServer,
    });
    emit("server_note", extras.notes);
    emit("server_extra", extras.extra);
    if (plan.server === "changed" && extras.notes.length === 0) console.log("server_note=changed: Vitest --changed only");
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
