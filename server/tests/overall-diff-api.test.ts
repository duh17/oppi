import { describe, expect, it } from "vitest";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { RouteHandler, type RouteContext } from "../src/routes/index.js";
import { makeRouteSessions } from "./harness/route-test-helpers.js";
import { CREDENTIAL_READ_REFUSAL } from "../src/file-edit-owner.js";
import type { Session, Workspace } from "../src/types.js";

interface MockResponse {
  statusCode: number;
  headers: Record<string, string>;
  body: string;
  writeHead: (status: number, headers: Record<string, string>) => MockResponse;
  end: (payload?: string) => void;
}

function makeResponse(): MockResponse {
  return {
    statusCode: 0,
    headers: {},
    body: "",
    writeHead(status: number, headers: Record<string, string>): MockResponse {
      this.statusCode = status;
      this.headers = headers;
      return this;
    },
    end(payload?: string): void {
      this.body = payload ?? "";
    },
  };
}

function makeUser(): User {
  return {
    id: "u1",
    name: "Bob",
    token: "tok",
    createdAt: Date.now(),
  };
}

function makeSession(id: string): Session {
  const now = Date.now();
  return {
    id,
    workspaceId: "w1",
    status: "ready",
    createdAt: now,
    lastActivity: now,
    messageCount: 0,
    tokens: { input: 0, output: 0 },
    cost: 0,
  };
}

function makeWorkspace(baseDir: string, session: Session): Workspace {
  const now = Date.now();
  return {
    id: session.workspaceId ?? "w1",
    name: "workspace",
    hostMount: workspaceRootDir(baseDir, session),
    createdAt: now,
    updatedAt: now,
  };
}

function workspaceTraceDir(baseDir: string, session: Session): string {
  return join(
    baseDir,
    session.workspaceId!,
    "sessions",
    session.id,
    "agent",
    "sessions",
    "--work--",
  );
}

function workspaceRootDir(baseDir: string, session: Session): string {
  return join(baseDir, session.workspaceId!, "workspace");
}

