import { execSync } from "node:child_process";
import { createHash } from "node:crypto";
import { brotliDecompressSync, gunzipSync } from "node:zlib";
import { once } from "node:events";
import {
  appendFileSync,
  mkdirSync,
  mkdtempSync,
  realpathSync,
  renameSync,
  rmSync,
  symlinkSync,
  truncateSync,
  utimesSync,
  writeFileSync,
} from "node:fs";
import type { FileHandle } from "node:fs/promises";
import {
  createServer,
  request as httpRequest,
  type IncomingMessage,
  type ServerResponse,
} from "node:http";
import { connect, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { PassThrough } from "node:stream";
import { MockWritableResponse as RouteResponse } from "./harness/route-test-helpers.js";

import { afterEach, describe, expect, it, vi } from "vitest";

// Record every handle `sendFileBytes` opens so a test can prove it was closed
// (a closed FileHandle reports fd -1). Opens pass through unchanged. A test
// may also change a file between its open and a read (`beforeRead`), as a
// writer racing the read does.
const openedHandles = vi.hoisted(
  () => [] as { path: string; handle: FileHandle; bytesRead: number }[],
);
const readHooks = vi.hoisted(() => ({
  beforeRead: undefined as ((path: string) => void) | undefined,
}));
vi.mock("node:fs/promises", async (importOriginal) => {
  const actual = await importOriginal<typeof import("node:fs/promises")>();
  return {
    ...actual,
    open: async (...args: Parameters<typeof actual.open>) => {
      const handle = await actual.open(...args);
      const entry = { path: String(args[0]), handle, bytesRead: 0 };
      const read = handle.read.bind(handle) as (...readArgs: unknown[]) => Promise<unknown>;
      (handle as { read: unknown }).read = async (...readArgs: unknown[]) => {
        readHooks.beforeRead?.(entry.path);
        const result = (await read(...readArgs)) as { bytesRead: number };
        entry.bytesRead += result.bytesRead;
        return result;
      };
      openedHandles.push(entry);
      return handle;
    },
  };
});

import { sendFileBytes, statServableFile } from "../src/current-file.js";
import {
  browseSizeLimit,
  getContentType,
  MAX_BROWSE_BOOK_FILE_SIZE,
  MAX_BROWSE_IMAGE_FILE_SIZE,
  MAX_BROWSE_TEXT_FILE_SIZE,
} from "../src/file-serving-policy.js";
import { listDirectoryEntries } from "../src/directory-listing.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createHostFileRoutes } from "../src/routes/host-files.js";
import { createWorkspaceFileRoutes } from "../src/routes/workspace-files.js";
import { CREDENTIAL_EXCLUDED, EXCLUDE_CREDENTIALS_HEADER } from "../src/file-edit-owner.js";
import { PAGE_FOLDER_REFUSED } from "../src/page-folder-read.js";
import type { RouteContext } from "../src/routes/types.js";
import type { Session, Workspace } from "../src/types.js";
import { createWorkspaceWorktree } from "../src/worktrees.js";

/** A response that holds the bytes it is given until a test reads it. */
class HeldResponse extends PassThrough {
  statusCode = 0;
  headers: Record<string, string> = {};
  body = Buffer.alloc(0);

  constructor() {
    super({ highWaterMark: 512 });
  }

  writeHead(statusCode: number, headers: Record<string, string | number> = {}): this {
    this.statusCode = statusCode;
    this.headers = Object.fromEntries(
      Object.entries(headers).map(([key, value]) => [key, String(value)]),
    );
    return this;
  }
}

class MockWritableResponse extends RouteResponse {
  text(): string {
    return this.body.toString("utf8");
  }
}

interface Fixture {
  dataDir: string;
  home: string;
  workspaces: Workspace[];
  sessions: Session[];
  /** Pi's agent directory; Pi's own when absent. */
  agentDir?: string;
}

const roots: string[] = [];

function tempRoot(prefix: string): string {
  const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  roots.push(root);
  return root;
}

afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

async function request(
  fixture: Fixture,
  method: string,
  pathAndQuery: string,
  headers: Record<string, string> = {},
): Promise<MockWritableResponse> {
  const dispatch = createHostFileRoutes(
    {
      storage: {
        getDataDir: () => fixture.dataDir,
        getWorkspace: (id: string) => fixture.workspaces.find((workspace) => workspace.id === id),
        listWorkspaces: () => fixture.workspaces,
        getSession: (id: string) => fixture.sessions.find((session) => session.id === id),
      },
    } as unknown as RouteContext,
    createRouteHelpers(),
    { homeDir: fixture.home, piAgentDir: fixture.agentDir },
  );
  const res = new MockWritableResponse();
  const finished = once(res, "finish");
  const url = new URL(`https://localhost${pathAndQuery}`);
  const handled = await dispatch({
    method,
    path: url.pathname,
    url,
    req: { headers } as IncomingMessage,
    res: res as unknown as ServerResponse,
  });
  expect(handled).toBe(true);
  if (!res.writableEnded) await finished;
  return res;
}

function query(params: Record<string, string>): string {
  return new URLSearchParams(params).toString();
}

function session(overrides: Partial<Session>): Session {
  return {
    id: "sess",
    status: "ready",
    createdAt: 1,
    lastActivity: 1,
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  } as Session;
}

function seed(): Fixture & { hostRoot: string; sandboxMount: string; outside: string } {
  const dataDir = tempRoot("oppi-current-data-");
  const home = tempRoot("oppi-current-home-");
  const hostRoot = tempRoot("oppi-current-host-ws-");
  const sandboxMount = tempRoot("oppi-current-sandbox-");
  const outside = tempRoot("oppi-current-outside-");

  writeFileSync(join(home, "notes.md"), "home notes\n");
  writeFileSync(join(hostRoot, "README.md"), "host workspace\n");
  mkdirSync(join(sandboxMount, "reports"));
  writeFileSync(join(sandboxMount, "reports", "out.txt"), "sandbox bytes\n");
  writeFileSync(join(outside, "private.txt"), "host-secret");
  symlinkSync(join(outside, "private.txt"), join(sandboxMount, "escape.txt"));
  symlinkSync(outside, join(sandboxMount, "escape-dir"));
  mkdirSync(join(dataDir, "drafts"), { recursive: true, mode: 0o700 });
  writeFileSync(join(dataDir, "drafts", "plan.md"), "draft plan\n");

  const workspaces: Workspace[] = [
    { id: "ws-host", name: "host", hostMount: hostRoot, createdAt: 1, updatedAt: 1 } as Workspace,
    {
      id: "ws-sandbox",
      name: "deep-research",
      runtime: "sandbox",
      hostMount: sandboxMount,
      createdAt: 1,
      updatedAt: 1,
    } as Workspace,
  ];
  const sessions = [
    session({ id: "host-session", workspaceId: "ws-host" }),
    session({ id: "sandbox-session", workspaceId: "ws-sandbox" }),
  ];
  return { dataDir, home, hostRoot, sandboxMount, outside, workspaces, sessions };
}

describe("GET/HEAD /files/current", () => {
  it("reads host paths outside any workspace and ~/ with the canonical path header", async () => {
    const fixture = seed();

    const absolute = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "host", path: join(fixture.outside, "private.txt") })}`,
    );
    expect(absolute.statusCode).toBe(200);
    expect(absolute.text()).toBe("host-secret");
    expect(absolute.headers["X-Oppi-Resolved-Path"]).toBe(join(fixture.outside, "private.txt"));

    const tilde = await request(
      fixture,
      "HEAD",
      `/files/current?${query({ origin: "host", path: "~/notes.md" })}`,
    );
    expect(tilde.statusCode).toBe(200);
    expect(tilde.headers["Content-Length"]).toBe("11");
    expect(tilde.headers["X-Oppi-Resolved-Path"]).toBe(join(fixture.home, "notes.md"));

    // Host origin has no relative namespace.
    const relative = await request(
      fixture,
      "HEAD",
      `/files/current?${query({ origin: "host", path: "notes.md" })}`,
    );
    expect(relative.statusCode).toBe(404);
  });

  it("fails closed for missing, unknown, duplicate, and conflicting origin parameters", async () => {
    const fixture = seed();
    const file = join(fixture.outside, "private.txt");
    for (const [search, message] of [
      [query({ path: file }), "Invalid origin"],
      [query({ origin: "owner", path: file }), "Invalid origin"],
      [query({ origin: "host" }), "path parameter required"],
      [
        query({ origin: "host", path: file, workspaceId: "ws-host" }),
        "Conflicting origin parameters",
      ],
      [query({ origin: "workspace", path: "README.md" }), "Conflicting origin parameters"],
      [
        query({
          origin: "workspace",
          workspaceId: "ws-host",
          sessionId: "host-session",
          path: "x",
        }),
        "Conflicting origin parameters",
      ],
      [
        query({ origin: "session", sessionId: "host-session", worktreeId: "main", path: "x" }),
        "Conflicting origin parameters",
      ],
      [
        query({ origin: "host", path: file, controlSessionId: "control-1" }),
        "Invalid query parameter: controlSessionId",
      ],
      [
        `origin=host&path=${encodeURIComponent(file)}&path=%2Fetc%2Fhosts`,
        "Invalid query parameter: path",
      ],
    ] as const) {
      const res = await request(fixture, "GET", `/files/current?${search}`);
      expect({ search, status: res.statusCode, body: JSON.parse(res.text()) }).toEqual({
        search,
        status: 400,
        body: { error: message },
      });
    }
  });

  it("resolves workspace, worktree, and host-workspace absolute paths without a secrecy check", async () => {
    const fixture = seed();
    execSync(
      "git init -b main && git add -A && git -c user.email=t@t -c user.name=t commit -qm init",
      {
        cwd: fixture.hostRoot,
        stdio: "ignore",
        env: { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null" },
      },
    );
    const worktree = await createWorkspaceWorktree(
      fixture.workspaces[0],
      { branch: "feature/current" },
      { dataDir: fixture.dataDir },
    );
    writeFileSync(join(worktree.path, "README.md"), "worktree bytes\n");

    const main = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "workspace", workspaceId: "ws-host", path: "README.md" })}`,
    );
    expect(main.text()).toBe("host workspace\n");

    const branch = await request(
      fixture,
      "GET",
      `/files/current?${query({
        origin: "workspace",
        workspaceId: "ws-host",
        worktreeId: worktree.id,
        path: "README.md",
      })}`,
    );
    expect(branch.text()).toBe("worktree bytes\n");

    const outsideHost = await request(
      fixture,
      "GET",
      `/files/current?${query({
        origin: "workspace",
        workspaceId: "ws-host",
        path: join(fixture.outside, "private.txt"),
      })}`,
    );
    expect(outsideHost.statusCode).toBe(200);
    expect(outsideHost.text()).toBe("host-secret");

    const missingWorktree = await request(
      fixture,
      "HEAD",
      `/files/current?${query({
        origin: "workspace",
        workspaceId: "ws-host",
        worktreeId: "gone",
        path: "README.md",
      })}`,
    );
    expect(missingWorktree.statusCode).toBe(404);
  });

  it("keeps sandbox workspace and session reads inside the mount after realpath", async () => {
    const fixture = seed();

    for (const origin of [
      { origin: "workspace", workspaceId: "ws-sandbox" },
      { origin: "session", sessionId: "sandbox-session" },
    ]) {
      const guest = await request(
        fixture,
        "GET",
        `/files/current?${query({ ...origin, path: "/workspace/deep-research/reports/out.txt" })}`,
      );
      expect(guest.statusCode).toBe(200);
      expect(guest.text()).toBe("sandbox bytes\n");
      // Sandbox files never disclose their host realpath.
      expect(guest.headers["X-Oppi-Resolved-Path"]).toBeUndefined();

      for (const path of [
        "escape.txt",
        "escape-dir/private.txt",
        "/workspace/deep-research/escape.txt",
        join(fixture.outside, "private.txt"),
        "../",
      ]) {
        const escaped = await request(
          fixture,
          "GET",
          `/files/current?${query({ ...origin, path })}`,
        );
        expect({ origin, path, status: escaped.statusCode }).toEqual({ origin, path, status: 403 });
        expect(escaped.text()).not.toContain("host-secret");
      }
    }
  });

  it("resolves session-relative paths from the session's actual cwd", async () => {
    const fixture = seed();

    const hostSession = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "session", sessionId: "host-session", path: "README.md" })}`,
    );
    expect(hostSession.text()).toBe("host workspace\n");

    const unknown = await request(
      fixture,
      "HEAD",
      `/files/current?${query({ origin: "session", sessionId: "nope", path: "plan.md" })}`,
    );
    expect(unknown.statusCode).toBe(404);
  });

  it("reads a worktree session from its worktree and never falls back to the main checkout", async () => {
    const fixture = seed();
    execSync(
      "git init -b main && git add -A && git -c user.email=t@t -c user.name=t commit -qm init",
      {
        cwd: fixture.hostRoot,
        stdio: "ignore",
        env: { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null" },
      },
    );
    const worktree = await createWorkspaceWorktree(
      fixture.workspaces[0],
      { branch: "feature/session-read" },
      { dataDir: fixture.dataDir },
    );
    mkdirSync(join(fixture.hostRoot, "notes"), { recursive: true });
    mkdirSync(join(worktree.path, "notes"), { recursive: true });
    writeFileSync(join(fixture.hostRoot, "notes", "hello.txt"), "wrong main checkout bytes\n");
    writeFileSync(join(worktree.path, "notes", "hello.txt"), "hello from worktree\n");
    fixture.sessions.push(
      session({ id: "worktree-session", workspaceId: "ws-host", worktreeId: worktree.id }),
    );
    const read = () =>
      request(
        fixture,
        "GET",
        `/files/current?${query({ origin: "session", sessionId: "worktree-session", path: "notes/hello.txt" })}`,
      );

    const found = await read();
    expect(found.statusCode).toBe(200);
    expect(found.text()).toBe("hello from worktree\n");

    // The main checkout still has the same path, so any fallback would serve it.
    rmSync(worktree.path, { recursive: true, force: true });
    const gone = await read();
    expect(gone.statusCode).toBe(404);
    expect(JSON.parse(gone.text())).toEqual({ error: "Session root not found" });
    expect(gone.text()).not.toContain("wrong main checkout bytes");
  });

  it("serves in-tree symlinks and `..` paths that leave a host workspace", async () => {
    const fixture = seed();
    symlinkSync(join(fixture.outside, "private.txt"), join(fixture.hostRoot, "outside-link.txt"));
    fixture.sessions.push(session({ id: "host-reader", workspaceId: "ws-host" }));

    for (const path of [
      "outside-link.txt",
      relative(fixture.hostRoot, join(fixture.outside, "private.txt")),
      join(fixture.outside, "private.txt"),
    ]) {
      const res = await request(
        fixture,
        "GET",
        `/files/current?${query({ origin: "session", sessionId: "host-reader", path })}`,
      );
      expect({ path, status: res.statusCode, body: res.text() }).toEqual({
        path,
        status: 200,
        body: "host-secret",
      });
    }
  });

  it("serves single byte ranges and rejects unsatisfiable ranges", async () => {
    const fixture = seed();
    const clip = join(fixture.outside, "clip.mp4");
    writeFileSync(clip, "0123456789");
    const search = `/files/current?${query({ origin: "host", path: clip })}`;

    const partial = await request(fixture, "GET", search, { range: "bytes=2-5" });
    expect(partial.statusCode).toBe(206);
    expect(partial.headers["Content-Range"]).toBe("bytes 2-5/10");
    expect(partial.headers["Content-Type"]).toBe("video/mp4");
    expect(partial.text()).toBe("2345");

    const unsatisfiable = await request(fixture, "GET", search, { range: "bytes=20-" });
    expect(unsatisfiable.statusCode).toBe(416);
    expect(unsatisfiable.headers["Content-Range"]).toBe("bytes */10");
  });
});

describe("browse size caps", () => {
  it("caps a whole read by the kind the name serves as", () => {
    const cap = (name: string) => browseSizeLimit(getContentType("", name));
    expect({
      text: cap("notes.md"),
      unrecognised: cap("archive-sample.zip"),
      image: cap("photo.png"),
      pdf: cap("report.pdf"),
      book: cap("novel.epub"),
      audio: cap("track.mp3"),
      video: cap("clip.mp4"),
    }).toEqual({
      text: MAX_BROWSE_TEXT_FILE_SIZE,
      unrecognised: MAX_BROWSE_TEXT_FILE_SIZE,
      image: MAX_BROWSE_IMAGE_FILE_SIZE,
      pdf: MAX_BROWSE_IMAGE_FILE_SIZE,
      book: MAX_BROWSE_BOOK_FILE_SIZE,
      audio: null,
      video: null,
    });
  });

  it("refuses a whole read over the cap but serves ranged and HEAD reads of any size", async () => {
    const fixture = seed();
    const archive = join(fixture.outside, "archive-sample.zip");
    writeFileSync(archive, "");
    truncateSync(archive, MAX_BROWSE_TEXT_FILE_SIZE + 1);
    const text = join(fixture.outside, "server.log");
    writeFileSync(text, "");
    truncateSync(text, MAX_BROWSE_TEXT_FILE_SIZE + 1);
    const size = MAX_BROWSE_TEXT_FILE_SIZE + 1;
    const search = (path: string) => `/files/current?${query({ origin: "host", path })}`;

    for (const path of [archive, text]) {
      const whole = await request(fixture, "GET", search(path));
      expect({ path, status: whole.statusCode, body: JSON.parse(whole.text()) }).toEqual({
        path,
        status: 413,
        body: { error: "File too large (max 100MB)" },
      });

      const head = await request(fixture, "HEAD", search(path));
      expect({ path, status: head.statusCode, length: head.headers["Content-Length"] }).toEqual({
        path,
        status: 200,
        length: String(size),
      });
      expect(head.body.length).toBe(0);
    }

    // A ranged read streams, so no cap applies: a download resuming near the end.
    const download = await request(fixture, "GET", search(archive), {
      range: `bytes=${size - 16}-`,
    });
    expect({
      status: download.statusCode,
      range: download.headers["Content-Range"],
      received: download.body.length,
    }).toEqual({
      status: 206,
      range: `bytes ${size - 16}-${size - 1}/${size}`,
      received: 16,
    });
  });

  it("states when the file was last modified", async () => {
    const fixture = seed();
    const archive = join(fixture.outside, "archive-sample.zip");
    writeFileSync(archive, "PK\u0005\u0006");
    const modified = new Date("2026-03-04T05:06:07Z");
    utimesSync(archive, modified, modified);

    const head = await request(
      fixture,
      "HEAD",
      `/files/current?${query({ origin: "host", path: archive })}`,
    );
    expect(head.headers["Last-Modified"]).toBe("Wed, 04 Mar 2026 05:06:07 GMT");
  });
});

describe("file versions and conditional reads", () => {
  const host = (path: string) => `/files/current?${query({ origin: "host", path })}`;

  it("names every read's version and answers a held one with 304 until the file changes", async () => {
    const fixture = seed();
    const clip = join(fixture.outside, "clip.mp4");
    writeFileSync(clip, Buffer.from([0, 0, 0, 1, 2, 3]));
    utimesSync(clip, new Date("2026-05-01T00:00:00Z"), new Date("2026-05-01T00:00:00Z"));

    const read = await request(fixture, "GET", host(clip));
    const head = await request(fixture, "HEAD", host(clip));
    const etag = read.headers.ETag;
    expect(etag).toMatch(/^"[0-9a-f-]+"$/);
    expect(head.headers.ETag).toBe(etag);
    expect(head.headers["Last-Modified"]).toBe("Fri, 01 May 2026 00:00:00 GMT");

    for (const method of ["GET", "HEAD"]) {
      const held = await request(fixture, method, host(clip), { "if-none-match": etag });
      expect({ status: held.statusCode, bytes: held.body.length, etag: held.headers.ETag }).toEqual(
        {
          status: 304,
          bytes: 0,
          etag,
        },
      );
      expect(held.headers["Content-Length"]).toBeUndefined();
    }
    const dated = await request(fixture, "GET", host(clip), {
      "if-modified-since": head.headers["Last-Modified"],
    });
    expect(dated.statusCode).toBe(304);

    writeFileSync(clip, Buffer.from([9, 9, 9, 9, 9, 9]));
    utimesSync(clip, new Date("2026-05-02T00:00:00Z"), new Date("2026-05-02T00:00:00Z"));
    const changed = await request(fixture, "GET", host(clip), { "if-none-match": etag });
    expect(changed.statusCode).toBe(200);
    expect([...changed.body]).toEqual([9, 9, 9, 9, 9, 9]);
    expect(changed.headers.ETag).not.toBe(etag);
    const redated = await request(fixture, "GET", host(clip), {
      "if-modified-since": head.headers["Last-Modified"],
    });
    expect(redated.statusCode).toBe(200);
  });

  it("tags an editable text file by its bytes on GET and HEAD alike, with its modification time", async () => {
    const fixture = seed();
    const readme = `/files/current?${query({ origin: "workspace", workspaceId: "ws-host", path: "README.md" })}`;
    utimesSync(
      join(fixture.hostRoot, "README.md"),
      new Date("2026-05-01T00:00:00Z"),
      new Date("2026-05-01T00:00:00Z"),
    );

    const read = await request(fixture, "GET", readme);
    const head = await request(fixture, "HEAD", readme);
    const etag = read.headers.ETag;
    expect(etag).toMatch(/^"sha256-[0-9a-f]{64}"$/);
    expect(head.headers.ETag).toBe(etag);
    expect(head.headers["Last-Modified"]).toBe("Fri, 01 May 2026 00:00:00 GMT");

    const held = await request(fixture, "GET", readme, { "if-none-match": etag });
    expect({ status: held.statusCode, bytes: held.body.length }).toEqual({ status: 304, bytes: 0 });

    writeFileSync(join(fixture.hostRoot, "README.md"), "edited\n");
    const changed = await request(fixture, "GET", readme, { "if-none-match": etag });
    expect({ status: changed.statusCode, body: changed.text() }).toEqual({
      status: 200,
      body: "edited\n",
    });
    expect(changed.headers.ETag).not.toBe(etag);
  });
});

describe("resumable, verified downloads", () => {
  const search = (path: string) => `/files/current?${query({ origin: "host", path })}`;

  it("names the version on ranged reads and resumes only while it holds", async () => {
    const fixture = seed();
    const archive = join(fixture.outside, "archive-sample.zip");
    writeFileSync(archive, "0123456789");

    const plain = await request(fixture, "GET", search(archive));
    const first = await request(fixture, "GET", search(archive), { range: "bytes=0-" });
    const etag = first.headers.ETag;
    expect(etag).toMatch(/^"[0-9a-f-]+"$/);
    expect(plain.headers.ETag).toBe(etag);

    const resumed = await request(fixture, "GET", search(archive), {
      range: "bytes=4-",
      "if-range": etag,
    });
    expect({
      status: resumed.statusCode,
      range: resumed.headers["Content-Range"],
      body: resumed.text(),
      etag: resumed.headers.ETag,
    }).toEqual({ status: 206, range: "bytes 4-9/10", body: "456789", etag });

    // Rewritten: the old tag no longer holds, so the whole new file comes back.
    writeFileSync(archive, "abcdefghijkl");
    utimesSync(archive, new Date("2026-05-01T00:00:00Z"), new Date("2026-05-01T00:00:00Z"));
    const restarted = await request(fixture, "GET", search(archive), {
      range: "bytes=4-",
      "if-range": etag,
    });
    expect({
      status: restarted.statusCode,
      range: restarted.headers["Content-Range"],
      body: restarted.text(),
    }).toEqual({ status: 200, range: undefined, body: "abcdefghijkl" });
    expect(restarted.headers.ETag).not.toBe(etag);

    // A date is not a version this server compares: the whole file.
    const dated = await request(fixture, "GET", search(archive), {
      range: "bytes=4-",
      "if-range": restarted.headers["Last-Modified"],
    });
    expect(dated.statusCode).toBe(200);
  });

  it("sends no more bytes than it announces when the file grows under the read", async () => {
    const fixture = seed();
    const data = join(fixture.outside, "data.csv");
    // Larger than the read stream's and the response's buffers, so the transfer
    // is still running when the writer appends.
    const settled = "day,score\n" + "1,90\n".repeat(80_000);
    writeFileSync(data, settled);
    const checked = await statServableFile(data);
    if (checked.kind !== "ok") throw new Error(`fixture not servable: ${checked.kind}`);

    // A response that holds what it is given: nothing reads it until the file
    // has grown, which is what a slow client does to an agent's rewrite.
    const res = new HeldResponse();
    const sending = sendFileBytes(
      { headers: {} } as IncomingMessage,
      res as unknown as ServerResponse,
      "GET",
      checked.file,
      { rangeLogTag: "test" },
    );
    await vi.waitFor(() => expect(res.headers["Content-Length"]).toBeDefined());
    const declared = Number(res.headers["Content-Length"]);
    expect(declared).toBe(Buffer.byteLength(settled));
    expect(res.headers.ETag).toBeDefined();

    appendFileSync(data, "2,88\n".repeat(40_000));
    res.on("data", (chunk: Buffer) => {
      res.body = Buffer.concat([res.body, chunk]);
    });
    res.resume();
    expect(await sending).toBe(200);

    // The body is the bytes the headers named, exactly: a file that grew under
    // the read is answered with a prefix of its new bytes, never with more than
    // `Content-Length`, whose extra bytes a client reads as the next response.
    expect(res.body.length).toBe(declared);
    expect(res.body.equals(Buffer.from(settled))).toBe(true);
  });

  it("sends the whole file's SHA-256 on request, computed once per version", async () => {
    const fixture = seed();
    const archive = join(fixture.outside, "archive-sample.zip");
    const bytes = Buffer.alloc(300_000, 7);
    writeFileSync(archive, bytes);
    const expected = `sha-256=:${createHash("sha256").update(bytes).digest("base64")}:`;
    const want = { "x-oppi-want-file-digest": "sha-256" };

    const unasked = await request(fixture, "GET", search(archive), { range: "bytes=0-0" });
    expect(unasked.headers["X-Oppi-File-Digest"]).toBeUndefined();

    openedHandles.length = 0;
    const tail = await request(fixture, "GET", search(archive), {
      ...want,
      range: "bytes=299990-",
    });
    expect(tail.headers["X-Oppi-File-Digest"]).toBe(expected);
    expect(tail.body.length).toBe(10);
    const firstRead = openedHandles.reduce((sum, entry) => sum + entry.bytesRead, 0);
    expect(firstRead).toBeGreaterThanOrEqual(bytes.length);

    openedHandles.length = 0;
    const again = await request(fixture, "GET", search(archive), {
      ...want,
      range: "bytes=299990-",
    });
    expect(again.headers["X-Oppi-File-Digest"]).toBe(expected);
    // Cached: only the ten bytes served are read.
    expect(openedHandles.reduce((sum, entry) => sum + entry.bytesRead, 0)).toBe(10);

    writeFileSync(archive, Buffer.alloc(300_000, 8));
    utimesSync(archive, new Date("2026-05-02T00:00:00Z"), new Date("2026-05-02T00:00:00Z"));
    const changed = await request(fixture, "HEAD", search(archive), want);
    expect(changed.headers["X-Oppi-File-Digest"]).not.toBe(expected);
  });

  it("compresses whole text-like files only", async () => {
    const fixture = seed();
    const log = join(fixture.outside, "server.log");
    const text = "2026-11-13 INFO request ok\n".repeat(2_000);
    writeFileSync(log, text);
    const archive = join(fixture.outside, "archive-sample.zip");
    writeFileSync(archive, Buffer.alloc(50_000, 1));
    const accepts = { "accept-encoding": "gzip, br" };

    const whole = await request(fixture, "GET", search(log), { ...accepts, range: "bytes=0-" });
    expect({
      status: whole.statusCode,
      encoding: whole.headers["Content-Encoding"],
      length: whole.headers["Content-Length"],
    }).toEqual({ status: 200, encoding: "br", length: undefined });
    expect(brotliDecompressSync(whole.body).toString("utf8")).toBe(text);
    expect(whole.body.length).toBeLessThan(text.length / 10);

    const gzip = await request(fixture, "GET", search(log), { "accept-encoding": "gzip" });
    expect(gunzipSync(gzip.body).toString("utf8")).toBe(text);

    // A resumed range is identity bytes at their offsets.
    const tail = await request(fixture, "GET", search(log), { ...accepts, range: "bytes=100-" });
    expect({ status: tail.statusCode, encoding: tail.headers["Content-Encoding"] }).toEqual({
      status: 206,
      encoding: undefined,
    });
    expect(tail.text()).toBe(text.slice(100));

    const zip = await request(fixture, "GET", search(archive), { ...accepts, range: "bytes=0-" });
    expect({ status: zip.statusCode, encoding: zip.headers["Content-Encoding"] }).toEqual({
      status: 206,
      encoding: undefined,
    });
  });
});

/**
 * A file an agent or a script rewrites in place while a read of it is on the
 * wire, on a kept-alive connection: the response framing must hold, or the
 * bytes it got wrong are read as the next response on the connection, which
 * then answers a different request with garbage.
 */
describe("a file rewritten under a read on a kept-alive connection", () => {
  interface WireResponse {
    status: number;
    contentLength: number;
    body: string;
    complete: boolean;
  }

  /**
   * Serves `/racy` with `sendFileBytes` and `/control` as eight fixed bytes,
   * takes a GET of each pipelined on one connection (the second asks to close
   * it), and returns every byte the server sent until the connection closed.
   */
  async function pipelinedGets(racy: string): Promise<Buffer> {
    const sending: Promise<number>[] = [];
    const server = createServer((req, res) => {
      if (req.url !== "/racy") {
        res.writeHead(200, { "Content-Length": "8" });
        res.end("control\n");
        return;
      }
      sending.push(
        statServableFile(racy).then((checked) => {
          if (checked.kind !== "ok") throw new Error(`fixture not servable: ${checked.kind}`);
          return sendFileBytes(req, res, "GET", checked.file, { rangeLogTag: "test" });
        }),
      );
    });
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const { port } = server.address() as AddressInfo;
    try {
      const socket = connect(port, "127.0.0.1");
      const received: Buffer[] = [];
      socket.on("data", (chunk: Buffer) => received.push(chunk));
      // A connection the server drops mid-response may also reset.
      socket.on("error", () => {});
      const closed = once(socket, "close");
      socket.write(
        "GET /racy HTTP/1.1\r\nHost: localhost\r\n\r\n" +
          "GET /control HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
      );
      await closed;
      // Every read handle is closed, whatever became of its response.
      expect(await Promise.all(sending)).toEqual([200]);
      return Buffer.concat(received);
    } finally {
      server.closeAllConnections();
      server.close();
    }
  }

  /** The responses in `raw`, framed as an HTTP/1.1 client frames them: by `Content-Length`. */
  function framed(raw: Buffer): WireResponse[] {
    const responses: WireResponse[] = [];
    let offset = 0;
    while (offset < raw.length) {
      const headEnd = raw.indexOf("\r\n\r\n", offset);
      const [statusLine = "", ...lines] = raw
        .subarray(offset, headEnd < 0 ? raw.length : headEnd)
        .toString("latin1")
        .split("\r\n");
      const status = /^HTTP\/1\.1 (\d{3}) /.exec(statusLine);
      if (headEnd < 0 || !status) {
        throw new Error(
          `response ${responses.length + 1} starts ${JSON.stringify(statusLine.slice(0, 80))}`,
        );
      }
      const contentLength = Number(
        lines.find((line) => /^content-length:/i.test(line))?.split(":")[1] ?? Number.NaN,
      );
      const body = raw.subarray(headEnd + 4, headEnd + 4 + contentLength);
      responses.push({
        status: Number(status[1]),
        contentLength,
        body: body.toString("latin1"),
        complete: body.length === contentLength,
      });
      offset = headEnd + 4 + contentLength;
    }
    return responses;
  }

  /** Runs `change` on the file once, at the first read of it after its open. */
  function onFirstRead(file: string, change: () => void): void {
    let changed = false;
    readHooks.beforeRead = (path) => {
      if (path !== file || changed) return;
      changed = true;
      change();
    };
  }

  afterEach(() => {
    readHooks.beforeRead = undefined;
  });

  it("answers a file empty at the open with no body, whatever a writer adds after", async () => {
    const racy = join(tempRoot("oppi-framing-empty-"), "weekly.csv");
    writeFileSync(racy, "");
    onFirstRead(racy, () => appendFileSync(racy, "week,km\n".repeat(500)));

    expect(framed(await pipelinedGets(racy))).toEqual([
      { status: 200, contentLength: 0, body: "", complete: true },
      { status: 200, contentLength: 8, body: "control\n", complete: true },
    ]);
  });

  it("closes the connection when a file shrinks under the read, before the next response", async () => {
    const racy = join(tempRoot("oppi-framing-shrink-"), "weekly.csv");
    writeFileSync(racy, "1234567890".repeat(10));
    onFirstRead(racy, () => truncateSync(racy, 10));

    // The client sees a read that failed and asks again; the other request on
    // the connection is never answered with the rest of this one's body.
    expect(framed(await pipelinedGets(racy))).toEqual([
      { status: 200, contentLength: 100, body: "1234567890", complete: false },
    ]);
  });
});

describe("GET /files/current for books", () => {
  it("serves EPUB as application/epub+zip under its own cap", async () => {
    const fixture = seed();
    expect(getContentType(".epub", "novel.epub")).toBe("application/epub+zip");

    const book = join(fixture.outside, "novel.epub");
    writeFileSync(book, "PK\u0003\u0004book bytes");
    const search = `/files/current?${query({ origin: "host", path: book })}`;
    const served = await request(fixture, "HEAD", search);
    expect({ status: served.statusCode, type: served.headers["Content-Type"] }).toEqual({
      status: 200,
      type: "application/epub+zip",
    });

    // Above the old 50 MB browse-media cap, still a book.
    const illustrated = join(fixture.outside, "illustrated.epub");
    writeFileSync(illustrated, "");
    truncateSync(illustrated, MAX_BROWSE_IMAGE_FILE_SIZE + 1);
    const large = await request(
      fixture,
      "HEAD",
      `/files/current?${query({ origin: "host", path: illustrated })}`,
    );
    expect(large.statusCode).toBe(200);

    // One byte over the book cap is refused, and no bytes are sent.
    const oversized = join(fixture.outside, "huge.epub");
    writeFileSync(oversized, "");
    truncateSync(oversized, MAX_BROWSE_BOOK_FILE_SIZE + 1);
    const refused = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "host", path: oversized })}`,
    );
    expect({ status: refused.statusCode, body: JSON.parse(refused.text()) }).toEqual({
      status: 413,
      body: { error: "File too large (max 100MB)" },
    });
  });
});

