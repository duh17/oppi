/**
 * The server opens a few files of a sandbox repository itself, on its one thread. A file that is
 * not a plain one must be refused, and the server must go on answering meanwhile.
 *
 * Each read runs in a child process of its own with a time limit: a read that waits would
 * otherwise stop this suite as it stops the server.
 */

import { execFile, execFileSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { pathToFileURL } from "node:url";
import { promisify } from "node:util";

import { afterEach, describe, expect, it } from "vitest";

import { execGit, type GitTrust } from "../src/shared/git-safe.js";
import { CLI } from "./harness/cli-process.js";

const execFileAsync = promisify(execFile);
const roots: string[] = [];

afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function repository(): { scratch: string; mount: string; gitDir: string } {
  const scratch = realpathSync(mkdtempSync(join(tmpdir(), "oppi-git-plain-")));
  roots.push(scratch);
  const mount = join(scratch, "mount");
  mkdirSync(mount);
  execFileSync("git", ["init", "--quiet", "--initial-branch=main"], { cwd: mount });
  return { scratch, mount, gitDir: join(mount, ".git") };
}

function replaceWithFifo(path: string): void {
  rmSync(path, { recursive: true, force: true });
  execFileSync("mkfifo", [path]);
}

/** A server that reads the repository while a client asks it something else. */
const WORKER = `
import { createServer } from "node:http";
const [, , module, root] = process.argv;
const { execGit } = await import(module);
const server = createServer((_req, res) => res.end("answered"));
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const [git, answer] = await Promise.all([
  execGit({ kind: "sandbox", root }, root, ["branch", "--show-current"], { timeout: 5000 }),
  fetch("http://127.0.0.1:" + server.address().port).then((response) => response.text()),
]);
console.log(JSON.stringify({ answer, refused: git.error?.name ?? null, stdout: git.stdout }));
process.exit(0);
`;

async function readWhileServing(scratch: string, mount: string): Promise<unknown> {
  const worker = join(scratch, "worker.mjs");
  writeFileSync(worker, WORKER);
  const gitSafe = pathToFileURL(join(dirname(CLI), "shared", "git-safe.js")).href;
  const { stdout } = await execFileAsync(process.execPath, [worker, gitSafe, mount], {
    timeout: 8_000,
    killSignal: "SIGKILL",
  });
  return JSON.parse(stdout);
}

describe("sandbox git: files that are not plain files", () => {
  it("control: a plain repository is read while the server answers", async () => {
    const { scratch, mount } = repository();

    await expect(readWhileServing(scratch, mount)).resolves.toEqual({
      answer: "answered",
      refused: null,
      stdout: "main\n",
    });
  });

  const cases: [string, (repo: ReturnType<typeof repository>) => void][] = [
    ["HEAD", ({ gitDir }) => replaceWithFifo(join(gitDir, "HEAD"))],
    [
      "HEAD, through a link",
      ({ scratch, gitDir }) => {
        replaceWithFifo(join(scratch, "elsewhere"));
        rmSync(join(gitDir, "HEAD"));
        symlinkSync(join(scratch, "elsewhere"), join(gitDir, "HEAD"));
      },
    ],
    ["config", ({ gitDir }) => replaceWithFifo(join(gitDir, "config"))],
    ["alternates", ({ gitDir }) => replaceWithFifo(join(gitDir, "objects", "info", "alternates"))],
    [".git", ({ gitDir }) => replaceWithFifo(gitDir)],
  ];
  it.each(cases)("refuses %s and goes on answering", async (_name, plant) => {
    const repo = repository();
    plant(repo);

    await expect(readWhileServing(repo.scratch, repo.mount)).resolves.toEqual({
      answer: "answered",
      refused: "SandboxGitRefusedError",
      stdout: "",
    });
  });
});

it("reads a sandbox repository's own config but no file it includes", async () => {
  const { scratch, mount, gitDir } = repository();
  writeFileSync(join(scratch, "included"), "[core]\n\tautocrlf = true\n");
  writeFileSync(
    join(gitDir, "config"),
    `[core]\n\tquotepath = false\n[include]\n\tpath = ${join(scratch, "included")}\n`,
  );
  const trust: GitTrust = { kind: "sandbox", root: mount };

  const shadow = await execGit(trust, mount, ["rev-parse", "--git-dir"]);

  const config = readFileSync(join(String(shadow.stdout).trim(), "config"), "utf8");
  expect(config).toContain("quotepath = false");
  expect(config).not.toContain("autocrlf");
});
