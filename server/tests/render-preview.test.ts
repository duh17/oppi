/**
 * Render preview's broker and routes, driven by fake devices: real WebSocket clients on the real
 * app-event mux, admitted with a device principal, and real HTTP requests to the real route
 * handlers. The broker runs on a hand-driven clock, so every clock is stepped, never slept. The
 * owner is the bearer `owner`, and the CLI reaches the same routes through a local socket.
 */
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { createServer, type IncomingMessage, type Server, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import { WebSocket, WebSocketServer, type RawData } from "ws";

import { AppEventStreamMux } from "../src/app-event-stream.js";
import {
  RENDER_FETCH_MS,
  RenderPreviewBroker,
  type RenderPreviewClock,
} from "../src/render-preview.js";
import type { RequestPrincipal } from "../src/request-principal.js";
import { createRouteHelpers } from "../src/routes/http.js";
import { createRenderPreviewRoutes } from "../src/routes/render-preview.js";
import type { RouteContext } from "../src/routes/types.js";
import type {
  RenderDeviceReport,
  RenderDeviceRequest,
  RenderProviderFrame,
  RenderRequestView,
  ServerConfig,
  Session,
  Workspace,
} from "../src/types.js";
import {
  checkDocument,
  NO_RENDERER_REASON,
  reportExitCode,
  reportLines,
  withDrawing,
} from "../src/view-check/report.js";
import { listenOnLocalApiFixture } from "./harness/local-api-socket.js";
import { runRender } from "./harness/render-cli.js";
import { makeTempDir } from "./harness/temp-dir.js";
import { PROVIDER_FRAME } from "./render-preview-fixtures.js";

const OWNER = "owner";
const PNG = (label: string, bytes = 0): Buffer =>
  Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    Buffer.from(label),
    Buffer.alloc(bytes),
  ]);

const DEVICES = [
  { id: "dev-phone", name: "Sam's iPhone" },
  { id: "dev-phone2", name: "Old iPhone" },
  { id: "dev-pad", name: "Sam's iPad" },
  { id: "dev-mac", name: "Sam's Mac" },
  { id: "dev-kitchen", name: "Kitchen iPad" },
];

/** Timers that fire only when the test steps the clock. */
class ManualClock implements RenderPreviewClock {
  time = 1_764_400_000_000;
  private seq = 0;
  private readonly timers = new Map<number, { at: number; fn: () => void }>();

  now(): number {
    return this.time;
  }

  setTimeout(fn: () => void, ms: number): number {
    this.seq += 1;
    this.timers.set(this.seq, { at: this.time + ms, fn });
    return this.seq;
  }

  clearTimeout(handle: unknown): void {
    this.timers.delete(handle as number);
  }

  /** How far ahead each pending timer is. */
  pending(): number[] {
    return [...this.timers.values()].map((timer) => timer.at - this.time);
  }

  advance(ms: number): void {
    const end = this.time + ms;
    for (;;) {
      let next: [number, { at: number; fn: () => void }] | undefined;
      for (const entry of this.timers) {
        if (entry[1].at <= end && (!next || entry[1].at < next[1].at)) next = entry;
      }
      if (!next) break;
      this.timers.delete(next[0]);
      this.time = next[1].at;
      next[1].fn();
    }
    this.time = end;
  }
}

interface Harness {
  base: string;
  dataDir: string;
  clock: ManualClock;
  broker: RenderPreviewBroker;
  sessions: Map<string, Session>;
  workspaces: Workspace[];
}

const cleanups: Array<() => Promise<void> | void> = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

function principalFor(req: IncomingMessage): RequestPrincipal | undefined {
  const token = req.headers.authorization?.replace(/^Bearer /, "");
  if (token === OWNER) return { kind: "owner" };
  return DEVICES.some((device) => device.id === token)
    ? { kind: "device", deviceId: token as string, tokenClass: "at_" }
    : undefined;
}

async function startHarness(): Promise<Harness> {
  const dataDir = makeTempDir("oppi-render-preview-");
  writeFileSync(join(dataDir, "config.json"), JSON.stringify({ token: OWNER }));
  const clock = new ManualClock();
  const broker = new RenderPreviewBroker({ dataDir, devices: () => DEVICES, clock });
  const sessions = new Map<string, Session>();
  const workspaces: Workspace[] = [];
  const agents = new Map([["agent-coach", { name: "Coach" }]]);
  const mux = new AppEventStreamMux({
    storage: { getSession: () => undefined },
    sessionRuntimes: {
      getActiveSessionIds: () => new Set(),
      getActiveSession: () => undefined,
      getPendingUIRequestMessages: () => [],
    },
    ensureSessionContextWindow: (session) => session,
    trackConnection: () => {},
    untrackConnection: () => {},
    renderProviders: broker,
  });
  const helpers = createRouteHelpers();
  const routes = createRenderPreviewRoutes(
    {
      renderPreview: broker,
      storage: {
        getSession: (id: string) => sessions.get(id),
        getWorkspace: (id: string) => workspaces.find((workspace) => workspace.id === id),
        listWorkspaces: () => workspaces,
        getAgentDefinitionStore: () => ({ getAgent: (id: string) => agents.get(id) }),
      },
    } as unknown as RouteContext,
    helpers,
  );
  const answer = async (req: IncomingMessage, res: ServerResponse): Promise<void> => {
    const principal = principalFor(req);
    if (!principal) {
      helpers.error(res, 401, "Unauthorized");
      return;
    }
    const url = new URL(req.url ?? "/", "http://harness");
    const handled = await routes({
      method: req.method ?? "GET",
      path: url.pathname,
      url,
      req,
      res,
      principal,
    });
    if (!handled) helpers.error(res, 404, "Not found");
  };
  const network = createServer((req, res) => void answer(req, res));
  const wss = new WebSocketServer({ noServer: true });
  network.on("upgrade", (req, socket, head) => {
    const principal = principalFor(req);
    wss.handleUpgrade(req, socket, head, (ws) =>
      mux.handleWebSocket(
        ws,
        undefined,
        principal?.kind === "device" ? principal.deviceId : undefined,
      ),
    );
  });
  await new Promise<void>((resolve) => network.listen(0, "127.0.0.1", resolve));
  const local = createServer((req, res) => void answer(req, res));
  await listenOnLocalApiFixture(local, dataDir);
  cleanups.push(async () => {
    broker.dispose();
    for (const client of wss.clients) client.terminate();
    await new Promise<void>((resolve) => wss.close(() => resolve()));
    network.closeAllConnections();
    local.closeAllConnections();
    await new Promise<void>((resolve) => network.close(() => resolve()));
    await new Promise<void>((resolve) => local.close(() => resolve()));
  });
  const port = (network.address() as AddressInfo).port;
  return { base: `127.0.0.1:${port}`, dataDir, clock, broker, sessions, workspaces };
}