describe("GET /files/current/sidecars", () => {
  it("returns only same-stem timed-text regular files beside a host video", async () => {
    const fixture = seed();
    const movies = join(fixture.home, "Movies");
    mkdirSync(movies);
    for (const name of [
      "clip.mp4",
      "clip.srt",
      "clip.en.srt",
      "clip.zh-Hans.vtt",
      "CLIP.fr.ass",
      "clip.txt",
      "clip2.srt",
      "other.srt",
      "notes.md",
    ]) {
      writeFileSync(join(movies, name), "1\n00:00:00,000 --> 00:00:01,000\nHi\n");
    }
    mkdirSync(join(movies, "clip.de.srt"));

    const res = await request(
      fixture,
      "GET",
      `/files/current/sidecars?${query({ origin: "host", path: "~/Movies/clip.mp4" })}`,
    );
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.text())).toEqual({
      names: ["CLIP.fr.ass", "clip.en.srt", "clip.srt", "clip.zh-Hans.vtt"],
      truncated: false,
    });

    const missing = await request(
      fixture,
      "GET",
      `/files/current/sidecars?${query({ origin: "host", path: "~/Movies/absent.mp4" })}`,
    );
    expect(missing.statusCode).toBe(404);
  });

  it("omits sandbox sidecars that escape the mount", async () => {
    const fixture = seed();
    writeFileSync(join(fixture.sandboxMount, "reports", "clip.mp4"), "video");
    writeFileSync(join(fixture.sandboxMount, "reports", "clip.srt"), "srt");
    symlinkSync(
      join(fixture.outside, "private.txt"),
      join(fixture.sandboxMount, "reports", "clip.en.srt"),
    );

    const res = await request(
      fixture,
      "GET",
      `/files/current/sidecars?${query({
        origin: "session",
        sessionId: "sandbox-session",
        path: "/workspace/deep-research/reports/clip.mp4",
      })}`,
    );
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.text())).toEqual({ names: ["clip.srt"], truncated: false });
  });
});

