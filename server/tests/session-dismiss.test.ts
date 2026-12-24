import { EventEmitter } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

import { MobileRendererRegistry } from "../src/shared/mobile-renderer.js";
import { PiTuiMirrorRuntime } from "../src/pi-tui-mirror-runtime.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { SessionRuntimes } from "../src/runtime-router.js";
import { createSessionRoutes } from "../src/routes/sessions.js";
import type { SessionBroadcastEvent } from "../src/session-broadcast.js";
import { SessionLifecycleService } from "../src/session-lifecycle-service.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import type { Session } from "../src/types.js";
import { makeRequest, makeResponse } from "./harness/route-test-helpers.js";

const managers: SessionManager[] = [];
const dirs: string[] = [];
afterEach(async () => {
  for (const manager of managers.splice(0)) await manager.stopAll().catch(() => {});
  for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

function fixture() {
  const dataDir = mkdtempSync(join(tmpdir(), "oppi-session-dismiss-"));
  dirs.push(dataDir);
  const storage = new Storage(dataDir);
  const workspace = storage.createWorkspace({ name: "project", hostMount: dataDir });
  const manager = new SessionManager(storage);
  managers.push(manager);
  const events: SessionBroadcastEvent[] = [];
  manager.on("session_event", (event: SessionBroadcastEvent) => events.push(event));
  const save = (id: string, fields: Partial<Session> & Pick<Session, "status">): void =>
    storage.saveSession({
      id,
      workspaceId: workspace.id,
      createdAt: 1,
      lastActivity: 1,
      messageCount: 1,
      tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      cost: 0,
      ...fields,
    });
  const mirror = new PiTuiMirrorRuntime(storage, { mobileRenderers: new MobileRendererRegistry() });
  const sessionRuntimes = new SessionRuntimes(storage, manager, mirror);
  const dispatch = createSessionRoutes(
    {
      storage,
      sessions: manager,
      sessionRuntimes,
      ensureSessionContextWindow: (s: Session) => s,
    } as never,
    createRouteHelpers(),
  );
  const post = async (id: string, action: string, body?: unknown) => {
    const res = makeResponse();
    const handled = await dispatch({
      method: "POST",
      path: `/sessions/${id}/${action}`,
      url: new URL(`http://localhost/sessions/${id}/${action}`),
      req: makeRequest(body),
      res: res as never,
    } as Parameters<ReturnType<typeof createSessionRoutes>>[0]);
    expect(handled).toBe(true);
    return { status: res.statusCode, body: res.body ? JSON.parse(res.body) : undefined };
  };
  const dismiss = (id: string) => post(id, "dismiss");
  return {
    storage,
    workspace,
    dataDir,
    manager,
    mirror,
    sessionRuntimes,
    events,
    save,
    post,
    dismiss,
  };
}

/** A terminal Pi's bridge socket, as `agent-runtime-parity.test.ts` drives one. */
class FakeBridgeWebSocket extends EventEmitter {
  readyState = WebSocket.OPEN;
  sent: Array<Record<string, unknown>> = [];
  send(data: string, cb?: (err?: Error) => void): void {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
    cb?.();
  }
  close(): void {
    this.readyState = WebSocket.CLOSED;
  }
  receive(message: Record<string, unknown>): void {
    this.emit("message", Buffer.from(JSON.stringify(message)), false);
  }
}

describe("dismissing a session's error", () => {
  it("POST /sessions/:id/dismiss makes a stopped error idle once, and tells the app", async () => {
    const f = fixture();
    f.save("failed", {
      status: "stopped",
      programStatus: { state: "error", message: "429 quota", since: 1_000 },
    });

    const first = await f.dismiss("failed");
    expect(first.status).toBe(200);
    expect(first.body).toMatchObject({
      ok: true,
      dismissed: true,
      session: { id: "failed", status: "stopped", programStatus: { state: "idle" } },
    });
    expect(f.storage.getSession("failed")?.programStatus?.state).toBe("idle");
    expect(f.storage.getSession("failed")?.programStatus?.message).toBeUndefined();
    // The app stream hears it as a state change, which it turns into a session summary.
    expect(f.events).toEqual([
      {
        sessionId: "failed",
        event: expect.objectContaining({
          type: "state",
          session: expect.objectContaining({
            programStatus: expect.objectContaining({ state: "idle" }),
          }),
        }),
      },
    ]);

    // Nothing left: a second Dismiss changes nothing and says so.
    const again = await f.dismiss("failed");
    expect(again.body).toMatchObject({ ok: true, dismissed: false });
    expect(f.events).toHaveLength(1);
  });

  it("leaves a session without an error, and a failed launch, as they are", async () => {
    const f = fixture();
    f.save("done", { status: "stopped", programStatus: { state: "done", since: 1_000 } });
    f.save("launch", {
      status: "error",
      programStatus: { state: "error", message: "No model", since: 1_000 },
    });

    expect((await f.dismiss("done")).body).toMatchObject({ dismissed: false });
    expect(f.storage.getSession("done")?.programStatus).toEqual({ state: "done", since: 1_000 });
    expect((await f.dismiss("launch")).body).toMatchObject({ dismissed: false });
    expect(f.storage.getSession("launch")?.programStatus?.state).toBe("error");
    expect((await f.dismiss("missing")).status).toBe(404);
  });

  it("the owner's Stop records idle on a session resting on an error", async () => {
    const f = fixture();
    f.save("failed", {
      status: "stopped",
      programStatus: { state: "error", message: "429 quota", since: 1_000 },
    });
    const lifecycle = new SessionLifecycleService({
      storage: f.storage,
      sessions: f.manager,
      sessionRuntimes: f.sessionRuntimes,
      ensureSessionContextWindow: (s) => s,
    } as never);

    const { session } = await lifecycle.stopSession(f.storage.getSession("failed")!);
    expect(session?.programStatus?.state).toBe("idle");
    expect(f.storage.getSession("failed")?.programStatus?.state).toBe("idle");
  });

  it("the stop_session command is the owner's Stop: it dismisses the error too", async () => {
    const f = fixture();
    f.save("failed", {
      status: "stopped",
      programStatus: { state: "error", message: "429 quota", since: 1_000 },
    });

    const stop = await f.post("failed", "command", { type: "stop_session", requestId: "stop-1" });
    expect(stop.status).toBe(200);
    expect(f.storage.getSession("failed")?.programStatus?.state).toBe("idle");
  });

  it("dismisses a connected terminal Pi's error in its own runtime, so its live status reads idle", async () => {
    const f = fixture();
    const ws = new FakeBridgeWebSocket();
    f.mirror.handleBridgeWebSocket(ws as unknown as WebSocket);
    ws.receive({
      type: "hello",
      protocolVersion: 2,
      bridgeId: "bridge-1",
      workspaceId: f.workspace.id,
      cwd: f.dataDir,
      capabilities: ["input_preflight:v1"],
      state: { piSessionId: "pi-1", sessionFile: join(f.dataDir, "pi.jsonl"), isIdle: true },
    });
    await vi.waitFor(() =>
      expect(ws.sent).toContainEqual(expect.objectContaining({ type: "hello_ack" })),
    );
    const id = String(ws.sent.find((m) => m.type === "hello_ack")?.sessionId);
    const event = (event: Record<string, unknown>) => ws.receive({ type: "event", event });
    event({ type: "agent_start" });
    event({
      type: "message_end",
      message: { role: "assistant", content: [], stopReason: "error", errorMessage: "429 quota" },
    });
    event({ type: "agent_settled" });
    await vi.waitFor(() =>
      expect(f.mirror.getActiveSession(id)?.programStatus?.state).toBe("error"),
    );

    expect((await f.dismiss(id)).body).toMatchObject({ dismissed: true });
    // The terminal's own tracker took it: its next save keeps idle, not the error.
    expect(f.mirror.getActiveSession(id)?.programStatus?.state).toBe("idle");
    expect(f.storage.getSession(id)?.programStatus?.state).toBe("idle");
  });
});
