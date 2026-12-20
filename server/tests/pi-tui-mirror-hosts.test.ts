import { EventEmitter } from "node:events";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { afterEach, describe, expect, it, vi } from "vitest";
import { WebSocket } from "ws";

import { canResumeStoppedMirrorAsOppi } from "../src/mirror-session-resume.js";
import { MobileRendererRegistry } from "../src/mobile-renderer.js";
import { buildSessionSummary } from "../src/session-summary.js";
import { PiTuiMirrorRuntime } from "../src/pi-tui-mirror-runtime.js";
import type { Storage } from "../src/storage.js";
import type { Session, Workspace } from "../src/types.js";

class FakeBridgeWebSocket extends EventEmitter {
  readyState = WebSocket.OPEN;
  sent: Array<Record<string, unknown>> = [];
  closeCode?: number;

  send(data: string): void {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
  }

  close(code?: number): void {
    this.readyState = WebSocket.CLOSED;
    this.closeCode = code;
  }

  receive(message: Record<string, unknown>): void {
    this.emit("message", Buffer.from(JSON.stringify(message)), false);
  }
}

const roots: string[] = [];

afterEach(() => {
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

function makeRuntime(experimental?: { mirrorHosts?: boolean }) {
  const root = mkdtempSync(join(tmpdir(), "oppi-mirror-hosts-"));
  roots.push(root);
  const sessionFile = join(root, "session.jsonl");
  writeFileSync(sessionFile, "");
  const workspace: Workspace = {
    id: "w1",
    name: "Workspace",
    skills: [],
    hostMount: root,
    createdAt: 1,
    updatedAt: 1,
  };
  const sessions = new Map<string, Session>();
  const storage = {
    getWorkspace: (id: string) => (id === workspace.id ? workspace : null),
    listWorkspaces: () => [workspace],
    listSessions: () => Array.from(sessions.values()),
    getSession: (id: string) => sessions.get(id) ?? null,
    createSession: (name?: string, model?: string, options?: { id?: string }) => {
      const session: Session = {
        id: options?.id ?? `sess-${sessions.size + 1}`,
        status: "ready",
        createdAt: 1,
        lastActivity: 1,
        messageCount: 0,
        tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
        cost: 0,
        ...(name ? { name } : {}),
        ...(model ? { model } : {}),
      };
      sessions.set(session.id, session);
      return session;
    },
    saveSession: (session: Session) => sessions.set(session.id, structuredClone(session)),
    getConfig: () => ({ dataDir: join(root, "data"), experimental }),
    getDataDir: () => join(root, "data"),
  } as unknown as Storage;
  const runtime = new PiTuiMirrorRuntime(storage, {
    mobileRenderers: new MobileRendererRegistry(),
  });
  return { root, sessionFile, sessions, runtime };
}

async function hello(
  harness: ReturnType<typeof makeRuntime>,
  extra: Record<string, unknown> = {},
): Promise<{ ws: FakeBridgeWebSocket; reply: Record<string, unknown> }> {
  const ws = new FakeBridgeWebSocket();
  harness.runtime.handleBridgeWebSocket(ws as unknown as WebSocket);
  ws.receive({
    type: "hello",
    protocolVersion: 2,
    bridgeId: "bridge-1",
    workspaceId: "w1",
    cwd: harness.root,
    capabilities: ["input_preflight:v1"],
    state: { piSessionId: "pi-1", sessionFile: harness.sessionFile, sessionName: "Trip notes" },
    ...extra,
  });
  await vi.waitFor(() => {
    expect(ws.sent.some((m) => m.type === "hello_ack" || m.type === "error")).toBe(true);
  });
  return { ws, reply: ws.sent.find((m) => m.type === "hello_ack" || m.type === "error")! };
}

const HOST = { id: "pi-roam", name: "Pi Roam", sessionUrl: "https://roam.example/s/pi-1" };

describe("mirror hosts (experimental.mirrorHosts)", () => {
  it("refuses a hello with host while the flag is unset, and still mirrors a terminal Pi", async () => {
    const refused = makeRuntime();
    const { ws, reply } = await hello(refused, { host: HOST });
    expect(reply).toMatchObject({ type: "error", code: "mirror_host_disabled" });
    expect(String(reply.error)).toContain("experimental.mirrorHosts");
    expect(ws.closeCode).toBe(1008);
    expect(refused.sessions.size).toBe(0);

    const plain = makeRuntime({ mirrorHosts: false });
    const ack = await hello(plain);
    expect(ack.reply).toMatchObject({ type: "hello_ack", sessionId: "pi-1" });
    expect(plain.sessions.get("pi-1")?.mirror).toMatchObject({ status: "connected" });
    expect(plain.sessions.get("pi-1")?.mirror).not.toHaveProperty("host");
  });

  it("saves the host and serves it in the session summary while the flag is on", async () => {
    const harness = makeRuntime({ mirrorHosts: true });
    const { ws, reply } = await hello(harness, { host: { ...HOST, extra: "dropped" } });
    expect(reply).toMatchObject({ type: "hello_ack", sessionId: "pi-1" });

    const saved = harness.sessions.get("pi-1")!;
    expect(saved.mirror).toMatchObject({ status: "connected", host: HOST });
    expect(saved.mirror?.host).toEqual(HOST);
    expect(buildSessionSummary(saved).mirror?.host).toEqual(HOST);

    // The host outlives the bridge: a disconnected host session still names its host.
    ws.emit("close");
    expect(harness.sessions.get("pi-1")?.mirror).toMatchObject({
      status: "disconnected",
      host: HOST,
    });
  });

  it.each([
    ["a missing name", { id: "pi-roam" }],
    ["a blank id", { id: " ", name: "Pi Roam" }],
    ["an overlong name", { id: "pi-roam", name: "x".repeat(33) }],
    ["an overlong id", { id: "x".repeat(33), name: "Pi Roam" }],
    ["a control character in the name", { id: "pi-roam", name: "Pi\u0007Roam" }],
    ["a bidi override in the name", { id: "pi-roam", name: "Pi \u202eRoam" }],
    ["a zero-width format character in the id", { id: "pi\u200broam", name: "Pi Roam" }],
    ["a non-http sessionUrl", { ...HOST, sessionUrl: "javascript:alert(1)" }],
    ["a non-object host", "Pi Roam"],
  ])("refuses a host with %s", async (_label, host) => {
    const harness = makeRuntime({ mirrorHosts: true });
    const { reply } = await hello(harness, { host });
    expect(reply).toMatchObject({ type: "error", code: "invalid_bridge_hello" });
    expect(harness.sessions.size).toBe(0);
  });

  it("accepts a 32-character host name", async () => {
    const harness = makeRuntime({ mirrorHosts: true });
    const name = "A".repeat(32);
    const { reply } = await hello(harness, { host: { id: "pi-roam", name } });
    expect(reply).toMatchObject({ type: "hello_ack", sessionId: "pi-1" });
    expect(harness.sessions.get("pi-1")?.mirror?.host?.name).toBe(name);
  });

  it("refuses input to a disconnected host session naming the host to continue in", async () => {
    const harness = makeRuntime({ mirrorHosts: true });
    const { ws } = await hello(harness, { host: HOST });
    ws.emit("close");

    const queued = { messageId: "m1", timestamp: 2 } as never;
    const expected = "Pi Roam is not connected; continue this session in Pi Roam";
    await expect(harness.runtime.sendPrompt("pi-1", "hi", queued)).rejects.toThrow(expected);
    await expect(harness.runtime.sendSteer("pi-1", "hi", queued)).rejects.toThrow(expected);
    await expect(harness.runtime.sendFollowUp("pi-1", "hi", queued)).rejects.toThrow(expected);
  });

  it("clears the host when a plain bridge reconnects to a stored host session", async () => {
    const harness = makeRuntime({ mirrorHosts: true });
    const first = await hello(harness, { host: HOST });
    first.ws.emit("close");
    expect(canResumeStoppedMirrorAsOppi(harness.sessions.get("pi-1")!, false)).toBe(false);

    const plain = await hello(harness);
    expect(plain.reply).toMatchObject({ type: "hello_ack", sessionId: "pi-1" });
    expect(harness.sessions.get("pi-1")?.mirror).not.toHaveProperty("host");

    // Without its host the session is an ordinary terminal mirror, resumable once offline.
    plain.ws.emit("close");
    expect(canResumeStoppedMirrorAsOppi(harness.sessions.get("pi-1")!, false)).toBe(true);
  });

  it("sets the host when a host bridge takes over a plain mirror", async () => {
    const harness = makeRuntime({ mirrorHosts: true });
    const plain = await hello(harness);
    plain.ws.emit("close");
    expect(canResumeStoppedMirrorAsOppi(harness.sessions.get("pi-1")!, false)).toBe(true);

    const hosted = await hello(harness, { host: HOST });
    expect(hosted.reply).toMatchObject({ type: "hello_ack", sessionId: "pi-1" });
    expect(harness.sessions.get("pi-1")?.mirror).toMatchObject({ status: "connected", host: HOST });

    hosted.ws.emit("close");
    expect(canResumeStoppedMirrorAsOppi(harness.sessions.get("pi-1")!, false)).toBe(false);
  });
});
