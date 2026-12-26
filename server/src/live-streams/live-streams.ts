/**
 * Live streams (the `liveStreams` feature switch, off by default): local programs publish RTMP
 * to a loopback listener, and paired devices watch over `WS /media/v1/streams/{name}`.
 *
 * - The owner defines streams (`oppi stream add|list|remove`, local socket only); each has a
 *   name and a publish key (`store.ts`). The owner and paired devices pause and resume them
 *   (`oppi stream pause|resume`, Stop stream in the app): paused, the publish ends and the key
 *   publishes nothing until resumed, across restarts. Devices never see a key.
 * - The RTMP listener (`rtmp-ingest.ts`) binds 127.0.0.1 only while the switch is on and a
 *   stream is defined; off, every viewer ends (`ended: off`) and every publisher is dropped.
 * - The lane admits device principals only (`server.ts` refuses the owner token and answers 404
 *   while off or for an unknown stream, before the upgrade), never rides the session stream,
 *   takes `auth_renew` like the other device streams, and is pinged by the server. Revocation
 *   and token expiry close it with the device's other sockets.
 * - The relay (`relay.ts`) holds the configuration and the last keyframe group and drops a slow
 *   viewer to the next keyframe. A viewer picks its tracks with `subscribe` (video and no audio
 *   until it does), which this lane reads beside `auth_renew`.
 * - An extension publishes in process (`publish`, behind `oppiHost().liveStreams(env)`): an FLV
 *   byte stream into the relay under the stream's own key, which never leaves this class. A
 *   stream it adds is a plugin stream: held in memory, never in the store, and removed once it
 *   has been neither live nor watched (by a device or a reader) for `PLUGIN_STREAM_IDLE_MS`, so
 *   tools that name streams per run leave nothing behind. A stream `oppi stream add` made stays.
 * - A local program reads a stream as FLV (`read`, `GET /media/v1/streams/{name}/flv` on the
 *   owner's socket only); the owner's list counts these readers apart from `viewers`.
 * - A stream's watchers are its devices and readers together. `onWatchers` tells a listener the
 *   number, at once and at each change, by the stream's name, so a listener outlives a publish,
 *   a pause and the stream's removal (it hears 0) and hears the stream again once it is back:
 *   what `oppiHost().liveStreams(env).onWatchers` and `GET /media/v1/streams/{name}/watchers`
 *   (`oppi stream watch`) give a producer that stops capturing while nobody watches.
 * - Every list says who started each stream (`origin`) and, while live, its publish
 *   (`publisher`), so the owner always knows what the Mac streams: the owner, a session (whose
 *   `oppi stream add` or `show` named it), or a plugin. A publish whose starter names a session
 *   calls `publishStarted`, which sends the owner a push once per session and stream.
 */
import type { WebSocket } from "ws";
import { isRecord } from "../shared/json-shape.js";
import { LIVE_STREAM_NAME_PATTERN } from "../shared/pin-route.js";
import { createLogger } from "../logger.js";
import { startServerPing } from "../stream.js";
import {
  answerAuthRenew,
  authRenewToken,
  MAX_AUTH_RENEW_FRAME_BYTES,
  type RenewStreamAccess,
} from "../stream-auth-renewal.js";
import type { ServerTelemetry } from "../telemetry/server-telemetry.js";
import type {
  LiveStreamClientMessage,
  LiveStreamCreateResponse,
  LiveStreamIngestStatus,
  LiveStreamListResponse,
  LiveStreamOrigin,
  LiveStreamOwnerSummary,
  LiveStreamPauseResponse,
  LiveStreamSummary,
} from "../types.js";
import { FlvStreamReader } from "./flv-stream.js";
import { RtmpIngest } from "./rtmp-ingest.js";
import { LiveStreamRelay, type PublishSink, type StreamReader } from "./relay.js";
import {
  LiveStreamStore,
  newLiveStream,
  type StoredLiveStream,
  type StreamOrigin,
} from "./store.js";

const log = createLogger({ base: { component: "live_streams" } });

