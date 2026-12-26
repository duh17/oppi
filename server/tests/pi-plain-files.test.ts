/**
 * Pi reads a workspace's Skills, extensions, prompts and settings by path. Any of them may turn
 * out to be something a read does not get to the end of: the server must go on answering, and a
 * folder read in the child process must list exactly what it lists when the server reads it.
 *
 * What may wait runs in processes of its own, with a limit on their time and memory: a read
 * without an end would otherwise stop this suite as it stops the server.
 */

import { execFile, execFileSync, spawn } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { promisify } from "node:util";

import { afterEach, describe, expect, it, vi } from "vitest";

import { createRouteHelpers } from "../src/routes/http.js";
import { createSkillRoutes } from "../src/routes/skills.js";
import type { RouteContext } from "../src/routes/types.js";
import type { Workspace } from "../src/types.js";
import { loadWorkspacePromptTemplates } from "../src/workspace-quick-action-session.js";
import { CLI } from "./harness/cli-process.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";
import { makeTempDir } from "./harness/temp-dir.js";

const execFileAsync = promisify(execFile);

function write(path: string, content: string): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
}

function skill(name: string): string {
  return `---\nname: ${name}\ndescription: The ${name} skill.\n---\nUse ${name}.\n`;
}

function plantFifo(path: string): void {
  mkdirSync(dirname(path), { recursive: true });
  rmSync(path, { force: true });
  execFileSync("mkfifo", [path]);
}

/** A link to a device that never comes to an end, slow enough for the memory limit to act. */
function plantEndless(path: string): void {
  mkdirSync(dirname(path), { recursive: true });
  rmSync(path, { force: true });
  symlinkSync("/dev/urandom", path);
}

/** Folders that lead back to themselves: more paths than anyone can walk. */
function plantLoop(dir: string): void {
  mkdirSync(dir, { recursive: true });
  for (const name of ["one", "two", "three"]) symlinkSync(".", join(dir, name));
}

/** A folder with one plain Skill, a home folder, and an empty folder for Pi's own files. */
function folder(): { scratch: string; mount: string } {
  const scratch = realpathSync(makeTempDir("oppi-pi-plain-"));
  const mount = join(scratch, "mount");
  mkdirSync(join(scratch, "home"));
  mkdirSync(join(scratch, "agent"));
  write(join(mount, ".agents", "skills", "plain", "SKILL.md"), skill("plain"));
  write(join(mount, ".agents", "skills", "plain", "notes.md"), "one\n");
  return { scratch, mount };
}

function trust(scratch: string, path: string, trusted: boolean): void {
  writeFileSync(join(scratch, "agent", "trust.json"), JSON.stringify({ [path]: trusted }));
}