/** A paired device's app: its app-event socket, and its HTTP calls with its own token. */
class FakeDevice {
  readonly events: Array<Record<string, unknown>> = [];
  private readonly seen = new Map<string, number>();
  private readonly listeners = new Set<() => void>();

  private constructor(
    readonly id: string,
    readonly ws: WebSocket,
    private readonly base: string,
  ) {
    ws.on("message", (data: RawData) => {
      this.events.push(JSON.parse(String(data)) as Record<string, unknown>);
      for (const listener of [...this.listeners]) listener();
    });
  }

  static async connect(
    harness: Harness,
    token: string,
    frame?: Partial<RenderProviderFrame>,
  ): Promise<FakeDevice> {
    const ws = new WebSocket(`ws://${harness.base}/app/events/stream`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    const device = new FakeDevice(token, ws, harness.base);
    cleanups.push(() => ws.terminate());
    await device.next("app_events_connected");
    if (frame) await device.declare(frame);
    return device;
  }

  /** Sends a `render_provider` frame and waits until the server has read it. */
  async declare(frame: Partial<RenderProviderFrame> = {}): Promise<void> {
    this.ws.send(JSON.stringify({ ...PROVIDER_FRAME, ...frame }));
    await this.barrier();
  }

  /** A round trip: every frame the server sent this socket before it has arrived. */
  async barrier(): Promise<void> {
    this.ws.send(JSON.stringify({ type: "auth_renew", token: "at_barrier" }));
    await this.next("auth_renew_result");
  }

  /** The next event of `type` this test has not taken yet. */
  async next(type: string): Promise<Record<string, unknown>> {
    const taken = this.seen.get(type) ?? 0;
    const find = (): Record<string, unknown> | undefined =>
      this.events.filter((event) => event.type === type)[taken];
    const found =
      find() ??
      (await new Promise<Record<string, unknown>>((resolve, reject) => {
        const timer = setTimeout(() => {
          this.listeners.delete(check);
          reject(new Error(`${this.id}: no ${type} in ${JSON.stringify(this.events)}`));
        }, 3_000);
        const check = (): void => {
          const event = find();
          if (!event) return;
          clearTimeout(timer);
          this.listeners.delete(check);
          resolve(event);
        };
        this.listeners.add(check);
      }));
    this.seen.set(type, taken + 1);
    return found;
  }

  /** The render events this socket received, as `type:id[:outcome]`. */
  renderEvents(): string[] {
    return this.events
      .filter((event) => String(event.type).startsWith("render_"))
      .map((event) =>
        [event.type, event.requestId, event.outcome].filter((part) => part !== undefined).join(":"),
      );
  }

  async requested(): Promise<string> {
    return String((await this.next("render_requested")).requestId);
  }

  read(id: string): Promise<Response> {
    return call(this.base, this.id, "GET", `/render/requests/${id}`);
  }

  post(id: string, body: Record<string, unknown>): Promise<Response> {
    return call(this.base, this.id, "POST", `/render/requests/${id}/state`, body);
  }

  put(id: string, n: number, png: Buffer, type = "image/png"): Promise<Response> {
    return fetch(`http://${this.base}/render/requests/${id}/pages/${n}`, {
      method: "PUT",
      headers: { Authorization: `Bearer ${this.id}`, "Content-Type": type },
      body: new Uint8Array(png),
    });
  }

  /** Fetch, say it draws under a remembered grant, upload `pages`, and post `report`. */
  async draw(id: string, report: RenderDeviceReport): Promise<void> {
    expect((await this.read(id)).status).toBe(200);
    expect((await this.post(id, { state: "drawing" })).status).toBe(200);
    for (const page of report.pages) {
      expect((await this.put(id, page.n, PNG(`page ${page.n}`))).status).toBe(200);
    }
    expect((await this.post(id, { state: "done", report })).status).toBe(200);
  }
}

function call(
  base: string,
  token: string,
  method: string,
  path: string,
  body?: unknown,
): Promise<Response> {
  return fetch(`http://${base}${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${token}`,
      ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
    },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  });
}

function createBody(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    markdown: "# A note\n",
    file: "note.md",
    folder: "/workspace/notes",
    window: 393,
    prefer: "phone",
    surface: "chat",
    pages: 4,
    timeoutMs: 10_000,
    ...overrides,
  };
}

async function create(
  harness: Harness,
  overrides: Record<string, unknown> = {},
): Promise<RenderRequestView> {
  const response = await call(
    harness.base,
    OWNER,
    "POST",
    "/render/requests",
    createBody(overrides),
  );
  expect(response.status, await response.clone().text()).toBe(201);
  return (await response.json()) as RenderRequestView;
}

async function ownerView(harness: Harness, id: string, query = ""): Promise<RenderRequestView> {
  const response = await call(harness.base, OWNER, "GET", `/render/requests/${id}${query}`);
  expect(response.status).toBe(200);
  return (await response.json()) as RenderRequestView;
}

async function cancel(harness: Harness, id: string): Promise<void> {
  expect((await call(harness.base, OWNER, "DELETE", `/render/requests/${id}`)).status).toBe(200);
}

const TWO_PAGES: RenderDeviceReport = {
  v: 1,
  renderer: {
    idiom: "phone",
    surface: "chat",
    window: 393,
    contentWidth: 361,
    scale: 2,
    theme: "dark",
    textSize: "L",
    build: "1.2.0 (62)",
  },
  pages: [
    { n: 1, width: 393, height: 750 },
    { n: 2, width: 393, height: 412 },
  ],
  blocks: [],
};

