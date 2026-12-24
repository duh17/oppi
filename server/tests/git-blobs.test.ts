import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdir, rm, unlink, writeFile } from "node:fs/promises";
import { join } from "node:path";

import { describe, expect, it, vi } from "vitest";

import { CREDENTIAL_EXCLUDED, EXCLUDE_CREDENTIALS_HEADER } from "../src/file-edit-owner.js";
import { getCommitFileDiff } from "../src/shared/git-commits.js";
import { PAGE_FOLDER_REFUSED } from "../src/page-folder-read.js";
import { execGit, HOST_GIT_TRUST } from "../src/shared/git-safe.js";
import { createRouteHelpers } from "../src/routes/http.js";
import type { RouteContext } from "../src/routes/types.js";
import { createWorkspaceRoutes } from "../src/routes/workspaces.js";
import type { Workspace } from "../src/types.js";
import { buildWorkspaceReviewDiff } from "../src/shared/workspace-review-diff.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { makeRequest, MockWritableResponse } from "./harness/route-test-helpers.js";

// Counts the `git show` runs, to prove one blob is read once however many ranges are asked for.
vi.mock("../src/shared/git-safe.js", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../src/shared/git-safe.js")>();
  return { ...actual, execGit: vi.fn(actual.execGit) };
});

function git(cwd: string, args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

/** A tiny but real PNG header, and a second one that differs, both with NUL bytes. */
const PNG_V1 = Buffer.from(
  "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4",
  "hex",
);
const PNG_V2 = Buffer.from(
  "89504e470d0a1a0a0000000d49484452000000020000000208060000007b1a43",
  "hex",
);

async function commitAll(dir: string, message: string): Promise<string> {
  git(dir, ["add", "-A"]);
  git(dir, ["commit", "-m", message]);
  return git(dir, ["rev-parse", "HEAD"]);
}

/** Commits: add logo.png (v1) + data.bin, modify logo.png (v2), delete both. */
async function binaryHistory(): Promise<{
  dir: string;
  added: string;
  modified: string;
  deleted: string;
}> {
  const dir = makeTempDir("oppi-git-blobs-");
  git(dir, ["init", "--initial-branch=main"]);
  git(dir, ["config", "user.email", "test@example.com"]);
  git(dir, ["config", "user.name", "Test User"]);
  await writeFile(join(dir, "logo.png"), PNG_V1);
  await writeFile(join(dir, "data.bin"), Buffer.from([1, 0, 2, 0, 3]));
  const added = await commitAll(dir, "add binaries");
  await writeFile(join(dir, "logo.png"), PNG_V2);
  const modified = await commitAll(dir, "change logo");
  await unlink(join(dir, "logo.png"));
  await unlink(join(dir, "data.bin"));
  const deleted = await commitAll(dir, "remove binaries");
  return { dir, added, modified, deleted };
}

async function getBlob(
  dir: string,
  query: Record<string, string>,
  range?: string,
  headers: Record<string, string> = {},
): Promise<{ status: number; headers: Record<string, string>; body: Buffer }> {
  return getWorkspaceRoute(dir, "/workspaces/ws-1/git/blob", query, range, headers);
}

/** A GET of a workspace route of `ws-1`, a workspace whose folder is `dir`. */
async function getWorkspaceRoute(
  dir: string,
  pathname: string,
  query: Record<string, string>,
  range?: string,
  headers: Record<string, string> = {},
): Promise<{ status: number; headers: Record<string, string>; body: Buffer }> {
  const workspace: Workspace = {
    id: "ws-1",
    name: "Default",
    hostMount: dir,
    systemPromptMode: "append",
    createdAt: 0,
    updatedAt: 0,
  };
  const ctx = {
    storage: { getWorkspace: vi.fn(() => workspace), getDataDir: vi.fn(() => dir) },
  } as unknown as RouteContext;
  const dispatch = createWorkspaceRoutes(ctx, createRouteHelpers());
  const req = makeRequest();
  if (range) req.headers.range = range;
  Object.assign(req.headers, headers);
  const res = new MockWritableResponse();
  const finished = new Promise<void>((done) => res.on("end", () => done()));
  const url = new URL(`http://localhost${pathname}`);
  for (const [key, value] of Object.entries(query)) url.searchParams.set(key, value);
  const handled = await dispatch({
    method: "GET",
    path: url.pathname,
    url,
    req,
    res: res as never,
  });
  expect(handled).toBe(true);
  await finished;
  return { status: res.statusCode, headers: res.headers, body: res.body };
}

describe("binary files in a commit diff", () => {
  it("reports which sides of an added, modified and deleted binary exist", async () => {
    const { dir, added, modified, deleted } = await binaryHistory();
    const diff = (sha: string) => getCommitFileDiff(dir, HOST_GIT_TRUST, sha, "logo.png", "ws-1");

    await expect(diff(added)).resolves.toMatchObject({
      hunks: [],
      nonText: { before: false, after: true },
    });
    await expect(diff(modified)).resolves.toMatchObject({
      hunks: [],
      nonText: { before: true, after: true },
    });
    await expect(diff(deleted)).resolves.toMatchObject({
      hunks: [],
      nonText: { before: true, after: false },
    });
  });

  it("still reports a binary larger than the text diff limit as a file, not a missing one", async () => {
    const dir = makeTempDir("oppi-git-blobs-large-");
    git(dir, ["init", "--initial-branch=main"]);
    git(dir, ["config", "user.email", "test@example.com"]);
    git(dir, ["config", "user.name", "Test User"]);
    await writeFile(join(dir, "big.bin"), Buffer.alloc(2 * 1024 * 1024, 0));
    await commitAll(dir, "seed");
    await writeFile(join(dir, "big.bin"), Buffer.alloc(2 * 1024 * 1024, 1));
    const sha = await commitAll(dir, "change");

    await expect(
      getCommitFileDiff(dir, HOST_GIT_TRUST, sha, "big.bin", "ws-1"),
    ).resolves.toMatchObject({ nonText: { before: true, after: true } });
  });
});

describe("binary files in the workspace review diff", () => {
  it("reports a changed, a new and a deleted binary, including one over the review size limit", async () => {
    const { dir } = await binaryHistory();
    await writeFile(join(dir, "logo.png"), PNG_V1);
    git(dir, ["add", "logo.png"]);
    git(dir, ["commit", "-m", "restore logo"]);
    const review = (path: string) =>
      buildWorkspaceReviewDiff({
        workspaceId: "ws-1",
        workspaceRoot: dir,
        trust: HOST_GIT_TRUST,
        path,
      });

    // Modified in the working tree.
    await writeFile(join(dir, "logo.png"), PNG_V2);
    await expect(review("logo.png")).resolves.toMatchObject({
      hunks: [],
      nonText: { before: true, after: true },
    });
    // New, and large: still a file, not "too large".
    await writeFile(join(dir, "new.bin"), Buffer.alloc(600 * 1024, 0));
    await expect(review("new.bin")).resolves.toMatchObject({
      nonText: { before: false, after: true },
    });
    // Deleted from the working tree.
    await rm(join(dir, "logo.png"));
    await expect(review("logo.png")).resolves.toMatchObject({
      nonText: { before: true, after: false },
    });
  });
});

describe("GET /workspaces/{id}/git/blob", () => {
  it("serves the bytes each commit stored, not the working tree", async () => {
    const { dir, added, modified, deleted } = await binaryHistory();
    // The working tree holds neither version.
    await writeFile(join(dir, "logo.png"), Buffer.from("working tree"));

    const atAdded = await getBlob(dir, { rev: added, path: "logo.png" });
    expect(atAdded.status).toBe(200);
    expect(atAdded.headers["Content-Type"]).toBe("image/png");
    expect(atAdded.body.equals(PNG_V1)).toBe(true);

    // Modified: the new side is the commit, the old side its parent.
    expect((await getBlob(dir, { rev: modified, path: "logo.png" })).body.equals(PNG_V2)).toBe(
      true,
    );
    expect(
      (await getBlob(dir, { rev: `${modified}^`, path: "logo.png" })).body.equals(PNG_V1),
    ).toBe(true);

    // Deleted: the old side only; the commit itself no longer has it.
    expect((await getBlob(dir, { rev: `${deleted}^`, path: "data.bin" })).body).toEqual(
      Buffer.from([1, 0, 2, 0, 3]),
    );
    expect((await getBlob(dir, { rev: deleted, path: "data.bin" })).status).toBe(404);
    expect((await getBlob(dir, { rev: `${added}^`, path: "logo.png" })).status).toBe(404);
  });

  it("serves one byte range and refuses anything that is not a revision", async () => {
    const { dir, added } = await binaryHistory();

    const ranged = await getBlob(dir, { rev: added, path: "logo.png" }, "bytes=0-3");
    expect(ranged.status).toBe(206);
    expect(ranged.headers["Content-Range"]).toBe(`bytes 0-3/${PNG_V1.length}`);
    expect(ranged.body).toEqual(PNG_V1.subarray(0, 4));

    for (const rev of ["", "--output=/tmp/x", "main", "HEAD~1"]) {
      expect((await getBlob(dir, { rev, path: "logo.png" })).status).toBe(400);
    }
    expect((await getBlob(dir, { rev: added, path: "" })).status).toBe(400);
  });
});

describe("credential files in Git reads", () => {
  it("serves the owner a tracked env file in the review diff, a commit's diff, and a blob", async () => {
    const dir = makeTempDir("oppi-git-credentials-");
    git(dir, ["init", "--initial-branch=main"]);
    git(dir, ["config", "user.email", "test@example.com"]);
    git(dir, ["config", "user.name", "Test User"]);
    await writeFile(join(dir, ".env"), "TOKEN=old\n");
    const sha = await commitAll(dir, "add config");
    await writeFile(join(dir, ".env"), "TOKEN=live\n");

    const review = await getWorkspaceRoute(dir, "/workspaces/ws-1/git/diff", { path: ".env" });
    expect(review.status).toBe(200);
    expect(JSON.parse(review.body.toString("utf8"))).toMatchObject({
      baselineText: "",
      currentText: "TOKEN=live\n",
    });
    expect(review.body.toString("utf8")).toContain("TOKEN=old");
    const commit = await getWorkspaceRoute(dir, `/workspaces/ws-1/git/commits/${sha}/diff`, {
      path: ".env",
    });
    expect(commit.status).toBe(200);
    expect(commit.body.toString("utf8")).toContain("TOKEN=old");
    const blob = await getWorkspaceRoute(dir, "/workspaces/ws-1/git/blob", {
      rev: sha,
      path: ".env",
    });
    expect(blob.status).toBe(200);
    expect(blob.body.toString("utf8")).toBe("TOKEN=old\n");
  });
});

describe("GET /workspaces/{id}/git/blob for playback", () => {
  const showRuns = () =>
    vi.mocked(execGit).mock.calls.filter(([, , args]) => args[0] === "show").length;

  it("serves every byte range of a video blob from one Git read", async () => {
    const dir = makeTempDir("oppi-git-blobs-video-");
    git(dir, ["init", "--initial-branch=main"]);
    git(dir, ["config", "user.email", "test@example.com"]);
    git(dir, ["config", "user.name", "Test User"]);
    const clip = randomBytes(300 * 1024);
    await writeFile(join(dir, "clip.mp4"), clip);
    const sha = await commitAll(dir, "add clip");
    vi.mocked(execGit).mockClear();

    for (const [header, expected] of [
      ["bytes=0-1023", clip.subarray(0, 1024)],
      ["bytes=1024-2047", clip.subarray(1024, 2048)],
      ["bytes=-100", clip.subarray(clip.length - 100)],
    ] as const) {
      const ranged = await getBlob(dir, { rev: sha, path: "clip.mp4" }, header);
      expect(ranged.status).toBe(206);
      expect(ranged.headers["Content-Type"]).toBe("video/mp4");
      expect(ranged.body.equals(expected)).toBe(true);
    }
    expect(showRuns()).toBe(1);

    // A moving HEAD is pinned to its commit first, so it shares that commit's entry: no new read.
    vi.mocked(execGit).mockClear();
    for (let i = 0; i < 2; i += 1) {
      expect((await getBlob(dir, { rev: "HEAD", path: "clip.mp4" }, "bytes=0-9")).status).toBe(206);
    }
    expect(showRuns()).toBe(0);

    // After a new commit, HEAD names another blob: no stale bytes.
    const next = randomBytes(1024);
    await writeFile(join(dir, "clip.mp4"), next);
    await commitAll(dir, "replace clip");
    expect((await getBlob(dir, { rev: "HEAD", path: "clip.mp4" })).body.equals(next)).toBe(true);
  });

  it("answers a Git failure that is not a missing file with a server error", async () => {
    const missingDir = join(makeTempDir("oppi-git-blobs-gone-"), "never-created");
    for (const rev of ["HEAD", "abcd1234"]) {
      expect((await getBlob(missingDir, { rev, path: "a.png" })).status).toBe(500);
    }
  });
});

describe("a page's reads at a revision", () => {
  async function pageHistory(): Promise<{ dir: string; sha: string }> {
    const dir = makeTempDir("oppi-git-blobs-page-");
    git(dir, ["init", "--initial-branch=main"]);
    git(dir, ["config", "user.email", "test@example.com"]);
    git(dir, ["config", "user.name", "Test User"]);
    await mkdir(join(dir, "site", ".hidden"), { recursive: true });
    await mkdir(join(dir, "other"));
    await writeFile(join(dir, "site", "app.js"), "app();");
    await writeFile(join(dir, "site", ".env"), "TOKEN=live\n");
    await writeFile(join(dir, "site", "deploy.pem"), "PRIVATE KEY\n");
    await writeFile(join(dir, "site", ".hidden", "x.js"), "hidden");
    await writeFile(join(dir, "other", "y.js"), "other");
    return { dir, sha: await commitAll(dir, "page") };
  }

  const EXPORT = { [EXCLUDE_CREDENTIALS_HEADER]: "1" };

  it("serves the page's own folder and refuses dot paths, `..` and other folders", async () => {
    const { dir, sha } = await pageHistory();
    const page = (path: string) =>
      getBlob(dir, { rev: sha, path, pageRoot: "site" }, undefined, EXPORT);
    const ok = await page("site/app.js");
    expect(ok.status).toBe(200);
    expect(ok.body.toString()).toBe("app();");
    for (const path of ["site/.hidden/x.js", "other/y.js", "site/../other/y.js", "/etc/hosts"]) {
      const res = await page(path);
      expect(res.status, path).toBe(403);
      expect(JSON.parse(res.body.toString()), path).toEqual(PAGE_FOLDER_REFUSED);
    }
  });

  it("serves a page at a revision whose folder is gone from the working tree", async () => {
    const { dir, sha } = await pageHistory();
    await rm(join(dir, "site"), { recursive: true });
    const res = await getBlob(dir, { rev: sha, path: "site/app.js", pageRoot: "site" });
    expect(res.status).toBe(200);
    expect(res.body.toString()).toBe("app();");
  });

  it("lists no folder's names to a page, while the owner still reads files", async () => {
    const { dir } = await pageHistory();
    await mkdir(join(dir, "site", "sub"));
    await writeFile(join(dir, "site", "sub", "z.js"), "z");
    await writeFile(join(dir, "site", "sub", ".npmrc"), "token");
    const rev = await commitAll(dir, "sub");
    const listing = await getBlob(dir, { rev, path: "site/sub", pageRoot: "site" });
    expect(listing.status).toBe(404);
    expect(listing.body.toString()).not.toContain(".npmrc");
    const file = await getBlob(dir, { rev, path: "site/sub/z.js", pageRoot: "site" });
    expect(file.status).toBe(200);
    expect(file.body.toString()).toBe("z");
  });

  it("leaves credential files out of a page's or an export's read, and serves the owner", async () => {
    const { dir, sha } = await pageHistory();
    for (const path of ["site/.env", "site/deploy.pem"]) {
      const exported = await getBlob(dir, { rev: sha, path }, undefined, EXPORT);
      expect(exported.status, path).toBe(403);
      expect(JSON.parse(exported.body.toString()), path).toEqual(CREDENTIAL_EXCLUDED);
      expect((await getBlob(dir, { rev: sha, path })).status, path).toBe(200);
    }
    const page = await getBlob(dir, { rev: sha, path: "site/deploy.pem", pageRoot: "site" });
    expect(page.status).toBe(403);
    expect(JSON.parse(page.body.toString())).toEqual(CREDENTIAL_EXCLUDED);
  });
});