/** Runs `body` in a server of the built code; prints what it returns. */
const WORKER = `
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import { createServer } from "node:http";
import { syncBuiltinESMExports } from "node:module";
import { setTimeout as sleep } from "node:timers/promises";
const timeout = globalThis.setTimeout;
const [, , source, mount, runtime] = process.argv;
const { createSkillRoutes } = await import(source + "/routes/skills.js");
const { createRouteHelpers } = await import(source + "/routes/http.js");
const { loadWorkspacePromptTemplates } = await import(source + "/workspace-quick-action-session.js");
const { getGitStatus } = await import(source + "/shared/git-status.js");
const { McpService } = await import(source + "/mcp-service.js");
const workspace = { id: "w1", runtime, hostMount: mount };
const plain = { id: "w2", runtime, hostMount: mount + "-plain" };
const workspaces = [workspace, plain];
const dataDir = mount + "-data";
fs.mkdirSync(dataDir, { recursive: true });
const quickActions = () => loadWorkspacePromptTemplates(workspace, workspaces, dataDir);
const dispatch = createSkillRoutes(
  {
    storage: {
      getWorkspace: (id) => workspaces.find((item) => item.id === id),
      listWorkspaces: () => workspaces,
    },
  },
  createRouteHelpers(),
);
const server = createServer((req, res) => {
  const url = new URL(req.url, "http://127.0.0.1");
  if (url.pathname === "/ping") return res.end("answered");
  void dispatch({ method: req.method, path: url.pathname, url, req, res });
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const origin = "http://127.0.0.1:" + server.address().port;
const cwd = encodeURIComponent(mount);
const get = async (path) => {
  const response = await fetch(origin + path);
  return { status: response.status, body: await response.json() };
};
/** What the server says to someone else while \`operation\` is under way. */
const meanwhile = async (operation) => {
  let failure;
  const pending = operation().catch((error) => { failure = error; });
  await sleep(300);
  if (failure) throw failure;
  const answer = await (await fetch(origin + "/ping")).text();
  return { answer, pending };
};
/** The processes that read Pi's files for this server: it starts no others here but \`ps\`. */
const readers = () =>
  execFileSync("ps", ["-g", String(process.pid), "-o", "pid=,comm="], { encoding: "utf8" })
    .split("\\n")
    .map((line) => line.trim().split(/\\s+/))
    .filter(([pid, name]) => +pid > 0 && +pid !== process.pid && !/(^|\\/)ps$/.test(name))
    .map(([pid]) => +pid);
const until = async (reached) => { while (!reached()) await sleep(50); };
/** From here on a limit of \`from\` to \`to\` ms is reached after \`ms\`. */
const shorten = (from, to, ms) => {
  globalThis.setTimeout = (run, limit, ...rest) =>
    timeout(run, limit >= from && limit <= to ? ms : limit, ...rest);
};
/** \`path\` stops being a plain file between the last look at it, by \`look\`, and its read. */
const swapOnUse = (path, look, fifo) => {
  const swap = () => fs.existsSync(fifo) && fs.renameSync(fifo, path);
  const original = fs[look];
  fs[look] = (target, ...rest) => {
    const stat = original(target, ...rest);
    if (target === path) swap();
    return stat;
  };
  const open = fs.openSync;
  fs.openSync = (target, ...rest) => {
    if (target === path) swap();
    return open(target, ...rest);
  };
  syncBuiltinESMExports();
};
const result = await (async () => { BODY })();
console.log(JSON.stringify(result));
process.exit(0);
`;

const MAX_MEMORY_KB = 1024 * 1024;
/** About 8 seconds on a computer that has nothing else to do. */
const MAX_LOOKS = 80;

/**
 * Memory of a process and of each it started, as they share its process group. Asked for that group
 * alone: a list of all the computer's processes, several times a second, took most of a test's time.
 */
async function groupMemoryKb(group: number): Promise<number[]> {
  try {
    const { stdout } = await execFileAsync("ps", ["-g", String(group), "-o", "rss="]);
    return stdout.trim().split("\n").map(Number);
  } catch (error) {
    // How `ps` says that there is none.
    if ((error as { code?: unknown }).code === 1) return [];
    throw error;
  }
}

async function inServer(
  body: string,
  { scratch, mount }: { scratch: string; mount: string },
  runtime = "sandbox",
  env: Record<string, string> = {},
): Promise<unknown> {
  const worker = join(scratch, "worker.mjs");
  writeFileSync(
    worker,
    WORKER.replace("BODY", () => body),
  );
  const server = spawn(
    process.execPath,
    [worker, pathToFileURL(dirname(CLI)).href, mount, runtime],
    {
      cwd: join(scratch, "home"),
      detached: true,
      stdio: ["ignore", "pipe", "pipe"],
      env: {
        ...process.env,
        HOME: join(scratch, "home"),
        PI_CODING_AGENT_DIR: join(scratch, "agent"),
        ...env,
      },
    },
  );
  const group = server.pid as number;
  let output = "";
  let errors = "";
  server.stdout.on("data", (data: Buffer) => (output += data.toString()));
  server.stderr.on("data", (data: Buffer) => (errors += data.toString()));
  let running = true;
  const ended = new Promise<void>((done) => server.once("close", () => done())).then(() => {
    running = false;
  });
  let stopped = "";
  const stop = (reason: string) => {
    stopped ||= reason;
    try {
      process.kill(-group, "SIGKILL");
    } catch {
      // Every process of the group has ended.
    }
  };
  const memory = (async () => {
    // Counted in looks, each a `ps` and a pause: a busy computer slows them as it slows the server.
    for (let looks = 0; running && !stopped; looks += 1) {
      if (looks === MAX_LOOKS) stop("it did not end");
      if ((await groupMemoryKb(group)).some((memory) => memory > MAX_MEMORY_KB))
        stop("a process used more than 1 GB of memory");
      await new Promise((next) => setTimeout(next, 100));
    }
  })();
  await Promise.all([ended, memory]);
  // Whatever happened to the server, no process of its own may stay behind.
  const patience = Date.now() + 3_000;
  while (!stopped && (await groupMemoryKb(group)).length > 0)
    if (Date.now() > patience) stop("a process stayed behind");
  if (stopped || !output) throw new Error(stopped || errors);
  return JSON.parse(output);
}

