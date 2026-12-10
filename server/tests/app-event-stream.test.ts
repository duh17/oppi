import { EventEmitter } from "node:events";
import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

import {
  APP_EVENT_MESSAGES_FIXTURE_DESCRIPTION,
  APP_EVENT_MESSAGES_SNAPSHOT_FILE,
  assertProtocolFixtureBytes,
  buildCanonicalAppEventMessages,
  serializeProtocolFixture,
} from "./protocol-fixtures.js";
import {
  APP_EVENT_ALLOWED_TYPES,
  APP_EVENT_FORBIDDEN_SERVER_MESSAGE_TYPES,
  APP_EVENT_REPLAY_MAX_AGE_MS,
  APP_EVENT_REPLAY_MAX_BYTES,
  APP_EVENT_REPLAY_MAX_EVENTS,
  AppEventStreamMux,
  isAppEventAllowedType,
  parseAppEventResumeRequest,
  type AppEventResumeRequest,
} from "../src/app-event-stream.js";
import type { AppEventMessage, ServerMessage, Session } from "../src/types.js";

const canonicalMessages = buildCanonicalAppEventMessages();
const expectedCanonicalSnapshot = serializeProtocolFixture(
  APP_EVENT_MESSAGES_FIXTURE_DESCRIPTION,
  canonicalMessages,
);

function makeSession(id = "sess-1", workspaceId = "ws-1"): Session {
  return {
    id,
    workspaceId,
    workspaceName: "Workspace One",
    name: "Test session",
    status: "ready",
    createdAt: 1_791_650_000_000,
    lastActivity: 1_791_650_010_000,
    model: "anthropic/claude-sonnet-4-20250514",
    messageCount: 1,
    tokens: { input: 10, output: 5, cacheRead: 0, cacheWrite: 0 },
    cost: 0.001,
    firstMessage: "Hello",
    launch: {
      source: "agent",
      agentId: "agent-reviewer",
      agentVersion: 4,
      agentIcon: { kind: "symbol", name: "checkmark.shield" },
      status: "accepted",
      requestedAt: 1_791_649_999_000,
    },
  };
}

class FakeWebSocket extends EventEmitter {
  readyState = WebSocket.OPEN;
  sent: AppEventMessage[] = [];

  send(data: string): void {
    this.sent.push(JSON.parse(data) as AppEventMessage);
  }

  ping(): void {}

  terminate(): void {
    this.readyState = WebSocket.CLOSED;
  }

  close(code = 1000): void {
    this.readyState = WebSocket.CLOSED;
    this.emit("close", code, Buffer.from(""));
  }

  receiveJson(value: unknown): void {
    this.emit("message", Buffer.from(JSON.stringify(value)), false);
  }
}

function makeMux(now: () => number = () => 1_791_650_100_000): {
  mux: AppEventStreamMux;
  session: Session;
  pendingMessages: ServerMessage[];
  trackConnection: ReturnType<typeof vi.fn>;
  untrackConnection: ReturnType<typeof vi.fn>;
} {
  const session = makeSession();
  const sessions = new Map([[session.id, session]]);
  const pendingMessages: ServerMessage[] = [];
  const trackConnection = vi.fn();
  const untrackConnection = vi.fn();
  const mux = new AppEventStreamMux({
    storage: {
      getSession: (sessionId: string) => sessions.get(sessionId),
    },
    sessionRuntimes: {
      getActiveSessionIds: () => new Set([session.id]),
      getActiveSession: (sessionId: string) => sessions.get(sessionId),
      getSessionSnapshot: (sessionId: string) => sessions.get(sessionId),
      getPendingUIRequestMessages: (sessionId: string) =>
        sessionId === session.id ? [...pendingMessages] : [],
    },
    ensureSessionContextWindow: (value) => value,
    trackConnection,
    untrackConnection,
    now,
  });

  return { mux, session, pendingMessages, trackConnection, untrackConnection };
}

