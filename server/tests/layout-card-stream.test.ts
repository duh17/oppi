import { EventEmitter } from "node:events";
import { tmpdir } from "node:os";
import { WebSocket } from "ws";
import { describe, expect, it, vi } from "vitest";

import { PANE_LAYOUTS_CLIENT_CAPABILITY } from "../src/extension-ui-contract.js";
import { BoundSessionStreamMux, type StreamContext } from "../src/stream.js";
import type { ClientMessage, ServerMessage, Session } from "../src/types.js";
import { WsMessageHandler, type WsSessionCommands } from "../src/ws-message-handler.js";

function makeSession(id: string, workspaceId?: string): Session {
  return {
    id,
    workspaceId,
    status: "ready",
    createdAt: Date.now(),
    lastActivity: Date.now(),
    messageCount: 0,
    tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    cost: 0,
  };
}

class FakeWebSocket extends EventEmitter {
  readyState: number = WebSocket.OPEN;
  sent: ServerMessage[] = [];

  send(data: string): void {
    this.sent.push(JSON.parse(data) as ServerMessage);
  }

  ping(): void {}

  terminate(): void {
    this.readyState = WebSocket.CLOSED;
  }

  receive(msg: ClientMessage): void {
    this.emit("message", Buffer.from(JSON.stringify(msg)), false);
  }

  sentOfType<T extends ServerMessage["type"]>(type: T): Array<Extract<ServerMessage, { type: T }>> {
    return this.sent.filter((message) => message.type === type) as Array<
      Extract<ServerMessage, { type: T }>
    >;
  }

  close(code = 1000): void {
    this.readyState = WebSocket.CLOSED;
    this.emit("close", code, Buffer.from(""));
  }
}

/**
 * A session stream whose session starts when the test says, so a socket can declare while it is
 * still opening; a real `WsMessageHandler` takes the socket's commands.
 */
function streamHarness(session: Session) {
  const subscribers = new Set<(message: ServerMessage) => void>();
  const broadcast = (message: ServerMessage): void => {
    for (const subscriber of subscribers) subscriber(message);
  };
  let resolveStart: ((session: Session) => void) | undefined;
  const started = new Promise<Session>((settle) => {
    resolveStart = settle;
  });
  const startSession = vi.fn(async () => started);
  const subscribe = (_id: string, callback: (message: ServerMessage) => void) => {
    subscribers.add(callback);
    return () => subscribers.delete(callback);
  };

  const handler = new WsMessageHandler({
    sessions: {
      getActiveSession: () => session,
      subscribe: () => () => {},
    } as unknown as WsSessionCommands,
    ensureSessionContextWindow: (target) => target,
    getModelCatalog: () => [],
  });

  const ctx = {
    storage: {
      getOwnerName: () => "test-user",
      getSession: (id: string) => (id === session.id ? session : undefined),
      saveSession: () => {},
      getDataDir: () => tmpdir(),
    },
    sessions: {
      startSession,
      subscribe,
      getActiveSession: () => session,
      getCurrentSeq: () => 0,
      getCatchUp: () => ({ events: [], currentSeq: 0, session, catchUpComplete: true }),
      getPendingUIRequestMessages: () => [],
    },
    sessionRuntimes: {
      isSessionConnected: () => true,
      getSessionSnapshot: () => session,
      getActiveSession: () => session,
      getCurrentSeq: () => 0,
      getCatchUp: () => ({ events: [], currentSeq: 0, session, catchUpComplete: true }),
      subscribe,
      getPendingUIRequestMessages: () => [],
      subscribeStartupUI: () => () => {},
      stopSession: vi.fn(async () => {}),
      stopSessionIfActive: vi.fn(async () => {}),
    },
    ensureSessionContextWindow: (target: Session) => target,
    resolveWorkspaceForSession: () => undefined,
    handleClientMessage: vi.fn(
      async (
        target: Session,
        message: ClientMessage,
        send: (frame: ServerMessage) => void,
        meta?: { connId?: string },
      ) => handler.handleClientMessage(target, message, send, meta),
    ),
    handleConnectionClosed: vi.fn(),
    trackConnection: vi.fn(),
    untrackConnection: vi.fn(),
  } as unknown as StreamContext;

  return { ctx, start: (s: Session) => resolveStart?.(s), startSession, broadcast };
}

/** Let every queued promise and the socket's inbound queue run. */
async function flush(): Promise<void> {
  for (let i = 0; i < 4; i++) await new Promise((resolve) => setTimeout(resolve, 0));
}

async function until(condition: () => boolean): Promise<void> {
  for (let i = 0; i < 200 && !condition(); i++) {
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
  expect(condition()).toBe(true);
}

describe("session stream layout cards", () => {
  it("sends a layout card only to sockets that declared pane-layouts:v1", async () => {
    const session = makeSession("sess-layouts", "w1");
    const { ctx, start, startSession, broadcast } = streamHarness(session);
    const mux = new BoundSessionStreamMux(ctx);

    // One declares while the session is still opening, one after, one never.
    const early = new FakeWebSocket();
    const opening = mux.handleWebSocket("w1", session.id, early as unknown as WebSocket);
    await until(() => startSession.mock.calls.length === 1);
    early.receive({ type: "client_capabilities", capabilities: [PANE_LAYOUTS_CLIENT_CAPABILITY] });
    start(session);
    await opening;
    const late = new FakeWebSocket();
    await mux.handleWebSocket("w1", session.id, late as unknown as WebSocket);
    late.receive({
      type: "client_capabilities",
      capabilities: ["extension-native-ui:v2:composites", PANE_LAYOUTS_CLIENT_CAPABILITY],
    });
    const never = new FakeWebSocket();
    await mux.handleWebSocket("w1", session.id, never as unknown as WebSocket);
    never.receive({
      type: "client_capabilities",
      capabilities: ["extension-native-ui:v2:composites"],
    });
    await flush();

    broadcast({
      type: "layout_proposal",
      toolCallId: "call-1",
      workspaceId: "w1",
      worktreeId: "main",
      checkout: "Main checkout",
      name: "review",
      path: ".oppi/layouts/review.json",
      file: { state: "missing" },
    });
    await flush();

    expect(early.sentOfType("layout_proposal").map((card) => card.toolCallId)).toEqual(["call-1"]);
    expect(late.sentOfType("layout_proposal").map((card) => card.toolCallId)).toEqual(["call-1"]);
    expect(never.sentOfType("layout_proposal")).toEqual([]);
    for (const ws of [early, late, never]) ws.close();
  });
});