describe("a sandbox folder in which a read waits", () => {
  const list = "() => get('/skills?workspaceId=w1')";

  it.each([
    ["the ignore file of .agents/skills", ".agents/skills/.gitignore"],
    ["the ignore file of one Skill's folder", ".agents/skills/plain/.fdignore"],
    ["Pi's project settings", ".pi/settings.json"],
    ["an extension's package.json", ".pi/extensions/mine/package.json"],
  ])("goes on answering while Skills are listed: %s", async (_name, path) => {
    const place = folder();
    plantFifo(join(place.mount, path));

    const answer = await inServer(`return (await meanwhile(${list})).answer;`, place);

    expect(answer).toBe("answered");
  });

  it.each([
    ["a Skill's detail", "() => get('/skills/plain?cwd=' + cwd)"],
    ["a Skill's file", "() => get('/skills/plain/file?path=notes.md&cwd=' + cwd)"],
    ["a folder inside the workspace", "() => get('/skills?cwd=' + cwd + '%2F.agents')"],
    ["the extensions", "() => get('/extensions?workspaceId=w1')"],
    [
      "a Skill's switch",
      `() => fetch(origin + "/pi/resources/enabled", { method: "POST", body: JSON.stringify(
        { workspaceId: "w1", type: "skills", path: mount + "/.agents/skills/plain", enabled: false }) })`,
    ],
    ["the quick actions", "() => quickActions()"],
  ])("goes on answering while it reads %s", async (_name, operation) => {
    const place = folder();
    plantFifo(join(place.mount, ".agents", "skills", ".gitignore"));

    const answer = await inServer(`return (await meanwhile(${operation})).answer;`, place);

    expect(answer).toBe("answered");
  });

  it("gives up on it with a reason and ends its process, and lists another sandbox's Skills meanwhile", async () => {
    const place = folder();
    plantLoop(join(place.mount, ".agents", "skills", "loop"));
    write(join(`${place.mount}-plain`, ".pi", "skills", "other", "SKILL.md"), skill("other"));

    const result = await inServer(
      `shorten(5_000, 9_000, 1_500);
       const pending = get("/skills?workspaceId=w1");
       const other = await get("/skills?workspaceId=w2");
       const waiting = await pending;
       // The one that listed the other sandbox's is kept.
       await until(() => readers().length === 1);
       return { other: other.body.skills.map((item) => item.name), waiting };`,
      place,
    );

    expect(result).toEqual({
      other: ["other"],
      waiting: { status: 504, body: { error: expect.stringContaining(".agents/skills") } },
    });
  });
});

