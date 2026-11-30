/**
 * Render preview's broker: the server asks one chosen, connected Oppi app to draw a Markdown
 * document off screen, and keeps the PNG pages and report it sends back for `oppi render`.
 *
 * - **Providers.** A paired device's app-event socket declares itself with `render_provider`
 *   (`AppEventStreamMux` hands every device socket to `attach` and its frames to the link; an
 *   owner socket never gets one). The last frame wins; a closed socket withdraws it. A socket
 *   that never sends one is never asked, so an old app costs no wait.
 * - **Choice.** `--device` names one device or an idiom. Otherwise an `active` phone or pad, the
 *   idiom the width asks for first, then the newest `active` frame; then the Mac app in any
 *   phase (it keeps its sockets while hidden). `--width mac` puts the Mac first.
 * - **One request.** `render_requested` goes to the chosen socket alone. The device fetches the
 *   request within 3 s and says what it does within 3 s more, or the next candidate is asked.
 *   A machine refusal falls through too. A denial, a lapsed prompt (120 s from the event), or a
 *   socket that closes after a prompt ends the request; a socket that closes before one falls
 *   through. Drawing has its own clock (`--timeout`, 10 s), started at the grant.
 * - **Limits.** One request in flight per device and two queued behind it; 8 live requests and
 *   30 creates a minute per server; 256 KB of Markdown, 8 pages, 4 MB a page, 16 MB a request.
 * - **Results.** Pages are written under `<data>/render-preview/<id>/` (folder 0700, files 0600)
 *   and kept 5 minutes after a final state, then deleted with the request; a start deletes what
 *   an earlier run left. Every request is logged with its caller, device and outcome.
 */

import { renameSync, rmSync } from "node:fs";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";

import { HttpStatusError } from "./http-status-error.js";
import { generateId } from "./id.js";
import { isRecord } from "./json-shape.js";
import { safeErrorMessage } from "./log-utils.js";
import { createLogger } from "./logger.js";
import type {
  AppEventMessage,
  DeviceRecord,
  RenderApproval,
  RenderCaller,
  RenderDeviceReport,
  RenderDeviceRequest,
  RenderDocumentSubject,
  RenderIdiom,
  RenderProviderFrame,
  RenderRequestState,
  RenderRequestView,
  RenderSettledOutcome,
  RenderStatePost,
} from "./types.js";

const log = createLogger({ base: { component: "render_preview" } });

/** A device must fetch the request this soon after `render_requested`, and answer as soon after. */
export const RENDER_FETCH_MS = 3_000;
/** The prompt's life, from `render_requested`: the pairing approval's. */
export const RENDER_APPROVAL_MS = 120_000;
/** Pages and report are kept this long after a final state, for a late `--resume`. */
export const RENDER_KEEP_MS = 5 * 60_000;
export const RENDER_DRAW_MS = { default: 10_000, min: 5_000, max: 30_000 } as const;
export const RENDER_PAGES = { default: 4, max: 8 } as const;
export const MAX_RENDER_MARKDOWN_BYTES = 256 * 1024;
export const MAX_RENDER_PAGE_BYTES = 4 * 1024 * 1024;
export const MAX_RENDER_REQUEST_BYTES = 16 * 1024 * 1024;
export const MAX_RENDER_QUEUED_PER_DEVICE = 2;
export const MAX_LIVE_RENDER_REQUESTS = 8;
export const MAX_RENDER_CREATES_PER_MINUTE = 30;
/** A 2× page 750 pt tall: 786 × 1,500 px on a phone. */
const PAGE_SCALE = 2;
const PAGE_HEIGHT = 750;
const STORE_FOLDER = "render-preview";
const PNG_SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

const FINAL_STATES = new Set<RenderRequestState>([
  "done",
  "failed",
  "denied",
  "expired",
  "cancelled",
  "no_renderer",
]);
/** States in which the request is the device's: it was told, and it may answer. */
const HELD_STATES = new Set<RenderRequestState>(["sent", "awaiting_approval", "drawing"]);
/** `--device phone|ipad|mac`. */
const WANTED_IDIOMS: Record<string, RenderIdiom> = { phone: "phone", ipad: "pad", mac: "mac" };
const IDIOM_WORDS: Record<RenderIdiom, string> = {
  phone: "an iPhone",
  pad: "an iPad",
  mac: "a Mac",
};
const REFUSAL_WORDS: Record<string, string> = {
  not_active: "not in the foreground",
  locked: "App Lock is on",
  switched_off: "previews are switched off",
  busy: "busy drawing another preview",
  unsupported_subject: "cannot draw this kind of request",
};