describe("render preview: which device", () => {
  it("asks an active phone or pad, the width's idiom first, and the Mac only when none is active", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const pad = await FakeDevice.connect(harness, "dev-pad", { idiom: "pad" });
    const mac = await FakeDevice.connect(harness, "dev-mac", { idiom: "mac", phase: "background" });

    // The pad's active frame is newer, but a phone width asks the phone first.
    const forPhone = await create(harness, { prefer: "phone" });
    expect(forPhone).toMatchObject({ state: "sent", device: { id: "dev-phone", idiom: "phone" } });
    expect(await phone.requested()).toBe(forPhone.id);
    await cancel(harness, forPhone.id);

    const forPad = await create(harness, { window: 744, prefer: "pad" });
    expect(forPad.device?.id).toBe("dev-pad");
    expect(await pad.requested()).toBe(forPad.id);
    await cancel(harness, forPad.id);

    // Neither in the foreground: the Mac app, though it is hidden.
    await phone.declare({ idiom: "phone", phase: "background" });
    await pad.declare({ idiom: "pad", phase: "inactive" });
    const forMac = await create(harness);
    expect(forMac.device?.id).toBe("dev-mac");
    expect(await mac.requested()).toBe(forMac.id);
    await cancel(harness, forMac.id);

    // Only the chosen socket heard of each request.
    await Promise.all([phone.barrier(), pad.barrier(), mac.barrier()]);
    expect(phone.renderEvents()).toEqual([
      `render_requested:${forPhone.id}`,
      `render_settled:${forPhone.id}:cancelled`,
    ]);
    expect(pad.renderEvents()).toEqual([
      `render_requested:${forPad.id}`,
      `render_settled:${forPad.id}:cancelled`,
    ]);
    expect(mac.renderEvents()).toEqual([
      `render_requested:${forMac.id}`,
      `render_settled:${forMac.id}:cancelled`,
    ]);
  });

  it("puts the Mac first for a Mac width, and otherwise the newest active frame of an idiom", async () => {
    const harness = await startHarness();
    const old = await FakeDevice.connect(harness, "dev-phone2", { idiom: "phone" });
    harness.clock.advance(1_000);
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });

    const newest = await create(harness);
    expect(newest.device?.id).toBe("dev-phone");
    await cancel(harness, newest.id);

    // The older phone says it is active again: its frame is now the newest.
    harness.clock.advance(1_000);
    await old.declare({ idiom: "phone" });
    const again = await create(harness);
    expect(again.device?.id).toBe("dev-phone2");
    await cancel(harness, again.id);

    const forMac = await create(harness, { window: 1024, prefer: "mac" });
    expect(forMac.device?.id).toBe("dev-mac");
    await cancel(harness, forMac.id);
    // A width in points prefers no idiom: the newest active phone or pad.
    const points = await create(harness, { window: 600, prefer: undefined });
    expect(points.device?.id).toBe("dev-phone2");
    expect(phone.renderEvents()).toEqual([
      `render_requested:${newest.id}`,
      `render_settled:${newest.id}:cancelled`,
    ]);
  });

  it("--device takes one device by name or id, or an idiom, and says why it cannot draw", async () => {
    const harness = await startHarness();
    await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    await FakeDevice.connect(harness, "dev-pad", { idiom: "pad", phase: "background" });
    const mac = await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });

    const named = await create(harness, { device: "sam's mac" });
    expect(named.device?.id).toBe("dev-mac");
    await cancel(harness, named.id);
    const byIdiom = await create(harness, { device: "mac" });
    expect(byIdiom.device?.id).toBe("dev-mac");
    await cancel(harness, byIdiom.id);
    const byId = await create(harness, { device: "dev-phone" });
    expect(byId.device?.id).toBe("dev-phone");
    await cancel(harness, byId.id);

    // The named device cannot draw: no picture, and no other device is asked.
    const pad = await create(harness, { device: "Sam's iPad" });
    expect(pad).toMatchObject({
      state: "no_renderer",
      reason: "No Oppi app is connected that can draw (Sam's iPad: in the background).",
      skipped: [{ device: "Sam's iPad", reason: "in the background" }],
    });
    expect((await create(harness, { device: "ipad" })).reason).toBe(
      "No Oppi app is connected that can draw (Sam's iPad: in the background).",
    );
    expect((await create(harness, { device: "Nope" })).reason).toBe(
      'No paired device is named "Nope".',
    );
    await mac.barrier();
    expect(mac.renderEvents()).toHaveLength(4);
  });

  it("without a device that can draw, answers at once with each device and why it was passed over", async () => {
    const harness = await startHarness();
    await FakeDevice.connect(harness, "dev-phone", { idiom: "phone", phase: "background" });
    await FakeDevice.connect(harness, "dev-phone2", { idiom: "phone", locked: true });
    await FakeDevice.connect(harness, "dev-pad", { idiom: "pad", available: false });
    // An app that predates render preview: connected, never declares itself.
    await FakeDevice.connect(harness, "dev-mac");

    const view = await create(harness);
    expect(view.state).toBe("no_renderer");
    expect(view.reason).toBe(
      "No Oppi app is connected that can draw (Sam's iPhone: in the background; Old iPhone: App Lock is on; Sam's iPad: previews are switched off; Sam's Mac: its app does not draw previews; Kitchen iPad: not connected).",
    );
  });

  it("never asks an app that does not declare itself, nor the owner's socket, and costs no wait", async () => {
    const harness = await startHarness();
    const oldApp = await FakeDevice.connect(harness, "dev-phone");
    const owner = await FakeDevice.connect(harness, OWNER);
    // The owner token cannot register a provider, whatever it sends.
    owner.ws.send(JSON.stringify(PROVIDER_FRAME));
    await owner.barrier();
    // A frame over 1,024 bytes is never read; an unreadable one withdraws the last good one.
    const padded = await FakeDevice.connect(harness, "dev-pad");
    padded.ws.send(JSON.stringify({ ...PROVIDER_FRAME, padding: "x".repeat(1_024) }));
    await padded.barrier();
    const newer = await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });
    await newer.declare({ v: 2 } as unknown as Partial<RenderProviderFrame>);

    const view = await create(harness);
    // Answered in the create itself: nothing was sent, so nothing is waited for.
    expect(view).toMatchObject({
      state: "no_renderer",
      skipped: [
        { device: "Sam's iPhone", reason: "its app does not draw previews" },
        { device: "Old iPhone", reason: "not connected" },
        { device: "Sam's iPad", reason: "its app does not draw previews" },
        { device: "Sam's Mac", reason: "its app does not draw previews" },
        { device: "Kitchen iPad", reason: "not connected" },
      ],
    });
    await Promise.all([oldApp.barrier(), owner.barrier(), padded.barrier(), newer.barrier()]);
    for (const socket of [oldApp, owner, padded, newer]) expect(socket.renderEvents()).toEqual([]);
  });
});

