/**
 * The relay between publishers and viewers: one channel per defined stream. It holds the
 * stream's decoder configuration and the frames since the last keyframe (the GOP cache), so a
 * viewer that joins late gets the configuration and that group at once and starts decoding at
 * the keyframe instead of waiting for the next one.
 *
 * Viewers are latest-frame-wins. A frame that would push a viewer's socket backlog
 * (`bufferedAmount`) past its cap is dropped, and so is every frame after it until the next
 * keyframe, which the viewer gets once the backlog is under the cap again: a slow viewer skips
 * ahead instead of falling behind, and its memory is bounded by the cap plus one frame. The cap
 * is about a second of the stream's own bytes (`backlogCap`), so a slow link costs at most about
 * a second of delay before it skips. A viewer that just joined may be one cached group behind
 * until its backlog first drains. A viewer with nothing queued takes any frame: a scene-change
 * keyframe bigger than the cap of a stream that was static would otherwise cost a waiting viewer
 * the whole group.
 *
 * Publish keys are held as SHA-256 digests. A publish's key is compared with every stream's in
 * constant time, so how long a refusal takes says nothing about how close a guess came.
 *
 * A paused stream ends its publish and refuses every publish until it is resumed. Its viewers
 * stay connected: they hear the pause, and later the resume, as `state`, so a stream resumed
 * from anywhere comes back on every screen that shows it.
 *
 * Nothing here knows who watches: the lane admits devices (`live-streams.ts`) and hands over
 * their sockets. Media frames go out with `compress: false`; video does not deflate.
 *
 * Readers are local programs reading one publish as FLV (`oppi stream read`), apart from viewers:
 * `viewers` stays the devices watching. A reader waits for a publish's configuration, gets it with
 * the cached group, and ends when that publish ends or sends a new configuration, so one read is
 * one coherent file; the stream's removal or the switch going off ends a waiting one too. The
 * same backlog rule as a viewer's skips a slow reader to the next keyframe. A frame's FLV tag is
 * made once, when a reader first needs it, and shared.
 *
 * Each publish ends in one `server.live_stream_publish` event: counts and bytes for the whole
 * publish, viewers and readers apart, never the stream's name or a viewer's identity.
 */
import { createHash, timingSafeEqual } from "node:crypto";
import type { EventTags } from "../telemetry/catalog.js";
import type { ServerTelemetry } from "../telemetry/server-telemetry.js";
import type {
  LiveStreamCodec,
  LiveStreamEndReason,
  LiveStreamReadEndReason,
  LiveStreamServerMessage,
  LiveStreamSummary,
} from "../types.js";
import { FLV_HEADER, flvConfigTag, flvFrameTag } from "./flv-writer.js";
import { encodeMediaFrame, MEDIA_HEADER_BYTES } from "./media-frame.js";

/** The part of a `ws` WebSocket the relay uses. */
export interface ViewerSocket {
  readonly readyState: number;
  readonly bufferedAmount: number;
  send(data: Buffer | string, options?: { binary?: boolean; compress?: boolean }): void;
  close(code?: number, reason?: string): void;
}

const OPEN = 1;
/** Frames since the last keyframe kept for late joiners; a longer group, or keyframe, is not. */
export const GOP_CACHE_MAX_BYTES = 8 * 1024 * 1024;
/** A viewer's backlog cap is about a second of the stream, within these bounds. */
export const MIN_BACKLOG_BYTES = 512 * 1024;
export const MAX_BACKLOG_BYTES = 4 * 1024 * 1024;

/**
 * The backlog rule for a viewer or a reader: whether a frame of `size` bytes goes out to one with
 * `backlog` bytes unsent. A refusal skips it to the next keyframe.
 */
function admit(
  delivery: Delivery,
  backlog: number,
  size: number,
  keyframe: boolean,
  cap: number,
): boolean {
  if (delivery.needsKeyframe && !keyframe) return false;
  if (backlog <= cap) delivery.joinAllowance = 0;
  if (backlog > 0 && backlog + size > Math.max(cap, delivery.joinAllowance)) {
    delivery.needsKeyframe = true;
    return false;
  }
  delivery.needsKeyframe = false;
  return true;
}

function keyDigest(key: string): Buffer {
  return createHash("sha256").update(key, "utf8").digest();
}

export interface StreamDefinition {
  name: string;
  key: string;
  /** Paused: publishes are refused. Absent is not paused. */
  paused?: boolean;
}