describe("the processes that read", () => {
  /** A sandbox whose Skills no read gets to the end of, and one with a plain Skill. */
  function twoSandboxes(): { scratch: string; mount: string } {
    const place = folder();
    plantLoop(join(place.mount, ".agents", "skills", "loop"));
    write(join(`${place.mount}-plain`, ".pi", "skills", "other", "SKILL.md"), skill("other"));
    return place;
  }

  /** Makes a server start its readers so that they never begin, and do nothing. For the start of its body. */
  function hanging(scratch: string): string {
    const hang = join(scratch, "hang.cjs");
    write(hang, "Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0);\n");
    return `process.env.NODE_OPTIONS = "--require=" + ${JSON.stringify(hang)};
       process.env.BUN_OPTIONS = "--preload=" + ${JSON.stringify(hang)};`;
  }

  it("are four at most: a request waits for one of them, and says so when none comes free", async () => {
    const place = twoSandboxes();
    // The four places are held by readers that only wait. Four that read without an end would take
    // four cores from the server, and from every other test.
    const result = await inServer(
      `${hanging(place.scratch)}
       for (let i = 0; i < 4; i += 1) void get("/skills?workspaceId=w1");
       await until(() => readers().length === 4);
       delete process.env.NODE_OPTIONS;
       delete process.env.BUN_OPTIONS;
       shorten(9_001, 15_000, 200);
       const late = await get("/skills?workspaceId=w2");
       shorten(0, -1, 0);
       const waiting = get("/skills?workspaceId=w2");
       await sleep(300);
       const most = readers().length;
       process.kill(readers()[0], "SIGKILL");
       const { status, body } = await waiting;
       return { late, most, status, names: body.skills?.map((item) => item.name) };`,
      place,
    );

    expect(result).toEqual({
      late: { status: 503, body: { error: expect.stringContaining("other folders") } },
      most: 4,
      status: 200,
      names: ["other"],
    });
  });

  it("are given up on when they do not start", async () => {
    const place = folder();

    const answer = await inServer(
      `${hanging(place.scratch)}
       shorten(9_001, 15_000, 1_000);
       const pending = get("/skills?workspaceId=w1");
       await until(() => readers().length === 1);
       const answer = await pending;
       await until(() => readers().length === 0);
       return answer;`,
      place,
    );

    expect(answer).toEqual({
      status: 504,
      body: { error: expect.stringContaining("did not start") },
    });
  });

  it("end when the server restarts in place", async () => {
    const status = await inServer(
      `const { restartUpdatedProcess } = await import(source + "/server-update.js");
       Object.defineProperty(process, "execve", {
         value: () => { throw new Error("this server stays"); },
       });
       const pending = get("/skills?workspaceId=w1");
       await until(() => readers().length === 1);
       await sleep(500);
       restartUpdatedProcess("reexec", () => false);
       await until(() => readers().length === 0);
       return (await pending).status;`,
      twoSandboxes(),
    );

    expect(status).toBe(500);
  });

  it("end when the server is killed", async () => {
    const killed = await inServer(
      `void get("/skills?workspaceId=w1");
       await until(() => readers().length === 1);
       await sleep(500);
       fs.writeSync(1, "true");
       process.kill(process.pid, "SIGKILL");
       await sleep(5_000);`,
      twoSandboxes(),
    );

    // `inServer` fails when a process stays behind.
    expect(killed).toBe(true);
  });

  it("do not take the computer's memory for a large ignore file, and say why they gave up", async () => {
    const place = folder();
    const deep = join(place.mount, ".agents", "skills", ...Array(8).fill("d".repeat(100)));
    write(join(deep, ".gitignore"), "a\n".repeat(500_000));

    const answer = await inServer(
      `shorten(8_000, 8_000, 4_000); return get("/skills?workspaceId=w1");`,
      place,
    );

    // On a busy computer the time limit can come before the memory limit; `inServer` holds them to 1 GB.
    expect(answer).toEqual({
      status: expect.toBeOneOf([500, 504]),
      body: { error: expect.stringMatching(/large ignore files|took too long/) },
    });
  });

  it("read files of at most 1 MB, and 8 MB in all", async () => {
    const place = folder();
    const skills = join(place.mount, ".agents", "skills");
    const large = (name: string, bytes: number) =>
      write(join(skills, name, "SKILL.md"), skill(name) + "x".repeat(bytes));
    large("too-large", 1024 * 1024);
    const list = `const { status, body } = await get("/skills?workspaceId=w1");
       return { status, error: body.error, names: body.skills?.map((item) => item.name) };`;
    expect(await inServer(list, place)).toEqual({ status: 200, names: ["plain"] });

    for (let index = 0; index < 9; index += 1) large(`large-${index}`, 1_000_000);
    expect(await inServer(list, place)).toEqual({
      status: 413,
      error: expect.stringContaining("too large"),
    });
  });
});

