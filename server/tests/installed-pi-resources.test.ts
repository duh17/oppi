/**
 * Lists of a folder's Pi resources, checked by effect: programs that record their runs stand in
 * for the package managers, and the lists must hold the same rows without any project-named run.
 */
import {
  chmodSync,
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { RouteHandler, type RouteContext } from "../src/routes/index.js";
import { loadDurableProjectResources } from "../src/durable-project-resources.js";
import { resolveInstallKind, resolveInstallKindAsync } from "../src/install-kind.js";
import { fetchLatestPublishedVersion } from "../src/server-update.js";
import type { Workspace } from "../src/types.js";
import { makeResponse, makeRouteSessions } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

let root: string;
let agentDir: string;
let project: string;

function write(path: string, content: string | object): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, typeof content === "string" ? content : JSON.stringify(content));
}

/** A program that logs its name, arguments and folder; `body` runs after that. */
function program(name: string, body = "exit 1"): string {
  const path = join(root, "bin", name);
  const log = (file: string, text: string) => `echo "${text}" >> "${join(root, file)}"`;
  write(
    path,
    ["#!/bin/sh", log("runs.log", `${name} $*`), log("folders.log", "$(pwd -P)"), body, ""].join(
      "\n",
    ),
  );
  chmodSync(path, 0o755);
  return path;
}

function logged(file: string): string[] {
  const log = join(root, file);
  return existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : [];
}
const runs = () => logged("runs.log");
/** The folder of each run, in the order of `runs()`. */
const folders = () => logged("folders.log");

function skill(dir: string, name: string): void {
  write(join(dir, name, "SKILL.md"), `---\nname: ${name}\ndescription: ${name}\n---\nBody\n`);
}

/** A package with one prompt, one Skill and one extension, all called after `name`. */
function packageAt(dir: string, name: string): void {
  write(join(dir, "package.json"), { name, version: "1.0.0" });
  write(join(dir, "prompts", `${name}-prompt.md`), "Prompt\n");
  skill(join(dir, "skills"), `${name}-skill`);
  write(join(dir, "extensions", `${name}-extension.ts`), "export default function () {}\n");
}

beforeEach(() => {
  root = makeTempDir("oppi-installed-resources-");
  agentDir = join(root, "home", ".pi", "agent");
  project = join(root, "project");
  vi.stubEnv("HOME", join(root, "home"));
  vi.stubEnv("PI_CODING_AGENT_DIR", agentDir);
  vi.stubEnv("PI_OFFLINE", undefined);
  program("git");
  program("npm");
  vi.stubEnv("PATH", `${join(root, "bin")}:${process.env.PATH}`);

  // The user's own package, found only through the user's npm command.
  const globalRoot = join(root, "global", "node_modules");
  packageAt(join(globalRoot, "user-pkg"), "user");
  write(join(agentDir, "settings.json"), {
    npmCommand: [program("user-npm", `[ "$1" = root ] && echo "${globalRoot}" || exit 1`)],
    packages: ["npm:user-pkg", "npm:user-missing"],
  });

  write(join(project, ".pi", "settings.json"), {
    npmCommand: [program("project-npm")],
    packages: ["npm:installed-pkg", "npm:missing-pkg", "git:example.invalid/a/missing"],
  });
  packageAt(join(project, ".pi", "npm", "node_modules", "installed-pkg"), "installed");
  write(join(project, ".pi", "prompts", "own-prompt.md"), "Prompt\n");
  write(join(project, ".pi", "extensions", "own-extension.ts"), "export default function () {}\n");
  skill(join(project, ".pi", "skills"), "own-skill");
});

afterEach(() => {
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
  vi.resetModules();
});

async function get(runtime: "host" | "sandbox", path: string): Promise<Record<string, unknown>> {
  const workspace = { id: "w1", name: "w", runtime, hostMount: project } as Workspace;
  const routes = new RouteHandler({
    sessions: makeRouteSessions(),
    storage: {
      getWorkspace: () => workspace,
      listWorkspaces: () => [workspace],
      getDataDir: () => root,
    },
  } as unknown as RouteContext);
  const res = makeResponse();
  const url = new URL(path, "http://localhost");
  await routes.dispatch("GET", url.pathname, url, {} as never, res as never);
  expect(res.statusCode, res.body).toBe(200);
  return JSON.parse(res.body) as Record<string, unknown>;
}

/** Runs other than the user's own npm answering where its global packages are. */
const otherRuns = () => runs().filter((run) => run !== "user-npm root -g");

const DECISIONS = [
  ["a host folder without a trust decision", "host", undefined],
  ["a trusted host folder", "host", true],
  ["a sandbox", "sandbox", undefined],
] as const;