export const LIVE_STREAMS_PATH = "/media/v1/streams";
export const DEFAULT_RTMP_PORT = 1935;
const PING_INTERVAL_MS = 30_000;
/** A plugin stream goes once it has been neither live nor watched this long. */
export const PLUGIN_STREAM_IDLE_MS = 10 * 60_000;
/** How often plugin streams are checked; one goes up to this much past its idle time. */
const PLUGIN_STREAM_SWEEP_MS = 60_000;
/**
 * How long a show's claim waits for a publish: one made while the stream is not live, or one
 * whose publish ended, lapses after this long without the next. A producer's reconnect stays the
 * showing session's; a later publish by someone else is not.
 */
export const SHOW_CLAIM_IDLE_MS = 60_000;

/** An origin that names a session: the ones a publish start tells the owner about. */
export interface SessionStreamOrigin {
  kind: "session" | "plugin";
  sessionId: string;
}

/** A session's `oppi stream show`: it takes the stream's publish now, or the next to start. */
interface ShowClaim {
  origin: StreamOrigin;
  /** Since when the stream had no publish for it; undefined while one runs. */
  idleSince?: number;
}

/** One `onWatchers` listener; `last` is the count it heard last. */
interface WatchersListener {
  changed: (watchers: number) => void;
  /** The server is stopping: it hears nothing more. */
  ended?: () => void;
  last?: number;
}

/** A stream a plugin's publish added: in memory only. */
interface PluginStream extends StoredLiveStream {
  /** When a check first found it neither live nor watched; undefined while it is either. */
  idleSince?: number;
}

function sameOrigin(a: StreamOrigin, b: StreamOrigin): boolean {
  return (
    a.kind === b.kind &&
    (a.kind === "owner" ? undefined : a.sessionId) ===
      (b.kind === "owner" ? undefined : b.sessionId)
  );
}

/** The stream a lane path names (`/media/v1/streams/<name>`), or undefined for another path. */
export function matchLiveStreamPath(pathname: string): string | undefined {
  if (!pathname.startsWith(`${LIVE_STREAMS_PATH}/`)) return undefined;
  const name = pathname.slice(LIVE_STREAMS_PATH.length + 1);
  return LIVE_STREAM_NAME_PATTERN.test(name) ? name : undefined;
}

export interface LiveStreamsOptions {
  dataDir: string;
  /** The `liveStreams` switch now. */
  enabled: () => boolean;
  /** The configured RTMP port (`liveStreams.rtmpPort`). */
  rtmpPort: () => number;
  /**
   * A stream was defined or removed, went live or stopped being live, or was paused or resumed:
   * the device list (`GET /media/v1/streams`) is stale. Changes in one turn call it once.
   */
  changed?: () => void;
  /** Where publishes and ingest refusals are recorded. */
  metrics?: ServerTelemetry;
  /** A session's names, for the origins in a list; undefined for a session that is gone. */
  describeSession?: (sessionId: string) => { sessionName?: string; agentName?: string } | undefined;
  /** A publish started whose starter names a session. Runs after the turn that started it. */
  publishStarted?: (stream: string, origin: SessionStreamOrigin) => void;
  now?: () => number;
}

export class LiveStreams {
  readonly relay: LiveStreamRelay;
  private readonly store: LiveStreamStore;
  private readonly ingest: RtmpIngest;
  private boundPort: number | undefined;
  private listenError: string | undefined;
  /** Listener changes run one at a time, in order. */
  private syncing: Promise<void> = Promise.resolve();
  private changeQueued = false;
  private readonly pluginStreams = new Map<string, PluginStream>();
  private sweepTimer: NodeJS.Timeout | undefined;
  /**
   * Each live stream's publish, by who started it (undefined when no one is known); a stream
   * leaves it when its publish ends.
   */
  private readonly publishes = new Map<string, StreamOrigin | undefined>();
  private readonly claims = new Map<string, ShowClaim>();
  /** The extension publish being handed to the relay now, so its start is the plugin's. */
  private extensionPublish: { name: string; origin: StreamOrigin } | undefined;
  /** `onWatchers` listeners by stream name. */
  private readonly watcherListeners = new Map<string, Set<WatchersListener>>();
  /** Streams whose watchers may have changed since the listeners last heard. */
  private readonly audienceChanged = new Set<string>();
  private readonly now: () => number;