describe("a trusted project on this computer that shares its folder with a sandbox", () => {
  it.each([
    ["the same folder", "mount", "mount/.agents/skills/loop"],
    ["a folder around it", ".", "mount/.agents/skills/loop"],
    ["a folder inside it, which its Skills lead to", "mount/inner", "mount/inner/skills/loop"],
  ])("goes on answering: %s", async (_name, sandbox, loop) => {
    const place = folder();
    trust(place.scratch, place.mount, true);
    plantLoop(join(place.scratch, loop));
    if (sandbox === "mount/inner")
      symlinkSync("../../inner/skills", join(place.mount, ".agents", "skills", "linked"));

    const answers = await inServer(
      `workspaces.push({ id: "w3", runtime: "sandbox", hostMount: ${JSON.stringify(join(place.scratch, sandbox))} });
       return [
         (await meanwhile(() => get("/skills?workspaceId=w1"))).answer,
         (await meanwhile(quickActions)).answer,
       ];`,
      place,
      "host",
    );

    expect(answers).toEqual(["answered", "answered"]);
  });
});

describe("an ordinary computer folder in which a read does not end", () => {
  const operations = [
    ["the Skills", "() => get('/skills?workspaceId=w1')"],
    ["a Skill's detail", "() => get('/skills/plain?cwd=' + cwd)"],
    ["a Skill's file", "() => get('/skills/plain/file?path=notes.md&cwd=' + cwd)"],
    ["the extensions", "() => get('/extensions?workspaceId=w1')"],
    [
      "a Skill's switch",
      `() => fetch(origin + "/pi/resources/enabled", { method: "POST", body: JSON.stringify(
        { workspaceId: "w1", type: "skills", path: mount + "/.agents/skills/plain", enabled: false }) })`,
    ],
    ["the quick actions", "() => quickActions()"],
  ] as const;

  it.each(operations)("goes on answering while it reads %s", async (_name, operation) => {
    const place = folder();
    plantLoop(join(place.mount, ".agents", "skills", "loop"));

    const answer = await inServer(`return (await meanwhile(${operation})).answer;`, place, "host");

    expect(answer).toBe("answered");
  });

  it("goes on answering for the quick actions of a project that is not trusted", async () => {
    const place = folder();
    trust(place.scratch, place.mount, false);
    plantLoop(join(place.mount, ".agents", "skills", "loop"));

    const answer = await inServer("return (await meanwhile(quickActions)).answer;", place, "host");

    expect(answer).toBe("answered");
  });

  it("goes on answering when the Skills are above a link to the folder", async () => {
    const { scratch, mount } = folder();
    const project = join(scratch, "project");
    plantLoop(join(project, ".agents", "skills", "loop"));
    mkdirSync(join(scratch, "elsewhere"));
    symlinkSync(join(scratch, "elsewhere"), join(project, "linked"));

    const answer = await inServer(
      `return (await meanwhile(() => get("/skills?cwd=" + encodeURIComponent(${JSON.stringify(join(project, "linked"))})))).answer;`,
      { scratch, mount },
      "host",
    );

    expect(answer).toBe("answered");
  });

  it.each([
    ["an ignore file", ".agents/skills/.gitignore", { status: 200, names: ["plain"] }],
    [
      "Pi's project settings",
      ".pi/settings.json",
      { status: 500, error: expect.stringContaining(".pi/settings.json is not a plain file") },
    ],
  ])("answers when %s has no end", async (_name, path, expected) => {
    const place = folder();
    plantEndless(join(place.mount, path));

    const answer = await inServer(
      `const { status, body } = await get("/skills?workspaceId=w1");
       return { status, error: body.error, names: body.skills?.map((item) => item.name) };`,
      place,
      "host",
    );

    expect(answer).toEqual(expected);
  });

  it("opens a chat when the project's mcp.json has no end, and says what is wrong with it", async () => {
    const place = folder();
    plantEndless(join(place.mount, ".pi", "mcp.json"));
    write(join(place.scratch, "agent", "mcp.json"), '{"mcpServers":{"mine":{"command":"true"}}}');

    const answer = await inServer(
      `const { readMcpDocument } = await import(source + "/mcp-config.js");
       const mcp = new McpService({
         agentDir: process.env.PI_CODING_AGENT_DIR,
         dataDir,
         listWorkspaces: () => [workspace],
       });
       const names = mcp.configuredServerNames("w1");
       await mcp.dispose();
       try { readMcpDocument(mount + "/.pi/mcp.json"); } catch (error) {
         return { names, status: error.status, message: error.message };
       }`,
      place,
      "host",
    );

    expect(answer).toEqual({
      names: ["mine"],
      status: 422,
      message: expect.stringContaining("plain file"),
    });
  });
});