/** 16-bit mono PCM WAV of `seconds` silence. */
function wav(seconds: number, sampleRate = 8_000): Buffer {
  const dataBytes = Math.round(seconds * sampleRate) * 2;
  const header = Buffer.alloc(44);
  header.write("RIFF", 0, "ascii");
  header.writeUInt32LE(36 + dataBytes, 4);
  header.write("WAVEfmt ", 8, "ascii");
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(1, 22);
  header.writeUInt32LE(sampleRate, 24);
  header.writeUInt32LE(sampleRate * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36, "ascii");
  header.writeUInt32LE(dataBytes, 40);
  return Buffer.concat([header, Buffer.alloc(dataBytes)]);
}

/** `fmt ` states 8 kHz mono 16-bit PCM: 16,000 bytes a second, 128 kbit/s. */
const PCM_8K_MONO = { codec: "pcm", sampleRate: 8_000, channels: 1, bitrate: 128_000 };

describe("GET /files/current/media-info", () => {
  it("reports audio length from the header and follows a rewrite of the same path", async () => {
    const fixture = seed();
    const clip = join(fixture.home, "clip.wav");
    writeFileSync(clip, wav(4.5));
    const url = `/files/current/media-info?${query({ origin: "host", path: "~/clip.wav" })}`;

    const first = await request(fixture, "GET", url);
    expect(first.statusCode).toBe(200);
    expect(JSON.parse(first.text())).toEqual({ durationSeconds: 4.5, format: PCM_8K_MONO });

    // An agent regenerating the clip in place must not keep the old length.
    writeFileSync(clip, wav(1.25));
    const rewritten = await request(fixture, "GET", url);
    expect(JSON.parse(rewritten.text())).toEqual({ durationSeconds: 1.25, format: PCM_8K_MONO });

    const clipHandles = openedHandles.filter((entry) => entry.path === clip);
    expect(clipHandles.length).toBeGreaterThan(0);
    for (const { handle } of clipHandles) expect(handle.fd).toBe(-1);
  });

  it("reports tags beside the length from a LIST that follows the audio", async () => {
    const fixture = seed();
    const value = Buffer.from("Episode 12", "utf8");
    const size = Buffer.alloc(4);
    size.writeUInt32LE(value.length);
    const subchunk = Buffer.concat([Buffer.from("INFOINAM", "latin1"), size, value]);
    const listSize = Buffer.alloc(4);
    listSize.writeUInt32LE(subchunk.length);
    const list = Buffer.concat([Buffer.from("LIST", "latin1"), listSize, subchunk]);
    const clip = Buffer.concat([wav(1), list]);
    writeFileSync(join(fixture.home, "episode.wav"), clip);

    const res = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/episode.wav" })}`,
    );
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.text())).toEqual({
      durationSeconds: 1,
      format: PCM_8K_MONO,
      tags: { title: "Episode 12" },
    });
  });

  it("keeps the length and format of a file whose tag section is garbage", async () => {
    const fixture = seed();
    const garbage = Buffer.alloc(64, 0xff);
    const size = Buffer.alloc(4);
    size.writeUInt32LE(garbage.length);
    const chunk = Buffer.concat([Buffer.from("id3 ", "latin1"), size, garbage]);
    writeFileSync(join(fixture.home, "bad-tags.wav"), Buffer.concat([wav(2), chunk]));

    const res = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/bad-tags.wav" })}`,
    );
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.text())).toEqual({ durationSeconds: 2, format: PCM_8K_MONO });
  });

  it("keeps the length when the tag pass exhausts its own budget", async () => {
    const fixture = seed();
    // 600 text frames of 4,000 bytes: more than the tag pass's 512 KiB budget.
    const text = Buffer.concat([Buffer.from([3]), Buffer.from("x".repeat(4_000), "utf8")]);
    const frames: Buffer[] = [];
    for (let i = 0; i < 600; i++) {
      const frame = Buffer.alloc(10);
      frame.write("TIT2", 0, "latin1");
      frame.writeUInt32BE(text.length, 4);
      frames.push(frame, text);
    }
    const body = Buffer.concat(frames);
    const tag = Buffer.concat([
      Buffer.from("ID3", "latin1"),
      Buffer.from([3, 0, 0]),
      Buffer.from([
        (body.length >> 21) & 0x7f,
        (body.length >> 14) & 0x7f,
        (body.length >> 7) & 0x7f,
        body.length & 0x7f,
      ]),
      body,
    ]);
    const size = Buffer.alloc(4);
    size.writeUInt32LE(tag.length);
    writeFileSync(
      join(fixture.home, "heavy-tags.wav"),
      Buffer.concat([wav(2), Buffer.from("id3 ", "latin1"), size, tag]),
    );

    const res = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/heavy-tags.wav" })}`,
    );
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.text())).toEqual({ durationSeconds: 2, format: PCM_8K_MONO });
  });

  it("answers without a length for unparseable, implausible, and non-audio files", async () => {
    const fixture = seed();
    writeFileSync(join(fixture.home, "broken.wav"), "not a wave file");
    // A crafted header: an `mvhd` with timescale 1 and a duration of 2^40
    // parses to ~1.1e12 s, which is not audio and must not reach the card.
    const mvhd = Buffer.alloc(8 + 32);
    mvhd.writeUInt32BE(mvhd.length, 0);
    mvhd.write("mvhd", 4, "ascii");
    mvhd[8] = 1;
    mvhd.writeUInt32BE(1, 28);
    mvhd.writeBigUInt64BE(2n ** 40n, 32);
    const moov = Buffer.concat([Buffer.alloc(8), mvhd]);
    moov.writeUInt32BE(moov.length, 0);
    moov.write("moov", 4, "ascii");
    writeFileSync(join(fixture.home, "crafted.m4a"), moov);

    for (const path of ["~/broken.wav", "~/crafted.m4a", "~/notes.md"]) {
      const res = await request(
        fixture,
        "GET",
        `/files/current/media-info?${query({ origin: "host", path })}`,
      );
      expect(res.statusCode).toBe(200);
      expect(JSON.parse(res.text())).toEqual({});
    }
  });

  it("skips metadata chunks of any size without reading them", async () => {
    const fixture = seed();
    // 18 MiB of LIST/INFO tags ahead of the audio: a parser that buffered them
    // would let a sandboxed session exhaust the server's heap.
    const tagBytes = 3 * 1024 * 1024;
    const list = Buffer.alloc(8 + 4 + 8 + tagBytes);
    list.write("LIST", 0, "ascii");
    list.writeUInt32LE(list.length - 8, 4);
    list.write("INFOINAM", 8, "ascii");
    list.writeUInt32LE(tagBytes, 16);
    const lists = Array.from({ length: 6 }, () => list);
    const header = wav(1);
    const bloated = Buffer.concat([header.subarray(0, 36), ...lists, header.subarray(36)]);
    bloated.writeUInt32LE(bloated.length - 8, 4);
    const path = join(fixture.home, "bloated.wav");
    writeFileSync(path, bloated);

    const res = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/bloated.wav" })}`,
    );
    expect(res.statusCode).toBe(200);
    expect(JSON.parse(res.text())).toEqual({ durationSeconds: 1, format: PCM_8K_MONO });
    const read = openedHandles
      .filter((entry) => entry.path === path)
      .reduce((total, entry) => total + entry.bytesRead, 0);
    expect(read).toBeLessThanOrEqual(4 * 1024);
  });

  it("keeps sandbox confinement and 404s a missing file", async () => {
    const fixture = seed();
    writeFileSync(join(fixture.outside, "host.wav"), wav(2));
    symlinkSync(join(fixture.outside, "host.wav"), join(fixture.sandboxMount, "escape.wav"));
    writeFileSync(join(fixture.sandboxMount, "reports", "take.wav"), wav(3));
    const sandboxURL = (path: string) =>
      `/files/current/media-info?${query({ origin: "session", sessionId: "sandbox-session", path })}`;

    const inside = await request(
      fixture,
      "GET",
      sandboxURL("/workspace/deep-research/reports/take.wav"),
    );
    expect(JSON.parse(inside.text())).toEqual({ durationSeconds: 3, format: PCM_8K_MONO });

    const escape = await request(fixture, "GET", sandboxURL("/workspace/deep-research/escape.wav"));
    expect(escape.statusCode).toBe(403);
    expect(escape.text()).not.toContain("durationSeconds");

    const missing = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/absent.wav" })}`,
    );
    expect(missing.statusCode).toBe(404);
  });
});