describe("AppEventMessage protocol", () => {
  it("keeps an explicit app-event allowlist", () => {
    expect(APP_EVENT_ALLOWED_TYPES).toEqual([
      "session_created",
      "session_imported",
      "session_discovered",
      "session_summary",
      "session_deleted",
      "session_ended",
      "stop_requested",
      "stop_confirmed",
      "stop_failed",
      "session_error",
      "extension_ui_request",
      "extension_ui_settled",
      "extension_ui_notification",
      "workspace_git_changed",
      "workspace_layouts_changed",
      "workspaces_changed",
      "pins_changed",
      "features_changed",
      "live_streams_changed",
      "pairing_approval_requested",
      "pairing_approval_settled",
    ]);

    for (const type of APP_EVENT_ALLOWED_TYPES) {
      expect(isAppEventAllowedType(type)).toBe(true);
    }
  });

  it("reports app-event fixture drift without writing tracked fixtures", () => {
    const tracked = readFileSync(APP_EVENT_MESSAGES_SNAPSHOT_FILE, "utf8");
    const drifted = tracked.replace('"message": "Build completed"', '"message": "Build changed"');

    expect(drifted).not.toBe(tracked);
    expect(() => assertProtocolFixtureBytes("app-event-messages.json", tracked, drifted)).toThrow(
      /app-event-messages\.json at byte \d+/,
    );
    expect(readFileSync(APP_EVENT_MESSAGES_SNAPSHOT_FILE, "utf8")).toBe(tracked);
  });

  it("matches the committed app-event fixture byte-for-byte", () => {
    const tracked = readFileSync(APP_EVENT_MESSAGES_SNAPSHOT_FILE, "utf8");

    expect(() =>
      assertProtocolFixtureBytes("app-event-messages.json", expectedCanonicalSnapshot, tracked),
    ).not.toThrow();

    const parsed = JSON.parse(tracked) as { messages?: Record<string, unknown> };
    expect(parsed.messages).toBeDefined();
    expect(Object.keys(parsed.messages ?? {})).toHaveLength(Object.keys(canonicalMessages).length);

    for (const [key, value] of Object.entries(canonicalMessages)) {
      const message = value as { type?: unknown; seq?: unknown; currentSeq?: unknown };
      expect(message.type, key).toBeTypeOf("string");
      expect(isAppEventAllowedType(message.type as string), key).toBe(true);
      expect("seq" in message).toBe(false);
      expect("currentSeq" in message).toBe(false);
    }
  });
});