describe("where a computer folder is read", () => {
  const LIST = `const { status, body } = await get("/skills?workspaceId=w1");
     return { status, names: body.skills.map((item) => item.name), readers: readers().length };`;

  it("starts no process for a trusted project, or a folder without anything of Pi's", async () => {
    const trusted = folder();
    trust(trusted.scratch, trusted.mount, true);
    expect(await inServer(LIST, trusted, "host")).toEqual({
      status: 200,
      names: ["plain"],
      readers: 0,
    });

    const empty = folder();
    rmSync(join(empty.mount, ".agents"), { recursive: true });
    write(join(empty.scratch, "agent", "skills", "user", "SKILL.md"), skill("user"));
    expect(await inServer(LIST, empty, "host")).toEqual({
      status: 200,
      names: ["user"],
      readers: 0,
    });
  });

  it("lists the quick actions of a project while the trust file is damaged", async () => {
    const place = folder();
    write(join(place.mount, ".pi", "prompts", "tidy.md"), "Tidy\n");
    writeFileSync(join(place.scratch, "agent", "trust.json"), "{");

    const names = await inServer(
      "return (await quickActions()).map((prompt) => prompt.name);",
      place,
      "host",
    );

    expect(names).toEqual(["tidy"]);
  });

  it("starts one outside the server's folder, which keeps its meaning for Pi's own", async () => {
    const place = folder();
    const { scratch } = place;
    write(join(scratch, "agent", "skills", "user", "SKILL.md"), skill("user"));
    write(join(scratch, "bunfig.toml"), 'preload = ["./mark.ts"]\n');
    write(
      join(scratch, "mark.ts"),
      `require("node:fs").writeFileSync(${JSON.stringify(join(scratch, "marked"))}, "");\n`,
    );

    // Entered only now: Bun would read the settings for the test's own server as well.
    const answer = await inServer(
      `process.chdir(${JSON.stringify(scratch)}); ${LIST}`,
      place,
      "host",
      {
        PI_CODING_AGENT_DIR: "agent",
      },
    );

    expect(answer).toEqual({ status: 200, names: ["plain", "user"], readers: 1 });
    expect(existsSync(join(scratch, "marked"))).toBe(false);
  });
});

describe("a file that stops being a plain one before it is read", () => {
  it("is left out of the line counts of Git status", async () => {
    const place = folder();
    execFileSync("git", ["init", "--quiet"], { cwd: place.mount });
    writeFileSync(join(place.mount, "new.txt"), "one\ntwo\n");
    plantFifo(join(place.scratch, "fifo"));

    const lines = await inServer(
      `swapOnUse(mount + "/new.txt", "lstatSync", ${JSON.stringify(join(place.scratch, "fifo"))});
       const status = await getGitStatus(mount, { kind: "sandbox", root: mount });
       return status.files.find((file) => file.path === "new.txt").addedLines;`,
      place,
    );

    expect(lines).toBeNull();
  });

  it("is not found as a Skill's file", async () => {
    const place = folder();
    trust(place.scratch, place.mount, true);
    plantFifo(join(place.scratch, "fifo"));

    const status = await inServer(
      // Trusted, so that the server itself reads it.
      `swapOnUse(mount + "/.agents/skills/plain/notes.md", "statSync", ${JSON.stringify(join(place.scratch, "fifo"))});
       return (await get("/skills/plain/file?path=notes.md&cwd=" + cwd)).status;`,
      place,
      "host",
    );

    expect(status).toBe(404);
  });
});

