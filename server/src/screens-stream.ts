/**
 * `WS /screens/stream`: plugin views for the app (`types/screens.ts`). One socket per app while
 * a plugin page is visible, multiplexed by watch id. A `watch` holds the view's object for
 * `{ scope, page }` (`plugin-views.ts`) and follows its page document: the first value whole, then each change as
 * Chord delta ops against the last value sent (`diffRevisions`, as the conversation stream does).
 * Every value is checked, given the text floors newer row kinds send, and budgeted as sent first
 * (`screenPageToSend`); a value that fails is reported
 * (`failed`) and the app keeps the last one. No sequence numbers and no replay: a reconnecting
 * app watches again and gets the current value.
 *
 * A watch ends `gone` when its view, its workspace or its page goes (a plugin unloaded, a page
 * that says `gone`), `off` when the view's feature switch is off (at `watch`, or when
 * `featuresChanged` turns it off), and `unsupported` for a vocabulary version or scope the view
 * does not serve. `act` runs on the watched object and answers its own `result`; it is never
 * retried. An `act` sent right after its `watch` waits for the page to open, and one already
 * running finishes even if the page is unwatched meanwhile: it is the person's own change.
 *
 * The server pings each socket (`startServerPing`), so one the network dropped without a close
 * ends here too. Connects, closes and watches are logged as metadata only: ids, entry, scope
 * and page, never a page or a form's values.
 */
import { BACKGROUND_CONTEXT, withAbortSignal } from "@earendil-works/chord/context";
import { diffRevisions } from "@earendil-works/chord/delta";
import type { JsonValue } from "@earendil-works/chord/json";
import type { WatchHandle } from "@earendil-works/chord/watch";
import type { WebSocket } from "ws";
import { isRecord } from "./json-shape.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { screenPageIdProblem, screenPageToSend, SCREENS_VERSION } from "./plugin-screens.js";
import {
  viewOn,
  viewTarget,
  type HostedView,
  type ViewHost,
  type ViewReference,
} from "./plugin-views.js";
import type { ServerFeatureSwitches } from "./server-features.js";
import { startServerPing } from "./stream.js";
import type { ServerTelemetry } from "./telemetry/server-telemetry.js";
import {
  answerAuthRenew,
  authRenewToken,
  MAX_AUTH_RENEW_FRAME_BYTES,
  type RenewStreamAccess,
} from "./stream-auth-renewal.js";
import type {
  ConversationDocOp,
  ScreenEndReason,
  ScreenNav,
  ScreensClientMessage,
  ScreensServerMessage,
  ScreenValue,
} from "./types.js";

const log = createLogger({ base: { component: "screens_stream" } });

/** Larger than any frame the app sends: a form's draft is a few kilobytes. */
const MAX_CLIENT_FRAME_BYTES = 128 * 1024;
const MAX_WATCHES_PER_SOCKET = 16;

interface ScreensStreamOptions {
  /** The plugins' views and their objects; loads the plugins on first use. */
  readonly views: () => Promise<ViewHost | undefined>;
  /** The server's feature switches now. */
  readonly features: () => Readonly<ServerFeatureSwitches>;
  /** Whether a workspace scope's workspace exists. */
  readonly workspaceExists: (id: string) => boolean;
  readonly renew?: RenewStreamAccess;
  readonly metrics?: ServerTelemetry;
  /** The keepalive ping's interval; tests shorten it. */
  readonly pingIntervalMs?: number;
}

const SCREENS_STREAM_PATH = "/screens/stream";
const PING_INTERVAL_MS = 30_000;

/** One watch, counted from its `watch` message on, before anything it waits for. */
interface Watching {
  readonly entry: string;
  /** The view, once the plugins have loaded and it was found. */
  view?: HostedView;
  readonly abort: AbortController;
  ref?: ViewReference;
  handle?: WatchHandle<JsonValue>;
  /** The last value sent, as sent; ops are computed against it. */
  last?: JsonValue;
  /** The screen object once open, or undefined once it never will be. */
  readonly ready: Promise<ViewReference | undefined>;
  readonly settle: (ref: ViewReference | undefined) => void;
  /** Acts still running: the screen object is released after the last one. */
  acts: number;
  ended: boolean;
}

export class ScreensStreamMux {
  private readonly sockets = new Set<ScreensSocket>();
  private connectionSeq = 0;

  constructor(private readonly options: ScreensStreamOptions) {}

  handleWebSocket(ws: WebSocket): void {
    this.connectionSeq += 1;
    const connId = `screens_stream_${this.connectionSeq}`;
    const connectedAt = Date.now();
    log.info("ws.screens_stream_connected", { connId, path: SCREENS_STREAM_PATH });
    const stopPing = startServerPing(
      ws,
      SCREENS_STREAM_PATH,
      this.options.pingIntervalMs ?? PING_INTERVAL_MS,
      this.options.metrics,
      connId,
    );
    const socket = new ScreensSocket(ws, this.options, connId);
    this.sockets.add(socket);
    ws.on("close", (code: number) => {
      stopPing();
      this.sockets.delete(socket);
      log.info("ws.screens_stream_closed", {
        connId,
        code,
        watches: socket.watchCount,
        durationMs: Date.now() - connectedAt,
      });
      socket.close();
    });
  }

