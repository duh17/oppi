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
 */
import { createHash, timingSafeEqual } from "node:crypto";
import type {
  LiveStreamCodec,
  LiveStreamEndReason,
  LiveStreamServerMessage,
  LiveStreamSummary,
} from "../types.js";
import { encodeMediaFrame } from "./media-frame.js";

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

function keyDigest(key: string): Buffer {
  return createHash("sha256").update(key, "utf8").digest();
}

export interface StreamDefinition {
  name: string;
  key: string;
  /** Paused: publishes are refused. Absent is not paused. */
  paused?: boolean;
}

/** What the ingest calls for one publish. `end` is safe to call more than once. */
export interface PublishSink {
  readonly name: string;
  config(codec: LiveStreamCodec, record: Buffer): void;
  frame(codec: LiveStreamCodec, keyframe: boolean, dts: number, cts: number, data: Buffer): void;
  end(): void;
}

export interface PublishRefusal {
  reason: "unknown_key" | "busy" | "paused";
  /** The stream the key named; absent when it named none. */
  name?: string;
}

interface Frame {
  wire: Buffer;
  keyframe: boolean;
}

interface Viewer {
  socket: ViewerSocket;
  /** Frames are skipped until a keyframe: at join without a cached group, and after a drop. */
  needsKeyframe: boolean;
  /** The join burst a new viewer may still be draining; 0 once its backlog fell under the cap. */
  joinAllowance: number;
}

class Channel {
  readonly viewers = new Set<Viewer>();
  keyDigest: Buffer;
  publisher: { disconnect: () => void } | undefined;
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

  /**
   * `changed` runs when what `list()` says of a stream's state may have changed: a stream was
   * defined or removed, went live or stopped being live, or was paused or resumed. Not for
   * viewers or frames.
   */
  constructor(options: { now?: () => number; changed?: () => void } = {}) {
    this.now = options.now ?? Date.now;
    this.changed = options.changed ?? (() => {});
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

  /**
   * A publisher asks to publish with `key`. One publisher per stream: a second one is refused
   * while the first is connected, and every one while the stream is paused. `disconnect` closes
   * the publisher's connection; the relay calls it when the stream is paused or removed or the
   * switch goes off.
   */
  publish(key: string, disconnect: () => void): PublishSink | PublishRefusal {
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
      end: () => {
        if (!current()) return;
        channel.publisher = undefined;
        channel.clearMedia();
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
    this.sendJson(socket, {
      type: "hello",
      v: 1,
      name,
      live: channel.live,
      paused: channel.paused,
    });
    if (channel.config) this.sendFrame(socket, channel.config.wire);
    if (channel.gopValid) {
      for (const frame of channel.gop) this.sendFrame(socket, frame.wire);
      viewer.needsKeyframe = false;
      viewer.joinAllowance = channel.gopBytes;
    }
    return () => {
      channel.viewers.delete(viewer);
    };
  }

  private onConfig(channel: Channel, codec: LiveStreamCodec, record: Buffer): void {
    // Some publishers repeat their sequence header; only a change resets viewers.
    if (channel.codec === codec && channel.record?.equals(record)) return;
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
    };
    channel.clearGop();
    for (const viewer of channel.viewers) {
      this.sendFrame(viewer.socket, channel.config.wire);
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
    };
    channel.countBytes(now, frame.wire.length);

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
    for (const viewer of channel.viewers) this.deliver(viewer, frame, cap);
  }

  private deliver(viewer: Viewer, frame: Frame, cap: number): void {
    const socket = viewer.socket;
    if (socket.readyState !== OPEN) return;
    if (viewer.needsKeyframe && !frame.keyframe) return;
    const backlog = socket.bufferedAmount;
    if (backlog <= cap) viewer.joinAllowance = 0;
    if (backlog > 0 && backlog + frame.wire.length > Math.max(cap, viewer.joinAllowance)) {
      viewer.needsKeyframe = true;
      return;
    }
    viewer.needsKeyframe = false;
    this.sendFrame(socket, frame.wire);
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
      // viewers hear one change, not two.
      channel.publisher = undefined;
      channel.clearMedia();
      publisher.disconnect();
    }
    for (const viewer of channel.viewers) {
      this.sendJson(viewer.socket, { type: "state", live: channel.live, paused });
    }
    this.changed();
  }

  private endChannel(channel: Channel, reason: LiveStreamEndReason): void {
    channel.publisher?.disconnect();
    channel.publisher = undefined;
    channel.clearMedia();
    for (const viewer of channel.viewers) {
      this.sendJson(viewer.socket, { type: "ended", reason });
      if (viewer.socket.readyState === OPEN) viewer.socket.close(1000, reason);
    }
    channel.viewers.clear();
  }

  private sendFrame(socket: ViewerSocket, wire: Buffer): void {
    if (socket.readyState === OPEN) socket.send(wire, { binary: true, compress: false });
  }

  private sendJson(socket: ViewerSocket, message: LiveStreamServerMessage): void {
    if (socket.readyState === OPEN) socket.send(JSON.stringify(message));
  }
}