describe("render preview: falling through", () => {
  it("a refusal, or 3 s without a fetch or without an answer, asks the next device", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const pad = await FakeDevice.connect(harness, "dev-pad", { idiom: "pad" });
    const mac = await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });
    const view = await create(harness);

    expect(await phone.requested()).toBe(view.id);
    expect((await phone.post(view.id, { state: "refused", reason: "not_active" })).status).toBe(
      200,
    );
    expect(await pad.requested()).toBe(view.id);
    // The phone was passed over: its reads and posts are now another device's request.
    expect((await phone.read(view.id)).status).toBe(404);

    // The pad fetches, then says nothing for 3 s.
    expect((await pad.read(view.id)).status).toBe(200);
    harness.clock.advance(RENDER_FETCH_MS - 1);
    expect((await ownerView(harness, view.id)).device?.id).toBe("dev-pad");
    harness.clock.advance(1);
    expect(await mac.requested()).toBe(view.id);
    await pad.barrier();
    expect(pad.renderEvents()).toEqual([
      `render_requested:${view.id}`,
      `render_settled:${view.id}:expired`,
    ]);

    // The Mac never fetches: no device is left.
    harness.clock.advance(RENDER_FETCH_MS);
    expect(await ownerView(harness, view.id)).toMatchObject({
      state: "no_renderer",
      reason:
        "No Oppi app could draw it (Sam's iPhone: not in the foreground; Old iPhone: not connected; Sam's iPad: did not answer within 3 s; Sam's Mac: did not answer within 3 s; Kitchen iPad: not connected).",
    });
  });

  it("a denial, or a prompt that lapses 120 s after the event, ends the request: no other device is asked", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const mac = await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });

    const denied = await create(harness);
    await phone.requested();
    await phone.read(denied.id);
    await phone.post(denied.id, { state: "awaiting_approval" });
    expect(await ownerView(harness, denied.id)).toMatchObject({
      state: "awaiting_approval",
      approval: { state: "waiting", device: "Sam's iPhone" },
      expiresAt: harness.clock.time + 120_000,
    });
    await phone.post(denied.id, { state: "denied" });
    expect(await ownerView(harness, denied.id)).toMatchObject({
      state: "denied",
      reason: 'Denied on "Sam\'s iPhone".',
      approval: { state: "denied" },
    });

    const lapsed = await create(harness);
    expect(await phone.requested()).toBe(lapsed.id);
    harness.clock.advance(1_000);
    await phone.read(lapsed.id);
    await phone.post(lapsed.id, { state: "awaiting_approval" });
    harness.clock.advance(118_999);
    expect((await ownerView(harness, lapsed.id)).state).toBe("awaiting_approval");
    harness.clock.advance(1);
    expect(await ownerView(harness, lapsed.id)).toMatchObject({
      state: "expired",
      reason: 'The approval on "Sam\'s iPhone" lapsed after 120 s.',
      approval: { state: "expired" },
    });
    await Promise.all([phone.barrier(), mac.barrier()]);
    expect(phone.renderEvents()).toEqual([
      `render_requested:${denied.id}`,
      `render_requested:${lapsed.id}`,
      `render_settled:${lapsed.id}:expired`,
    ]);
    expect(mac.renderEvents()).toEqual([]);
  });

  it("a socket that closes falls through before a prompt and ends the request after one", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const mac = await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });
    const before = await create(harness);
    await phone.requested();
    // Drawing under a remembered grant: no prompt was shown.
    await phone.post(before.id, { state: "drawing" });
    expect((await phone.put(before.id, 1, PNG("the phone's"))).status).toBe(200);
    phone.ws.close();
    expect(await mac.requested()).toBe(before.id);
    // The phone's page is not the Mac's.
    await mac.post(before.id, { state: "drawing" });
    const report = { ...TWO_PAGES, pages: [TWO_PAGES.pages[0]] };
    expect((await mac.post(before.id, { state: "done", report })).status).toBe(400);
    await cancel(harness, before.id);

    const again = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const after = await create(harness);
    await again.requested();
    await again.post(after.id, { state: "awaiting_approval" });
    again.ws.close();
    await vi.waitFor(async () =>
      expect(await ownerView(harness, after.id)).toMatchObject({
        state: "failed",
        reason: `"Sam's iPhone" left before it finished.`,
      }),
    );
    await mac.barrier();
    expect(mac.renderEvents()).toEqual([
      `render_requested:${before.id}`,
      `render_settled:${before.id}:cancelled`,
    ]);
  });

  it("a closing socket moves a request queued behind it once, to wherever it is routed", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const pad = await FakeDevice.connect(harness, "dev-pad", { idiom: "pad" });
    const first = await create(harness);
    const second = await create(harness);
    expect([first.state, second.state, second.device?.id]).toEqual(["sent", "queued", "dev-phone"]);

    // No prompt yet: the first falls through to the pad, and the second queues behind it there.
    phone.ws.close();
    expect(await pad.requested()).toBe(first.id);
    expect(await ownerView(harness, second.id)).toMatchObject({
      state: "queued",
      device: { id: "dev-pad" },
    });
    await cancel(harness, first.id);
    expect(await pad.requested()).toBe(second.id);
  });

  it("a closing socket after a prompt leaves the request it freed on the next device", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const pad = await FakeDevice.connect(harness, "dev-pad", { idiom: "pad" });
    const first = await create(harness);
    await phone.requested();
    await phone.post(first.id, { state: "awaiting_approval" });
    const second = await create(harness);

    // The first ends with the phone; the second, queued behind it, goes to the pad and stays.
    phone.ws.close();
    expect(await pad.requested()).toBe(second.id);
    expect((await ownerView(harness, first.id)).state).toBe("failed");
    expect(await ownerView(harness, second.id)).toMatchObject({
      state: "sent",
      device: { id: "dev-pad" },
    });
    expect((await pad.read(second.id)).status).toBe(200);
    await pad.barrier();
    expect(pad.renderEvents()).toEqual([`render_requested:${second.id}`]);
  });

  it("a page a passed-over device was still writing never lands", async () => {
    const dataDir = makeTempDir("oppi-render-late-page-");
    const broker = new RenderPreviewBroker({
      dataDir,
      devices: () => DEVICES,
      clock: new ManualClock(),
    });
    cleanups.push(() => broker.dispose());
    const phone = broker.attach("dev-phone", () => true);
    phone.frame({ ...PROVIDER_FRAME });
    broker.attach("dev-mac", () => true).frame({ ...PROVIDER_FRAME, idiom: "mac" });
    const { id } = broker.create({
      caller: { kind: "cli" },
      subject: { kind: "document", markdown: "# A note\n", surface: "chat" },
      window: 393,
      prefer: "phone",
      pages: 4,
      drawMs: 10_000,
      document: { markdown: "# A note\n", file: "-", folder: "/workspace" },
    });
    broker.post(id, "dev-phone", { state: "drawing" });

    // The phone's socket closes while its page is being written; the Mac takes the request.
    const late = broker.putPage(id, "dev-phone", 1, PNG("the phone's"));
    phone.closed();
    broker.post(id, "dev-mac", { state: "drawing" });
    await expect(late).rejects.toMatchObject({ status: 409 });
    const folder = join(dataDir, "render-preview", id);
    expect(readdirSync(folder)).toEqual([]);

    await broker.putPage(id, "dev-mac", 1, PNG("the Mac's"));
    expect(readFileSync(join(folder, "page-1.png"))).toEqual(PNG("the Mac's"));
  });
});

