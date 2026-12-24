import { describe, it, expect, beforeAll, afterAll, vi } from "vitest";
import { execSync } from "node:child_process";
import { mkdtempSync, rmSync, statSync, utimesSync, writeFileSync, mkdirSync } from "node:fs";
import { rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { homedir, tmpdir } from "node:os";
import { execGit, HOST_GIT_TRUST } from "../src/shared/git-safe.js";
import { getGitStatus, getWorkspaceGitSummary } from "../src/shared/git-status.js";

vi.mock("../src/shared/git-safe.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/shared/git-safe.js")>();
  return { ...actual, execGit: vi.fn(actual.execGit) };
});

// ─── Helpers ───

function gitIn(dir: string, cmd: string): string {
  return execSync(`git ${cmd}`, { cwd: dir, encoding: "utf-8" }).trim();
}

// ─── Fixtures ───

let repoDir: string;
let nonGitDir: string;
let tildeRepoDir: string;

beforeAll(() => {
  // Create a real git repo with commits
  repoDir = mkdtempSync(join(tmpdir(), "git-status-test-repo-"));
  gitIn(repoDir, "init -b main");
  gitIn(repoDir, 'config user.email "test@test.com"');
  gitIn(repoDir, 'config user.name "Test"');

  writeFileSync(join(repoDir, "file1.txt"), "hello\n");
  gitIn(repoDir, "add file1.txt");
  gitIn(repoDir, 'commit -m "initial commit"');

  // Create a non-git directory
  nonGitDir = mkdtempSync(join(tmpdir(), "git-status-test-noGit-"));
  writeFileSync(join(nonGitDir, "readme.txt"), "not a repo\n");

  // Keep one fixture under HOME so tilde expansion is tested without assuming
  // a developer-specific checkout path exists on the runner.
  tildeRepoDir = mkdtempSync(join(homedir(), ".oppi-git-status-test-"));
  gitIn(tildeRepoDir, "init -b main");
  gitIn(tildeRepoDir, 'config user.email "test@test.com"');
  gitIn(tildeRepoDir, 'config user.name "Test"');
  writeFileSync(join(tildeRepoDir, "README.md"), "fixture\n");
  gitIn(tildeRepoDir, "add README.md");
  gitIn(tildeRepoDir, 'commit -m "fixture"');
});

afterAll(() => {
  rmSync(repoDir, { recursive: true, force: true });
  rmSync(nonGitDir, { recursive: true, force: true });
  rmSync(tildeRepoDir, { recursive: true, force: true });
});

// ─── Tests ───