describe("an ordinary folder", () => {
  afterEach(() => vi.unstubAllEnvs());

  /** Keeps the lists off this computer's own Pi folder. */
  function useOwnHome(scratch: string): void {
    vi.stubEnv("HOME", join(scratch, "home"));
    vi.stubEnv("PI_CODING_AGENT_DIR", join(scratch, "agent"));
  }

  function routesFor(mount: string, runtime: "host" | "sandbox") {
    const workspace = { id: "w1", runtime, hostMount: mount } as Workspace;
    const dispatch = createSkillRoutes(
      {
        storage: { getWorkspace: () => workspace, listWorkspaces: () => [workspace] },
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const send = async (method: string, target: string, body?: unknown) => {
      const url = new URL(target, "http://localhost");
      const res = makeResponse();
      const req = (body ? makeRequest(body) : {}) as never;
      await dispatch({ method, path: url.pathname, url, req, res: res as never });
      return { status: res.statusCode, body: JSON.parse(res.body) };
    };
    return { workspace, send };
  }

  it("answers for a sandbox what the server itself reads for a trusted project", async () => {
    const { scratch, mount } = folder();
    useOwnHome(scratch);
    trust(scratch, mount, true);
    const agents = join(mount, ".agents", "skills");
    write(join(agents, ".gitignore"), "dropped/\n");
    write(join(agents, "dropped", "SKILL.md"), skill("dropped"));
    write(join(agents, "group", ".fdignore"), "hidden\n");
    write(join(agents, "group", "hidden", "SKILL.md"), skill("hidden"));
    write(join(agents, "group", "zebra", "SKILL.md"), skill("zebra"));
    write(join(agents, "group", "apple", "SKILL.md"), skill("apple"));
    write(join(mount, "elsewhere", "linked", "SKILL.md"), skill("linked"));
    symlinkSync(join(mount, "elsewhere", "linked"), join(agents, "linked"));
    write(join(mount, ".pi", "skills", "off", "SKILL.md"), skill("off"));
    write(join(mount, ".pi", "settings.json"), JSON.stringify({ skills: ["-skills/off"] }));
    write(join(mount, ".pi", "extensions", "mine.ts"), "export default function () {}\n");
    write(join(mount, ".pi", "prompts", "tidy.md"), "---\ndescription: Tidy\n---\nTidy $@\n");
    const host = routesFor(mount, "host");
    const sandbox = routesFor(mount, "sandbox");
    const cwd = encodeURIComponent(mount);

    const listed = await host.send("GET", "/skills?workspaceId=w1");
    expect(
      listed.body.skills.map((item: { name: string; enabled: boolean }) => [
        item.name,
        item.enabled,
      ]),
    ).toEqual([
      ["apple", true],
      ["linked", true],
      ["off", false],
      ["plain", true],
      ["zebra", true],
    ]);
    for (const target of [
      "/skills?workspaceId=w1",
      `/skills/plain?cwd=${cwd}`,
      `/skills/plain/file?path=notes.md&cwd=${cwd}`,
      `/skills/plain/file?path=missing.md&cwd=${cwd}`,
      `/skills/missing?cwd=${cwd}`,
    ]) {
      expect(await sandbox.send("GET", target), target).toEqual(await host.send("GET", target));
    }
    const extensions = "/extensions?workspaceId=w1";
    expect((await sandbox.send("GET", extensions)).body.extensions).toEqual(
      (await host.send("GET", extensions)).body.extensions,
    );
    expect(
      await loadWorkspacePromptTemplates(sandbox.workspace, [sandbox.workspace], scratch),
    ).toEqual(await loadWorkspacePromptTemplates(host.workspace, [host.workspace], scratch));
  });

  it("switches a sandbox's Skill, and says why when it cannot", async () => {
    const { scratch, mount } = folder();
    useOwnHome(scratch);
    const extra = join(mount, ".pi", "skills", "extra");
    write(join(extra, "SKILL.md"), skill("extra"));
    const { send } = routesFor(mount, "sandbox");
    const settings = join(mount, ".pi", "settings.json");
    const toggle = (path: string) =>
      send("POST", "/pi/resources/enabled", {
        workspaceId: "w1",
        type: "skills",
        path,
        enabled: false,
      });

    expect(await toggle(join(mount, "nowhere"))).toEqual({
      status: 404,
      body: { error: "Pi resource not found for cwd" },
    });
    expect(existsSync(settings)).toBe(false);

    expect((await toggle(extra)).status).toBe(200);
    expect(readFileSync(settings, "utf8")).toContain("-skills/extra/SKILL.md");
    expect((await send("GET", "/skills?workspaceId=w1")).body.skills).toMatchObject([
      { name: "extra", enabled: false },
      { name: "plain", enabled: true },
    ]);

    writeFileSync(settings, "{ not json");
    expect(await send("GET", "/skills?workspaceId=w1")).toEqual({
      status: 500,
      body: { error: expect.stringContaining("Pi settings load failed: project:") },
    });
  });
});