describe("render preview: who may do what", () => {
  it("the owner creates, reads, downloads and cancels; the chosen device alone reads the request and answers; any other device gets 404", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const pad = await FakeDevice.connect(harness, "dev-pad", { idiom: "pad" });
    const view = await create(harness);
    await phone.requested();
    const at = (path: string) => `/render/requests/${view.id}${path}`;

    // A device never creates, long-polls, downloads or cancels, not even the chosen one.
    for (const device of ["dev-phone", "dev-pad"]) {
      expect(
        (await call(harness.base, device, "POST", "/render/requests", createBody())).status,
      ).toBe(404);
      expect((await call(harness.base, device, "DELETE", at(""))).status).toBe(404);
      expect((await call(harness.base, device, "GET", at("/pages/1"))).status).toBe(404);
    }
    // Another device cannot read or answer it.
    expect((await pad.read(view.id)).status).toBe(404);
    expect((await pad.post(view.id, { state: "drawing" })).status).toBe(404);
    // The owner cannot answer for the device.
    expect(
      (await call(harness.base, OWNER, "POST", at("/state"), { state: "drawing" })).status,
    ).toBe(404);

    const request = (await (await phone.read(view.id)).json()) as RenderDeviceRequest;
    expect(request).toEqual({
      v: 1,
      id: view.id,
      expiresAt: harness.clock.time + 120_000,
      caller: { kind: "cli" },
      subject: {
        kind: "document",
        markdown: "# A note\n",
        sourceFilePath: "/workspace/notes/note.md",
        surface: "chat",
      },
      page: { window: 393, scale: 2, pageHeight: 750, maxPages: 4 },
    });
    await phone.post(view.id, { state: "drawing" });
    expect((await pad.put(view.id, 1, PNG("x"))).status).toBe(404);
    expect((await call(harness.base, OWNER, "PUT", at("/pages/1"))).status).toBe(404);
    expect((await phone.put(view.id, 1, PNG("page 1"))).status).toBe(200);
    await phone.post(view.id, {
      state: "done",
      report: { ...TWO_PAGES, pages: [TWO_PAGES.pages[0]] },
    });

    const page = await call(harness.base, OWNER, "GET", at("/pages/1"));
    expect(page.headers.get("content-type")).toBe("image/png");
    expect(Buffer.from(await page.arrayBuffer())).toEqual(PNG("page 1"));
    expect(pad.renderEvents()).toEqual([]);

    // An id with a broken escape names no request, for anyone.
    const broken = "/render/requests/%E0%A4%A";
    expect((await call(harness.base, OWNER, "GET", broken)).status).toBe(404);
    expect((await call(harness.base, OWNER, "GET", `${broken}/pages/1`)).status).toBe(404);
    expect((await call(harness.base, "dev-phone", "GET", broken)).status).toBe(404);
    expect(
      (await call(harness.base, "dev-phone", "POST", `${broken}/state`, { state: "drawing" }))
        .status,
    ).toBe(404);
  });

  it("names a session caller from the server's records and refuses an unknown, ended or sandboxed one", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    harness.workspaces.push(
      { id: "ws-kypu", name: "kypu", hostMount: "/workspace", runtime: "host" } as Workspace,
      { id: "ws-box", name: "box", hostMount: "/sandbox/box", runtime: "sandbox" } as Workspace,
    );
    const session = (id: string, status: Session["status"], workspaceId: string): Session =>
      ({
        id,
        name: "Training page",
        status,
        workspaceId,
        launch: { agentId: "agent-coach" },
      }) as Session;
    harness.sessions.set("s-live", session("s-live", "busy", "ws-kypu"));
    harness.sessions.set("s-ended", session("s-ended", "stopped", "ws-kypu"));
    harness.sessions.set("s-box", session("s-box", "busy", "ws-box"));

    const view = await create(harness, { callerSessionId: "s-live" });
    await phone.requested();
    const request = (await (await phone.read(view.id)).json()) as RenderDeviceRequest;
    expect(request.caller).toEqual({
      kind: "session",
      sessionId: "s-live",
      sessionName: "Training page",
      agentId: "agent-coach",
      agentName: "Coach",
      workspaceId: "ws-kypu",
      workspaceName: "kypu",
    });
    expect(request.subject).toMatchObject({
      workspaceId: "ws-kypu",
      sourceFilePath: "notes/note.md",
    });

    const refused = async (sessionId: string): Promise<[number, string]> => {
      const response = await call(
        harness.base,
        OWNER,
        "POST",
        "/render/requests",
        createBody({ callerSessionId: sessionId }),
      );
      return [response.status, ((await response.json()) as { error: string }).error];
    };
    expect(await refused("s-nope")).toEqual([400, "No session s-nope."]);
    expect(await refused("s-ended")).toEqual([409, "Session s-ended has ended."]);
    expect(await refused("s-box")).toEqual([
      403,
      "A session in a sandbox workspace cannot ask an app to draw.",
    ]);
  });
});