describe("GET /workspaces/:wid/sessions/:id/diff", () => {
  it("returns baseline/current text and net stats for edit revisions", async () => {
    const baseDir = mkdtempSync(join(tmpdir(), "oppi-server-overall-diff-"));
    const session = makeSession("s1");

    try {
      const traceDir = workspaceTraceDir(baseDir, session);
      mkdirSync(traceDir, { recursive: true });

      const workspaceDir = workspaceRootDir(baseDir, session);
      mkdirSync(workspaceDir, { recursive: true });
      writeFileSync(join(workspaceDir, "file.txt"), "B", "utf8");

      const jsonl = [
        JSON.stringify({ type: "session", id: "root", timestamp: "2026-02-11T02:00:00.000Z" }),
        JSON.stringify({
          type: "message",
          id: "u-msg",
          parentId: "root",
          timestamp: "2026-02-11T02:00:01.000Z",
          message: { role: "user", content: "edit file" },
        }),
        JSON.stringify({
          type: "message",
          id: "a-msg",
          parentId: "u-msg",
          timestamp: "2026-02-11T02:00:02.000Z",
          message: {
            role: "assistant",
            content: [
              {
                type: "toolCall",
                id: "tc-edit-1",
                name: "edit",
                arguments: {
                  path: "file.txt",
                  oldText: "A",
                  newText: "B",
                },
              },
            ],
          },
        }),
      ].join("\n");

      writeFileSync(join(traceDir, "20260211_uuid.jsonl"), `${jsonl}\n`, "utf8");

      const ctx = {
        sessions: makeRouteSessions(),
        storage: {
          getSession: (sessionId: string) => (sessionId === session.id ? session : undefined),
          getWorkspace: () => makeWorkspace(baseDir, session),
          getDataDir: () => baseDir,
        },
      } as unknown as RouteContext;

      const routes = new RouteHandler(ctx);
      const res = makeResponse();

      await routes.dispatch(
        "GET",
        "/workspaces/w1/sessions/s1/diff",
        new URL("http://localhost/workspaces/w1/sessions/s1/diff?path=file.txt"),
        {} as never,
        res as never,
      );

      expect(res.statusCode).toBe(200);
      const body = JSON.parse(res.body) as {
        workspaceId: string;
        path: string;
        revisionCount: number;
        baselineText: string;
        currentText: string;
        addedLines: number;
        removedLines: number;
        hunks: Array<{
          oldStart: number;
          oldCount: number;
          newStart: number;
          newCount: number;
          lines: Array<{
            kind: string;
            text: string;
            oldLine: number | null;
            newLine: number | null;
          }>;
        }>;
        cacheKey: string;
      };

      expect(body.workspaceId).toBe("w1");
      expect(body.path).toBe("file.txt");
      expect(body.revisionCount).toBe(1);
      expect(body.baselineText).toBe("A");
      expect(body.currentText).toBe("B");
      expect(body.addedLines).toBe(1);
      expect(body.removedLines).toBe(1);
      expect(body.hunks).toHaveLength(1);
      expect(body.hunks[0].lines).toEqual([
        {
          kind: "removed",
          text: "A",
          oldLine: 1,
          newLine: null,
          spans: [{ start: 0, end: 1, kind: "changed" }],
        },
        {
          kind: "added",
          text: "B",
          oldLine: null,
          newLine: 1,
          spans: [{ start: 0, end: 1, kind: "changed" }],
        },
      ]);
      expect(body.cacheKey).toContain("s1:file.txt:");
    } finally {
      rmSync(baseDir, { recursive: true, force: true });
    }
  });

  it("refuses the diff of an env file the session edited, but not of its template", async () => {
    const baseDir = mkdtempSync(join(tmpdir(), "oppi-server-overall-diff-"));
    const session = makeSession("s1");

    try {
      const traceDir = workspaceTraceDir(baseDir, session);
      mkdirSync(traceDir, { recursive: true });
      const workspaceDir = workspaceRootDir(baseDir, session);
      mkdirSync(workspaceDir, { recursive: true });
      writeFileSync(join(workspaceDir, ".env"), "TOKEN=new\nDB_PASSWORD=hunter2\n", "utf8");
      writeFileSync(join(workspaceDir, ".env.example"), "TOKEN=\n", "utf8");
      const edit = (id: string, parentId: string, path: string, oldText: string, newText: string) =>
        JSON.stringify({
          type: "message",
          id,
          parentId,
          timestamp: "2026-02-11T02:00:02.000Z",
          message: {
            role: "assistant",
            content: [
              {
                type: "toolCall",
                id: `tc-${id}`,
                name: "edit",
                arguments: { path, oldText, newText },
              },
            ],
          },
        });
      const jsonl = [
        JSON.stringify({ type: "session", id: "root", timestamp: "2026-02-11T02:00:00.000Z" }),
        edit("a1", "root", ".env", "TOKEN=old", "TOKEN=new"),
        edit("a2", "a1", ".env.example", "TOKEN=x", "TOKEN="),
      ].join("\n");
      writeFileSync(join(traceDir, "20260211_uuid.jsonl"), `${jsonl}\n`, "utf8");

      const ctx = {
        sessions: makeRouteSessions(),
        storage: {
          getSession: () => session,
          getWorkspace: () => makeWorkspace(baseDir, session),
          getDataDir: () => baseDir,
        },
      } as unknown as RouteContext;
      const routes = new RouteHandler(ctx);
      const diff = async (path: string) => {
        const res = makeResponse();
        await routes.dispatch(
          "GET",
          "/workspaces/w1/sessions/s1/diff",
          new URL(
            `http://localhost/workspaces/w1/sessions/s1/diff?path=${encodeURIComponent(path)}`,
          ),
          {} as never,
          res as never,
        );
        return res;
      };

      const env = await diff(".env");
      expect(env.statusCode).toBe(403);
      expect(JSON.parse(env.body)).toEqual(CREDENTIAL_READ_REFUSAL);
      expect(env.body).not.toContain("hunter2");

      const template = await diff(".env.example");
      expect(template.statusCode).toBe(200);
      expect(JSON.parse(template.body).currentText).toBe("TOKEN=\n");
    } finally {
      rmSync(baseDir, { recursive: true, force: true });
    }
  });

  it("returns 404 when requested path has no mutations", async () => {
    const baseDir = mkdtempSync(join(tmpdir(), "oppi-server-overall-diff-"));
    const session = makeSession("s1");

    try {
      const traceDir = workspaceTraceDir(baseDir, session);
      mkdirSync(traceDir, { recursive: true });
      writeFileSync(join(traceDir, "20260211_uuid.jsonl"), "", "utf8");

      const ctx = {
        sessions: makeRouteSessions(),
        storage: {
          getSession: () => session,
          getWorkspace: () => makeWorkspace(baseDir, session),
          getDataDir: () => baseDir,
        },
      } as unknown as RouteContext;

      const routes = new RouteHandler(ctx);
      const res = makeResponse();

      await routes.dispatch(
        "GET",
        "/workspaces/w1/sessions/s1/diff",
        new URL("http://localhost/workspaces/w1/sessions/s1/diff?path=file.txt"),
        {} as never,
        res as never,
      );

      expect(res.statusCode).toBe(404);
    } finally {
      rmSync(baseDir, { recursive: true, force: true });
    }
  });

  it("returns 400 when path query parameter is missing", async () => {
    const baseDir = mkdtempSync(join(tmpdir(), "oppi-server-overall-diff-"));
    const session = makeSession("s1");

    try {
      const ctx = {
        sessions: makeRouteSessions(),
        storage: {
          getSession: () => session,
          getWorkspace: () => makeWorkspace(baseDir, session),
          getDataDir: () => baseDir,
        },
      } as unknown as RouteContext;

      const routes = new RouteHandler(ctx);
      const res = makeResponse();

      await routes.dispatch(
        "GET",
        "/workspaces/w1/sessions/s1/diff",
        new URL("http://localhost/workspaces/w1/sessions/s1/diff"),
        {} as never,
        res as never,
      );

      expect(res.statusCode).toBe(400);
      expect(res.body).toContain("path parameter required");
    } finally {
      rmSync(baseDir, { recursive: true, force: true });
    }
  });

  it("supports namespaced write tool calls and ignores non-mutations", async () => {
    const baseDir = mkdtempSync(join(tmpdir(), "oppi-server-overall-diff-"));
    const session = makeSession("s1");

    try {
      const traceDir = workspaceTraceDir(baseDir, session);
      mkdirSync(traceDir, { recursive: true });

      const workspaceDir = workspaceRootDir(baseDir, session);
      mkdirSync(workspaceDir, { recursive: true });
      writeFileSync(join(workspaceDir, "file.txt"), "hello", "utf8");

      const jsonl = [
        JSON.stringify({ type: "session", id: "root", timestamp: "2026-02-11T02:00:00.000Z" }),
        JSON.stringify({
          type: "message",
          id: "a-msg",
          parentId: "root",
          timestamp: "2026-02-11T02:00:02.000Z",
          message: {
            role: "assistant",
            content: [
              {
                type: "toolCall",
                id: "tc-read-ignore",
                name: "functions.read",
                arguments: {
                  path: "file.txt",
                },
              },
              {
                type: "toolCall",
                id: "tc-write-1",
                name: "functions.write",
                arguments: {
                  path: "file.txt",
                  content: "hello",
                },
              },
            ],
          },
        }),
      ].join("\n");

      writeFileSync(join(traceDir, "20260211_uuid.jsonl"), `${jsonl}\n`, "utf8");

      const ctx = {
        sessions: makeRouteSessions(),
        storage: {
          getSession: (sessionId: string) => (sessionId === session.id ? session : undefined),
          getWorkspace: () => makeWorkspace(baseDir, session),
          getDataDir: () => baseDir,
        },
      } as unknown as RouteContext;

      const routes = new RouteHandler(ctx);
      const res = makeResponse();

      await routes.dispatch(
        "GET",
        "/workspaces/w1/sessions/s1/diff",
        new URL("http://localhost/workspaces/w1/sessions/s1/diff?path=file.txt"),
        {} as never,
        res as never,
      );

      expect(res.statusCode).toBe(200);
      const body = JSON.parse(res.body) as {
        revisionCount: number;
        baselineText: string;
        currentText: string;
        addedLines: number;
        removedLines: number;
      };

      expect(body.revisionCount).toBe(1);
      expect(body.baselineText).toBe("");
      expect(body.currentText).toBe("hello");
      expect(body.addedLines).toBe(1);
      expect(body.removedLines).toBe(0);
    } finally {
      rmSync(baseDir, { recursive: true, force: true });
    }
  });

  it("supports workspace-scoped overall diff route", async () => {
    const baseDir = mkdtempSync(join(tmpdir(), "oppi-server-overall-diff-"));
    const session = makeSession("s1");

    try {
      const traceDir = workspaceTraceDir(baseDir, session);
      mkdirSync(traceDir, { recursive: true });

      const workspaceDir = workspaceRootDir(baseDir, session);
      mkdirSync(workspaceDir, { recursive: true });
      writeFileSync(join(workspaceDir, "file.txt"), "B", "utf8");

      const jsonl = [
        JSON.stringify({ type: "session", id: "root", timestamp: "2026-02-11T02:00:00.000Z" }),
        JSON.stringify({
          type: "message",
          id: "a-msg",
          parentId: "root",
          timestamp: "2026-02-11T02:00:02.000Z",
          message: {
            role: "assistant",
            content: [
              {
                type: "toolCall",
                id: "tc-edit-1",
                name: "edit",
                arguments: {
                  path: "file.txt",
                  oldText: "A",
                  newText: "B",
                },
              },
            ],
          },
        }),
      ].join("\n");

      writeFileSync(join(traceDir, "20260211_uuid.jsonl"), `${jsonl}\n`, "utf8");

      const ctx = {
        sessions: makeRouteSessions(),
        storage: {
          getSession: (sessionId: string) => (sessionId === session.id ? session : undefined),
          getWorkspace: () => makeWorkspace(baseDir, session),
          getDataDir: () => baseDir,
        },
      } as unknown as RouteContext;

      const routes = new RouteHandler(ctx);
      const res = makeResponse();

      await routes.dispatch(
        "GET",
        "/workspaces/w1/sessions/s1/diff",
        new URL("http://localhost/workspaces/w1/sessions/s1/diff?path=file.txt"),
        {} as never,
        res as never,
      );

      expect(res.statusCode).toBe(200);
      const body = JSON.parse(res.body) as {
        path: string;
        baselineText: string;
        currentText: string;
      };
      expect(body.path).toBe("file.txt");
      expect(body.baselineText).toBe("A");
      expect(body.currentText).toBe("B");
    } finally {
      rmSync(baseDir, { recursive: true, force: true });
    }
  });
});