  constructor(private readonly options: LiveStreamsOptions) {
    this.now = options.now ?? Date.now;
    this.relay = new LiveStreamRelay({
      now: this.now,
      // Each publish's start and end calls this as it happens, so a reconnect is seen as two.
      changed: () => {
        this.notePublishes();
        this.queueChanged();
      },
      audience: (name) => this.queueAudience(name),
      metrics: options.metrics,
    });
    this.store = new LiveStreamStore(options.dataDir);
    this.ingest = new RtmpIngest(this.relay, { metrics: options.metrics });
    try {
      this.relay.define(this.definitions());
    } catch (error) {
      log.warn("live_stream.store_unavailable", { error: (error as Error).message });
    }
  }

  /**
   * Matches the listener to the switch and the streams: bound while the switch is on and a
   * stream exists. With the switch off every viewer ends and every publisher is dropped.
   *
   * Never rejects: a change that throws is logged, and the next sync runs as usual. A rejection
   * kept in the chain would skip every later change, so the listener could never close again.
   */
  sync(): Promise<void> {
    this.syncing = this.syncing
      .then(() => this.syncNow())
      .catch((error: unknown) => {
        log.error("live_stream.sync_failed", {
          error: error instanceof Error ? error.message : String(error),
        });
      });
    return this.syncing;
  }

  private async syncNow(): Promise<void> {
    const enabled = this.options.enabled();
    if (!enabled) this.relay.endAll("off");
    const listen = enabled && this.relay.list().length > 0;
    if (listen && !this.ingest.listening) {
      const port = this.options.rtmpPort();
      try {
        this.boundPort = await this.ingest.listen(port);
        this.listenError = undefined;
        log.info("live_stream.ingest_listening", { port: this.boundPort });
      } catch (error) {
        this.listenError = `127.0.0.1:${port}: ${(error as Error).message}`;
        log.warn("live_stream.ingest_unavailable", { error: this.listenError });
      }
    } else if (!listen && this.ingest.listening) {
      await this.ingest.close();
      this.boundPort = undefined;
      log.info("live_stream.ingest_stopped", {});
    }
    if (!listen) this.listenError = undefined;
  }

  /** The `liveStreams` switch is on. */
  get enabled(): boolean {
    return this.options.enabled();
  }

  /** A device may open the lane for `name`: the switch is on and the stream is defined. */
  admits(name: string): boolean {
    return this.enabled && this.relay.has(name);
  }

  /**
   * The streams as the owner sees them (publish URLs, the listener), or as a device does. A
   * device's list goes on without the stored streams' origins while the store cannot be read;
   * the owner's fails, as its URLs need the keys.
   */
  list(owner: boolean): LiveStreamListResponse {
    let definitions: StoredLiveStream[];
    try {
      definitions = this.definitions();
    } catch (error) {
      if (owner) throw error;
      definitions = [...this.pluginStreams.values()];
    }
    const stored = new Map(definitions.map((stream) => [stream.name, stream]));
    const streams = this.relay.list().flatMap((state) => {
      const definition = stored.get(state.name);
      if (!definition) return owner ? [] : [state];
      const summary = this.summary(definition, state);
      return [owner ? this.ownerSummary(definition, summary) : summary];
    });
    return owner ? { streams, ingest: this.ingestStatus() } : { streams };
  }

  /** Adds stream `name`, started by `origin`: the owner, or the session whose call ran the add. */
  async create(name: string, origin: StreamOrigin): Promise<LiveStreamCreateResponse> {
    const stream = this.store.add(name, origin, [...this.pluginStreams.values()]);
    this.relay.define(this.definitions());
    await this.sync();
    const summary = { name, live: false, paused: false, viewers: 0 };
    return {
      stream: this.ownerSummary(stream, this.summary(stream, summary)),
      ingest: this.ingestStatus(),
    };
  }