describe("render preview: clocks", () => {
  it("drawing has --timeout from the grant, not from the request", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const view = await create(harness, { timeoutMs: 5_000 });
    await phone.requested();
    await phone.read(view.id);
    await phone.post(view.id, { state: "awaiting_approval" });
    harness.clock.advance(100_000);
    await phone.post(view.id, { state: "drawing", scope: "once" });
    expect((await ownerView(harness, view.id)).approval).toEqual({
      state: "granted",
      device: "Sam's iPhone",
      scope: "once",
    });
    harness.clock.advance(4_999);
    expect((await ownerView(harness, view.id)).state).toBe("drawing");
    harness.clock.advance(1);
    expect(await ownerView(harness, view.id)).toMatchObject({
      state: "failed",
      reason: `"Sam's iPhone" took longer than 5 s to draw it.`,
    });
    await phone.barrier();
    expect(phone.renderEvents().at(-1)).toBe(`render_settled:${view.id}:failed`);
    // Too late: the request is over.
    expect((await phone.put(view.id, 1, PNG("late"))).status).toBe(409);
  });

  it("a long-poll answers at a change or when its wait runs out", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const view = await create(harness);
    await phone.requested();

    const changed = ownerView(harness, view.id, `?wait=25&after=${view.revision}`);
    await phone.read(view.id);
    await phone.post(view.id, { state: "awaiting_approval" });
    expect((await changed).state).toBe("awaiting_approval");

    const current = await ownerView(harness, view.id);
    let answered = false;
    const quiet = ownerView(harness, view.id, `?wait=25&after=${current.revision}`).then((next) => {
      answered = true;
      return next;
    });
    // The read is waiting on the server's clock.
    await vi.waitFor(() => expect(harness.clock.pending()).toContain(25_000));
    expect(answered).toBe(false);
    harness.clock.advance(25_000);
    expect((await quiet).revision).toBe(current.revision);
  });

  it("keeps pages 5 minutes after the end, owner-only on disk, then deletes them", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const view = await create(harness);
    await phone.requested();
    await phone.draw(view.id, TWO_PAGES);

    const folder = join(harness.dataDir, "render-preview", view.id);
    expect(statSync(folder).mode & 0o777).toBe(0o700);
    expect(statSync(join(folder, "page-2.png")).mode & 0o777).toBe(0o600);
    const done = await ownerView(harness, view.id);
    expect(done).toMatchObject({
      state: "done",
      approval: { state: "remembered", device: "Sam's iPhone" },
      pages: [
        { n: 1, bytes: PNG("page 1").byteLength },
        { n: 2, bytes: PNG("page 2").byteLength },
      ],
      keptUntil: harness.clock.time + 5 * 60_000,
    });

    harness.clock.advance(5 * 60_000 - 1);
    expect(
      (await call(harness.base, OWNER, "GET", `/render/requests/${view.id}/pages/2`)).status,
    ).toBe(200);
    harness.clock.advance(1);
    await vi.waitFor(() => expect(existsSync(folder)).toBe(false));
    const gone = await call(harness.base, OWNER, "GET", `/render/requests/${view.id}`);
    expect(gone.status).toBe(404);
    expect(((await gone.json()) as { error: string }).error).toBe(
      `No render request ${view.id}; results are kept 5 minutes.`,
    );
  });

  it("a start deletes what an earlier run left", () => {
    const dataDir = makeTempDir("oppi-render-leftovers-");
    const left = join(dataDir, "render-preview", "rr_earlier");
    mkdirSync(left, { recursive: true });
    writeFileSync(join(left, "page-1.png"), PNG("old"));
    new RenderPreviewBroker({ dataDir, devices: () => [] }).removeLeftovers();
    expect(existsSync(join(dataDir, "render-preview"))).toBe(false);
  });
});

describe("render preview: limits", () => {
  it("refuses an oversized document, a page count or timeout out of range", async () => {
    const harness = await startHarness();
    const status = async (overrides: Record<string, unknown>): Promise<number> =>
      (await call(harness.base, OWNER, "POST", "/render/requests", createBody(overrides))).status;
    expect(await status({ markdown: "x".repeat(256 * 1024) })).toBe(201);
    expect(await status({ markdown: "x".repeat(256 * 1024 + 1) })).toBe(413);
    expect(await status({ pages: 8 })).toBe(201);
    expect(await status({ pages: 9 })).toBe(400);
    expect(await status({ pages: 0 })).toBe(400);
    expect(await status({ timeoutMs: 4_999 })).toBe(400);
    expect(await status({ timeoutMs: 30_001 })).toBe(400);
    expect(await status({ window: 100 })).toBe(400);
  });

  it("takes a page of 4 MB and a request of 16 MB, PNGs only, numbered within the pages asked", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const view = await create(harness, { pages: 8 });
    await phone.requested();
    await phone.read(view.id);
    await phone.post(view.id, { state: "drawing" });

    const fourMB = 4 * 1024 * 1024;
    const page = (bytes: number): Buffer => PNG("", bytes - PNG("").byteLength);
    expect((await phone.put(view.id, 1, page(fourMB + 1))).status).toBe(413);
    expect((await phone.put(view.id, 9, PNG("x"))).status).toBe(400);
    expect((await phone.put(view.id, 1, Buffer.from("GIF89a"))).status).toBe(400);
    expect((await phone.put(view.id, 1, PNG("x"), "image/jpeg")).status).toBe(415);
    for (const n of [1, 2, 3, 4])
      expect((await phone.put(view.id, n, page(fourMB))).status).toBe(200);
    expect((await phone.put(view.id, 5, PNG("one byte over"))).status).toBe(413);
    // Replacing a page counts its new size, not both.
    expect((await phone.put(view.id, 4, PNG("small"))).status).toBe(200);
    expect((await phone.put(view.id, 5, PNG("now it fits"))).status).toBe(200);
    // A report may not name a page it did not upload.
    const missing = await phone.post(view.id, {
      state: "done",
      report: { ...TWO_PAGES, pages: [{ n: 6, width: 393, height: 750 }] },
    });
    expect(missing.status).toBe(400);
  });

  it("holds one request per device in flight and two queued behind it; the next is sent when it ends", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const first = await create(harness);
    const second = await create(harness);
    const third = await create(harness);
    expect([first.state, second.state, third.state]).toEqual(["sent", "queued", "queued"]);
    expect(second.device?.id).toBe("dev-phone");
    const fourth = await create(harness);
    expect(fourth).toMatchObject({
      state: "no_renderer",
      reason:
        "No Oppi app could draw it (Sam's iPhone: busy: its queue is full; Old iPhone: not connected; Sam's iPad: not connected; Sam's Mac: not connected; Kitchen iPad: not connected).",
    });

    expect(await phone.requested()).toBe(first.id);
    await phone.draw(first.id, TWO_PAGES);
    expect(await phone.requested()).toBe(second.id);
    await phone.post(second.id, { state: "refused", reason: "busy" });
    // Refused and nobody else can draw it; the third is next.
    expect((await ownerView(harness, second.id)).state).toBe("no_renderer");
    expect(await phone.requested()).toBe(third.id);
  });

  it("allows 8 live requests a server and 30 creates a minute", async () => {
    const harness = await startHarness();
    await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    await FakeDevice.connect(harness, "dev-pad", { idiom: "pad" });
    await FakeDevice.connect(harness, "dev-mac", { idiom: "mac" });
    const live = [];
    for (let i = 0; i < 8; i += 1) live.push(await create(harness));
    expect(live.every((view) => view.state === "sent" || view.state === "queued")).toBe(true);
    const ninth = await call(harness.base, OWNER, "POST", "/render/requests", createBody());
    expect(ninth.status).toBe(429);
    expect(((await ninth.json()) as { error: string }).error).toBe(
      "8 render requests are already open on this server; wait for one to finish.",
    );
    for (const view of live) await cancel(harness, view.id);

    // 9 creates so far this minute, the refused one too; 21 more fit.
    for (let i = 0; i < 21; i += 1) await create(harness, { device: "Nope" });
    const over = await call(harness.base, OWNER, "POST", "/render/requests", createBody());
    expect(over.status).toBe(429);
    expect(((await over.json()) as { error: string }).error).toBe(
      "Too many render requests: at most 30 a minute.",
    );
    harness.clock.advance(59_999);
    expect((await call(harness.base, OWNER, "POST", "/render/requests", createBody())).status).toBe(
      429,
    );
    harness.clock.advance(1);
    expect((await call(harness.base, OWNER, "POST", "/render/requests", createBody())).status).toBe(
      201,
    );
  });
});

