import { describe, expect, it } from "vitest";

import {
  admitSessionRoute,
  matchFocusedSessionStreamPath,
  type SessionRouteStore,
} from "../src/session-route-scope.js";
import type { Session, Workspace } from "../src/types.js";

function workspace(id: string): Workspace {
  return { id, name: id } as Workspace;
}

function session(overrides: Partial<Session> = {}): Session {
  return {
    id: "sess-1",
    status: "ready",
    createdAt: 1,
    lastActivity: 1,
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
    ...overrides,
  };
}

function store(options: {
  workspaces?: Record<string, Workspace>;
  sessions?: Record<string, Session>;
}): SessionRouteStore {
  return {
    getWorkspace: (id) => options.workspaces?.[id],
    getSession: (id) => options.sessions?.[id],
  };
}

describe("matchFocusedSessionStreamPath", () => {
  it("matches only the workspace session stream path", () => {
    expect(matchFocusedSessionStreamPath("/workspaces/ws-1/sessions/session-1/stream")).toEqual({
      scope: "workspace",
      workspaceId: "ws-1",
      sessionId: "session-1",
    });
    expect(matchFocusedSessionStreamPath("/control-sessions/control-1/stream")).toBeNull();
    expect(matchFocusedSessionStreamPath("/sessions/session-1/stream")).toBeNull();
  });

  it("URL-decodes stream ids and rejects malformed encoding", () => {
    expect(matchFocusedSessionStreamPath("/workspaces/ws%2F1/sessions/sess%201/stream")).toEqual({
      scope: "workspace",
      workspaceId: "ws/1",
      sessionId: "sess 1",
    });
    expect(matchFocusedSessionStreamPath("/workspaces/%/sessions/s/stream")).toBeNull();
  });
});

describe("admitSessionRoute", () => {
  const ws = workspace("ws-1");
  const owned = session({ id: "sess-1", workspaceId: "ws-1" });
  const foreign = session({ id: "sess-2", workspaceId: "ws-2" });
  const workspaceless = session({
    id: "stray",
    workspaceId: undefined,
    serverDurable: { storeId: "stray", conversationId: 4 },
  });

  it("admits a workspace session and reports missing workspace, missing session, and wrong workspace", () => {
    const lookup = store({
      workspaces: { "ws-1": ws },
      sessions: { "sess-1": owned, "sess-2": foreign },
    });

    expect(
      admitSessionRoute(lookup, { scope: "workspace", workspaceId: "ws-1", sessionId: "sess-1" }),
    ).toEqual({ kind: "ok", session: owned, workspace: ws });
    expect(
      admitSessionRoute(lookup, {
        scope: "workspace",
        workspaceId: "missing",
        sessionId: "sess-1",
      }),
    ).toEqual({ kind: "workspace-missing" });
    expect(
      admitSessionRoute(lookup, { scope: "workspace", workspaceId: "ws-1", sessionId: "missing" }),
    ).toEqual({ kind: "session-missing" });
    expect(
      admitSessionRoute(lookup, { scope: "workspace", workspaceId: "ws-1", sessionId: "sess-2" }),
    ).toEqual({ kind: "wrong-workspace" });
  });

  it("skips workspace existence for stream-style workspace admission", () => {
    const lookup = store({ sessions: { "sess-1": owned, "sess-2": foreign } });
    const route = { scope: "workspace" as const, workspaceId: "ws-1", sessionId: "sess-1" };

    expect(admitSessionRoute(lookup, route)).toEqual({ kind: "workspace-missing" });
    expect(admitSessionRoute(lookup, route, { workspaceMustExist: false })).toEqual({
      kind: "ok",
      session: owned,
    });
    expect(
      admitSessionRoute(
        lookup,
        { scope: "workspace", workspaceId: "ws-1", sessionId: "sess-2" },
        { workspaceMustExist: false },
      ),
    ).toEqual({ kind: "wrong-workspace" });
  });

  it("admits any existing session on the generic family, workspace-less included", () => {
    const lookup = store({ sessions: { stray: workspaceless, "sess-1": owned } });

    expect(admitSessionRoute(lookup, { scope: "generic", sessionId: "sess-1" })).toEqual({
      kind: "ok",
      session: owned,
    });
    expect(admitSessionRoute(lookup, { scope: "generic", sessionId: "stray" })).toEqual({
      kind: "ok",
      session: workspaceless,
    });
    expect(admitSessionRoute(lookup, { scope: "generic", sessionId: "missing" })).toEqual({
      kind: "session-missing",
    });
  });
});