/** A WAV whose `id3 ` chunk holds one ID3v2.3 `APIC` front cover. */
function wavWithCover(cover: Buffer): Buffer {
  const apic = Buffer.concat([
    Buffer.from([0]),
    Buffer.from("image/png\u0000", "latin1"),
    Buffer.from([3, 0]),
    cover,
  ]);
  const frameHeader = Buffer.alloc(10);
  frameHeader.write("APIC", 0, "latin1");
  frameHeader.writeUInt32BE(apic.length, 4);
  const frames = Buffer.concat([frameHeader, apic]);
  const size = frames.length;
  const tag = Buffer.concat([
    Buffer.from("ID3", "latin1"),
    Buffer.from([3, 0, 0]),
    Buffer.from([(size >> 21) & 0x7f, (size >> 14) & 0x7f, (size >> 7) & 0x7f, size & 0x7f]),
    frames,
  ]);
  const chunkSize = Buffer.alloc(4);
  chunkSize.writeUInt32LE(tag.length);
  const clip = Buffer.concat([wav(1), Buffer.from("id3 ", "latin1"), chunkSize, tag]);
  clip.writeUInt32LE(clip.length - 8, 4);
  return clip;
}

describe("GET /files/current/media-artwork", () => {
  const cover = Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.alloc(256, 0x5a),
  ]);
  const artworkURL = (path: string) =>
    `/files/current/media-artwork?${query({ origin: "host", path })}`;

  it("names the cover in media info and serves it under the file's version", async () => {
    const fixture = seed();
    writeFileSync(join(fixture.home, "song.wav"), wavWithCover(cover));

    const info = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/song.wav" })}`,
    );
    expect(JSON.parse(info.text())).toMatchObject({ artwork: { mimeType: "image/png" } });

    const art = await request(fixture, "GET", artworkURL("~/song.wav"));
    expect(art.statusCode).toBe(200);
    expect(art.headers["Content-Type"]).toBe("image/png");
    expect(art.body.equals(cover)).toBe(true);
    const etag = art.headers.ETag;
    expect(etag).toMatch(/^".+"$/);

    // A client holding this version revalidates without the bytes.
    const held = await request(fixture, "GET", artworkURL("~/song.wav"), {
      "if-none-match": etag ?? "",
    });
    expect(held.statusCode).toBe(304);
    expect(held.body.length).toBe(0);

    // A rewritten file is a new version and a new cover.
    const newCover = Buffer.concat([cover.subarray(0, 8), Buffer.alloc(300, 0x6b)]);
    writeFileSync(join(fixture.home, "song.wav"), wavWithCover(newCover));
    const changed = await request(fixture, "GET", artworkURL("~/song.wav"), {
      "if-none-match": etag ?? "",
    });
    expect(changed.statusCode).toBe(200);
    expect(changed.body.equals(newCover)).toBe(true);
  });

  it("answers 404 for audio without a cover, a non-audio file, and a missing file", async () => {
    const fixture = seed();
    writeFileSync(join(fixture.home, "plain.wav"), wav(1));
    const info = await request(
      fixture,
      "GET",
      `/files/current/media-info?${query({ origin: "host", path: "~/plain.wav" })}`,
    );
    expect(JSON.parse(info.text())).not.toHaveProperty("artwork");

    for (const path of ["~/plain.wav", "~/notes.md", "~/absent.wav"]) {
      const res = await request(fixture, "GET", artworkURL(path));
      expect(res.statusCode).toBe(404);
      expect(res.headers["Content-Type"]).not.toMatch(/^image\//);
    }
  });

  it("keeps sandbox confinement", async () => {
    const fixture = seed();
    writeFileSync(join(fixture.outside, "host.wav"), wavWithCover(cover));
    symlinkSync(join(fixture.outside, "host.wav"), join(fixture.sandboxMount, "escape.wav"));
    const escape = await request(
      fixture,
      "GET",
      `/files/current/media-artwork?${query({
        origin: "session",
        sessionId: "sandbox-session",
        path: "/workspace/deep-research/escape.wav",
      })}`,
    );
    expect(escape.statusCode).toBe(403);
    expect(escape.body.includes(cover)).toBe(false);
  });
});

