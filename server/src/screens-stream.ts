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
 * A watch ends `gone` when its view, its workspace, its session or its page goes (a plugin
 * unloaded, a page that says `gone`), `off` when the view's feature switch or its plugin's
 * extension is off, or the extension does not allow the session's runtime (at `watch`, or when
 * `featuresChanged` finds it off), and `unsupported` for a vocabulary version or scope the view
 * does not serve. An `ended` for a session that does not exist, a Classic one (chat views need a
 * durable session; its index answers, empty), or an extension that is off, says so in its
 * `message`. A `session:<id>` scope names a chat (`ViewSessions`): any session the session routes
 * admit, which every caller who may open the stream may see.
 *
 * `act` runs on the watched object and answers its own `result`; it is never retried. An `act`
 * sent right after its `watch` waits for the page to open, and one already running finishes even
 * if the page is unwatched meanwhile: it is the person's own change.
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
import { isRecord } from "./shared/json-shape.js";
import { createLogger } from "./logger.js";
import { safeErrorMessage } from "./log-utils.js";
import { screenPageIdProblem, screenPageToSend, SCREENS_VERSION } from "./shared/plugin-screens.js";
import {
  CHAT_INDEX_ID,
  sessionSelectsNamedView,
  viewEnabled,
  viewOn,
  viewScope,
  viewSession,
  type HostedView,
  type ViewHost,
  type ViewReference,
} from "./plugin-views.js";
import type { PluginRuntime } from "./plugin-runtimes.js";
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
  ScreenOrder,
  ScreensClientMessage,
  ScreensServerMessage,
  ScreenValue,
} from "./types.js";

const log = createLogger({ base: { component: "screens_stream" } });

/** Larger than any frame the app sends: a form's draft is a few kilobytes. */
const MAX_CLIENT_FRAME_BYTES = 128 * 1024;
/** An open page is one, and so is each part of a long list the person asked for (`ScreenSection.more`). */
const MAX_WATCHES_PER_SOCKET = 64;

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
  /** Why the view is not offered now (`off`), or undefined while it is; set with `view`. */
  off?: () => string | undefined;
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

  /**
   * A feature or extension switch changed: every watch of an entry no longer offered ends `off`.
   */
  featuresChanged(): void {
    for (const socket of this.sockets) socket.endOff();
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

  endOff(): void {
    for (const [id, watching] of [...this.watches]) {
      const off = watching.off?.();
      if (off === undefined) continue;
      this.end(id);
      this.send({ type: "ended", watch: id, reason: "off", ...(off ? { message: off } : {}) });
    }
  }

  /**
   * Why `view` is not offered now: its feature switch is off (no words: the app names the
   * switch), or its plugin's extension is off or does not allow the chat's `runtime`. Undefined
   * while it is offered.
   */
  private offWords(
    host: ViewHost,
    view: HostedView,
    runtime: PluginRuntime | undefined,
    namedSelected = true,
  ): string | undefined {
    if (!viewOn(view.view, this.options.features())) return "";
    if (
      viewEnabled(
        view,
        (name) => host.extensionEnabled(name),
        runtime,
        () => namedSelected,
      )
    )
      return undefined;
    const extension = view.extension ?? view.plugin;
    if (!viewEnabled(view, (name) => host.extensionEnabled(name)))
      return `${extension} is turned off on this server: \`oppi extensions enable ${extension}\` turns it on.`;
    if (runtime !== undefined && !view.runtimes.includes(runtime))
      return `${extension} does not run in ${runtime} sessions.`;
    return `${extension} is not enabled for this session.`;
  }

  private async watch(message: Extract<ScreensClientMessage, { type: "watch" }>): Promise<void> {
    const { watch: id, entry: entryId, scope, page } = message;
    log.info("screens.watch", { connId: this.connId, watch: id, entry: entryId, scope, page });
    this.end(id);
    const ended = (reason: ScreenEndReason, words?: string): void =>
      this.send({ type: "ended", watch: id, reason, ...(words ? { message: words } : {}) });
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
    const scoped = viewScope(view.view, scope);
    if (!scoped) {
      this.end(id);
      return ended("unsupported");
    }
    if (scoped.scope === "workspace" && !this.options.workspaceExists(scoped.workspaceId)) {
      this.end(id);
      return ended("gone");
    }
    let runtime: PluginRuntime | undefined;
    let namedSelected = true;
    const context = withAbortSignal(watching.abort.signal, BACKGROUND_CONTEXT);
    if (scoped.scope === "session") {
      const session = viewSession(scoped.sessionId);
      if (!session) {
        this.end(id);
        return ended("gone", `No session ${scoped.sessionId} on this server.`);
      }
      // A Classic chat has no chat views; its index answers, empty.
      if (!session.target && entryId !== CHAT_INDEX_ID) {
        this.end(id);
        return ended("gone", "Chat views need a durable session.");
      }
      runtime = session.runtime;
      if (entryId !== CHAT_INDEX_ID && view.selection === "named") {
        namedSelected = await sessionSelectsNamedView(view, session, context);
        if (!current()) return;
      }
    }
    const viewHost = host;
    const off = (): string | undefined => this.offWords(viewHost, view, runtime, namedSelected);
    const offNow = off();
    if (offNow !== undefined) {
      this.end(id);
      return ended("off", offNow);
    }
    watching.view = view;
    watching.off = off;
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
          ...(message.section !== undefined ? { section: message.section } : {}),
          ...(message.values ? { values: message.values } : {}),
          ...(message.order ? { order: message.order } : {}),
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
/** Edit's order: no more sections than a page holds rows, no more ids than a section does. */
const MAX_ORDER_SECTIONS = 64;
const MAX_ORDER_ITEMS = 200;

function parseOrder(value: unknown): ScreenOrder[] | undefined {
  if (!Array.isArray(value) || value.length > MAX_ORDER_SECTIONS) return undefined;
  const order: ScreenOrder[] = [];
  for (const entry of value) {
    if (
      !isRecord(entry) ||
      typeof entry.section !== "string" ||
      !Array.isArray(entry.items) ||
      entry.items.length > MAX_ORDER_ITEMS ||
      !entry.items.every((item) => typeof item === "string")
    )
      return undefined;
    order.push({ section: entry.section, items: entry.items as string[] });
  }
  return order;
}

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
      const section = text("section");
      const order = value.order === undefined ? undefined : parseOrder(value.order);
      if (value.order !== undefined && !order) return undefined;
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
        ...(section ? { section } : {}),
        ...(values ? { values } : {}),
        ...(order ? { order } : {}),
      };
    }
    default:
      return undefined;
  }
}