  /**
   * `oppi stream show` by `origin`: the stream's publish now counts as its, unless a plugin's,
   * and so does the next to start while the claim lasts (`SHOW_CLAIM_IDLE_MS`).
   */
  claim(name: string, origin: StreamOrigin): void {
    if (!this.relay.has(name)) return;
    const live = this.publishes.has(name);
    const publisher = this.publishes.get(name);
    this.claims.set(name, live ? { origin } : { origin, idleSince: this.now() });
    if (!live || publisher?.kind === "plugin" || (publisher && sameOrigin(publisher, origin)))
      return;
    this.publishes.set(name, origin);
    this.announce(name, origin);
    this.queueChanged();
  }

  /**
   * An extension's publish into stream `name` (`oppiHost().liveStreams(env).publish`), adding the
   * stream when there is none. The relay takes it as it takes an RTMP publish, under the stream's
   * key, so one publisher per stream holds for both. Rejects with a reason for the model.
   */
  async publish(
    name: string,
    origin: Extract<StreamOrigin, { kind: "plugin" }> = { kind: "plugin" },
  ): Promise<ExtensionPublish> {
    if (!this.enabled) throw new Error("Live Streams is off on this server (Server Settings)");
    if (!this.relay.has(name)) {
      // Added and defined in this turn, so a second publish of the name finds it.
      const stream = newLiveStream(name, this.definitions(), origin);
      this.pluginStreams.set(name, stream);
      this.relay.define(this.definitions());
      this.sweepTimer ??= setInterval(() => this.sweepPluginStreams(), PLUGIN_STREAM_SWEEP_MS);
      this.sweepTimer.unref();
      await this.sync();
    }
    const key = this.definitions().find((stream) => stream.name === name)?.key;
    if (!key || !this.relay.has(name)) throw new Error(`No live stream named ${name}`);
    // The relay takes the call that ends the publish before the publish exists.
    const owner: { publish?: ExtensionPublish } = {};
    this.extensionPublish = { name, origin };
    let result: ReturnType<LiveStreamRelay["publish"]>;
    try {
      result = this.relay.publish(key, "plugin", () =>
        owner.publish?.closedByServer(
          !this.enabled ? "off" : this.relay.has(name) ? "closed" : "removed",
        ),
      );
    } finally {
      this.extensionPublish = undefined;
    }
    if ("reason" in result) {
      this.options.metrics?.record(
        "server.live_stream_refused",
        {},
        { reason: result.reason, ingest: "plugin" },
      );
      throw new Error(
        result.reason === "busy"
          ? `Live stream ${name} already has a publisher`
          : result.reason === "paused"
            ? `Live stream ${name} is stopped; it takes video again once someone resumes it`
            : `Live stream ${name} refused the publish (${result.reason})`,
      );
    }
    const publish = (owner.publish = new ExtensionPublish(result));
    log.info("live_stream.extension_publish_started", { stream: name });
    void publish.ended.then((end) =>
      log.info("live_stream.extension_publish_ended", {
        stream: name,
        reason: end.reason,
        ...(end.detail ? { detail: end.detail } : {}),
      }),
    );
    return publish;
  }

  /** Devices watching stream `name` now; 0 for a stream that does not exist. */
  viewers(name: string): number {
    return this.relay.list().find((stream) => stream.name === name)?.viewers ?? 0;
  }

  /**
   * Calls `changed` with the watchers of stream `name` (devices and local readers): soon after
   * this call, then at each change, once per turn with the number then, until the returned call
   * stops it. A stream that does not exist has 0. `ended` runs when the server stops, after which
   * nothing more comes. A listener that throws is logged and keeps listening.
   */
  onWatchers(name: string, changed: (watchers: number) => void, ended?: () => void): () => void {
    const listener: WatchersListener = { changed, ...(ended ? { ended } : {}) };
    let listeners = this.watcherListeners.get(name);
    if (!listeners) this.watcherListeners.set(name, (listeners = new Set()));
    listeners.add(listener);
    this.queueAudience(name);
    return () => {
      const current = this.watcherListeners.get(name);
      if (!current?.delete(listener)) return;
      if (current.size === 0) this.watcherListeners.delete(name);
    };
  }

