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
 *   viewer to the next keyframe.
 * - An extension publishes in process (`publish`, behind `oppiHost().liveStreams(env)`): an FLV
 *   byte stream into the relay under the stream's own key, which never leaves this class. A
 *   stream it adds is a plugin stream: held in memory, never in the store, and removed once it
 *   has been neither live nor watched (by a device or a reader) for `PLUGIN_STREAM_IDLE_MS`, so
 *   tools that name streams per run leave nothing behind. A stream `oppi stream add` made stays.
 * - A local program reads a stream as FLV (`read`, `GET /media/v1/streams/{name}/flv` on the
 *   owner's socket only); the owner's list counts these readers apart from `viewers`.
 */
import type { WebSocket } from "ws";
import { isRecord } from "../json-shape.js";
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
  LiveStreamCreateResponse,
  LiveStreamIngestStatus,
  LiveStreamListResponse,
  LiveStreamOwnerSummary,
  LiveStreamPauseResponse,
  LiveStreamSummary,
} from "../types.js";
import { FlvStreamReader } from "./flv-stream.js";
import { RtmpIngest } from "./rtmp-ingest.js";
import { LiveStreamRelay, type PublishSink, type StreamReader } from "./relay.js";
import {
  LIVE_STREAM_NAME_PATTERN,
  LiveStreamStore,
  newLiveStream,
  type StoredLiveStream,
} from "./store.js";

const log = createLogger({ base: { component: "live_streams" } });

export const LIVE_STREAMS_PATH = "/media/v1/streams";
export const DEFAULT_RTMP_PORT = 1935;
const PING_INTERVAL_MS = 30_000;
/** A plugin stream goes once it has been neither live nor watched this long. */
export const PLUGIN_STREAM_IDLE_MS = 10 * 60_000;
/** How often plugin streams are checked; one goes up to this much past its idle time. */
const PLUGIN_STREAM_SWEEP_MS = 60_000;

/** A stream a plugin's publish added: in memory only. */
interface PluginStream extends StoredLiveStream {
  /** When a check first found it neither live nor watched; undefined while it is either. */
  idleSince?: number;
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

  constructor(private readonly options: LiveStreamsOptions) {
    this.relay = new LiveStreamRelay({
      changed: () => this.queueChanged(),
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

  list(owner: boolean): LiveStreamListResponse {
    const streams = this.relay.list();
    if (!owner) return { streams };
    const stored = new Map(this.definitions().map((stream) => [stream.name, stream]));
    return {
      streams: streams.flatMap((summary): LiveStreamOwnerSummary[] => {
        const definition = stored.get(summary.name);
        return definition ? [this.ownerSummary(definition, summary)] : [];
      }),
      ingest: this.ingestStatus(),
    };
  }

  async create(name: string): Promise<LiveStreamCreateResponse> {
    const stream = this.store.add(name, [...this.pluginStreams.values()]);
    this.relay.define(this.definitions());
    await this.sync();
    return {
      stream: this.ownerSummary(stream, { name, live: false, paused: false, viewers: 0 }),
      ingest: this.ingestStatus(),
    };
  }

  /**
   * An extension's publish into stream `name` (`oppiHost().liveStreams(env).publish`), adding the
   * stream when there is none. The relay takes it as it takes an RTMP publish, under the stream's
   * key, so one publisher per stream holds for both. Rejects with a reason for the model.
   */
  async publish(name: string): Promise<ExtensionPublish> {
    if (!this.enabled)
      throw new Error("Live Streams is off on this server (Server Settings → Features)");
    if (!this.relay.has(name)) {
      // Added and defined in this turn, so a second publish of the name finds it.
      const stream = newLiveStream(name, this.definitions());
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
    const result = this.relay.publish(key, "plugin", () =>
      owner.publish?.closedByServer(
        !this.enabled ? "off" : this.relay.has(name) ? "closed" : "removed",
      ),
    );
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
   * A local reader of stream `name` (`GET /media/v1/streams/{name}/flv`); the call that removes
   * it, or undefined while the switch is off or for an unknown stream.
   */
  read(name: string, reader: StreamReader): (() => void) | undefined {
    return this.enabled ? this.relay.read(name, reader) : undefined;
  }

  /** False when no stream has that name. Its viewers end `removed` and its publisher drops. */
  async remove(name: string): Promise<boolean> {
    if (!this.pluginStreams.delete(name) && !this.store.remove(name)) return false;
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
    const summary = this.relay.list().find((candidate) => candidate.name === name);
    if (!summary) return undefined;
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
      const token = isRecord(parsed) ? authRenewToken(parsed) : undefined;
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