/** A local program reading a stream as FLV (`GET /media/v1/streams/{name}/flv`). */
export interface StreamReader {
  /** Bytes written and not yet taken by the program. */
  readonly backlog: number;
  /** One FLV tag, or the header, in pieces to write in order. */
  write(chunks: readonly Buffer[]): void;
  /** The relay is done with this reader; it calls nothing on it after. */
  end(reason: LiveStreamReadEndReason): void;
}

/** Why a publish ended. */
export type PublishEndReason = EventTags<"server.live_stream_publish">["reason"];
/** How a publisher reached the relay: the RTMP listener, or an extension in process. */
export type PublishIngest = EventTags<"server.live_stream_publish">["ingest"];

/** What the ingest calls for one publish. `end` is safe to call more than once; the first counts. */
export interface PublishSink {
  readonly name: string;
  config(codec: LiveStreamCodec, record: Buffer): void;
  frame(codec: LiveStreamCodec, keyframe: boolean, dts: number, cts: number, data: Buffer): void;
  end(reason: PublishEndReason): void;
}

export interface PublishRefusal {
  reason: "unknown_key" | "busy" | "paused";
  /** The stream the key named; absent when it named none. */
  name?: string;
}

interface Frame {
  wire: Buffer;
  keyframe: boolean;
  dts: number;
  cts: number;
  /** Its FLV tag, made for the first reader that takes it. */
  flv?: Buffer[];
  flvBytes?: number;
}

/** One publish's totals, for its `server.live_stream_publish` event. */
interface PublishStats {
  ingest: PublishIngest;
  startedAt: number;
  frames: number;
  ingestBytes: number;
  viewerJoins: number;
  viewersPeak: number;
  sentBytes: number;
  viewerSkips: number;
  readerJoins: number;
  readersPeak: number;
  readBytes: number;
  readerSkips: number;
}

/** Where a viewer or reader is in the stream, for the backlog rule (`admit`). */
interface Delivery {
  /** Frames are skipped until a keyframe: at join without a cached group, and after a drop. */
  needsKeyframe: boolean;
  /** The join burst it may still be draining; 0 once its backlog fell under the cap. */
  joinAllowance: number;
}

interface Viewer extends Delivery {
  socket: ViewerSocket;
}

interface Reader extends Delivery {
  sink: StreamReader;
  /** It has the FLV header and a configuration: the next publish end or new one ends it. */
  started: boolean;
}

class Channel {
  readonly viewers = new Set<Viewer>();
  readonly readers = new Set<Reader>();
  keyDigest: Buffer;
  publisher: { disconnect: () => void } | undefined;
  /** The current publish's totals; undefined while nothing publishes. */
  stats: PublishStats | undefined;
  codec: LiveStreamCodec | undefined;
  config: Frame | undefined;
  record: Buffer | undefined;
  gop: Frame[] = [];
  gopBytes = 0;
  /** The cache holds a whole group from its keyframe. */
  gopValid = false;
  sequence = 0;
  secondStart = 0;
  secondBytes = 0;
  lastSecondBytes = 0;

  constructor(
    readonly name: string,
    keyDigest: Buffer,
    public paused: boolean,
  ) {
    this.keyDigest = keyDigest;
  }

  get live(): boolean {
    return this.publisher !== undefined;
  }

  /** About a second of the stream's bytes, so a slow viewer is never much more behind. */
  backlogCap(): number {
    return Math.min(MAX_BACKLOG_BYTES, Math.max(MIN_BACKLOG_BYTES, this.lastSecondBytes));
  }

  countBytes(now: number, bytes: number): void {
    if (now - this.secondStart >= 1000) {
      this.lastSecondBytes = now - this.secondStart < 2000 ? this.secondBytes : 0;
      this.secondStart = now;
      this.secondBytes = 0;
    }
    this.secondBytes += bytes;
  }

  clearMedia(): void {
    this.codec = undefined;
    this.config = undefined;
    this.record = undefined;
    this.clearGop();
  }

  clearGop(): void {
    this.gop = [];
    this.gopBytes = 0;
    this.gopValid = false;
  }
}

export class LiveStreamRelay {
  private readonly channels = new Map<string, Channel>();
  private readonly now: () => number;
  private readonly changed: () => void;
  private readonly metrics: ServerTelemetry | undefined;

  /**
   * `changed` runs when what `list()` says of a stream's state may have changed: a stream was
   * defined or removed, went live or stopped being live, or was paused or resumed. Not for
   * viewers or frames.
   */
  constructor(
    options: { now?: () => number; changed?: () => void; metrics?: ServerTelemetry } = {},
  ) {
    this.now = options.now ?? Date.now;
    this.changed = options.changed ?? (() => {});
    this.metrics = options.metrics;
  }