describe("checked path swapped before the bytes are served", () => {
  it("refuses a final-component or intermediate-directory symlink swap", async () => {
    const mount = tempRoot("oppi-swap-mount-");
    const outside = tempRoot("oppi-swap-outside-");
    writeFileSync(join(outside, "out.txt"), "host-secret");
    const checkedPath = join(mount, "dir", "out.txt");

    for (const swap of [
      () => {
        rmSync(checkedPath);
        symlinkSync(join(outside, "out.txt"), checkedPath);
      },
      () => {
        renameSync(join(mount, "dir"), join(mount, "dir-was"));
        symlinkSync(outside, join(mount, "dir"));
      },
    ]) {
      rmSync(join(mount, "dir"), { recursive: true, force: true });
      rmSync(join(mount, "dir-was"), { recursive: true, force: true });
      mkdirSync(join(mount, "dir"));
      writeFileSync(checkedPath, "in-mount");
      const checked = await statServableFile(checkedPath);
      if (checked.kind !== "ok") throw new Error(`fixture not servable: ${checked.kind}`);

      swap();
      const res = new MockWritableResponse();
      const finished = once(res, "finish");
      const status = await sendFileBytes(
        undefined,
        res as unknown as ServerResponse,
        "GET",
        checked.file,
        { rangeLogTag: "test" },
      );
      if (!res.writableEnded) await finished;
      expect(status).toBe(404);
      expect(res.statusCode).toBe(404);
      expect(res.text()).not.toContain("host-secret");
    }
  });

  it("closes the file handle when a client aborts a Range GET mid-transfer", async () => {
    const root = tempRoot("oppi-range-abort-");
    const clip = join(root, "clip.mp4");
    // Far larger than socket and stream buffers, so the abort lands mid-transfer.
    writeFileSync(clip, Buffer.alloc(8 * 1024 * 1024, 7));
    const checked = await statServableFile(clip);
    if (checked.kind !== "ok") throw new Error(`fixture not servable: ${checked.kind}`);

    const served: { sending: Promise<number>; closed: Promise<unknown> }[] = [];
    const server = createServer((req, res) => {
      served.push({
        closed: once(res, "close"),
        sending: sendFileBytes(req, res, req.method ?? "GET", checked.file, {
          rangeLogTag: "test",
        }),
      });
    });
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const { port } = server.address() as AddressInfo;

    const get = (range: string, abortOnFirstChunk: boolean) =>
      new Promise<{ status: number; bytes: number }>((resolveGet, rejectGet) => {
        const req = httpRequest({ port, host: "127.0.0.1", headers: { range } }, (res) => {
          let bytes = 0;
          res.on("data", (chunk: Buffer) => {
            bytes += chunk.length;
            if (abortOnFirstChunk) {
              req.destroy();
              resolveGet({ status: res.statusCode ?? 0, bytes });
            }
          });
          res.on("end", () => resolveGet({ status: res.statusCode ?? 0, bytes }));
        });
        req.on("error", (error) => {
          if (!abortOnFirstChunk) rejectGet(error);
        });
        req.end();
      });

    try {
      const aborted = await get("bytes=1024-", true);
      expect(aborted.status).toBe(206);
      expect(aborted.bytes).toBeGreaterThan(0);
      await served[0].closed;
      expect(await served[0].sending).toBe(206);
      const abortedHandles = openedHandles.filter((entry) => entry.path === clip);
      expect(abortedHandles).toHaveLength(1);
      expect(abortedHandles[0].handle.fd).toBe(-1);

      const next = await get("bytes=0-99", false);
      expect(next).toEqual({ status: 206, bytes: 100 });
      expect(await served[1].sending).toBe(206);
    } finally {
      server.closeAllConnections();
      server.close();
    }
  });

  it("omits escaping child symlinks from a confined listing", async () => {
    const mount = tempRoot("oppi-list-mount-");
    const outside = tempRoot("oppi-list-outside-");
    writeFileSync(join(outside, "big.bin"), "x".repeat(4096));
    writeFileSync(join(mount, "kept.txt"), "k");
    symlinkSync("kept.txt", join(mount, "kept-alias.txt"));
    symlinkSync(join(outside, "big.bin"), join(mount, "escape.bin"));

    const confined = await listDirectoryEntries(mount, ".", { confineSymlinks: true });
    expect(confined?.entries.map((entry) => entry.name).sort()).toEqual([
      "kept-alias.txt",
      "kept.txt",
    ]);
    const host = await listDirectoryEntries(mount, ".");
    expect(host?.entries.map((entry) => entry.name).sort()).toEqual([
      "escape.bin",
      "kept-alias.txt",
      "kept.txt",
    ]);
  });
});