  /**
   * A local reader of stream `name` (`GET /media/v1/streams/{name}/flv`); the call that removes
   * it, or undefined while the switch is off or for an unknown stream.
   */
  read(name: string, reader: StreamReader): (() => void) | undefined {
    return this.enabled ? this.relay.read(name, reader) : undefined;
  }

  /** False when no stream has that name. Its viewers end `removed` and its publisher drops. */
  async remove(name: string): Promise<boolean> {
    if (!this.pluginStreams.delete(name) && !this.store.remove(name)) return false;
    this.claims.delete(name);
    this.relay.define(this.definitions());
    await this.sync();
    return true;
  }

  /** A stream of that name is defined, whether or not the switch is on. */
  has(name: string): boolean {
    return this.relay.has(name);
  }

  /**
   * Pauses or resumes stream `name`: paused, its publish ends and its key publishes nothing
   * until it is resumed; its viewers stay and hear both. The answer is the stream as `owner`
   * or a device may see it, so a device's has no publish URL. Undefined when no stream has that
   * name.
   */
  setPaused(name: string, paused: boolean, owner: boolean): LiveStreamPauseResponse | undefined {
    const plugin = this.pluginStreams.get(name);
    if (plugin) plugin.paused = paused;
    const stream = plugin ?? this.store.setPaused(name, paused);
    if (!stream) return undefined;
    this.relay.define(this.definitions());
    const state = this.relay.list().find((candidate) => candidate.name === name);
    if (!state) return undefined;
    const summary = this.summary(stream, state);
    return { stream: owner ? this.ownerSummary(stream, summary) : summary };
  }

  /** An admitted device socket for stream `name`. */
  handleWebSocket(ws: WebSocket, name: string, renew: RenewStreamAccess | undefined): void {
    const unwatch = this.relay.watch(name, ws);
    if (!unwatch) {
      ws.close(1008, "Not found");
      return;
    }
    const connectedAt = Date.now();
    log.info("ws.live_stream_connected", { stream: name });
    const stopPing = startServerPing(ws, LIVE_STREAMS_PATH, PING_INTERVAL_MS);
    ws.on("message", (data, isBinary) => {
      if (isBinary) return;
      const text = data.toString();
      if (text.length > MAX_AUTH_RENEW_FRAME_BYTES) return;
      let parsed: unknown;
      try {
        parsed = JSON.parse(text);
      } catch {
        return;
      }
      if (!isRecord(parsed)) return;
      const tracks = subscription(parsed);
      if (tracks) {
        this.relay.subscribe(name, ws, tracks);
        return;
      }
      const token = authRenewToken(parsed);
      if (token === undefined) return;
      answerAuthRenew(renew, ws, token, "media", (message) => {
        if (ws.readyState === ws.OPEN) ws.send(JSON.stringify(message));
      });
    });
    ws.on("close", (code: number) => {
      stopPing();
      unwatch();
      log.info("ws.live_stream_closed", {
        stream: name,
        code,
        durationMs: Date.now() - connectedAt,
      });
    });
  }

  /** Server shutdown: the listener closes and publishers drop; viewer sockets close with the server's. */
  async stop(): Promise<void> {
    clearInterval(this.sweepTimer);
    this.sweepTimer = undefined;
    // A read's response stays open until it ends, and the local server waits for it to close.
    this.relay.endReaders("closed");
    // So does a watch of the watchers.
    const listeners = [...this.watcherListeners.values()].flatMap((set) => [...set]);
    this.watcherListeners.clear();
    for (const listener of listeners) listener.ended?.();
    await this.syncing;
    await this.ingest.close();
    this.boundPort = undefined;
  }