  /** Replaces the defined streams; a stream no longer defined ends its viewers and publisher. */
  define(definitions: readonly StreamDefinition[]): void {
    const names = new Set(definitions.map((definition) => definition.name));
    let changed = false;
    for (const [name, channel] of this.channels) {
      if (names.has(name)) continue;
      this.channels.delete(name);
      this.endChannel(channel, "removed");
      changed = true;
    }
    for (const definition of definitions) {
      const channel = this.channels.get(definition.name);
      const digest = keyDigest(definition.key);
      const paused = definition.paused === true;
      if (!channel) {
        this.channels.set(definition.name, new Channel(definition.name, digest, paused));
        changed = true;
        continue;
      }
      if (!channel.keyDigest.equals(digest)) {
        channel.keyDigest = digest;
        channel.publisher?.disconnect();
      }
      if (channel.paused !== paused) this.setPaused(channel, paused);
    }
    if (changed) this.changed();
  }

  has(name: string): boolean {
    return this.channels.has(name);
  }

  /** Local programs reading stream `name` now; 0 for a stream that is not defined. */
  readers(name: string): number {
    return this.channels.get(name)?.readers.size ?? 0;
  }

  list(): LiveStreamSummary[] {
    return [...this.channels.values()].map((channel) => ({
      name: channel.name,
      live: channel.live,
      paused: channel.paused,
      ...(channel.codec ? { codec: channel.codec } : {}),
      viewers: channel.viewers.size,
    }));
  }

  /** Every viewer ends with `reason` and every publisher is disconnected; the streams stay. */
  endAll(reason: LiveStreamEndReason): void {
    let wasLive = false;
    for (const channel of this.channels.values()) {
      wasLive ||= channel.live;
      this.endChannel(channel, reason);
    }
    if (wasLive) this.changed();
  }

  /** Every reader ends with `reason` (the server is stopping); viewers and publishers stay. */
  endReaders(reason: LiveStreamReadEndReason): void {
    for (const channel of this.channels.values()) this.endReadersOf(channel, reason, true);
  }

  /**
   * A publisher asks to publish with `key`. One publisher per stream: a second one is refused
   * while the first is connected, and every one while the stream is paused. `disconnect` closes
   * the publisher's connection; the relay calls it when the stream is paused or removed or the
   * switch goes off. `ingest` says how the publisher arrived, for its telemetry.
   */
  publish(
    key: string,
    ingest: PublishIngest,
    disconnect: () => void,
  ): PublishSink | PublishRefusal {
    const digest = keyDigest(key);
    let channel: Channel | undefined;
    for (const candidate of this.channels.values()) {
      if (timingSafeEqual(candidate.keyDigest, digest)) channel = candidate;
    }
    if (!channel) return { reason: "unknown_key" };
    if (channel.paused) return { reason: "paused", name: channel.name };
    if (channel.publisher) return { reason: "busy", name: channel.name };
    const publisher = { disconnect };
    channel.publisher = publisher;
    channel.stats = {
      ingest,
      startedAt: this.now(),
      frames: 0,
      ingestBytes: 0,
      viewerJoins: channel.viewers.size,
      viewersPeak: channel.viewers.size,
      sentBytes: 0,
      viewerSkips: 0,
      readerJoins: channel.readers.size,
      readersPeak: channel.readers.size,
      readBytes: 0,
      readerSkips: 0,
    };
    channel.clearMedia();
    channel.sequence = 0;
    const current = (): boolean => channel.publisher === publisher;
    for (const viewer of channel.viewers) {
      viewer.needsKeyframe = true;
      this.sendJson(viewer.socket, { type: "state", live: true, paused: false });
    }
    this.changed();
    return {
      name: channel.name,
      config: (codec, record) => {
        if (current()) this.onConfig(channel, codec, record);
      },
      frame: (codec, keyframe, dts, cts, data) => {
        if (current()) this.onFrame(channel, codec, keyframe, dts, cts, data);
      },
      end: (reason) => {
        if (!current()) return;
        this.recordPublish(channel, reason);
        channel.publisher = undefined;
        channel.clearMedia();
        this.endReadersOf(channel, "ended", false);
        for (const viewer of channel.viewers) {
          this.sendJson(viewer.socket, { type: "state", live: false, paused: channel.paused });
        }
        this.changed();
      },
    };
  }