/**
 * The owner reads a key, token, or env file like any other file: a link, a
 * chart, or the file browser opens `~/.ssh/id_ed25519` or a checkout's `.env`
 * on every origin. An image or PDF export reads with
 * `X-Oppi-Exclude-Credentials`, and those reads leave a credential out by every
 * name a read can give it, after symlinks, so its bytes never land in a
 * document that leaves the owner's devices.
 */
describe("credential reads", () => {
  function seedCredentials() {
    const fixture = seed();
    const { home, hostRoot, dataDir } = fixture;
    mkdirSync(join(home, ".ssh"));
    writeFileSync(join(home, ".ssh", "id_ed25519"), "PRIVATE KEY\n");
    mkdirSync(join(home, ".aws"));
    writeFileSync(join(home, ".aws", "usage.csv"), "key,cost\nAKIA,1\n");
    mkdirSync(join(home, ".claude"));
    writeFileSync(join(home, ".claude", ".credentials.json"), '{"oauth":"sk_live"}\n');
    mkdirSync(join(home, "notes"));
    writeFileSync(join(home, "notes", "keys.md"), "keyboard shortcuts\n");
    symlinkSync(join(home, ".ssh", "id_ed25519"), join(home, "notes", "pace.csv"));
    mkdirSync(join(home, "code", "deploy", ".ssh"), { recursive: true });
    writeFileSync(join(home, "code", "deploy", ".ssh", "config"), "Host prod\n");
    writeFileSync(join(hostRoot, ".env"), "TOKEN=live\n");
    writeFileSync(join(hostRoot, ".env.local"), "TOKEN=live\n");
    writeFileSync(join(hostRoot, "server.pem"), "CERT\n");
    writeFileSync(join(hostRoot, ".env.example"), "TOKEN=\n");
    writeFileSync(join(dataDir, "config.json"), '{"token":"sk_live"}\n');
    mkdirSync(join(dataDir, "ssh"));
    writeFileSync(join(dataDir, "ssh", "id_ed25519"), "PRIVATE KEY\n");
    mkdirSync(join(dataDir, "backups"));
    writeFileSync(join(dataDir, "backups", "config-pre-migration.json"), '{"token":"sk_live"}\n');
    mkdirSync(join(dataDir, "runtime-backups"));
    writeFileSync(join(dataDir, "runtime-backups", "server-runtime.tgz"), "config.json sk_live\n");
    return fixture;
  }

  /** The header every read of an image or PDF export sends. */
  const EXPORT = { [EXCLUDE_CREDENTIALS_HEADER]: "1" };

  function expectExcluded(res: MockWritableResponse, what: string) {
    expect(res.statusCode, what).toBe(403);
    if (res.text()) expect(JSON.parse(res.text()), what).toEqual(CREDENTIAL_EXCLUDED);
    expect(res.text(), what).not.toMatch(/PRIVATE KEY|AKIA|sk_live|TOKEN=live|Host prod/);
  }

  it("serves the owner a credential through every origin, by any name", async () => {
    const fixture = seedCredentials();
    const { home, dataDir } = fixture;
    const claude = join(home, ".claude", ".credentials.json");
    const reads: Array<[Record<string, string>, string]> = [
      [{ origin: "host", path: "~/.claude/.credentials.json" }, '{"oauth":"sk_live"}\n'],
      // A host workspace and its sessions resolve absolute paths too.
      [{ origin: "workspace", workspaceId: "ws-host", path: claude }, '{"oauth":"sk_live"}\n'],
      [{ origin: "session", sessionId: "host-session", path: claude }, '{"oauth":"sk_live"}\n'],
      [{ origin: "workspace", workspaceId: "ws-host", path: ".env" }, "TOKEN=live\n"],
      [{ origin: "session", sessionId: "host-session", path: ".env" }, "TOKEN=live\n"],
      [{ origin: "host", path: "~/.ssh/id_ed25519" }, "PRIVATE KEY\n"],
      // A link with an innocent name that leads to a key.
      [{ origin: "host", path: "~/notes/pace.csv" }, "PRIVATE KEY\n"],
      [{ origin: "host", path: join(dataDir, "config.json") }, '{"token":"sk_live"}\n'],
    ];
    for (const [params, body] of reads) {
      const what = `${params.origin} ${params.path}`;
      const res = await request(fixture, "GET", `/files/current?${query(params)}`);
      expect(res.statusCode, what).toBe(200);
      expect(res.text(), what).toBe(body);
    }
  });

  it("leaves a credential out of an export by any name: ~, file://, `..`, encoding, links", async () => {
    const fixture = seedCredentials();
    const { home, dataDir } = fixture;
    const names = [
      "~/.ssh/id_ed25519",
      join(home, ".aws", "usage.csv"),
      `file://${join(home, ".ssh", "id_ed25519")}`,
      "~/notes/../.ssh/id_ed25519",
      // A link with an innocent name that leads to a key.
      "~/notes/pace.csv",
      // A key store nested anywhere.
      "~/code/deploy/.ssh/config",
      // Oppi's own auth tokens and keys, and the backups that can hold copies.
      join(dataDir, "config.json"),
      join(dataDir, "ssh", "id_ed25519"),
      join(dataDir, "backups", "config-pre-migration.json"),
      join(dataDir, "runtime-backups", "server-runtime.tgz"),
    ];
    for (const path of names) {
      for (const method of ["GET", "HEAD"]) {
        const res = await request(
          fixture,
          method,
          `/files/current?${query({ origin: "host", path })}`,
          EXPORT,
        );
        expectExcluded(res, `${method} ${path}`);
      }
    }
    // A percent-encoded `..` and `/` still name the key.
    expectExcluded(
      await request(
        fixture,
        "GET",
        "/files/current?origin=host&path=~%2Fnotes%2F%2E%2E%2F.ssh%2Fid_ed25519",
        EXPORT,
      ),
      "encoded traversal",
    );
    // The companion routes answer nothing about it either.
    for (const route of ["sidecars", "media-info"]) {
      expectExcluded(
        await request(
          fixture,
          "GET",
          `/files/current/${route}?${query({ origin: "host", path: "~/.ssh/id_ed25519" })}`,
          EXPORT,
        ),
        route,
      );
    }
  });

  it("exports the neighbours: a note about keys, an env template, and the rest of the data directory", async () => {
    const fixture = seedCredentials();
    const plan = await request(
      fixture,
      "GET",
      `/files/current?${query({
        origin: "host",
        path: join(fixture.dataDir, "drafts", "plan.md"),
      })}`,
      EXPORT,
    );
    expect(plan.statusCode).toBe(200);
    expect(plan.text()).toBe("draft plan\n");

    const keys = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "host", path: "~/notes/keys.md" })}`,
      EXPORT,
    );
    expect(keys.statusCode).toBe(200);
    expect(keys.text()).toBe("keyboard shortcuts\n");

    const template = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "workspace", workspaceId: "ws-host", path: ".env.example" })}`,
      EXPORT,
    );
    expect(template.statusCode).toBe(200);
    expect(template.text()).toBe("TOKEN=\n");
  });

  it("leaves out a home credential that a host workspace or its session names by absolute path", async () => {
    const fixture = seedCredentials();
    const { home } = fixture;
    mkdirSync(join(home, ".config", "foo"), { recursive: true });
    writeFileSync(join(home, ".config", "foo", "tokens.json"), '{"t":"sk_live"}\n');

    for (const path of [
      join(home, ".claude", ".credentials.json"),
      join(home, ".config", "foo", "tokens.json"),
    ]) {
      for (const origin of [
        { origin: "workspace", workspaceId: "ws-host" },
        { origin: "session", sessionId: "host-session" },
      ]) {
        const res = await request(
          fixture,
          "GET",
          `/files/current?${query({ ...origin, path })}`,
          EXPORT,
        );
        expectExcluded(res, `${origin.origin} ${path}`);
      }
    }
  });

  it("leaves out a checkout's env and key files through the workspace and its sessions", async () => {
    const fixture = seedCredentials();
    for (const path of [".env", ".env.local", "server.pem"]) {
      for (const origin of [
        { origin: "workspace", workspaceId: "ws-host" },
        { origin: "session", sessionId: "host-session" },
      ]) {
        const res = await request(
          fixture,
          "GET",
          `/files/current?${query({ ...origin, path })}`,
          EXPORT,
        );
        expectExcluded(res, `${origin.origin} ${path}`);
      }
    }
  });

  it("exports a checkout's design tokens and secrets docs, but not a tokens file in the home folder", async () => {
    const fixture = seedCredentials();
    mkdirSync(join(fixture.hostRoot, "docs"));
    writeFileSync(join(fixture.hostRoot, "design-tokens.json"), '{"color":"#fff"}\n');
    writeFileSync(join(fixture.hostRoot, "tokens.json"), '{"space":4}\n');
    writeFileSync(join(fixture.hostRoot, "docs", "secrets.md"), "# Rotating secrets\n");
    writeFileSync(join(fixture.home, "tokens.json"), '{"github":"live"}\n');

    for (const path of ["design-tokens.json", "tokens.json", "docs/secrets.md"]) {
      for (const origin of [
        { origin: "workspace", workspaceId: "ws-host", path },
        { origin: "session", sessionId: "host-session", path },
        // A host link into the checkout is the same repository file.
        { origin: "host", path: join(fixture.hostRoot, path) },
      ]) {
        const res = await request(fixture, "GET", `/files/current?${query(origin)}`, EXPORT);
        expect(res.statusCode, `${origin.origin} ${path}`).toBe(200);
      }
    }
    expectExcluded(
      await request(
        fixture,
        "GET",
        `/files/current?${query({ origin: "host", path: "~/tokens.json" })}`,
        EXPORT,
      ),
      "~/tokens.json",
    );
  });

  it("leaves out Pi's config files that can hold API keys, and exports the rest", async () => {
    const seeded = seedCredentials();
    const fixture = { ...seeded, agentDir: join(seeded.home, ".pi", "agent") };
    mkdirSync(fixture.agentDir, { recursive: true });
    writeFileSync(join(fixture.agentDir, "models.json"), '{"providers":{"x":{"apiKey":"AKIA"}}}\n');
    writeFileSync(
      join(fixture.agentDir, "mcp.json"),
      '{"servers":{"x":{"env":{"TOKEN=live":"1"}}}}\n',
    );
    writeFileSync(join(fixture.agentDir, "settings.json"), '{"theme":"dark"}\n');
    writeFileSync(join(fixture.agentDir, "SYSTEM.md"), "# Pi\n");

    for (const path of ["~/.pi/agent/models.json", "~/.pi/agent/mcp.json"]) {
      expectExcluded(
        await request(fixture, "GET", `/files/current?${query({ origin: "host", path })}`, EXPORT),
        path,
      );
    }
    const settings = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "host", path: "~/.pi/agent/settings.json" })}`,
      EXPORT,
    );
    expect(settings.statusCode).toBe(200);
    const system = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "pi", path: "SYSTEM.md" })}`,
      EXPORT,
    );
    expect(system.text()).toBe("# Pi\n");
  });

  it("lists a credential folder's files for the owner", async () => {
    const fixture = seedCredentials();
    const names = (res: MockWritableResponse) =>
      JSON.parse(res.text()).entries.map((entry: { name: string }) => entry.name);
    for (const path of ["/host/contents/.ssh/", "/host/contents/notes/..%2F.ssh/"]) {
      const res = await request(fixture, "GET", path);
      expect(res.statusCode, path).toBe(200);
      expect(names(res), path).toEqual(["id_ed25519"]);
    }

    mkdirSync(join(fixture.hostRoot, ".ssh"));
    writeFileSync(join(fixture.hostRoot, ".ssh", "deploy_key"), "PRIVATE KEY\n");
    const dispatch = createWorkspaceFileRoutes(
      {
        storage: {
          getDataDir: () => fixture.dataDir,
          getWorkspace: (id: string) => fixture.workspaces.find((workspace) => workspace.id === id),
        },
      } as unknown as RouteContext,
      createRouteHelpers(),
    );
    const workspaceList = async (path: string) => {
      const res = new MockWritableResponse();
      const finished = once(res, "finish");
      const url = new URL(`https://localhost${path}`);
      await dispatch({
        method: "GET",
        path: url.pathname,
        url,
        req: { headers: {} } as IncomingMessage,
        res: res as unknown as ServerResponse,
      });
      if (!res.writableEnded) await finished;
      return res;
    };
    const keyStore = await workspaceList("/workspaces/ws-host/contents/.ssh/");
    expect(keyStore.statusCode).toBe(200);
    expect(names(keyStore)).toEqual(["deploy_key"]);
  });
});