export type RenderPreviewEvent = Extract<
  AppEventMessage,
  { type: "render_requested" | "render_settled" }
>;

/** One device socket on the app-event stream, as the mux holds it. */
export interface RenderProviderLink {
  /** A `render_provider` frame read from the socket. */
  frame(record: Record<string, unknown>): void;
  /** The socket closed: its provider is withdrawn. */
  closed(): void;
}

/** What the app-event stream sees of the broker. */
export interface RenderProviderPort {
  /** A paired device opened a socket; `send` writes an event to that socket alone. */
  attach(deviceId: string, send: (event: RenderPreviewEvent) => boolean): RenderProviderLink;
}

export interface RenderPreviewClock {
  now(): number;
  setTimeout(fn: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

const systemClock: RenderPreviewClock = {
  now: () => Date.now(),
  setTimeout: (fn, ms) => {
    const timer = setTimeout(fn, ms);
    timer.unref?.();
    return timer;
  },
  clearTimeout: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
};

export interface RenderPreviewDeps {
  dataDir: string;
  /** The server's paired-device records: names, and which are revoked. */
  devices: () => ReadonlyArray<Pick<DeviceRecord, "id" | "name" | "revokedAt">>;
  clock?: RenderPreviewClock;
}

/** A create the route has read and whose caller it has resolved. */
export interface RenderRequestInput {
  caller: RenderCaller;
  subject: RenderDocumentSubject;
  window: number;
  prefer?: RenderIdiom;
  device?: string;
  pages: number;
  drawMs: number;
  document: RenderRequestView["document"];
}

/** A refusal with its HTTP status; the route answers it as is. */
export class RenderPreviewRefusal extends HttpStatusError {}

interface ProviderSocket {
  deviceId: string;
  send: (event: RenderPreviewEvent) => boolean;
  /** The socket's last readable `render_provider` frame. */
  declared?: RenderProviderFrame;
  frameAt: number;
  /** When it last said `active`. */
  activeAt: number;
}

interface RequestRecord {
  id: string;
  revision: number;
  state: RenderRequestState;
  createdAt: number;
  input: RenderRequestInput;
  /** Devices asked or passed over, and why each did not draw. */
  tried: Map<string, string>;
  /** The device it is queued on or held by. */
  socket?: ProviderSocket;
  device?: { id: string; name: string; idiom: RenderIdiom };
  queuedAt: number;
  expiresAt?: number;
  fetched: boolean;
  promptShown: boolean;
  approval: RenderApproval | null;
  reason?: string;
  skipped: RenderRequestView["skipped"];
  report: RenderDeviceReport | null;
  /** Uploaded pages: number → bytes. */
  pages: Map<number, number>;
  pageBytes: number;
  keptUntil?: number;
  /** The state's clock, then the retention clock. */
  timer?: unknown;
  waiters: Set<() => void>;
}

export class RenderPreviewBroker implements RenderProviderPort {
  private readonly clock: RenderPreviewClock;
  private readonly store: string;
  private readonly sockets = new Set<ProviderSocket>();
  private readonly requests = new Map<string, RequestRecord>();
  private creates: number[] = [];

  constructor(private readonly deps: RenderPreviewDeps) {
    this.clock = deps.clock ?? systemClock;
    this.store = join(deps.dataDir, STORE_FOLDER);
  }

  /** Delete what an earlier run left. Call once this process owns the data folder. */
  removeLeftovers(): void {
    rmSync(this.store, { recursive: true, force: true });
  }

  /** Stop every clock and answer every waiting read; nothing is deleted. */
  dispose(): void {
    for (const record of this.requests.values()) {
      this.clearTimer(record);
      this.notify(record);
    }
    this.requests.clear();
  }

  attach(deviceId: string, send: (event: RenderPreviewEvent) => boolean): RenderProviderLink {
    const socket: ProviderSocket = { deviceId, send, frameAt: 0, activeAt: 0 };
    this.sockets.add(socket);
    return {
      frame: (record) => this.declare(socket, record),
      closed: () => this.socketClosed(socket),
    };
  }

  // ─── The owner ───

  create(input: RenderRequestInput): RenderRequestView {
    const now = this.clock.now();
    this.creates = this.creates.filter((at) => at > now - 60_000);
    if (this.creates.length >= MAX_RENDER_CREATES_PER_MINUTE) {
      throw new RenderPreviewRefusal(
        429,
        `Too many render requests: at most ${MAX_RENDER_CREATES_PER_MINUTE} a minute.`,
      );
    }
    this.creates.push(now);
    if (this.liveRecords().length >= MAX_LIVE_RENDER_REQUESTS) {
      throw new RenderPreviewRefusal(
        429,
        `${MAX_LIVE_RENDER_REQUESTS} render requests are already open on this server; wait for one to finish.`,
      );
    }
    const record: RequestRecord = {
      id: `rr_${generateId(12)}`,
      revision: 0,
      state: "queued",
      createdAt: now,
      input,
      tried: new Map(),
      queuedAt: now,
      fetched: false,
      promptShown: false,
      approval: null,
      skipped: [],
      report: null,
      pages: new Map(),
      pageBytes: 0,
      waiters: new Set(),
    };
    this.requests.set(record.id, record);
    log.info("render_preview.created", {
      requestId: record.id,
      ...callerFields(input.caller),
      wanted: input.device,
    });
    this.route(record);
    return this.view(record);
  }

  /** The owner's view, or a refusal for a request this server does not hold. */
  ownerView(id: string): RenderRequestView {
    return this.view(this.record(id));
  }

  /**
   * Resolves when the request moves past `revision` or ends, or after `ms`, or when `signal`
   * aborts (the reader went away). Resolves at once when it already has.
   */
  waitForChange(id: string, revision: number, ms: number, signal?: AbortSignal): Promise<void> {
    const record = this.requests.get(id);
    if (!record || record.revision !== revision || FINAL_STATES.has(record.state) || ms <= 0) {
      return Promise.resolve();
    }
    return new Promise((resolve) => {
      const done = (): void => {
        record.waiters.delete(done);
        this.clock.clearTimeout(timer);
        signal?.removeEventListener("abort", done);
        resolve();
      };
      const timer = this.clock.setTimeout(done, ms);
      record.waiters.add(done);
      signal?.addEventListener("abort", done);
    });
  }

  cancel(id: string): RenderRequestView {
    const record = this.record(id);
    if (!FINAL_STATES.has(record.state)) {
      this.finish(record, "cancelled", { reason: "Cancelled.", settle: "cancelled" });
    }
    return this.view(record);
  }

  /** A drawn page's PNG, once the request is done. */
  async readPage(id: string, n: number): Promise<Buffer> {
    const record = this.record(id);
    if (record.state !== "done" || !record.report?.pages.some((page) => page.n === n)) {
      throw new RenderPreviewRefusal(404, `Request ${id} has no page ${n}.`);
    }
    return readFile(this.pagePath(record.id, n));
  }

  // ─── The chosen device ───

  /** The request as the chosen device reads it; the read stops the fetch clock. */
  deviceRead(id: string, deviceId: string): RenderDeviceRequest {
    const record = this.chosen(id, deviceId);
    if (!HELD_STATES.has(record.state)) {
      throw new RenderPreviewRefusal(409, `The request is ${record.state}.`);
    }
    if (record.state === "sent" && !record.fetched) {
      record.fetched = true;
      // Fetched: it has as long again to say whether it prompts, draws or refuses.
      this.arm(record, RENDER_FETCH_MS, () => this.silent(record));
    }
    const { input } = record;
    return {
      v: 1,
      id: record.id,
      expiresAt: record.expiresAt ?? 0,
      caller: input.caller,
      subject: input.subject,
      page: {
        window: input.window,
        scale: PAGE_SCALE,
        pageHeight: PAGE_HEIGHT,
        maxPages: input.pages,
      },
    };
  }

  /** `POST /render/requests/{id}/state` from the chosen device. */
  post(id: string, deviceId: string, post: RenderStatePost): RenderRequestState {
    const record = this.chosen(id, deviceId);
    const name = record.device?.name ?? deviceId;
    const allowed: Record<RenderStatePost["state"], readonly RenderRequestState[]> = {
      awaiting_approval: ["sent"],
      drawing: ["sent", "awaiting_approval"],
      done: ["drawing"],
      denied: ["sent", "awaiting_approval"],
      refused: ["sent", "awaiting_approval", "drawing"],
      failed: ["sent", "awaiting_approval", "drawing"],
    };
    if (!allowed[post.state].includes(record.state)) {
      throw new RenderPreviewRefusal(409, `The request is ${record.state}.`);
    }
    switch (post.state) {
      case "awaiting_approval":
        record.state = "awaiting_approval";
        record.promptShown = true;
        record.approval = { state: "waiting", device: name };
        this.arm(record, Math.max(0, (record.expiresAt ?? 0) - this.clock.now()), () => {
          record.approval = { state: "expired", device: name };
          this.finish(record, "expired", {
            reason: `The approval on "${name}" lapsed after ${RENDER_APPROVAL_MS / 1000} s.`,
            settle: "expired",
          });
        });
        this.bump(record);
        break;
      case "drawing": {
        record.approval = {
          state: record.state === "awaiting_approval" ? "granted" : "remembered",
          device: name,
          ...(post.scope !== undefined ? { scope: post.scope } : {}),
        };
        record.state = "drawing";
        const drawMs = record.input.drawMs;
        this.arm(record, drawMs, () =>
          this.finish(record, "failed", {
            reason: `"${name}" took longer than ${drawMs / 1000} s to draw it.`,
            settle: "failed",
          }),
        );
        this.bump(record);
        break;
      }
      case "done": {
        const { report } = post;
        if (report.pages.length > record.input.pages) {
          throw new RenderPreviewRefusal(
            400,
            `At most ${record.input.pages} pages were asked for.`,
          );
        }
        const missing = report.pages.find((page) => !record.pages.has(page.n));
        if (missing) {
          throw new RenderPreviewRefusal(400, `Page ${missing.n} was not uploaded.`);
        }
        record.report = report;
        this.finish(record, "done", {});
        break;
      }
      case "denied":
        record.approval = { state: "denied", device: name };
        this.finish(record, "denied", { reason: `Denied on "${name}".` });
        break;
      case "refused": {
        const words = REFUSAL_WORDS[post.reason] ?? `refused (${post.reason})`;
        // A person saw a prompt: no other device is asked.
        if (record.promptShown) {
          this.finish(record, "failed", {
            reason: `"${name}" stopped after its prompt: ${words}.`,
          });
        } else {
          this.passOver(record, words);
        }
        break;
      }
      case "failed":
        this.finish(record, "failed", { reason: `"${name}" could not draw it: ${post.message}` });
        break;
    }
    return record.state;
  }

  /** `PUT /render/requests/{id}/pages/{n}` from the chosen device, while it draws. */
  async putPage(id: string, deviceId: string, n: number, data: Buffer): Promise<void> {
    const record = this.chosen(id, deviceId);
    if (record.state !== "drawing") {
      throw new RenderPreviewRefusal(409, `The request is ${record.state}.`);
    }
    if (!Number.isInteger(n) || n < 1 || n > record.input.pages) {
      throw new RenderPreviewRefusal(400, `A page is 1 to ${record.input.pages}.`);
    }
    if (data.byteLength > MAX_RENDER_PAGE_BYTES) {
      throw new RenderPreviewRefusal(413, "A page is at most 4 MB.");
    }
    if (!data.subarray(0, PNG_SIGNATURE.length).equals(PNG_SIGNATURE)) {
      throw new RenderPreviewRefusal(400, "A page is a PNG.");
    }
    const previous = record.pages.get(n) ?? 0;
    if (record.pageBytes - previous + data.byteLength > MAX_RENDER_REQUEST_BYTES) {
      throw new RenderPreviewRefusal(413, "A request's pages are at most 16 MB.");
    }
    // Counted before the write, so two uploads at once cannot both fit.
    record.pageBytes += data.byteLength - previous;
    record.pages.set(n, data.byteLength);
    // Written under a name of its own and moved into place only if this device still holds the
    // request: a device passed over mid-upload must not overwrite the next device's page.
    const folder = join(this.store, record.id);
    const temp = join(folder, `.page-${n}-${generateId(8)}.tmp`);
    const holds = (): boolean => record.device?.id === deviceId && record.state === "drawing";
    try {
      await mkdir(folder, { recursive: true, mode: 0o700 });
      await writeFile(temp, data, { mode: 0o600 });
    } catch (error) {
      // Passed over meanwhile, its count was cleared with the rest.
      if (holds()) {
        record.pageBytes -= data.byteLength - previous;
        if (previous > 0) record.pages.set(n, previous);
        else record.pages.delete(n);
      }
      await rm(temp, { force: true });
      throw error;
    }
    if (!holds()) {
      await rm(temp, { force: true });
      throw new RenderPreviewRefusal(409, `The request is ${record.state}.`);
    }
    // Synchronous: nothing runs between the check and the move.
    renameSync(temp, this.pagePath(record.id, n));
  }

  // ─── Providers ───

  private declare(socket: ProviderSocket, record: Record<string, unknown>): void {
    // An unreadable frame withdraws the provider: the server cannot vouch for an older one.
    socket.declared = parseProviderFrame(record);
    socket.frameAt = this.clock.now();
    if (socket.declared?.phase === "active") socket.activeAt = socket.frameAt;
  }

  private socketClosed(socket: ProviderSocket): void {
    this.sockets.delete(socket);
    const held = this.liveRecords().filter((record) => record.socket === socket);
    for (const record of held) {
      // Handling one request can route another: a request queued here may already be on
      // another device, or over.
      if (record.socket !== socket || FINAL_STATES.has(record.state)) continue;
      if (record.state === "queued") {
        this.passOver(record, "disconnected");
      } else if (record.promptShown) {
        this.finish(record, "failed", {
          reason: `"${record.device?.name ?? socket.deviceId}" left before it finished.`,
        });
      } else {
        this.passOver(record, "disconnected before it answered");
      }
    }
  }

  // ─── Routing ───

  /** Send the request to the best device left, queue it behind that device, or end it. */
  private route(record: RequestRecord): void {
    for (;;) {
      const socket = this.nextCandidate(record);
      if (!socket) {
        record.skipped = this.skippedDevices(record);
        this.finish(record, "no_renderer", { reason: this.noRendererReason(record) });
        return;
      }
      if (!this.busy(socket.deviceId, record)) {
        this.send(record, socket);
        return;
      }
      if (this.queuedOn(socket.deviceId, record) < MAX_RENDER_QUEUED_PER_DEVICE) {
        record.state = "queued";
        record.socket = socket;
        record.device = this.deviceInfo(socket);
        record.queuedAt = this.clock.now();
        this.bump(record);
        return;
      }
      record.tried.set(socket.deviceId, "busy: its queue is full");
    }
  }

  private send(record: RequestRecord, socket: ProviderSocket): void {
    const now = this.clock.now();
    record.state = "sent";
    record.socket = socket;
    record.device = this.deviceInfo(socket);
    record.expiresAt = now + RENDER_APPROVAL_MS;
    record.fetched = false;
    record.promptShown = false;
    record.approval = null;
    this.arm(record, RENDER_FETCH_MS, () => this.silent(record));
    this.bump(record);
    const delivered = socket.send({
      type: "render_requested",
      emittedAt: now,
      requestId: record.id,
      expiresAt: record.expiresAt,
    });
    if (!delivered) this.passOver(record, "disconnected before it answered");
  }

  /** The device said nothing in time: it hears the request is over, and the next one is asked. */
  private silent(record: RequestRecord): void {
    if (record.state !== "sent" || !record.socket) return;
    this.settle(record, "expired");
    this.passOver(record, `did not answer within ${RENDER_FETCH_MS / 1000} s`);
  }

  /** The device did not draw and no prompt was shown: ask the next one, and free this one. */
  private passOver(record: RequestRecord, reason: string): void {
    const socket = record.socket;
    if (!socket) return;
    const held = HELD_STATES.has(record.state);
    this.clearTimer(record);
    record.tried.set(socket.deviceId, reason);
    record.socket = undefined;
    record.device = undefined;
    record.expiresAt = undefined;
    record.approval = null;
    // Pages it uploaded before it left are not the next device's: each must upload its own.
    record.pages.clear();
    record.pageBytes = 0;
    record.state = "queued";
    this.route(record);
    if (held) this.release(socket.deviceId);
  }

  /** The device is free: its oldest queued request is routed again (to it, or to a better one). */
  private release(deviceId: string): void {
    if (this.busy(deviceId)) return;
    const next = this.liveRecords()
      .filter((record) => record.state === "queued" && record.socket?.deviceId === deviceId)
      .sort((a, b) => a.queuedAt - b.queuedAt)[0];
    if (next) this.route(next);
  }

  private nextCandidate(record: RequestRecord): ProviderSocket | undefined {
    const prefer = record.input.prefer;
    // Mac first only when the width asks for one; otherwise an active phone or pad, the asked
    // idiom first, newest active frame first, then the Mac in any phase.
    const tier = (idiom: RenderIdiom | undefined): number =>
      prefer === "mac" ? (idiom === "mac" ? 0 : 1) : idiom === "mac" ? 2 : idiom === prefer ? 0 : 1;
    const newest = (socket: ProviderSocket): number =>
      socket.declared?.idiom === "mac" ? socket.frameAt : socket.activeAt;
    return [...this.declaredSockets().values()]
      .filter(
        (socket) =>
          !record.tried.has(socket.deviceId) &&
          this.wants(record, socket) &&
          ineligibleReason(socket) === undefined,
      )
      .sort(
        (a, b) => tier(a.declared?.idiom) - tier(b.declared?.idiom) || newest(b) - newest(a),
      )[0];
  }

  /** Each paired device's socket with the newest readable frame. */
  private declaredSockets(): Map<string, ProviderSocket> {
    const paired = new Set(this.pairedDevices().map((device) => device.id));
    const best = new Map<string, ProviderSocket>();
    for (const socket of this.sockets) {
      if (!socket.declared || !paired.has(socket.deviceId)) continue;
      const held = best.get(socket.deviceId);
      if (!held || socket.frameAt >= held.frameAt) best.set(socket.deviceId, socket);
    }
    return best;
  }

  /** Whether `--device` (a name, an id, or an idiom) takes this device. */
  private wants(
    record: RequestRecord,
    socket: Pick<ProviderSocket, "deviceId" | "declared">,
  ): boolean {
    const wanted = record.input.device;
    if (wanted === undefined) return true;
    if (socket.deviceId === wanted) return true;
    if (this.deviceName(socket.deviceId).toLowerCase() === wanted.toLowerCase()) return true;
    const idiom = WANTED_IDIOMS[wanted.toLowerCase()];
    return idiom !== undefined && socket.declared?.idiom === idiom;
  }

  private busy(deviceId: string, except?: RequestRecord): boolean {
    return this.liveRecords().some(
      (record) =>
        record !== except && HELD_STATES.has(record.state) && record.socket?.deviceId === deviceId,
    );
  }

  private queuedOn(deviceId: string, except: RequestRecord): number {
    return this.liveRecords().filter(
      (record) =>
        record !== except && record.state === "queued" && record.socket?.deviceId === deviceId,
    ).length;
  }

  // ─── Why no device drew it ───

  /** Every device `--device` takes, and why it did not draw. */
  private skippedDevices(record: RequestRecord): RenderRequestView["skipped"] {
    const declared = this.declaredSockets();
    const rows: RenderRequestView["skipped"] = [];
    for (const device of this.pairedDevices()) {
      const socket =
        declared.get(device.id) ?? [...this.sockets].find((s) => s.deviceId === device.id);
      if (!this.wants(record, { deviceId: device.id, declared: socket?.declared })) continue;
      const reason =
        record.tried.get(device.id) ??
        (socket ? (ineligibleReason(socket) ?? "not asked") : "not connected");
      rows.push({ device: device.name, reason });
    }
    return rows;
  }

  private noRendererReason(record: RequestRecord): string {
    const wanted = record.input.device;
    if (record.skipped.length === 0) {
      if (wanted === undefined) {
        return "No Oppi app is connected that can draw (no device is paired with this server).";
      }
      const idiom = WANTED_IDIOMS[wanted.toLowerCase()];
      return idiom
        ? `No Oppi app on ${IDIOM_WORDS[idiom]} is connected that can draw.`
        : `No paired device is named "${wanted}".`;
    }
    const lead =
      record.tried.size > 0
        ? "No Oppi app could draw it"
        : "No Oppi app is connected that can draw";
    return `${lead} (${record.skipped.map((row) => `${row.device}: ${row.reason}`).join("; ")}).`;
  }

  // ─── State ───

  private finish(
    record: RequestRecord,
    state: RenderRequestState,
    end: { reason?: string; settle?: RenderSettledOutcome },
  ): void {
    const socket = record.socket;
    const held = HELD_STATES.has(record.state);
    if (end.settle && held) this.settle(record, end.settle);
    this.clearTimer(record);
    record.state = state;
    record.reason = end.reason;
    record.expiresAt = undefined;
    record.keptUntil = this.clock.now() + RENDER_KEEP_MS;
    record.timer = this.clock.setTimeout(() => void this.forget(record), RENDER_KEEP_MS);
    log.info("render_preview.settled", {
      requestId: record.id,
      ...callerFields(record.input.caller),
      // As `auth.device_enrolled` logs one: the id is redacted, the name is not.
      device: record.device?.id,
      name: record.device?.name,
      outcome: state,
      reason: end.reason,
      pages: record.report?.pages.length,
    });
    this.bump(record);
    if (held && socket) this.release(socket.deviceId);
  }

  /** Tell the holding device the server ended or moved its request. */
  private settle(record: RequestRecord, outcome: RenderSettledOutcome): void {
    record.socket?.send({
      type: "render_settled",
      emittedAt: this.clock.now(),
      requestId: record.id,
      outcome,
    });
  }

  private async forget(record: RequestRecord): Promise<void> {
    record.timer = undefined;
    this.requests.delete(record.id);
    try {
      await rm(join(this.store, record.id), { recursive: true, force: true });
    } catch (error) {
      log.warn("render_preview.cleanup_failed", {
        requestId: record.id,
        error: safeErrorMessage(error),
      });
    }
  }

  private arm(record: RequestRecord, ms: number, fire: () => void): void {
    this.clearTimer(record);
    record.timer = this.clock.setTimeout(() => {
      record.timer = undefined;
      fire();
    }, ms);
  }

  private clearTimer(record: RequestRecord): void {
    if (record.timer !== undefined) this.clock.clearTimeout(record.timer);
    record.timer = undefined;
  }

  private bump(record: RequestRecord): void {
    record.revision += 1;
    this.notify(record);
  }

  private notify(record: RequestRecord): void {
    for (const waiter of [...record.waiters]) waiter();
  }

  private record(id: string): RequestRecord {
    const record = this.requests.get(id);
    if (!record) {
      throw new RenderPreviewRefusal(
        404,
        `No render request ${id}; results are kept ${RENDER_KEEP_MS / 60_000} minutes.`,
      );
    }
    return record;
  }

  /** The request, if `deviceId` is the device it was sent to; any other device gets 404. */
  private chosen(id: string, deviceId: string): RequestRecord {
    const record = this.requests.get(id);
    if (!record || record.device?.id !== deviceId || record.state === "queued") {
      throw new RenderPreviewRefusal(404, `No render request ${id}.`);
    }
    return record;
  }

  private liveRecords(): RequestRecord[] {
    return [...this.requests.values()].filter((record) => !FINAL_STATES.has(record.state));
  }

  private pairedDevices(): ReadonlyArray<Pick<DeviceRecord, "id" | "name">> {
    return this.deps.devices().filter((device) => device.revokedAt === undefined);
  }

  private deviceName(deviceId: string): string {
    return this.pairedDevices().find((device) => device.id === deviceId)?.name ?? deviceId;
  }

  private deviceInfo(socket: ProviderSocket): NonNullable<RequestRecord["device"]> {
    return {
      id: socket.deviceId,
      name: this.deviceName(socket.deviceId),
      idiom: socket.declared?.idiom ?? "phone",
    };
  }

  private pagePath(id: string, n: number): string {
    return join(this.store, id, `page-${n}.png`);
  }

  private view(record: RequestRecord): RenderRequestView {
    return {
      v: 1,
      id: record.id,
      revision: record.revision,
      state: record.state,
      createdAt: record.createdAt,
      ...(record.expiresAt !== undefined ? { expiresAt: record.expiresAt } : {}),
      ...(record.device ? { device: record.device } : {}),
      caller: record.input.caller,
      approval: record.approval,
      ...(record.reason !== undefined ? { reason: record.reason } : {}),
      skipped: record.skipped,
      report: record.report,
      pages: (record.report?.pages ?? []).map((page) => ({
        n: page.n,
        bytes: record.pages.get(page.n) ?? 0,
      })),
      ...(record.keptUntil !== undefined ? { keptUntil: record.keptUntil } : {}),
      document: record.input.document,
    };
  }
}

/** Why a declared socket cannot be asked now; undefined when it can. */
function ineligibleReason(socket: Pick<ProviderSocket, "declared">): string | undefined {
  const frame = socket.declared;
  if (!frame) return "its app does not draw previews";
  if (!frame.available) return "previews are switched off";
  if (frame.locked) return "App Lock is on";
  // An iOS app that is not active can neither prompt nor safely draw; the Mac app draws hidden.
  if (frame.idiom !== "mac" && frame.phase !== "active") {
    return frame.phase === "background" ? "in the background" : "not in the foreground";
  }
  return undefined;
}

function callerFields(caller: RenderCaller): Record<string, unknown> {
  return caller.kind === "session"
    ? { caller: "session", sessionId: caller.sessionId, agentId: caller.agentId }
    : { caller: "cli" };
}

const PHASES = new Set(["active", "inactive", "background"]);
const IDIOMS = new Set(["phone", "pad", "mac"]);

/** A `render_provider` frame, or undefined when it is not one this server reads. */
export function parseProviderFrame(
  record: Record<string, unknown>,
): RenderProviderFrame | undefined {
  const { v, available, phase, locked, idiom, window, build } = record;
  if (
    record.type !== "render_provider" ||
    v !== 1 ||
    typeof available !== "boolean" ||
    typeof locked !== "boolean" ||
    typeof phase !== "string" ||
    !PHASES.has(phase) ||
    typeof idiom !== "string" ||
    !IDIOMS.has(idiom) ||
    !Array.isArray(window) ||
    window.length !== 2 ||
    !window.every((side) => typeof side === "number" && Number.isFinite(side) && side > 0) ||
    typeof build !== "string" ||
    build.length > 64
  ) {
    return undefined;
  }
  return {
    type: "render_provider",
    v: 1,
    available,
    phase: phase as RenderProviderFrame["phase"],
    locked,
    idiom: idiom as RenderIdiom,
    window: [window[0] as number, window[1] as number],
    build,
  };
}

/** A device's state post, or the reason it is not one. */
export function parseStatePost(value: unknown): RenderStatePost | string {
  if (!isRecord(value)) return "The body is a JSON object.";
  switch (value.state) {
    case "awaiting_approval":
      return { state: "awaiting_approval" };
    case "drawing": {
      const scope = value.scope;
      if (scope === undefined) return { state: "drawing" };
      if (typeof scope !== "string" || !/^[a-z_]{1,40}$/.test(scope)) {
        return "scope is a short word.";
      }
      return { state: "drawing", scope };
    }
    case "done": {
      const report = parseDeviceReport(value.report);
      return report ?? "report is a device report (v 1, renderer, pages, blocks).";
    }
    case "denied":
      return { state: "denied" };
    case "refused": {
      const reason = value.reason;
      if (typeof reason !== "string" || !/^[a-z_]{1,40}$/.test(reason)) {
        return "reason is a refusal such as not_active.";
      }
      return { state: "refused", reason };
    }
    case "failed": {
      const message = value.message;
      if (typeof message !== "string" || message.trim() === "") return "message is required.";
      return { state: "failed", message: message.trim().slice(0, 500) };
    }
    default:
      return "state is awaiting_approval, drawing, done, denied, refused or failed.";
  }
}

function parseDeviceReport(value: unknown): RenderStatePost | undefined {
  if (!isRecord(value) || value.v !== 1 || !isRecord(value.renderer)) return undefined;
  const { pages, blocks } = value;
  if (!Array.isArray(pages) || !Array.isArray(blocks) || !blocks.every(isRecord)) return undefined;
  const pagesRead = pages.every(
    (page) =>
      isRecord(page) &&
      Number.isInteger(page.n) &&
      typeof page.width === "number" &&
      typeof page.height === "number",
  );
  if (!pagesRead) return undefined;
  // The CLI reads the rest as the contract's `deviceReport`; the server only keeps it.
  return { state: "done", report: value as unknown as RenderDeviceReport };
}