  /**
   * Adds a viewer of stream `name`: `hello`, then the configuration and the cached group when
   * the stream is live. Returns the call that removes it (the socket closed), or undefined for
   * a stream that is not defined.
   */
  watch(name: string, socket: ViewerSocket): (() => void) | undefined {
    const channel = this.channels.get(name);
    if (!channel) return undefined;
    const viewer: Viewer = { socket, needsKeyframe: true, joinAllowance: 0 };
    channel.viewers.add(viewer);
    if (channel.stats) {
      channel.stats.viewerJoins += 1;
      channel.stats.viewersPeak = Math.max(channel.stats.viewersPeak, channel.viewers.size);
    }
    this.sendJson(socket, {
      type: "hello",
      v: 1,
      name,
      live: channel.live,
      paused: channel.paused,
    });
    if (channel.config) this.sendFrame(channel, socket, channel.config.wire);
    if (channel.gopValid) {
      for (const frame of channel.gop) this.sendFrame(channel, socket, frame.wire);
      viewer.needsKeyframe = false;
      viewer.joinAllowance = channel.gopBytes;
    }
    return () => {
      channel.viewers.delete(viewer);
    };
  }

  /**
   * Adds a local reader of stream `name`. With a configuration at hand it starts at once: the FLV
   * header, the configuration, and the cached group; otherwise it waits for one. Returns the call
   * that removes it (the program went away), or undefined for a stream that is not defined.
   */
  read(name: string, sink: StreamReader): (() => void) | undefined {
    const channel = this.channels.get(name);
    if (!channel) return undefined;
    const reader: Reader = { sink, started: false, needsKeyframe: true, joinAllowance: 0 };
    channel.readers.add(reader);
    if (channel.stats) {
      channel.stats.readerJoins += 1;
      channel.stats.readersPeak = Math.max(channel.stats.readersPeak, channel.readers.size);
    }
    if (channel.codec && channel.record) {
      this.startReader(channel, reader, channel.codec, channel.record);
      if (channel.gopValid) {
        for (const frame of channel.gop) {
          const tag = this.flvTag(channel.codec, frame);
          this.writeReader(channel, sink, tag);
          reader.joinAllowance += frame.flvBytes ?? 0;
        }
        reader.needsKeyframe = false;
      }
    }
    return () => {
      channel.readers.delete(reader);
    };
  }

  private startReader(
    channel: Channel,
    reader: Reader,
    codec: LiveStreamCodec,
    record: Buffer,
  ): void {
    reader.started = true;
    reader.needsKeyframe = true;
    this.writeReader(channel, reader.sink, [FLV_HEADER]);
    this.writeReader(channel, reader.sink, flvConfigTag(codec, record));
  }

  /**
   * Ends a channel's started readers with `reason`; `all` ends the waiting ones too, for a reason
   * no later publish can undo.
   */
  private endReadersOf(channel: Channel, reason: LiveStreamReadEndReason, all: boolean): void {
    for (const reader of channel.readers) {
      if (!all && !reader.started) continue;
      channel.readers.delete(reader);
      reader.sink.end(reason);
    }
  }

  private flvTag(codec: LiveStreamCodec, frame: Frame): Buffer[] {
    if (!frame.flv) {
      frame.flv = flvFrameTag(
        codec,
        frame.keyframe,
        frame.dts,
        frame.cts,
        frame.wire.subarray(MEDIA_HEADER_BYTES),
      );
      frame.flvBytes = frame.flv.reduce((total, piece) => total + piece.length, 0);
    }
    return frame.flv;
  }

  private onConfig(channel: Channel, codec: LiveStreamCodec, record: Buffer): void {
    // Some publishers repeat their sequence header; only a change resets viewers.
    if (channel.codec === codec && channel.record?.equals(record)) return;
    // A started read ends here, so it stays one coherent file; a waiting one starts.
    this.endReadersOf(channel, "changed", false);
    for (const reader of channel.readers) this.startReader(channel, reader, codec, record);
    channel.codec = codec;
    channel.record = Buffer.from(record);
    channel.config = {
      wire: encodeMediaFrame(
        {
          codec,
          keyframe: false,
          config: true,
          sequence: channel.sequence,
          serverTimeMs: this.now(),
          dts: 0,
          cts: 0,
        },
        record,
      ),
      keyframe: false,
      dts: 0,
      cts: 0,
    };
    channel.clearGop();
    for (const viewer of channel.viewers) {
      this.sendFrame(channel, viewer.socket, channel.config.wire);
      viewer.needsKeyframe = true;
    }
  }