describe("getWorkspaceGitSummary", () => {
  it("returns a compact non-repo result", async () => {
    await expect(getWorkspaceGitSummary(nonGitDir, HOST_GIT_TRUST)).resolves.toEqual({
      isGitRepo: false,
      changedCount: 0,
      ahead: null,
      behind: null,
    });
  });

  it("omits failed probes instead of reporting a false clean tree", async () => {
    const brokenRepo = mkdtempSync(join(tmpdir(), "git-status-summary-broken-"));
    mkdirSync(join(brokenRepo, ".git"));
    try {
      await expect(getWorkspaceGitSummary(brokenRepo, HOST_GIT_TRUST)).resolves.toBeUndefined();
    } finally {
      rmSync(brokenRepo, { recursive: true, force: true });
    }
  });

  it("counts changed paths without loading full file details", async () => {
    writeFileSync(join(repoDir, "file1.txt"), "modified\n");
    writeFileSync(join(repoDir, "summary-untracked.txt"), "new\n");
    try {
      await expect(getWorkspaceGitSummary(repoDir, HOST_GIT_TRUST)).resolves.toEqual({
        isGitRepo: true,
        changedCount: 2,
        ahead: null,
        behind: null,
      });
    } finally {
      gitIn(repoDir, "checkout -- file1.txt");
      rmSync(join(repoDir, "summary-untracked.txt"));
    }
  });

  it("reports ahead/behind against the upstream next to the changed count", async () => {
    const root = mkdtempSync(join(tmpdir(), "git-status-summary-upstream-"));
    const remote = join(root, "remote.git");
    const local = join(root, "local");
    const peer = join(root, "peer");
    const identity = "-c user.email=test@test.com -c user.name=Test";
    try {
      gitIn(root, `init --bare -b main ${remote}`);
      gitIn(root, `clone ${remote} ${local}`);
      writeFileSync(join(local, "a.txt"), "a\n");
      gitIn(local, "add a.txt");
      gitIn(local, `${identity} commit -m first`);
      gitIn(local, "push -u origin HEAD:main");
      const summary = () => getWorkspaceGitSummary(local, HOST_GIT_TRUST);

      await expect(summary()).resolves.toEqual({
        isGitRepo: true,
        changedCount: 0,
        ahead: 0,
        behind: 0,
      });

      writeFileSync(join(local, "b.txt"), "b\n");
      gitIn(local, "add b.txt");
      gitIn(local, `${identity} commit -m second`);
      writeFileSync(join(local, "untracked.txt"), "u\n");
      await expect(summary()).resolves.toEqual({
        isGitRepo: true,
        changedCount: 1,
        ahead: 1,
        behind: 0,
      });

      gitIn(root, `clone ${remote} ${peer}`);
      writeFileSync(join(peer, "c.txt"), "c\n");
      gitIn(peer, "add c.txt");
      gitIn(peer, `${identity} commit -m third`);
      gitIn(peer, "push origin HEAD:main");
      gitIn(local, "fetch origin");
      await expect(summary()).resolves.toMatchObject({ ahead: 1, behind: 1 });

      gitIn(local, "reset --hard origin/main~1");
      await expect(summary()).resolves.toMatchObject({ ahead: 0, behind: 1 });

      gitIn(local, "update-ref -d refs/remotes/origin/main");
      await expect(summary()).resolves.toMatchObject({ ahead: null, behind: null });
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("getGitStatus", () => {
  it("returns isGitRepo false for non-git directory", async () => {
    const status = await getGitStatus(nonGitDir, HOST_GIT_TRUST);
    expect(status.isGitRepo).toBe(false);
    expect(status.branch).toBeNull();
    expect(status.dirtyCount).toBe(0);
  });

  it("returns isGitRepo false for nonexistent directory", async () => {
    const status = await getGitStatus("/tmp/does-not-exist-xyz-abc", HOST_GIT_TRUST);
    expect(status.isGitRepo).toBe(false);
  });

  it("detects branch name", async () => {
    const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
    expect(status.isGitRepo).toBe(true);
    expect(status.branch).toBe("main");
  });

  it("detects HEAD sha", async () => {
    const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
    expect(status.headSha).toBeTruthy();
    expect(status.headSha!.length).toBeGreaterThanOrEqual(7);
  });

  it("shows clean status when no changes", async () => {
    const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
    expect(status.dirtyCount).toBe(0);
    expect(status.untrackedCount).toBe(0);
    expect(status.stagedCount).toBe(0);
    expect(status.totalFiles).toBe(0);
    expect(status.files).toHaveLength(0);
    expect(status.addedLines).toBe(0);
    expect(status.removedLines).toBe(0);
  });

  it("detects untracked files with line counts", async () => {
    writeFileSync(join(repoDir, "untracked.txt"), "new file\n");
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.untrackedCount).toBe(1);
      const file = status.files.find((f) => f.path === "untracked.txt" && f.status === "??");
      expect(file).toBeDefined();
      // Untracked files get line counts from reading the file, as git would count them
      expect(file!.addedLines).toBe(1);
      expect(file!.removedLines).toBe(0);
      // Total should include the untracked file's lines
      expect(status.addedLines).toBe(1);
    } finally {
      rmSync(join(repoDir, "untracked.txt"));
    }
  });

  it("detects modified files with per-file line stats", async () => {
    writeFileSync(join(repoDir, "file1.txt"), "modified\nline2\nline3\n");
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.dirtyCount).toBe(1);
      const file = status.files.find((f) => f.path === "file1.txt");
      expect(file).toBeDefined();
      // "hello\n" → "modified\nline2\nline3\n" = 3 added, 1 removed
      expect(file!.addedLines).toBe(3);
      expect(file!.removedLines).toBe(1);
      // Totals
      expect(status.addedLines).toBe(3);
      expect(status.removedLines).toBe(1);
    } finally {
      gitIn(repoDir, "checkout -- file1.txt");
    }
  });

  it("detects staged files", async () => {
    writeFileSync(join(repoDir, "staged.txt"), "staged\n");
    gitIn(repoDir, "add staged.txt");
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.stagedCount).toBe(1);
      expect(status.files.some((f) => f.path === "staged.txt")).toBe(true);
    } finally {
      gitIn(repoDir, "reset HEAD staged.txt");
      rmSync(join(repoDir, "staged.txt"));
    }
  });

  it("counts a file with staged and unstaged changes once", async () => {
    writeFileSync(join(repoDir, "file1.txt"), "staged\n");
    gitIn(repoDir, "add file1.txt");
    writeFileSync(join(repoDir, "file1.txt"), "staged and dirty\n");
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.stagedCount).toBe(1);
      expect(status.dirtyCount).toBe(1);
      expect(status.totalFiles).toBe(1);
    } finally {
      gitIn(repoDir, "reset HEAD file1.txt");
      gitIn(repoDir, "checkout -- file1.txt");
    }
  });

  it("detects stash entries", async () => {
    writeFileSync(join(repoDir, "file1.txt"), "stash me\n");
    gitIn(repoDir, "stash push -m test-stash");
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.stashCount).toBeGreaterThanOrEqual(1);
    } finally {
      gitIn(repoDir, "stash drop");
    }
  });

  it("returns last commit message and date", async () => {
    const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
    expect(status.lastCommitMessage).toBe("initial commit");
    expect(status.lastCommitDate).toBeTruthy();
    // ISO date format
    expect(status.lastCommitDate).toMatch(/^\d{4}-\d{2}-\d{2}T/);
  });

  it("returns null ahead/behind when no upstream", async () => {
    const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
    // No remote configured → null
    expect(status.ahead).toBeNull();
    expect(status.behind).toBeNull();
  });

  it("handles detached HEAD", async () => {
    const sha = gitIn(repoDir, "rev-parse HEAD");
    gitIn(repoDir, `checkout ${sha}`);
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.isGitRepo).toBe(true);
      expect(status.branch).toBeNull();
      expect(status.headSha).toBeTruthy();
    } finally {
      gitIn(repoDir, "checkout main");
    }
  });

  it("caps files at 500", async () => {
    // 510 untracked files in repo root (not a subdir — git shows subdir as single entry), made
    // and removed all at once: one after another, a busy disk took seconds for them.
    const bulk = Array.from({ length: 510 }, (_, i) =>
      join(repoDir, `bulk-${String(i).padStart(3, "0")}.txt`),
    );
    await Promise.all(bulk.map((path, i) => writeFile(path, `content-${i}\n`)));
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.files).toHaveLength(500);
      expect(status.untrackedCount).toBe(510);
      expect(status.totalFiles).toBeGreaterThanOrEqual(510);
    } finally {
      await Promise.all(bulk.map((path) => rm(path, { force: true })));
    }
  });

  it("resolves tilde paths", async () => {
    const homeRelativePath = `~/${tildeRepoDir.slice(homedir().length + 1)}`;
    const status = await getGitStatus(homeRelativePath, HOST_GIT_TRUST);
    expect(status.isGitRepo).toBe(true);
    expect(status.branch).toBe("main");
  });

  it("handles mixed status (staged + dirty + untracked)", async () => {
    // Create a staged file
    writeFileSync(join(repoDir, "a-staged.txt"), "staged\n");
    gitIn(repoDir, "add a-staged.txt");

    // Create a modified tracked file
    writeFileSync(join(repoDir, "file1.txt"), "modified\n");

    // Create an untracked file
    writeFileSync(join(repoDir, "z-untracked.txt"), "new\n");

    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      expect(status.stagedCount).toBe(1);
      expect(status.dirtyCount).toBe(1);
      expect(status.untrackedCount).toBe(1);
      expect(status.totalFiles).toBe(3);
    } finally {
      gitIn(repoDir, "reset HEAD a-staged.txt");
      rmSync(join(repoDir, "a-staged.txt"));
      gitIn(repoDir, "checkout -- file1.txt");
      rmSync(join(repoDir, "z-untracked.txt"));
    }
  });

  it("never writes the index, and a file whose stat changed but content did not is no change", async () => {
    const index = join(repoDir, ".git", "index");
    const before = statSync(index).mtimeMs;
    // Same bytes, newer mtime: porcelain status/diff would refresh and rewrite the index.
    utimesSync(join(repoDir, "file1.txt"), new Date(), new Date(Date.now() + 5_000));
    try {
      const status = await getGitStatus(repoDir, HOST_GIT_TRUST);
      const summary = await getWorkspaceGitSummary(repoDir, HOST_GIT_TRUST);

      expect(statSync(index).mtimeMs).toBe(before);
      expect(status.files).toEqual([]);
      expect(status).toMatchObject({ dirtyCount: 0, addedLines: 0, removedLines: 0 });
      expect(summary?.changedCount).toBe(0);
    } finally {
      gitIn(repoDir, "update-index --refresh");
    }
  });

  it("returns empty recentCommits without spawning a recent-commits git log", async () => {
    vi.mocked(execGit).mockClear();
    const status = await getGitStatus(repoDir, HOST_GIT_TRUST);

    expect(Object.hasOwn(status, "recentCommits")).toBe(true);
    expect(status.recentCommits).toEqual([]);
    expect(status.lastCommitMessage).toBe("initial commit");
    expect(status.lastCommitDate).toMatch(/^\d{4}-\d{2}-\d{2}T/);

    const hasRecentCommitsLog = vi
      .mocked(execGit)
      .mock.calls.some(
        ([, , args]) => args[0] === "log" && args.some((arg) => arg.startsWith("--max-count")),
      );
    expect(hasRecentCommitsLog).toBe(false);
  });
});