  /** The stored streams, then the plugin streams. */
  private definitions(): StoredLiveStream[] {
    return [...this.store.list(), ...this.pluginStreams.values()];
  }

  /** Removes each plugin stream that has been neither live nor watched for its idle time. */
  private sweepPluginStreams(): void {
    const now = Date.now();
    const states = new Map(this.relay.list().map((summary) => [summary.name, summary]));
    let removed = false;
    for (const [name, stream] of this.pluginStreams) {
      const state = states.get(name);
      if (state && (state.live || state.viewers > 0 || this.relay.readers(name) > 0)) {
        stream.idleSince = undefined;
      } else if (stream.idleSince === undefined) {
        stream.idleSince = now;
      } else if (now - stream.idleSince >= PLUGIN_STREAM_IDLE_MS) {
        this.pluginStreams.delete(name);
        removed = true;
        log.info("live_stream.plugin_stream_expired", { stream: name });
      }
    }
    if (this.pluginStreams.size === 0) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = undefined;
    }
    if (!removed) return;
    try {
      this.relay.define(this.definitions());
    } catch (error) {
      log.warn("live_stream.store_unavailable", { error: (error as Error).message });
      return;
    }
    void this.sync();
  }

  /**
   * Notes each publish that started or ended since the last call, and who started each that
   * started: an extension's publish is its plugin's; a program's is the claim of the session that
   * showed the stream, while that lasts, else whoever added the stream.
   */
  private notePublishes(): void {
    const now = this.now();
    const live = new Set<string>();
    for (const state of this.relay.list()) {
      if (!state.live) continue;
      live.add(state.name);
      if (this.publishes.has(state.name)) continue;
      const origin = this.startedBy(state.name, now);
      this.publishes.set(state.name, origin);
      if (origin) this.announce(state.name, origin);
    }
    for (const name of this.publishes.keys()) {
      if (live.has(name)) continue;
      this.publishes.delete(name);
      const claim = this.claims.get(name);
      if (claim) claim.idleSince = now;
    }
    for (const name of this.claims.keys()) if (!this.relay.has(name)) this.claims.delete(name);
  }

  /** Who started the publish of `name` that just began; undefined when no one is known. */
  private startedBy(name: string, now: number): StreamOrigin | undefined {
    if (this.extensionPublish?.name === name) return this.extensionPublish.origin;
    const claim = this.claims.get(name);
    if (claim && (claim.idleSince === undefined || now - claim.idleSince < SHOW_CLAIM_IDLE_MS)) {
      claim.idleSince = undefined;
      return claim.origin;
    }
    this.claims.delete(name);
    try {
      return this.definitions().find((stream) => stream.name === name)?.origin;
    } catch {
      // A damaged store names no one; the publish goes on.
      return undefined;
    }
  }

  /** Tells `publishStarted` of a publish whose starter names a session, after this turn. */
  private announce(name: string, origin: StreamOrigin): void {
    const publishStarted = this.options.publishStarted;
    if (!publishStarted || origin.kind === "owner" || !origin.sessionId) return;
    const named: SessionStreamOrigin = { kind: origin.kind, sessionId: origin.sessionId };
    queueMicrotask(() => publishStarted(name, named));
  }

  /** `state` with who started the stream and its publish, names as they are now. */
  private summary(stream: StoredLiveStream, state: LiveStreamSummary): LiveStreamSummary {
    const publisher = state.live ? this.publishes.get(stream.name) : undefined;
    return {
      ...state,
      ...(stream.origin ? { origin: this.described(stream.origin) } : {}),
      ...(publisher ? { publisher: this.described(publisher) } : {}),
    };
  }

  private described(origin: StreamOrigin): LiveStreamOrigin {
    if (origin.kind === "owner" || !origin.sessionId) return { kind: origin.kind };
    const names = this.options.describeSession?.(origin.sessionId);
    return {
      kind: origin.kind,
      sessionId: origin.sessionId,
      ...(names?.sessionName ? { sessionName: names.sessionName } : {}),
      ...(names?.agentName ? { agentName: names.agentName } : {}),
    };
  }

  /** Tells each listener of `name` its watchers after this turn, when they changed. */
  private queueAudience(name: string): void {
    if (!this.watcherListeners.has(name)) return;
    if (this.audienceChanged.size === 0) queueMicrotask(() => this.tellAudience());
    this.audienceChanged.add(name);
  }

  private tellAudience(): void {
    const names = [...this.audienceChanged];
    this.audienceChanged.clear();
    for (const name of names) {
      const watchers = this.relay.watchers(name);
      for (const listener of this.watcherListeners.get(name) ?? []) {
        if (listener.last === watchers) continue;
        listener.last = watchers;
        try {
          listener.changed(watchers);
        } catch (error) {
          log.warn("live_stream.watchers_listener_failed", {
            stream: name,
            error: error instanceof Error ? error.message : String(error),
          });
        }
      }
    }
  }

  /** Once for the changes of one turn: a pause drops a publisher and pauses in one call. */
  private queueChanged(): void {
    if (this.changeQueued) return;
    this.changeQueued = true;
    queueMicrotask(() => {
      this.changeQueued = false;
      this.options.changed?.();
    });
  }

  private ownerSummary(
    stream: StoredLiveStream,
    summary: LiveStreamSummary,
  ): LiveStreamOwnerSummary {
    return {
      ...summary,
      url: `rtmp://127.0.0.1:${this.boundPort ?? this.options.rtmpPort()}/live/${stream.key}`,
      createdAt: stream.createdAt,
      readers: this.relay.readers(stream.name),
    };
  }

  private ingestStatus(): LiveStreamIngestStatus {
    return {
      enabled: this.options.enabled(),
      listening: this.ingest.listening,
      port: this.boundPort ?? this.options.rtmpPort(),
      ...(this.listenError ? { error: this.listenError } : {}),
    };
  }
}