describe("AppEventStreamMux", () => {
  it("delivers the app stream vertical slice and never forwards focused frames", () => {
    const { mux, session, pendingMessages, trackConnection, untrackConnection } = makeMux();
    const ws = new FakeWebSocket();

    mux.handleWebSocket(ws as unknown as WebSocket);
    expect(trackConnection).toHaveBeenCalledWith(ws);
    expect(ws.sent).toEqual([
      { type: "app_events_connected", serverTime: 1_791_650_100_000, snapshotRequired: true },
    ]);

    mux.emitSessionCreated(session);

    session.status = "busy";
    session.lastActivity += 1;
    mux.handleSessionBroadcastEvent({
      sessionId: session.id,
      event: { type: "state", session },
    });

    mux.handleSessionBroadcastEvent({
      sessionId: session.id,
      event: { type: "text_delta", delta: "hidden" },
    });
    mux.handleSessionBroadcastEvent({
      sessionId: session.id,
      event: { type: "tool_start", tool: "bash", args: { command: "echo nope" } },
    });
    mux.handleSessionBroadcastEvent({
      sessionId: session.id,
      event: { type: "message_end", role: "assistant", content: "done" },
    });

    const request: ServerMessage = {
      type: "extension_ui_request",
      id: "ask-1",
      sessionId: session.id,
      method: "ask",
      title: "Approve?",
      questions: [
        {
          id: "q1",
          question: "Approve?",
          options: [{ value: "yes", label: "Yes" }],
        },
      ],
      allowCustom: false,
    };
    pendingMessages.push(request);
    mux.handleSessionBroadcastEvent({ sessionId: session.id, event: request });

    pendingMessages.length = 0;
    mux.handleSessionBroadcastEvent({
      sessionId: session.id,
      event: { type: "extension_ui_settled", id: "ask-1", sessionId: session.id },
    });

    ws.receiveJson({ type: "prompt", message: "client frames are ignored" });

    const types = ws.sent.map((message) => message.type);
    expect(types).toEqual([
      "app_events_connected",
      "session_created",
      "session_summary",
      "extension_ui_request",
      "session_summary",
      "extension_ui_settled",
      "session_summary",
    ]);

    for (const forbidden of APP_EVENT_FORBIDDEN_SERVER_MESSAGE_TYPES) {
      expect(types).not.toContain(forbidden);
    }
    for (const message of ws.sent) {
      expect("seq" in message).toBe(false);
      expect("currentSeq" in message).toBe(false);
    }

    const created = ws.sent.find(
      (message): message is Extract<AppEventMessage, { type: "session_created" }> =>
        message.type === "session_created",
    );
    expect(created?.summary.pendingAskCount).toBe(0);

    const summaries = ws.sent.filter(
      (message): message is Extract<AppEventMessage, { type: "session_summary" }> =>
        message.type === "session_summary",
    );
    expect(summaries.map((message) => message.summary.pendingAskCount)).toEqual([0, 1, 0]);

    ws.close();
    expect(untrackConnection).toHaveBeenCalledWith(ws);
  });

  it("keeps session surface notifications on the session stream and forwards notify", () => {
    const { mux, session } = makeMux();
    const ws = new FakeWebSocket();
    mux.handleWebSocket(ws as unknown as WebSocket);

    const surfaces: ServerMessage[] = [
      { type: "extension_ui_notification", method: "setWorkingMessage", message: "Busy · 3s" },
      { type: "extension_ui_notification", method: "setStatus", statusKey: "k", statusText: "on" },
      {
        type: "extension_ui_notification",
        method: "setWidget",
        widgetKey: "w",
        widgetLines: ["x"],
      },
      { type: "extension_ui_notification", method: "set_editor_text", text: "draft" },
    ];
    for (const event of surfaces) mux.handleSessionBroadcastEvent({ sessionId: session.id, event });
    for (const message of ["Build done", "Build done"]) {
      mux.handleSessionBroadcastEvent({
        sessionId: session.id,
        event: { type: "extension_ui_notification", method: "notify", message, notifyType: "info" },
      });
    }

    const forwarded = ws.sent.filter(
      (message): message is Extract<AppEventMessage, { type: "extension_ui_notification" }> =>
        message.type === "extension_ui_notification",
    );
    // Every notify is an event the user should see, so repeats are not coalesced.
    expect(forwarded.map((message) => [message.method, message.message])).toEqual([
      ["notify", "Build done"],
      ["notify", "Build done"],
    ]);
  });

  it("converts focused git_status to invalidation-only workspace_git_changed", () => {
    const { mux, session } = makeMux();
    const ws = new FakeWebSocket();
    mux.handleWebSocket(ws as unknown as WebSocket);

    mux.handleSessionBroadcastEvent({
      sessionId: session.id,
      event: {
        type: "git_status",
        workspaceId: "ws-1",
        worktreeId: "wt_feature",
        status: {
          isGitRepo: true,
          branch: "main",
          headSha: "abc",
          ahead: 0,
          behind: 0,
          dirtyCount: 1,
          untrackedCount: 0,
          stagedCount: 0,
          files: [{ status: "M", path: "README.md", addedLines: 2, removedLines: 1 }],
          totalFiles: 1,
          addedLines: 2,
          removedLines: 1,
          stashCount: 0,
          lastCommitMessage: null,
          lastCommitDate: null,
        },
      },
    });

    const gitChanged = ws.sent.find(
      (message): message is Extract<AppEventMessage, { type: "workspace_git_changed" }> =>
        message.type === "workspace_git_changed",
    );
    expect(gitChanged).toEqual({
      type: "workspace_git_changed",
      workspaceId: "ws-1",
      worktreeId: "wt_feature",
      sessionId: session.id,
      emittedAt: 1_791_650_100_000,
      reason: "mutation_tool",
    });
    expect(gitChanged).not.toHaveProperty("status");
    expect(gitChanged).not.toHaveProperty("files");
    expect(gitChanged).not.toHaveProperty("addedLines");
    expect(gitChanged).not.toHaveProperty("removedLines");
  });
});