describe("render preview: the whole loop", () => {
  it("a fake device draws two pages and the owner collects them and the report", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const view = await create(harness);
    const id = await phone.requested();
    await phone.read(id);
    await phone.post(id, { state: "awaiting_approval" });
    await phone.post(id, { state: "drawing" });
    await phone.put(id, 1, PNG("page 1"));
    await phone.put(id, 2, PNG("page 2"));
    await phone.post(id, { state: "done", report: TWO_PAGES });

    const done = await ownerView(harness, view.id);
    expect(done).toMatchObject({
      state: "done",
      device: { id: "dev-phone", name: "Sam's iPhone", idiom: "phone" },
      approval: { state: "granted", device: "Sam's iPhone" },
      report: TWO_PAGES,
    });
    for (const n of [1, 2]) {
      const page = await call(harness.base, OWNER, "GET", `/render/requests/${id}/pages/${n}`);
      expect(Buffer.from(await page.arrayBuffer())).toEqual(PNG(`page ${n}`));
    }
  });
});

// ─── The CLI ───

const NOTE = [
  "# Training",
  "",
  "```vega-lite",
  JSON.stringify({
    data: { values: [{ week: "W1", km: 3 }] },
    mark: "bar",
    encoding: { x: { field: "week", type: "ordinal" }, y: { field: "km", type: "quantitative" } },
  }),
  "```",
  "",
  "```csv",
  "week,km",
  "W1,3",
  "```",
  "",
].join("\n");

const NOTE_REPORT: RenderDeviceReport = {
  ...TWO_PAGES,
  blocks: [
    { kind: "chart", outcome: "native", rows: 1, page: 1, frame: [16, 80, 361, 240] },
    {
      kind: "table",
      outcome: "card",
      reason: "The table did not load.",
      page: 1,
      frame: [16, 340, 361, 80],
    },
  ],
};

/** `oppi render <argv>` against the harness's local socket, as the owner. */
function render(
  harness: Harness | { dataDir: string },
  argv: string[],
  callerSessionId?: string,
): ReturnType<typeof runRender> {
  return runRender(
    {
      getConfig: () => ({}) as ServerConfig,
      getToken: () => OWNER,
      getDataDir: () => harness.dataDir,
    },
    argv,
    callerSessionId,
  );
}

describe("oppi render with a device", () => {
  it("downloads the pages, merges the device's outcome per block, and says the picture first", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const notes = makeTempDir("oppi-render-note-");
    writeFileSync(join(notes, "note.md"), NOTE);
    const out = join(notes, "pages");

    const run = render(harness, [join(notes, "note.md"), "--out", out]);
    await phone.draw(await phone.requested(), NOTE_REPORT);
    const { lines, exitCode } = await run;

    expect(lines[0]).toBe(
      "picture: 2 pages · Sam's iPhone · chat 361 pt · dark · text size L · exact for iPhone and iPad",
    );
    expect(lines.slice(1, 3)).toEqual([
      `  ${join(out, "page-1.png")}`,
      `  ${join(out, "page-2.png")}`,
    ]);
    expect(lines[3]).toBe('approval: remembered on "Sam\'s iPhone"');
    expect(lines).toContain("  L3: ok · app: native, 1 row, page 1");
    expect(lines).toContain("  L7 (csv): ok · app: a card, page 1");
    expect(lines).toContain("    ≠ checker says drawn, the app drew a card");
    expect(lines).toContain("    app: The table did not load.");
    expect(readFileSync(join(out, "page-2.png"))).toEqual(PNG("page 2"));
    expect(statSync(join(out, "page-1.png")).mode & 0o777).toBe(0o600);
    // What the app drew counts: the table's card fails the run.
    expect(exitCode).toBe(1);
  });

  it("says the document was truncated at the page limit, and keeps each request's pages in an owner-only temp folder", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    const notes = makeTempDir("oppi-render-note-");
    writeFileSync(join(notes, "note.md"), NOTE);
    const run = render(harness, [join(notes, "note.md"), "--pages", "2", "--json"]);
    const id = await phone.requested();
    // The table sits past the two pages drawn.
    const [chart, table] = NOTE_REPORT.blocks;
    await phone.draw(id, { ...NOTE_REPORT, blocks: [chart!, { ...table!, page: 3 }] });
    const report = JSON.parse((await run).lines.join("\n")) as {
      picture: { truncated: boolean };
      pages: Array<{ path: string }>;
    };
    expect(report.picture).toMatchObject({ state: "drawn", truncated: true });

    // Without --out, a folder per request under the temp folder.
    const folder = join(tmpdir(), "oppi-render", id);
    cleanups.push(() => rmSync(join(tmpdir(), "oppi-render"), { recursive: true, force: true }));
    expect(report.pages.map((page) => page.path)).toEqual([
      join(folder, "page-1.png"),
      join(folder, "page-2.png"),
    ]);
    expect(statSync(folder).mode & 0o777).toBe(0o700);
  });

  it("waits for approval on stderr, returns at once with --approval-wait 0, and --resume collects the picture", async () => {
    const harness = await startHarness();
    const phone = await FakeDevice.connect(harness, "dev-phone", { idiom: "phone" });
    harness.workspaces.push({
      id: "ws-kypu",
      name: "kypu",
      hostMount: "/workspace",
      runtime: "host",
    } as Workspace);
    harness.sessions.set("s-live", {
      id: "s-live",
      name: "Training page",
      status: "busy",
      workspaceId: "ws-kypu",
      launch: { agentId: "agent-coach" },
    } as Session);
    const notes = makeTempDir("oppi-render-note-");
    writeFileSync(join(notes, "note.md"), NOTE);

    const device = (async () => {
      const id = await phone.requested();
      await phone.read(id);
      await phone.post(id, { state: "awaiting_approval" });
      return id;
    })();
    const waiting = await render(
      harness,
      [join(notes, "note.md"), "--approval-wait", "0"],
      "s-live",
    );
    const id = await device;
    const until = new Date(harness.clock.time + 120_000).toLocaleTimeString("en-GB", {
      hour12: false,
    });
    expect(waiting.stderr).toBe(
      'waiting for approval on "Sam\'s iPhone" (Coach · kypu), up to 0 s\n',
    );
    expect(waiting.lines[0]).toBe(
      `picture: waiting for approval on "Sam's iPhone" until ${until}. After approving: oppi render --resume ${id}`,
    );
    // The static report still stands, and no picture is not a failure.
    expect(waiting.lines[1]).toContain("note.md: 1 vega-lite blocks and 1 linked");
    expect(waiting.exitCode).toBe(0);

    await phone.post(id, { state: "drawing" });
    for (const n of [1, 2]) await phone.put(id, n, PNG(`page ${n}`));
    await phone.post(id, { state: "done", report: NOTE_REPORT });
    const out = join(notes, "resumed");
    const resumed = await render(harness, ["--resume", id, "--out", out]);
    expect(resumed.lines[0]).toMatch(/^picture: 2 pages · Sam's iPhone/);
    expect(resumed.lines[3]).toBe('approval: granted on "Sam\'s iPhone"');
    // Without a file, the document the request was made with is checked.
    expect(resumed.lines[4]).toBe(
      `${join(notes, "note.md")}: 1 vega-lite blocks and 1 linked · 2 ok · 0 draw via Vega · 0 card · 0 invalid`,
    );
    expect(existsSync(join(out, "page-2.png"))).toBe(true);
  });
});