/** A viewer's `subscribe` frame; a field that is not a boolean is left as it is. */
function subscription(message: Record<string, unknown>): LiveStreamClientMessage | undefined {
  if (message.type !== "subscribe") return undefined;
  return {
    type: "subscribe",
    ...(typeof message.video === "boolean" ? { video: message.video } : {}),
    ...(typeof message.audio === "boolean" ? { audio: message.audio } : {}),
  };
}

/** Why an extension's publish ended (`OppiLiveStreamEnd` in `oppi/v1`). */
export interface ExtensionPublishEnd {
  reason: "ended" | "invalid" | "removed" | "off" | "closed";
  detail?: string;
}

/** One extension publish: FLV bytes in, relay frames out (`OppiLiveStreamPublisher`). */
export class ExtensionPublish {
  readonly name: string;
  readonly ended: Promise<ExtensionPublishEnd>;
  private readonly reader: FlvStreamReader;
  private settle!: (end: ExtensionPublishEnd) => void;
  private done = false;

  constructor(private readonly sink: PublishSink) {
    this.name = sink.name;
    this.reader = new FlvStreamReader(sink);
    this.ended = new Promise((resolve) => (this.settle = resolve));
  }

  write(chunk: Uint8Array): void {
    if (this.done) return;
    const invalid = this.reader.write(chunk);
    if (invalid) this.finish({ reason: "invalid", detail: invalid });
  }

  end(): void {
    this.finish({ reason: "ended" });
  }

  /**
   * The relay let go of this publisher. Its own end runs after the relay's change, as an RTMP
   * connection's close does: by then the relay has detached it, unless only its key changed.
   */
  closedByServer(reason: ExtensionPublishEnd["reason"]): void {
    if (this.done) return;
    this.done = true;
    queueMicrotask(() => this.sink.end("stream_closed"));
    this.settle({ reason });
  }

  private finish(end: ExtensionPublishEnd): void {
    if (this.done) return;
    this.done = true;
    // An extension that stopped left; one whose bytes were not FLV broke the protocol.
    this.sink.end(end.reason === "invalid" ? "protocol_error" : "publisher_left");
    this.settle(end);
  }
}