  /** A feature switch changed: every watch of an entry whose feature is now off ends `off`. */
  featuresChanged(): void {
    const features = this.options.features();
    for (const socket of this.sockets) socket.endOff(features);
  }
}

class ScreensSocket {
  private readonly watches = new Map<string, Watching>();

  constructor(
    private readonly ws: WebSocket,
    private readonly options: ScreensStreamOptions,
    private readonly connId: string,
  ) {
    ws.on("message", (data, isBinary) => {
      if (isBinary) return;
      const text = data.toString();
      if (text.length > MAX_CLIENT_FRAME_BYTES) return;
      let parsed: unknown;
      try {
        parsed = JSON.parse(text);
      } catch {
        return;
      }
      if (!isRecord(parsed)) return;
      const token = text.length <= MAX_AUTH_RENEW_FRAME_BYTES ? authRenewToken(parsed) : undefined;
      if (token !== undefined) {
        answerAuthRenew(options.renew, ws, token, "screens", (message) => this.sendRaw(message));
        return;
      }
      const message = parseClientMessage(parsed);
      if (!message) return;
      if (message.type === "watch") void this.watch(message);
      else if (message.type === "unwatch") this.end(message.watch);
      else void this.act(message);
    });
  }

  get watchCount(): number {
    return this.watches.size;
  }

  close(): void {
    for (const id of [...this.watches.keys()]) this.end(id);
  }

  endOff(features: Readonly<ServerFeatureSwitches>): void {
    for (const [id, watching] of [...this.watches]) {
      if (!watching.view || viewOn(watching.view.view, features)) continue;
      this.end(id);
      this.send({ type: "ended", watch: id, reason: "off" });
    }
  }

  private async watch(message: Extract<ScreensClientMessage, { type: "watch" }>): Promise<void> {
    const { watch: id, entry: entryId, scope, page } = message;
    log.info("screens.watch", { connId: this.connId, watch: id, entry: entryId, scope, page });
    this.end(id);
    const ended = (reason: ScreenEndReason): void =>
      this.send({ type: "ended", watch: id, reason });
    if (message.v !== SCREENS_VERSION || screenPageIdProblem(page)) return ended("unsupported");
    if (this.watches.size >= MAX_WATCHES_PER_SOCKET)
      return this.send({ type: "failed", watch: id, message: "Too many open screens" });
    // Counted now, so the limit holds while the plugins load; an unwatch meanwhile replaces it.
    let settle: (ref: ViewReference | undefined) => void = () => undefined;
    const ready = new Promise<ViewReference | undefined>((resolve) => (settle = resolve));
    const watching: Watching = {
      entry: entryId,
      abort: new AbortController(),
      ready,
      settle,
      acts: 0,
      ended: false,
    };
    this.watches.set(id, watching);
    const current = (): boolean => this.watches.get(id) === watching;
    let host: ViewHost | undefined;
    try {
      host = await this.options.views();
    } catch (error) {
      log.warn("screens.unavailable", { error: safeErrorMessage(error) });
    }
    if (!current()) return;
    const view = host?.views().find((candidate) => candidate.view.id === entryId);
    if (!host || !view) {
      this.end(id);
      return ended("gone");
    }
    const target = viewTarget(view.view, scope);
    if (!target) {
      this.end(id);
      return ended("unsupported");
    }
    if (target.scope === "workspace" && !this.options.workspaceExists(target.workspaceId)) {
      this.end(id);
      return ended("gone");
    }
    if (!viewOn(view.view, this.options.features())) {
      this.end(id);
      return ended("off");
    }
    watching.view = view;
    const context = withAbortSignal(watching.abort.signal, BACKGROUND_CONTEXT);
    try {
      const ref = await host.open(view, { scope, page }, context);
      if (!current()) return ref.release();
      watching.ref = ref;
      watching.settle(ref);
      const handle = await ref.page.watch(context);
      if (!current()) {
        void handle.stop();
        return;
      }
      watching.handle = handle;
      this.deliver(id, watching, handle.value);
      handle.start(async (call) => {
        if (call.kind === "value") this.deliver(id, watching, call.value);
      });
      void handle.closed.then((end) => {
        if (this.watches.get(id) !== watching) return;
        this.end(id);
        if (end.kind === "ended" || end.kind === "failed") ended("gone");
      });
    } catch (error) {
      if (this.watches.get(id) !== watching) return;
      this.end(id);
      this.send({ type: "failed", watch: id, message: safeErrorMessage(error) });
    }
  }