  private onFrame(
    channel: Channel,
    codec: LiveStreamCodec,
    keyframe: boolean,
    dts: number,
    cts: number,
    data: Buffer,
  ): void {
    // A frame before its configuration, or of another codec, cannot be decoded.
    if (!channel.config || channel.codec !== codec || data.length === 0) return;
    const now = this.now();
    const frame: Frame = {
      wire: encodeMediaFrame(
        {
          codec,
          keyframe,
          config: false,
          sequence: channel.sequence++,
          serverTimeMs: now,
          dts,
          cts,
        },
        data,
      ),
      keyframe,
      dts,
      cts,
    };
    channel.countBytes(now, frame.wire.length);
    if (channel.stats) {
      channel.stats.frames += 1;
      channel.stats.ingestBytes += data.length;
    }

    if (keyframe) {
      channel.gop = [frame];
      channel.gopBytes = frame.wire.length;
      channel.gopValid = true;
    } else if (channel.gopValid) {
      channel.gop.push(frame);
      channel.gopBytes += frame.wire.length;
    }
    if (channel.gopBytes > GOP_CACHE_MAX_BYTES) channel.clearGop();

    const cap = channel.backlogCap();
    for (const viewer of channel.viewers) {
      const socket = viewer.socket;
      if (socket.readyState !== OPEN) continue;
      const waiting = viewer.needsKeyframe && !frame.keyframe;
      if (admit(viewer, socket.bufferedAmount, frame.wire.length, frame.keyframe, cap)) {
        this.sendFrame(channel, socket, frame.wire);
      } else if (!waiting && channel.stats) {
        channel.stats.viewerSkips += 1;
      }
    }
    for (const reader of channel.readers) {
      if (!reader.started || (reader.needsKeyframe && !frame.keyframe)) continue;
      const tag = this.flvTag(codec, frame);
      if (admit(reader, reader.sink.backlog, frame.flvBytes ?? 0, frame.keyframe, cap)) {
        this.writeReader(channel, reader.sink, tag);
      } else if (channel.stats) {
        channel.stats.readerSkips += 1;
      }
    }
  }

  /** Writes FLV to a reader, counting its bytes into the publish's totals. */
  private writeReader(channel: Channel, sink: StreamReader, chunks: readonly Buffer[]): void {
    sink.write(chunks);
    if (channel.stats) {
      for (const chunk of chunks) channel.stats.readBytes += chunk.length;
    }
  }

  private recordPublish(channel: Channel, reason: PublishEndReason): void {
    const stats = channel.stats;
    channel.stats = undefined;
    if (!stats) return;
    this.metrics?.record(
      "server.live_stream_publish",
      {
        duration_ms: Math.max(0, this.now() - stats.startedAt),
        frames: stats.frames,
        ingest_bytes: stats.ingestBytes,
        viewer_joins: stats.viewerJoins,
        viewers_peak: stats.viewersPeak,
        sent_bytes: stats.sentBytes,
        viewer_skips: stats.viewerSkips,
        reader_joins: stats.readerJoins,
        readers_peak: stats.readersPeak,
        read_bytes: stats.readBytes,
        reader_skips: stats.readerSkips,
      },
      { reason, ingest: stats.ingest, ...(channel.codec ? { video_codec: channel.codec } : {}) },
    );
  }

  /**
   * Paused, the publish ends and publishes are refused; resumed, they are taken again. Either
   * way the viewers stay and hear it.
   */
  private setPaused(channel: Channel, paused: boolean): void {
    channel.paused = paused;
    const publisher = channel.publisher;
    if (paused && publisher) {
      // Detached before its connection closes, so the publish's own end finds it gone and the
      // viewers hear one change, not two; the publish is recorded here, as paused.
      this.recordPublish(channel, "paused");
      channel.publisher = undefined;
      channel.clearMedia();
      this.endReadersOf(channel, "paused", false);
      publisher.disconnect();
    }
    for (const viewer of channel.viewers) {
      this.sendJson(viewer.socket, { type: "state", live: channel.live, paused });
    }
    this.changed();
  }

  private endChannel(channel: Channel, reason: LiveStreamEndReason): void {
    channel.publisher?.disconnect();
    // A publisher whose disconnect ended its publish was recorded with its reason.
    if (channel.stats) this.recordPublish(channel, "stream_closed");
    channel.publisher = undefined;
    channel.clearMedia();
    this.endReadersOf(channel, reason, true);
    for (const viewer of channel.viewers) {
      this.sendJson(viewer.socket, { type: "ended", reason });
      if (viewer.socket.readyState === OPEN) viewer.socket.close(1000, reason);
    }
    channel.viewers.clear();
  }

  private sendFrame(channel: Channel, socket: ViewerSocket, wire: Buffer): void {
    if (socket.readyState !== OPEN) return;
    socket.send(wire, { binary: true, compress: false });
    if (channel.stats) channel.stats.sentBytes += wire.length;
  }

  private sendJson(socket: ViewerSocket, message: LiveStreamServerMessage): void {
    if (socket.readyState === OPEN) socket.send(JSON.stringify(message));
  }
}