describe.each(DECISIONS)("lists of %s", (_name, runtime, trusted) => {
  beforeEach(() => {
    if (trusted !== undefined) write(join(agentDir, "trust.json"), { [project]: trusted });
  });

  it("quick actions show installed prompts and install nothing", async () => {
    const { actions } = (await get(runtime, "/workspaces/w1/quick-actions")) as {
      actions: { promptTemplateName: string; sourceScope: string }[];
    };
    expect(otherRuns()).toEqual([]);
    expect(actions.map((action) => [action.promptTemplateName, action.sourceScope]).sort()).toEqual(
      [
        ["installed-prompt", "project"],
        ["own-prompt", "project"],
        ["user-prompt", "user"],
      ],
    );
  });

  it("Skills, a Skill's detail and extensions run only the user's npm", async () => {
    const { skills } = (await get(runtime, "/skills?workspaceId=w1")) as {
      skills: { name: string }[];
    };
    const { extensions } = (await get(runtime, "/extensions?workspaceId=w1")) as {
      extensions: { name: string }[];
    };
    await get(runtime, `/skills/own-skill?cwd=${encodeURIComponent(project)}`);
    await get(runtime, `/skills/own-skill/file?path=SKILL.md&cwd=${encodeURIComponent(project)}`);
    expect(otherRuns()).toEqual([]);
    expect(skills.map((row) => row.name)).toEqual(["installed-skill", "own-skill", "user-skill"]);
    expect(extensions.map((row) => row.name)).toEqual(
      expect.arrayContaining(["installed-extension", "own-extension", "user-extension"]),
    );
  });
});

it("a distrusted folder's prompts stay listed, and nothing it names runs", async () => {
  write(join(agentDir, "trust.json"), { [project]: false });
  const { actions } = (await get("host", "/workspaces/w1/quick-actions")) as {
    actions: { promptTemplateName: string }[];
  };
  expect(otherRuns()).toEqual([]);
  expect(actions.map((action) => action.promptTemplateName).sort()).toEqual([
    "installed-prompt",
    "own-prompt",
    "user-prompt",
  ]);
});

it("a trusted session start still installs with the project's command", async () => {
  await loadDurableProjectResources({ hostCwd: project, agentDir, projectTrusted: true });
  expect(runs().some((run) => run.startsWith("project-npm install missing-pkg "))).toBe(true);
  expect(runs().some((run) => run.startsWith("git clone "))).toBe(true);
});

describe("a server started in a project folder", () => {
  const testFolder = process.cwd();
  let home: string;
  beforeEach(() => {
    home = realpathSync(join(root, "home"));
    process.chdir(project);
  });
  afterEach(() => process.chdir(testFolder));

  it("the server's own Skill list holds the folder's Skills and runs none of its commands", async () => {
    vi.resetModules();
    const { SkillRegistry } = await import("../src/skills.js");
    const registry = new SkillRegistry();
    await registry.resolvePackageSkills();
    registry.scan();
    expect(otherRuns()).toEqual([]);
    expect(
      registry
        .list()
        .map((row) => row.name)
        .sort(),
    ).toEqual(["installed-skill", "own-skill", "user-skill"]);
  });

  it.each(["host", "sandbox"] as const)(
    "runs npm from home for the lists of a %s",
    async (kind) => {
      await get(kind, "/workspaces/w1/quick-actions");
      await get(kind, "/skills?workspaceId=w1");
      await get(kind, "/extensions?workspaceId=w1");
      expect(folders()).toEqual([home, home, home]);
      expect(process.cwd()).toBe(realpathSync(project));
    },
  );

  it("installs from home at a session start, and a clone's packages in the clone", async () => {
    program("git", `mkdir -p "$3" && echo '{}' > "$3/package.json"`);
    program("project-npm", "exit 0");
    await loadDurableProjectResources({ hostCwd: project, agentDir, projectTrusted: true });
    const clone = realpathSync(join(project, ".pi", "git", "example.invalid", "a", "missing"));
    const inClone = runs().filter((_run, index) => folders()[index] === clone);
    expect(inClone).toEqual(["project-npm install"]);
    expect(new Set(folders())).toEqual(new Set([home, clone]));
    expect(process.cwd()).toBe(realpathSync(project));
  });

  it("runs the npm of its own update check from home", async () => {
    resolveInstallKind("oppi-server");
    await resolveInstallKindAsync("oppi-server", root);
    await fetchLatestPublishedVersion("oppi-server");
    expect(runs()).toEqual(["npm root -g", "npm root -g", "npm view oppi-server version"]);
    expect(folders()).toEqual([home, home, home]);
  });
});