  /** Check `value` and send it whole the first time, else what changed since the last one. */
  private deliver(id: string, watching: Watching, value: JsonValue): void {
    if (this.watches.get(id) !== watching) return;
    if (isRecord(value) && value.gone === true) {
      this.end(id);
      this.send({ type: "ended", watch: id, reason: "gone" });
      return;
    }
    const checked = screenPageToSend(value);
    if (checked.problem !== undefined) {
      const { problem } = checked;
      log.warn("screens.page_refused", { entry: watching.entry, problem });
      this.send({ type: "failed", watch: id, message: `The page was refused: ${problem}` });
      return;
    }
    const sent = checked.page as unknown as JsonValue;
    const last = watching.last;
    watching.last = sent;
    if (last === undefined) {
      this.send({ type: "value", watch: id, value: checked.page });
      return;
    }
    const ops = diffRevisions(last, sent) as ConversationDocOp[];
    if (ops.length > 0) this.send({ type: "ops", watch: id, ops });
  }

  private async act(message: Extract<ScreensClientMessage, { type: "act" }>): Promise<void> {
    const { call, watch: id } = message;
    const watching = this.watches.get(id);
    // A page still opening answers once it is open.
    const ref = watching && (watching.ref ?? (await watching.ready));
    if (!watching || !ref) {
      this.send({ type: "result", call, ok: false, message: "This page is not open." });
      return;
    }
    watching.acts += 1;
    try {
      // Not the watch's context: leaving the page does not cancel a change the person made.
      const answer = await ref.act(
        {
          action: message.action,
          ...(message.row !== undefined ? { row: message.row } : {}),
          ...(message.values ? { values: message.values } : {}),
        },
        BACKGROUND_CONTEXT,
      );
      const result = actResult(answer);
      this.send({ type: "result", call, ...result });
      // The app closes the page itself on `pop`: its watch ends here without a frame, so the page
      // drawn again (perhaps gone) reaches only other devices, and no `ended` closes it twice.
      if (result.nav?.kind === "pop" && this.watches.get(id) === watching) this.end(id);
    } catch (error) {
      this.send({ type: "result", call, ok: false, message: safeErrorMessage(error) });
    } finally {
      watching.acts -= 1;
      if (watching.ended && watching.acts === 0) ref.release();
    }
  }

  private end(id: string): void {
    const watching = this.watches.get(id);
    if (!watching) return;
    this.watches.delete(id);
    watching.ended = true;
    watching.abort.abort();
    watching.settle(undefined);
    void watching.handle?.stop();
    if (watching.acts === 0) watching.ref?.release();
  }

  private send(message: ScreensServerMessage): void {
    this.sendRaw(message);
  }

  private sendRaw(message: object): void {
    if (this.ws.readyState === this.ws.OPEN) this.ws.send(JSON.stringify(message));
  }
}

/** A plugin's `act` answer as the wire carries it; anything else is a failure without words. */
function actResult(answer: unknown): { ok: boolean; message?: string; nav?: ScreenNav } {
  if (!isRecord(answer) || typeof answer.ok !== "boolean") return { ok: false };
  const nav = answer.nav;
  const validNav =
    isRecord(nav) &&
    (nav.kind === "pop" ||
      ((nav.kind === "push" || nav.kind === "present") && typeof nav.page === "string"));
  return {
    ok: answer.ok,
    ...(typeof answer.message === "string" ? { message: answer.message } : {}),
    ...(validNav ? { nav: nav as ScreenNav } : {}),
  };
}

const MAX_VALUES = 64;

function parseClientMessage(value: Record<string, unknown>): ScreensClientMessage | undefined {
  const text = (key: string): string | undefined =>
    typeof value[key] === "string" && (value[key] as string).length > 0
      ? (value[key] as string)
      : undefined;
  const watch = text("watch");
  if (!watch) return undefined;
  switch (value.type) {
    case "watch": {
      const entry = text("entry");
      const scope = text("scope");
      const page = text("page");
      if (!entry || !scope || !page || typeof value.v !== "number") return undefined;
      return { type: "watch", watch, entry, scope, page, v: value.v };
    }
    case "unwatch":
      return { type: "unwatch", watch };
    case "act": {
      const call = text("call");
      const action = text("action");
      if (!call || !action) return undefined;
      const row = text("row");
      let values: ScreenValue[] | undefined;
      if (value.values !== undefined) {
        if (!Array.isArray(value.values) || value.values.length > MAX_VALUES) return undefined;
        values = [];
        for (const item of value.values) {
          if (
            !isRecord(item) ||
            typeof item.field !== "string" ||
            (typeof item.value !== "string" && typeof item.value !== "boolean")
          )
            return undefined;
          values.push({ field: item.field, value: item.value });
        }
      }
      return {
        type: "act",
        watch,
        call,
        action,
        ...(row ? { row } : {}),
        ...(values ? { values } : {}),
      };
    }
    default:
      return undefined;
  }
}
