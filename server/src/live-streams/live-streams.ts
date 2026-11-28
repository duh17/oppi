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
import type {
  LiveStreamCreateResponse,
  LiveStreamIngestStatus,
  LiveStreamListResponse,
  LiveStreamOwnerSummary,
  LiveStreamPauseResponse,
  LiveStreamSummary,
} from "../types.js";
import { LiveStreamRelay } from "./relay.js";
import { RtmpIngest } from "./rtmp-ingest.js";
import { LIVE_STREAM_NAME_PATTERN, LiveStreamStore, type StoredLiveStream } from "./store.js";

const log = createLogger({ base: { component: "live_streams" } });

export const LIVE_STREAMS_PATH = "/media/v1/streams";
export const DEFAULT_RTMP_PORT = 1935;
const PING_INTERVAL_MS = 30_000;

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

  constructor(private readonly options: LiveStreamsOptions) {
    this.relay = new LiveStreamRelay({ changed: () => this.queueChanged() });
    this.store = new LiveStreamStore(options.dataDir);
    this.ingest = new RtmpIngest(this.relay);
    try {
      this.relay.define(this.store.list());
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
    const stored = new Map(this.store.list().map((stream) => [stream.name, stream]));
    return {
      streams: streams.flatMap((summary): LiveStreamOwnerSummary[] => {
        const definition = stored.get(summary.name);
        return definition ? [this.ownerSummary(definition, summary)] : [];
      }),
      ingest: this.ingestStatus(),
    };
  }

  async create(name: string): Promise<LiveStreamCreateResponse> {
    const stream = this.store.add(name);
    this.relay.define(this.store.list());
    await this.sync();
    return {
      stream: this.ownerSummary(stream, { name, live: false, paused: false, viewers: 0 }),
      ingest: this.ingestStatus(),
    };
  }

  /** False when no stream has that name. Its viewers end `removed` and its publisher drops. */
  async remove(name: string): Promise<boolean> {
    if (!this.store.remove(name)) return false;
    this.relay.define(this.store.list());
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
    const stream = this.store.setPaused(name, paused);
    if (!stream) return undefined;
    this.relay.define(this.store.list());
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
    await this.syncing;
    await this.ingest.close();
    this.boundPort = undefined;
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