describe("oppi render without a picture", () => {
  it("names each device and why when no app can draw", async () => {
    const harness = await startHarness();
    await FakeDevice.connect(harness, "dev-phone", { idiom: "phone", phase: "background" });
    const notes = makeTempDir("oppi-render-note-");
    writeFileSync(join(notes, "note.md"), NOTE);
    const { lines, exitCode } = await render(harness, [join(notes, "note.md")]);
    expect(lines[0]).toBe(
      "picture: none. No Oppi app is connected that can draw (Sam's iPhone: in the background; Old iPhone: not connected; Sam's iPad: not connected; Sam's Mac: not connected; Kitchen iPad: not connected).",
    );
    expect(exitCode).toBe(0);
  });

  it("gives the static report with the old reason from a server without render preview, or none running", async () => {
    const notes = makeTempDir("oppi-render-note-");
    writeFileSync(join(notes, "note.md"), NOTE);
    const older = makeTempDir("oppi-render-older-");
    const server: Server = createServer((_req, res) => {
      res.writeHead(404, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "Not found" }));
    });
    await listenOnLocalApiFixture(server, older);
    cleanups.push(() => new Promise<void>((resolve) => server.close(() => resolve())));
    for (const dataDir of [older, makeTempDir("oppi-render-down-")]) {
      const { lines } = await render({ dataDir }, [join(notes, "note.md")]);
      expect(lines[0]).toBe("picture: none. This server cannot ask an app to draw yet.");
      expect(lines[2]).toBe("  L3: ok");
    }
  });
});

describe("merging a drawing into the report", () => {
  const chart = (mark: string, transform?: object[]): string =>
    "```vega-lite\n" +
    JSON.stringify({
      data: { values: [{ week: "W1", km: 3 }] },
      ...(transform ? { transform } : {}),
      mark,
      encoding: { x: { field: "week", type: "ordinal" }, y: { field: "km", type: "quantitative" } },
    }) +
    "\n```\n";
  // L1 a native chart, L5 one outside the subset, L9 a table.
  const text = `${chart("bar")}\n${chart("point", [{ sample: 1 }])}\n\`\`\`csv\nweek,km\nW1,3\n\`\`\`\n`;
  const block = (
    kind: RenderDeviceReport["blocks"][number]["kind"],
    outcome: RenderDeviceReport["blocks"][number]["outcome"],
    extra: object = {},
  ) =>
    ({
      kind,
      outcome,
      page: 1,
      frame: [0, 0, 361, 100],
      ...extra,
    }) as RenderDeviceReport["blocks"][number];
  const merge = async (
    blocks: RenderDeviceReport["blocks"],
    renderer: Partial<RenderDeviceReport["renderer"]> = {},
  ) =>
    withDrawing(
      await checkDocument({
        text,
        file: "note.md",
        folder: "/workspace",
        connection: {
          getConfig: () => ({}) as ServerConfig,
          getToken: () => OWNER,
          getDataDir: () => "/nonexistent",
        },
        pictureReason: NO_RENDERER_REASON,
        files: { size: () => undefined, read: () => "" },
      }),
      {
        requestId: "rr_merge",
        device: "Sam's Mac",
        report: { ...TWO_PAGES, renderer: { ...TWO_PAGES.renderer, ...renderer }, blocks },
        approval: null,
        paths: new Map([
          [1, "/out/page-1.png"],
          [2, "/out/page-2.png"],
        ]),
      },
    );

  it("pairs blocks by kind in document order, keeps the device's other blocks, and lets what was drawn decide the exit", async () => {
    // A Mermaid diagram the checker never reads sits between the charts.
    const report = await merge([
      block("chart", "native"),
      block("diagram", "card", { reason: "Mermaid could not parse line 2" }),
      block("chart", "native"),
      block("table", "drawn"),
    ]);
    expect(
      report.blocks.map((entry) => [entry.line, entry.kind, entry.verdict, entry.drawn?.outcome]),
    ).toEqual([
      [1, "chart", "ok", "native"],
      [5, "chart", "vega", "native"],
      [9, "table", "ok", "drawn"],
    ]);
    expect(report.uncheckedBlocks).toEqual([
      block("diagram", "card", { reason: "Mermaid could not parse line 2" }),
    ]);
    const lines = reportLines(report);
    expect(lines).toContain("    ≠ checker says via Vega, the app drew native");
    expect(lines).toContain("  diagram: app: a card, page 1");
    expect(lines).toContain("    app: Mermaid could not parse line 2");
    // The diagram drew as a card.
    expect(reportExitCode(report)).toBe(1);
    expect(
      reportExitCode(
        await merge([block("chart", "native"), block("chart", "engine"), block("table", "drawn")]),
      ),
    ).toBe(0);
  });

  it("calls a Mac's picture exact only at the Mac's width", async () => {
    const atPhone = reportLines(await merge([], { idiom: "mac", window: 393 }))[0];
    expect(atPhone).toBe(
      "picture: 2 pages · Sam's Mac · chat 361 pt · dark · text size L · Mac text metrics",
    );
    const atMac = reportLines(await merge([], { idiom: "mac", window: 1024 }))[0];
    expect(atMac).toMatch(/· exact for Mac$/);
  });
});