describe("page folder reads (pageRoot)", () => {
  function seedPage() {
    const fixture = seed();
    const site = tempRoot("oppi-page-site-");
    writeFileSync(join(site, "index.html"), "<p>page</p>");
    writeFileSync(join(site, "app.js"), "app();");
    mkdirSync(join(site, "data"));
    writeFileSync(join(site, "data", "points.json"), "[1]");
    writeFileSync(join(site, ".secret.txt"), "dot secret");
    mkdirSync(join(site, ".git"));
    writeFileSync(join(site, ".git", "config"), "dot folder");
    writeFileSync(join(site, "server.pem"), "PRIVATE KEY\n");
    symlinkSync(join(fixture.outside, "private.txt"), join(site, "link-out.js"));
    symlinkSync(fixture.outside, join(site, "link-dir"));
    symlinkSync(join(site, ".secret.txt"), join(site, "link-dot.js"));
    mkdirSync(join(fixture.home, "Desktop", "proj"), { recursive: true });
    writeFileSync(join(fixture.home, "Desktop", "app.js"), "desktop");
    writeFileSync(join(fixture.home, "Desktop", "proj", "app.js"), "project");
    return { ...fixture, site };
  }

  const PAGE = { [EXCLUDE_CREDENTIALS_HEADER]: "1" };

  function pageRead(fixture: Fixture, params: Record<string, string>) {
    return request(fixture, "GET", `/files/current?${query(params)}`, PAGE);
  }

  function expectRefused(res: MockWritableResponse, what: string) {
    expect(res.statusCode, what).toBe(403);
    expect(res.text(), what).not.toMatch(/host-secret|dot secret|dot folder|PRIVATE KEY/);
  }

  it("serves a page the files inside its own folder", async () => {
    const fixture = seedPage();
    const { site } = fixture;
    for (const [path, body] of [
      [join(site, "app.js"), "app();"],
      [join(site, "data", "points.json"), "[1]"],
    ]) {
      const res = await pageRead(fixture, { origin: "host", path, pageRoot: site });
      expect(res.statusCode, path).toBe(200);
      expect(res.text(), path).toBe(body);
    }
    // A subfolder of a broad home folder is an ordinary page folder, by `~` too.
    const project = await pageRead(fixture, {
      origin: "host",
      path: "~/Desktop/proj/app.js",
      pageRoot: "~/Desktop/proj",
    });
    expect(project.statusCode).toBe(200);
    expect(project.text()).toBe("project");
  });

  it("refuses a symlink that leaves the folder, which the owner's own read follows", async () => {
    const fixture = seedPage();
    const { site } = fixture;
    for (const path of [join(site, "link-out.js"), join(site, "link-dir", "private.txt")]) {
      const res = await pageRead(fixture, { origin: "host", path, pageRoot: site });
      expectRefused(res, path);
      expect(JSON.parse(res.text()), path).toEqual(PAGE_FOLDER_REFUSED);
      const owner = await request(
        fixture,
        "GET",
        `/files/current?${query({ origin: "host", path })}`,
      );
      expect(owner.text(), path).toBe("host-secret");
    }
  });

  it("refuses `..`, even one that lands back inside, and a path outside the folder", async () => {
    const fixture = seedPage();
    const { site, outside } = fixture;
    for (const path of [
      `${site}/../${relative(join(site, ".."), outside)}/private.txt`,
      `${site}/data/../app.js`,
      join(outside, "private.txt"),
    ]) {
      expectRefused(await pageRead(fixture, { origin: "host", path, pageRoot: site }), path);
    }
  });

  it("refuses dot files and dot folders, by name and behind a link", async () => {
    const fixture = seedPage();
    const { site } = fixture;
    for (const name of [".secret.txt", ".git/config", "link-dot.js"]) {
      const path = join(site, name);
      expectRefused(await pageRead(fixture, { origin: "host", path, pageRoot: site }), name);
    }
  });

  it("reads nothing for a page in /, the home folder, its ancestors, or a broad home folder", async () => {
    const fixture = seedPage();
    const { home, site } = fixture;
    for (const [path, pageRoot] of [
      ["~/notes.md", "~"],
      [join(home, "notes.md"), home],
      [join(home, "notes.md"), join(home, "..")],
      [join(site, "app.js"), "/"],
      [join(home, "Desktop", "app.js"), join(home, "Desktop")],
      ["~/Desktop/app.js", "~/desktop"],
    ]) {
      expectRefused(await pageRead(fixture, { origin: "host", path, pageRoot }), pageRoot);
    }
  });

  it.runIf(process.platform === "darwin")(
    "reads nothing for a broad folder spelled on macOS's data volume",
    async () => {
      const fixture = seedPage();
      const dataHome = `/System/Volumes/Data${realpathSync(fixture.home)}`;
      for (const [path, pageRoot] of [
        [join(dataHome, "notes.md"), dataHome],
        [join(dataHome, "Desktop", "app.js"), join(dataHome, "Desktop")],
        [join(dataHome, "Desktop", "app.js"), "/System/Volumes/Data"],
      ]) {
        expectRefused(await pageRead(fixture, { origin: "host", path, pageRoot }), pageRoot);
      }
      const project = join(dataHome, "Desktop", "proj");
      const ok = await pageRead(fixture, {
        origin: "host",
        path: join(project, "app.js"),
        pageRoot: project,
      });
      expect(ok.statusCode).toBe(200);
      expect(ok.text()).toBe("project");
    },
  );

  it("leaves credential files out of a page read", async () => {
    const fixture = seedPage();
    const res = await request(
      fixture,
      "GET",
      `/files/current?${query({ origin: "host", path: join(fixture.site, "server.pem"), pageRoot: fixture.site })}`,
    );
    expectRefused(res, "server.pem");
    expect(JSON.parse(res.text())).toEqual(CREDENTIAL_EXCLUDED);
  });

  it("holds workspace and session page reads to the page folder", async () => {
    const fixture = seedPage();
    const { hostRoot, sandboxMount, outside } = fixture;
    mkdirSync(join(hostRoot, "site"));
    writeFileSync(join(hostRoot, "site", "app.js"), "ws app");
    symlinkSync(join(outside, "private.txt"), join(hostRoot, "site", "out.js"));
    for (const origin of [
      { origin: "workspace", workspaceId: "ws-host" },
      { origin: "session", sessionId: "host-session" },
    ]) {
      const ok = await pageRead(fixture, { ...origin, path: "site/app.js", pageRoot: "site" });
      expect(ok.statusCode, origin.origin).toBe(200);
      expect(ok.text(), origin.origin).toBe("ws app");
      for (const [path, pageRoot] of [
        ["site/out.js", "site"],
        ["README.md", "site"],
        [join(outside, "private.txt"), "site"],
      ]) {
        expectRefused(
          await pageRead(fixture, { ...origin, path, pageRoot }),
          `${origin.origin} ${path}`,
        );
      }
    }
    const sandbox = await pageRead(fixture, {
      origin: "workspace",
      workspaceId: "ws-sandbox",
      path: "reports/out.txt",
      pageRoot: "reports",
    });
    expect(sandbox.statusCode).toBe(200);
    expectRefused(
      await pageRead(fixture, {
        origin: "workspace",
        workspaceId: "ws-sandbox",
        path: "escape.txt",
        pageRoot: ".",
      }),
      "sandbox escape",
    );
  });

  it("takes pageRoot only on reads through the host, a workspace or a session", async () => {
    const fixture = seedPage();
    const pi = await pageRead(fixture, { origin: "pi", path: "SYSTEM.md", pageRoot: "." });
    expect(pi.statusCode).toBe(400);
    const put = await request(
      fixture,
      "PUT",
      `/files/current?${query({ origin: "host", path: join(fixture.site, "app.js"), pageRoot: fixture.site })}`,
    );
    expect(put.statusCode).toBe(400);
  });
});