describe("AppEventStreamMux resume", () => {
  type Frame = Record<string, unknown>;

  function connect(mux: AppEventStreamMux, resume?: AppEventResumeRequest): FakeWebSocket {
    const ws = new FakeWebSocket();
    mux.handleWebSocket(ws as unknown as WebSocket, undefined, undefined, resume);
    return ws;
  }

  /** A numbered socket's handshake: where the stream stands. */
  function position(ws: FakeWebSocket): { streamEpoch: string; cursor: number } {
    const connected = ws.sent[0] as Frame;
    expect(connected["type"]).toBe("app_events_connected");
    return {
      streamEpoch: connected["streamEpoch"] as string,
      cursor: connected["cursor"] as number,
    };
  }

  function emitPins(mux: AppEventStreamMux, revisions: number[]): void {
    for (const revision of revisions) mux.emitPinsChanged(revision);
  }

  it("replays exactly the events a short drop missed, in order, without seq keys", () => {
    const { mux, session } = makeMux();
    const first = connect(mux, {});
    emitPins(mux, [1]);
    const { streamEpoch } = position(first);
    const applied = (first.sent.at(-1) as Frame)["cursor"] as number;
    first.close();

    mux.emitSessionCreated(session);
    emitPins(mux, [2]);
    mux.emitLiveStreamsChanged();

    const second = connect(mux, { streamEpoch, afterCursor: applied });
    const frames = second.sent as unknown as Frame[];
    expect(frames[0]).toEqual({
      type: "app_events_connected",
      serverTime: 1_791_650_100_000,
      snapshotRequired: false,
      streamEpoch,
      cursor: applied + 3,
    });
    expect(frames.slice(1).map((frame) => [frame["type"], frame["cursor"]])).toEqual([
      ["session_created", applied + 1],
      ["pins_changed", applied + 2],
      ["live_streams_changed", applied + 3],
    ]);
    expect(frames[2]).toMatchObject({ revision: 2 });
    for (const frame of frames) {
      expect("seq" in frame).toBe(false);
      expect("currentSeq" in frame).toBe(false);
    }

    // Live events follow the replay on the same numbering.
    emitPins(mux, [3]);
    expect(second.sent.at(-1)).toMatchObject({ type: "pins_changed", cursor: applied + 4 });
  });

  it("answers a client that missed nothing with an empty replay", () => {
    const { mux } = makeMux();
    const first = connect(mux, {});
    emitPins(mux, [1, 2]);
    const { streamEpoch } = position(first);
    first.close();

    const second = connect(mux, { streamEpoch, afterCursor: 2 });
    expect(second.sent).toEqual([
      expect.objectContaining({ snapshotRequired: false, streamEpoch, cursor: 2 }),
    ]);
  });

  it.each([
    ["no cursor", () => ({})],
    ["another boot's epoch", () => ({ streamEpoch: "other-boot", afterCursor: 0 })],
    ["a cursor this boot never sent", (epoch: string) => ({ streamEpoch: epoch, afterCursor: 9 })],
  ])("asks for a snapshot on %s", (_label, request: (epoch: string) => AppEventResumeRequest) => {
    const { mux } = makeMux();
    const first = connect(mux, {});
    emitPins(mux, [1, 2]);
    const { streamEpoch } = position(first);

    const second = connect(mux, request(streamEpoch));
    expect(second.sent).toEqual([
      {
        type: "app_events_connected",
        serverTime: 1_791_650_100_000,
        snapshotRequired: true,
        streamEpoch,
        cursor: 2,
      },
    ]);
  });

  it("asks for a snapshot once the ring dropped an event the client missed", () => {
    const { mux } = makeMux();
    const { streamEpoch } = position(connect(mux, {}));
    emitPins(
      mux,
      Array.from({ length: APP_EVENT_REPLAY_MAX_EVENTS + 1 }, (_, index) => index),
    );

    const overflowed = connect(mux, { streamEpoch, afterCursor: 0 });
    expect(overflowed.sent).toHaveLength(1);
    expect(overflowed.sent[0]).toMatchObject({ snapshotRequired: true });

    // The oldest event still held is the one after cursor 1.
    const held = connect(mux, { streamEpoch, afterCursor: 1 });
    expect(held.sent[0]).toMatchObject({ snapshotRequired: false });
    expect(held.sent).toHaveLength(APP_EVENT_REPLAY_MAX_EVENTS + 1);
  });

  it("asks for a snapshot when the missed events outgrow the byte budget", () => {
    const { mux, session } = makeMux();
    const { streamEpoch } = position(connect(mux, {}));
    const notice = "x".repeat(4_096);
    const count = Math.ceil(APP_EVENT_REPLAY_MAX_BYTES / notice.length) + 1;
    for (let index = 0; index < count; index += 1) {
      mux.handleSessionBroadcastEvent({
        sessionId: session.id,
        event: {
          type: "extension_ui_notification",
          method: "notify",
          message: `${index}${notice}`,
        },
      });
    }
    expect(count).toBeLessThan(APP_EVENT_REPLAY_MAX_EVENTS);

    const resumed = connect(mux, { streamEpoch, afterCursor: 0 });
    expect(resumed.sent).toHaveLength(1);
    expect(resumed.sent[0]).toMatchObject({ snapshotRequired: true });
  });

  it("replays missed frames when the resume point and missed frames are within the age limit", () => {
    let now = 1_791_650_100_000;
    const { mux } = makeMux(() => now);
    const { streamEpoch } = position(connect(mux, {}));
    emitPins(mux, [1]);

    now += 10_000;
    emitPins(mux, [2]);

    // Exactly at the limit from cursor 1 (the resume point): still replays.
    now = 1_791_650_100_000 + APP_EVENT_REPLAY_MAX_AGE_MS;
    const withinLimit = connect(mux, { streamEpoch, afterCursor: 1 });
    expect(withinLimit.sent).toEqual([
      {
        type: "app_events_connected",
        serverTime: now,
        snapshotRequired: false,
        streamEpoch,
        cursor: 2,
      },
      expect.objectContaining({ type: "pins_changed", revision: 2, cursor: 2 }),
    ]);

    // Quiet server (zero missed events) within the limit from cursor 2: still resumes.
    now = 1_791_650_100_000 + 10_000 + APP_EVENT_REPLAY_MAX_AGE_MS;
    const quietWithinLimit = connect(mux, { streamEpoch, afterCursor: 2 });
    expect(quietWithinLimit.sent).toEqual([
      {
        type: "app_events_connected",
        serverTime: now,
        snapshotRequired: false,
        streamEpoch,
        cursor: 2,
      },
    ]);
  });

  it("asks for a snapshot once the resume point exceeds the age limit", () => {
    let now = 1_791_650_100_000;
    const { mux } = makeMux(() => now);
    const { streamEpoch } = position(connect(mux, {}));

    // Quiet server from cursor 0: past the age limit forces a snapshot.
    now = 1_791_650_100_000 + APP_EVENT_REPLAY_MAX_AGE_MS + 1;
    const staleCursorZero = connect(mux, { streamEpoch, afterCursor: 0 });
    expect(staleCursorZero.sent).toEqual([
      {
        type: "app_events_connected",
        serverTime: now,
        snapshotRequired: true,
        streamEpoch,
        cursor: 0,
      },
    ]);

    // Cursor 1 emitted now; cursor 2 emitted just before reconnect (itself fresh),
    // but the resume point (cursor 1) is older than APP_EVENT_REPLAY_MAX_AGE_MS.
    const cursor1At = now;
    emitPins(mux, [1]);
    now = cursor1At + APP_EVENT_REPLAY_MAX_AGE_MS;
    emitPins(mux, [2]);
    now = cursor1At + APP_EVENT_REPLAY_MAX_AGE_MS + 1;

    const staleResumePoint = connect(mux, { streamEpoch, afterCursor: 1 });
    expect(staleResumePoint.sent).toEqual([
      {
        type: "app_events_connected",
        serverTime: now,
        snapshotRequired: true,
        streamEpoch,
        cursor: 2,
      },
    ]);

    // Quiet server with zero missed events after cursor 2: past the limit forces a snapshot.
    now = cursor1At + APP_EVENT_REPLAY_MAX_AGE_MS + APP_EVENT_REPLAY_MAX_AGE_MS + 1;
    const quietStale = connect(mux, { streamEpoch, afterCursor: 2 });
    expect(quietStale.sent).toEqual([
      {
        type: "app_events_connected",
        serverTime: now,
        snapshotRequired: true,
        streamEpoch,
        cursor: 2,
      },
    ]);
  });

  it("keeps today's frames for an app that does not ask for numbering", () => {
    const { mux } = makeMux();
    const ws = connect(mux);
    emitPins(mux, [1]);

    expect(ws.sent).toEqual([
      { type: "app_events_connected", serverTime: 1_791_650_100_000, snapshotRequired: true },
      { type: "pins_changed", emittedAt: 1_791_650_100_000, revision: 1 },
    ]);
  });

  it("reads the resume request from the upgrade query", () => {
    const parse = (query: string) => parseAppEventResumeRequest(new URLSearchParams(query));
    expect(parse("")).toBeUndefined();
    expect(parse("streamEpoch=e&afterCursor=3")).toBeUndefined();
    expect(parse("resume=1")).toEqual({});
    expect(parse("resume=1&streamEpoch=e&afterCursor=3")).toEqual({
      streamEpoch: "e",
      afterCursor: 3,
    });
    expect(parse("resume=1&streamEpoch=e&afterCursor=-1")).toEqual({});
    expect(parse("resume=1&streamEpoch=e&afterCursor=1e3")).toEqual({});
    expect(parse("resume=1&afterCursor=3")).toEqual({});
  });
});
