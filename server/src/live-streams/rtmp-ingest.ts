/**
 * The loopback RTMP ingest: a publish-only RTMP server for local producers (ffmpeg, OBS,
 * rec-rs, GStreamer, an `idb` simulator stream through ffmpeg). It binds 127.0.0.1 only, and
 * refuses a connection from anywhere else, so nothing off this Mac can publish.
 *
 * Written here rather than taken from a package because the publish side is small and fixed:
 * the plain handshake, chunk stream reassembly, the AMF0 `connect` / `createStream` /
 * `publish` exchange, FLV video tags (`flv-video.ts`) and AAC audio tags (`flv-audio.ts`). RTMP playback, RTMPS, AMF3 objects,
 * and the digest handshake are not served: ffmpeg, librtmp (OBS) and GStreamer accept the plain
 * handshake from a server whose S1 version is zero.
 *
 * A publish names its stream by key (`rtmp://127.0.0.1:<port>/live/<key>`); an unknown key is
 * refused with `NetStream.Publish.BadName` and the connection closes, and so is a key whose
 * stream is paused, with `NetStream.Publish.Denied`. The key is never logged, and refusals are
 * logged at most once a minute for each stream and reason (`RefusalLog`), because a producer
 * of a paused stream keeps trying (a loop, OBS's reconnect). Data messages (`onMetaData`) are
 * read and dropped. Audio the relay does not carry (not AAC) is dropped too, and the video goes
 * on: the relay logs why once a publish.
 *
 * Until it publishes, a connection has shown no key, so it gets little: a few seconds for each
 * step from accept to the publish, and `MAX_PENDING_BYTES_BEFORE_PUBLISH` of unfinished
 * messages, room for a publish's commands. A message's buffer grows as its chunks arrive, never
 * to the length its header names before the bytes are there, and each payload byte is copied
 * once from the read into its message, so a large chunk costs no more to read than small ones.
 *
 * A connection refused or dropped before it publishes is one `server.live_stream_refused` event,
 * by reason; a publish's end is the relay's `server.live_stream_publish`.
 */
import { createServer, type Server, type Socket } from "node:net";
import { randomBytes } from "node:crypto";
import { createLogger } from "../logger.js";
import type { EventTags } from "../shared/telemetry/catalog.js";
import type { ServerTelemetry } from "../telemetry/server-telemetry.js";
import { Amf0Error, decodeAmf0, encodeAmf0, type Amf0Encodable, type Amf0Value } from "./amf0.js";
import { parseAudioTag } from "./flv-audio.js";
import { parseVideoTag } from "./flv-video.js";
import type { LiveStreamRelay, PublishEndReason, PublishRefusal, PublishSink } from "./relay.js";

const log = createLogger({ base: { component: "live_streams" } });

const HANDSHAKE_SIZE = 1536;
const RTMP_VERSION = 3;
/**
 * The most a connection holds of unfinished messages, which also bounds one message: before it
 * publishes, a publish's commands with room to spare; after, more than any access unit a
 * producer sends. Past it, the connection ends.
 */
const MAX_PENDING_BYTES_BEFORE_PUBLISH = 64 * 1024;
const MAX_PENDING_BYTES = 16 * 1024 * 1024;
const MAX_CHUNK_SIZE = 16 * 1024 * 1024;
const MAX_CHUNK_STREAMS = 64;
const MAX_CONNECTIONS = 16;
/** A 3-byte basic header, a type 0 message header, an extended timestamp. */
const MAX_CHUNK_HEADER_BYTES = 3 + 11 + 4;
const OUT_CHUNK_SIZE = 4096;
const WINDOW_ACK_SIZE = 5_000_000;
/**
 * From accept to the end of the handshake, to `connect`, and to `NetStream.Publish.Start`.
 * Producers take milliseconds for each; a connection that dawdles holds one of
 * `MAX_CONNECTIONS` from a real publisher.
 */
const HANDSHAKE_DEADLINE_MS = 2_000;
const CONNECT_DEADLINE_MS = 3_000;
const PUBLISH_DEADLINE_MS = 10_000;
/** A publisher that sends nothing this long has stalled. */
const IDLE_TIMEOUT_MS = 30_000;
/** How long a refused publisher has to read its answer and hang up. */
const REFUSAL_LINGER_MS = 2_000;
/** The refusals of one stream for one reason log at most once in this long. */
export const REFUSAL_LOG_INTERVAL_MS = 60_000;

const MSG_SET_CHUNK_SIZE = 1;
const MSG_ABORT = 2;
const MSG_USER_CONTROL = 4;
const MSG_WINDOW_ACK_SIZE = 5;
const MSG_SET_PEER_BANDWIDTH = 6;
const MSG_ACK = 3;
const MSG_AUDIO = 8;
const MSG_VIDEO = 9;
const MSG_AMF3_COMMAND = 17;
const MSG_AMF0_COMMAND = 20;
const USER_PING_REQUEST = 6;
const USER_PING_RESPONSE = 7;

const CONTROL_CHUNK_STREAM = 2;
const COMMAND_CHUNK_STREAM = 3;
const STATUS_CHUNK_STREAM = 5;
const PUBLISH_STREAM_ID = 1;

const EMPTY = Buffer.alloc(0);

class ProtocolError extends Error {}

type RefusalReason = EventTags<"server.live_stream_refused">["reason"];
/** Why the ingest ends a connection; a socket that closed or failed on its own has none. */
type CloseReason =
  | "handshake_timeout"
  | "connect_timeout"
  | "publish_timeout"
  | "idle_timeout"
  | "stream_closed"
  | "unsupported_video"
  | "protocol_error"
  | "play_refused"
  | "server_restart";

/** How a close ends a publish; a publisher that hung up or unpublished left. */
function publishEndReason(reason: CloseReason | undefined): PublishEndReason {
  switch (reason) {
    case "idle_timeout":
    case "stream_closed":
    case "unsupported_video":
    case "protocol_error":
    case "server_restart":
      return reason;
    default:
      return "publisher_left";
  }
}

/**
 * How a close refuses a connection that never published; none for a hang-up, a shutdown, or a
 * refusal that counted itself when it answered (a bad key, a busy stream, a play request).
 */
function refusalReason(reason: CloseReason | undefined): RefusalReason | undefined {
  switch (reason) {
    case "handshake_timeout":
    case "connect_timeout":
    case "publish_timeout":
      return "deadline";
    case "protocol_error":
      return reason;
    default:
      return undefined;
  }
}

export function isLoopbackAddress(address: string | undefined): boolean {
  if (!address) return false;
  const v4 = address.startsWith("::ffff:") ? address.slice(7) : address;
  return v4.startsWith("127.") || address === "::1";
}

/**
 * The publish refusal log: for each stream and reason, the first refusal, then at most one line
 * a minute saying how many were refused since. A producer of a paused stream retrying every
 * second adds a line a minute, not one a second. It names the stream, never the key.
 */
class RefusalLog {
  private readonly logged = new Map<string, { at: number; since: number }>();

  constructor(private readonly now: () => number) {}

  record(refusal: PublishRefusal): void {
    const key = `${refusal.reason}/${refusal.name ?? ""}`;
    const now = this.now();
    const last = this.logged.get(key);
    if (last && now - last.at < REFUSAL_LOG_INTERVAL_MS) {
      last.since += 1;
      return;
    }
    log.warn("live_stream.publish_refused", {
      reason: refusal.reason,
      stream: refusal.name,
      ...(last?.since ? { notLogged: last.since } : {}),
    });
    this.logged.set(key, { at: now, since: 0 });
    // Streams come and go: forget the ones quiet past the interval, so the map stays small.
    if (this.logged.size > 64) {
      for (const [stale, entry] of this.logged) {
        if (now - entry.at >= REFUSAL_LOG_INTERVAL_MS) this.logged.delete(stale);
      }
    }
  }
}

/** What a refused publisher reads: the status code and why, which ffmpeg prints. */
function refusalStatus(refusal: PublishRefusal): { code: string; description: string } {
  switch (refusal.reason) {
    case "paused":
      return {
        code: "NetStream.Publish.Denied",
        description: `Stream ${refusal.name ?? ""} is paused. Resume it in Oppi, or with: oppi stream resume ${refusal.name ?? "<name>"}`,
      };
    case "busy":
      return {
        code: "NetStream.Publish.BadName",
        description: "This stream already has a publisher.",
      };
    case "unknown_key":
      return { code: "NetStream.Publish.BadName", description: "Unknown stream key." };
  }
}

export class RtmpIngest {
  private server: Server | undefined;
  private readonly connections = new Set<RtmpConnection>();
  private readonly refusals: RefusalLog;
  private readonly metrics: ServerTelemetry | undefined;

  constructor(
    private readonly relay: Pick<LiveStreamRelay, "publish">,
    options: { now?: () => number; metrics?: ServerTelemetry } = {},
  ) {
    this.refusals = new RefusalLog(options.now ?? Date.now);
    this.metrics = options.metrics;
  }

  get listening(): boolean {
    return this.server?.listening === true;
  }

  /** Binds 127.0.0.1:`port` (0 picks one) and resolves with the bound port. */
  async listen(port: number): Promise<number> {
    if (this.server) throw new Error("RTMP ingest is already listening");
    const server = createServer((socket) => this.accept(socket));
    server.maxConnections = MAX_CONNECTIONS;
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen({ host: "127.0.0.1", port, exclusive: true }, () => {
        server.off("error", reject);
        resolve();
      });
    });
    server.on("error", (error) => log.warn("live_stream.ingest_error", { error: error.message }));
    this.server = server;
    const address = server.address();
    return typeof address === "object" && address ? address.port : port;
  }

  /** Stops listening and drops every connection; their publishes end. */
  async close(): Promise<void> {
    const server = this.server;
    this.server = undefined;
    for (const connection of this.connections) connection.destroy("server_restart");
    if (!server) return;
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }

  private accept(socket: Socket): void {
    if (!isLoopbackAddress(socket.remoteAddress)) {
      log.warn("live_stream.ingest_refused_remote", { address: socket.remoteAddress });
      this.metrics?.record(
        "server.live_stream_refused",
        {},
        { reason: "not_loopback", ingest: "rtmp" },
      );
      socket.destroy();
      return;
    }
    const connection = new RtmpConnection(
      socket,
      this.relay,
      (refusal) => this.refusals.record(refusal),
      () => this.connections.delete(connection),
      this.metrics,
    );
    this.connections.add(connection);
  }
}

interface ChunkStream {
  timestamp: number;
  delta: number;
  length: number;
  typeId: number;
  streamId: number;
  extended: boolean;
  /** The message arriving on this chunk stream, as much as has arrived; none between messages. */
  message: Buffer | undefined;
  received: number;
}

/** A chunk header as read, before it is applied to its chunk stream. */
interface ChunkHeader {
  /** The bytes it takes. */
  size: number;
  fmt: number;
  csid: number;
  timestamp: number;
  length: number;
  typeId: number;
  streamId: number;
  extended: boolean;
}

class RtmpConnection {
  private phase: "c0c1" | "c2" | "chunks" = "c0c1";
  /** C0 and C1 as they arrive. */
  private readonly c0c1 = Buffer.alloc(1 + HANDSHAKE_SIZE);
  /** Bytes of the handshake part being read, C0 and C1 and then C2. */
  private handshakeReceived = 0;
  /** A chunk header a read cut short, kept for the next read. */
  private headerTail: Buffer = EMPTY;
  /** The chunk whose payload is arriving, and how much of it is still to come. */
  private chunk: { stream: ChunkStream; remaining: number } | undefined;
  /** Bytes held for unfinished messages, on every chunk stream. */
  private pendingBytes = 0;
  private inChunkSize = 128;
  private outChunkSize = 128;
  private readonly chunkStreams = new Map<number, ChunkStream>();
  private bytesReceived = 0;
  private lastAck = 0;
  private peerWindowAckSize = 0;
  private connected = false;
  private sink: PublishSink | undefined;
  private closed = false;
  /** Refused: the answer is being written, and nothing more is read. */
  private ending = false;
  private readonly acceptedAt = performance.now();
  private deadline: ReturnType<typeof setTimeout> | undefined;

  constructor(
    private readonly socket: Socket,
    private readonly relay: Pick<LiveStreamRelay, "publish">,
    private readonly refused: (refusal: PublishRefusal) => void,
    private readonly onClose: () => void,
    private readonly metrics: ServerTelemetry | undefined,
  ) {
    socket.setNoDelay(true);
    this.arm("handshake_timeout", HANDSHAKE_DEADLINE_MS);
    socket.on("data", (data: Buffer) => this.onData(data));
    socket.on("error", () => this.destroy());
    socket.on("close", () => this.destroy());
    socket.on("timeout", () => this.destroy("idle_timeout"));
  }

  destroy(reason?: CloseReason): void {
    if (this.closed) return;
    this.closed = true;
    clearTimeout(this.deadline);
    if (reason) log.info("live_stream.ingest_closed", { reason, stream: this.sink?.name });
    if (this.sink) {
      log.info("live_stream.publish_ended", { stream: this.sink.name });
      this.sink.end(publishEndReason(reason));
      this.sink = undefined;
    } else {
      const refusal = refusalReason(reason);
      if (refusal) {
        this.metrics?.record("server.live_stream_refused", {}, { reason: refusal, ingest: "rtmp" });
      }
    }
    this.socket.destroy();
    this.onClose();
  }

  /** Ends the connection for `reason` unless it gets to its next step `ms` after accept. */
  private arm(reason: CloseReason, ms: number): void {
    clearTimeout(this.deadline);
    const left = Math.max(0, this.acceptedAt + ms - performance.now());
    this.deadline = setTimeout(() => this.destroy(reason), left);
  }

  /** What unfinished messages may hold in all, and so the longest one. */
  private get pendingLimit(): number {
    return this.sink ? MAX_PENDING_BYTES : MAX_PENDING_BYTES_BEFORE_PUBLISH;
  }

  private onData(data: Buffer): void {
    if (this.closed || this.ending) return;
    this.bytesReceived += data.length;
    try {
      let offset = 0;
      if (this.phase !== "chunks") offset = this.readHandshake(data, offset);
      if (this.phase === "chunks") this.readChunks(data, offset);
      if (this.closed || this.ending) return;
      this.acknowledge();
    } catch (error) {
      const detail = error instanceof ProtocolError || error instanceof Amf0Error;
      log.warn("live_stream.ingest_protocol_error", {
        stream: this.sink?.name,
        error: detail ? (error as Error).message : String(error),
      });
      this.destroy("protocol_error");
    }
  }

  /**
   * Handshake bytes from `start`: C0 and C1, answered with S0, S1 and S2, then C2, the client's
   * echo of S1, in which nothing is checked. Returns where they end in `data`.
   */
  private readHandshake(data: Buffer, start: number): number {
    let offset = start;
    while (this.phase !== "chunks" && offset < data.length) {
      const size = this.phase === "c0c1" ? 1 + HANDSHAKE_SIZE : HANDSHAKE_SIZE;
      const take = Math.min(size - this.handshakeReceived, data.length - offset);
      if (this.phase === "c0c1") {
        data.copy(this.c0c1, this.handshakeReceived, offset, offset + take);
        if (this.c0c1[0] !== RTMP_VERSION) {
          throw new ProtocolError(`RTMP version ${this.c0c1[0]} is not supported`);
        }
      }
      this.handshakeReceived += take;
      offset += take;
      if (this.handshakeReceived < size) break;
      this.handshakeReceived = 0;
      if (this.phase === "c0c1") {
        this.answerC1(this.c0c1.subarray(1));
        this.phase = "c2";
      } else {
        this.phase = "chunks";
        this.arm("connect_timeout", CONNECT_DEADLINE_MS);
      }
    }
    return offset;
  }

  /** S0, S1 and S2. */
  private answerC1(c1: Buffer): void {
    const s1 = Buffer.alloc(HANDSHAKE_SIZE);
    // Time and a zero version: the plain handshake, which clients do not digest-check.
    randomBytes(HANDSHAKE_SIZE - 8).copy(s1, 8);
    const s2 = Buffer.from(c1);
    s2.writeUInt32BE(Math.floor(performance.now()) >>> 0, 4);
    this.socket.write(Buffer.concat([Buffer.from([RTMP_VERSION]), s1, s2]));
  }

  /** Chunks from `start` to the end of `data`: each header, then its payload into its message. */
  private readChunks(data: Buffer, start: number): void {
    let offset = start;
    while (offset < data.length && !this.closed && !this.ending) {
      const chunk = this.chunk;
      if (!chunk) {
        offset = this.readHeader(data, offset);
        continue;
      }
      const take = Math.min(chunk.remaining, data.length - offset);
      this.append(chunk.stream, data.subarray(offset, offset + take));
      offset += take;
      chunk.remaining -= take;
      if (chunk.remaining === 0) this.endChunk(chunk.stream);
    }
  }

  /**
   * The chunk header at `offset`, after the part of it an earlier read ended in, if one did.
   * Returns where it ends.
   */
  private readHeader(data: Buffer, offset: number): number {
    const tail = this.headerTail.length;
    const source =
      tail > 0
        ? Buffer.concat([this.headerTail, data.subarray(offset, offset + MAX_CHUNK_HEADER_BYTES)])
        : data;
    const header = this.parseHeader(source, tail > 0 ? 0 : offset);
    if (!header) {
      // Shorter than a header, so this is all that is left of the read.
      this.headerTail = Buffer.from(tail > 0 ? source : data.subarray(offset));
      return data.length;
    }
    this.headerTail = EMPTY;
    this.startChunk(header);
    return offset + header.size - tail;
  }

  /** The chunk header at `start` in `buf`, or undefined when `buf` ends inside it. */
  private parseHeader(buf: Buffer, start: number): ChunkHeader | undefined {
    let p = start;
    if (buf.length - p < 1) return undefined;
    const first = buf.readUInt8(p);
    const fmt = first >> 6;
    let csid = first & 0x3f;
    p += 1;
    if (csid === 0) {
      if (buf.length - p < 1) return undefined;
      csid = 64 + buf.readUInt8(p);
      p += 1;
    } else if (csid === 1) {
      if (buf.length - p < 2) return undefined;
      csid = 64 + buf.readUInt16LE(p);
      p += 2;
    }
    const stream = this.chunkStreams.get(csid);
    if (!stream && fmt !== 0) {
      throw new ProtocolError("A chunk stream must start with a full header");
    }
    const headerLength = fmt === 0 ? 11 : fmt === 1 ? 7 : fmt === 2 ? 3 : 0;
    if (buf.length - p < headerLength) return undefined;
    let timestamp = 0;
    let length = stream?.length ?? 0;
    let typeId = stream?.typeId ?? 0;
    let streamId = stream?.streamId ?? 0;
    if (fmt <= 2) {
      timestamp = buf.readUIntBE(p, 3);
      p += 3;
    }
    if (fmt <= 1) {
      length = buf.readUIntBE(p, 3);
      typeId = buf.readUInt8(p + 3);
      p += 4;
    }
    if (fmt === 0) {
      streamId = buf.readUInt32LE(p);
      p += 4;
    }
    const extended = fmt <= 2 ? timestamp === 0xffffff : stream?.extended === true;
    if (extended) {
      if (buf.length - p < 4) return undefined;
      if (fmt <= 2) timestamp = buf.readUInt32BE(p);
      p += 4;
    }
    return { size: p - start, fmt, csid, timestamp, length, typeId, streamId, extended };
  }

  /** Applies a header to its chunk stream; its payload, if it has one, is read next. */
  private startChunk(header: ChunkHeader): void {
    let stream = this.chunkStreams.get(header.csid);
    if (!stream) {
      if (this.chunkStreams.size >= MAX_CHUNK_STREAMS) {
        throw new ProtocolError("Too many chunk streams");
      }
      stream = {
        timestamp: 0,
        delta: 0,
        length: 0,
        typeId: 0,
        streamId: 0,
        extended: false,
        message: undefined,
        received: 0,
      };
      this.chunkStreams.set(header.csid, stream);
    }
    // A full or type 1/2 header starts a message; a type 3 header continues one, or starts
    // the next with the same header and delta.
    if (header.fmt !== 3 || !stream.message) {
      if (header.length > this.pendingLimit) {
        throw new ProtocolError(`Message of ${header.length} bytes is too large`);
      }
      // A message left unfinished on this chunk stream is dropped.
      this.pendingBytes -= stream.message?.length ?? 0;
      if (header.fmt === 0) {
        stream.timestamp = header.timestamp;
        stream.delta = 0;
      } else if (header.fmt === 3) {
        stream.timestamp = (stream.timestamp + stream.delta) >>> 0;
      } else {
        stream.delta = header.timestamp;
        stream.timestamp = (stream.timestamp + header.timestamp) >>> 0;
      }
      stream.length = header.length;
      stream.typeId = header.typeId;
      stream.streamId = header.streamId;
      stream.message = EMPTY;
      stream.received = 0;
    }
    stream.extended = header.extended;
    const remaining = Math.min(this.inChunkSize, stream.length - stream.received);
    if (remaining > 0) this.chunk = { stream, remaining };
    else this.endChunk(stream);
  }

  /**
   * Payload bytes for the message on `stream`. Its buffer doubles as they arrive, up to the
   * message's length, so it holds at most twice what has arrived.
   */
  private append(stream: ChunkStream, bytes: Buffer): void {
    let message = stream.message ?? EMPTY;
    const received = stream.received + bytes.length;
    if (received > message.length) {
      const size = Math.min(stream.length, Math.max(received, message.length * 2));
      this.pendingBytes += size - message.length;
      if (this.pendingBytes > this.pendingLimit) {
        throw new ProtocolError(`Unfinished messages past ${this.pendingLimit} bytes`);
      }
      const grown = Buffer.allocUnsafe(size);
      message.copy(grown, 0, 0, stream.received);
      message = grown;
      stream.message = grown;
    }
    bytes.copy(message, stream.received);
    stream.received = received;
  }

  /** A chunk's payload is in; the message it completes, if it completes one, is dispatched. */
  private endChunk(stream: ChunkStream): void {
    this.chunk = undefined;
    const message = stream.message;
    if (!message || stream.received < stream.length) return;
    this.pendingBytes -= message.length;
    stream.message = undefined;
    stream.received = 0;
    this.dispatch(stream.typeId, stream.streamId, stream.timestamp, message);
  }

  private dispatch(typeId: number, streamId: number, timestamp: number, message: Buffer): void {
    switch (typeId) {
      case MSG_SET_CHUNK_SIZE: {
        if (message.length < 4) throw new ProtocolError("Short Set Chunk Size");
        const size = message.readUInt32BE(0) & 0x7fffffff;
        if (size < 1 || size > MAX_CHUNK_SIZE) throw new ProtocolError(`Chunk size ${size}`);
        this.inChunkSize = size;
        return;
      }
      case MSG_ABORT:
        if (message.length >= 4) {
          const stream = this.chunkStreams.get(message.readUInt32BE(0));
          if (stream?.message) {
            this.pendingBytes -= stream.message.length;
            stream.message = undefined;
            stream.received = 0;
          }
        }
        return;
      case MSG_WINDOW_ACK_SIZE:
        if (message.length >= 4) this.peerWindowAckSize = message.readUInt32BE(0);
        return;
      case MSG_USER_CONTROL:
        if (message.length >= 6 && message.readUInt16BE(0) === USER_PING_REQUEST) {
          const pong = Buffer.alloc(6);
          pong.writeUInt16BE(USER_PING_RESPONSE, 0);
          message.copy(pong, 2, 2, 6);
          this.send(CONTROL_CHUNK_STREAM, MSG_USER_CONTROL, 0, pong);
        }
        return;
      case MSG_VIDEO:
        this.onVideo(timestamp, message);
        return;
      case MSG_AUDIO:
        this.onAudio(timestamp, message);
        return;
      case MSG_AMF0_COMMAND:
        this.onCommand(streamId, decodeAmf0(message));
        return;
      case MSG_AMF3_COMMAND:
        // An AMF3 command message holds AMF0 values after a format byte of 0.
        if (message[0] === 0) this.onCommand(streamId, decodeAmf0(message.subarray(1)));
        return;
      default:
        // Acknowledgements, peer bandwidth, data (`onMetaData`), shared objects and
        // aggregates: nothing the relay uses.
        return;
    }
  }

  private onCommand(streamId: number, values: Amf0Value[]): void {
    const [name, transaction] = values;
    if (typeof name !== "string") return;
    const txn = typeof transaction === "number" ? transaction : 0;
    if (!this.connected && name !== "connect") {
      throw new ProtocolError(`${name} before connect`);
    }
    switch (name) {
      case "connect": {
        if (this.connected) return;
        this.connected = true;
        this.arm("publish_timeout", PUBLISH_DEADLINE_MS);
        const options = values[2];
        const encoding =
          options !== null && typeof options === "object" && !Array.isArray(options)
            ? (options as Record<string, Amf0Value>).objectEncoding
            : undefined;
        const ack = Buffer.alloc(4);
        ack.writeUInt32BE(WINDOW_ACK_SIZE);
        this.send(CONTROL_CHUNK_STREAM, MSG_WINDOW_ACK_SIZE, 0, ack);
        const bandwidth = Buffer.alloc(5);
        bandwidth.writeUInt32BE(WINDOW_ACK_SIZE);
        bandwidth[4] = 2; // Dynamic.
        this.send(CONTROL_CHUNK_STREAM, MSG_SET_PEER_BANDWIDTH, 0, bandwidth);
        const chunkSize = Buffer.alloc(4);
        chunkSize.writeUInt32BE(OUT_CHUNK_SIZE);
        this.send(CONTROL_CHUNK_STREAM, MSG_SET_CHUNK_SIZE, 0, chunkSize);
        this.outChunkSize = OUT_CHUNK_SIZE;
        this.command(
          0,
          "_result",
          txn,
          { fmsVer: "FMS/3,0,1,123", capabilities: 31 },
          {
            level: "status",
            code: "NetConnection.Connect.Success",
            description: "Connection succeeded.",
            objectEncoding: typeof encoding === "number" ? encoding : 0,
          },
        );
        return;
      }
      case "releaseStream":
      case "FCPublish":
        if (txn > 0) this.command(0, "_result", txn, null);
        return;
      case "createStream":
        this.command(0, "_result", txn, null, PUBLISH_STREAM_ID);
        return;
      case "publish":
        this.onPublish(streamId, values[3]);
        return;
      case "FCUnpublish":
      case "deleteStream":
      case "closeStream":
        if (this.sink) {
          log.info("live_stream.publish_ended", { stream: this.sink.name });
          this.sink.end("publisher_left");
          this.sink = undefined;
        }
        return;
      case "play":
      case "play2":
        this.status(
          streamId,
          "error",
          "NetStream.Play.Failed",
          "This server only takes publishes.",
        );
        this.metrics?.record(
          "server.live_stream_refused",
          {},
          { reason: "play_refused", ingest: "rtmp" },
        );
        this.closeAfterWrite("play_refused");
        return;
      default:
        return;
    }
  }

  private onPublish(streamId: number, rawName: Amf0Value): void {
    if (this.sink) throw new ProtocolError("A connection publishes once");
    // A publish name may carry a query (`key?vhost=…`); the key is the part before it.
    const key = typeof rawName === "string" ? (rawName.split("?")[0] ?? "") : "";
    const sink = this.relay.publish(key, "rtmp", () => this.destroy("stream_closed"));
    if ("reason" in sink) {
      this.refused(sink);
      this.metrics?.record(
        "server.live_stream_refused",
        {},
        { reason: sink.reason, ingest: "rtmp" },
      );
      const { code, description } = refusalStatus(sink);
      this.status(streamId, "error", code, description);
      this.closeAfterWrite();
      return;
    }
    this.sink = sink;
    clearTimeout(this.deadline);
    this.socket.setTimeout(IDLE_TIMEOUT_MS);
    log.info("live_stream.publish_started", { stream: sink.name });
    this.status(streamId, "status", "NetStream.Publish.Start", `Publishing ${sink.name}.`);
  }

  private onVideo(timestamp: number, message: Buffer): void {
    const sink = this.sink;
    if (!sink) return;
    const tag = parseVideoTag(message);
    switch (tag.kind) {
      case "config":
        sink.config(tag.codec, tag.record);
        return;
      case "frame":
        sink.frame(tag.codec, tag.keyframe, timestamp, tag.cts, tag.data);
        return;
      case "none":
        return;
      case "unsupported":
        log.warn("live_stream.unsupported_video", { stream: sink.name, detail: tag.detail });
        this.destroy("unsupported_video");
        return;
    }
  }

  private onAudio(timestamp: number, message: Buffer): void {
    const sink = this.sink;
    if (!sink) return;
    const tag = parseAudioTag(message);
    switch (tag.kind) {
      case "config":
        sink.audioConfig(tag.codec, tag.record);
        return;
      case "frame":
        sink.audioFrame(tag.codec, timestamp, tag.data);
        return;
      case "none":
        return;
      case "unsupported":
        sink.audioRefused(tag.detail);
        return;
    }
  }

  /** Acknowledges the publisher's bytes each time a window of them has arrived. */
  private acknowledge(): void {
    if (this.peerWindowAckSize <= 0 || this.phase !== "chunks") return;
    if (this.bytesReceived - this.lastAck < this.peerWindowAckSize) return;
    this.lastAck = this.bytesReceived;
    const sequence = Buffer.alloc(4);
    sequence.writeUInt32BE(this.bytesReceived >>> 0);
    this.send(CONTROL_CHUNK_STREAM, MSG_ACK, 0, sequence);
  }

  private command(streamId: number, ...values: Amf0Encodable[]): void {
    this.send(COMMAND_CHUNK_STREAM, MSG_AMF0_COMMAND, streamId, encodeAmf0(values));
  }

  private status(streamId: number, level: string, code: string, description: string): void {
    this.send(
      STATUS_CHUNK_STREAM,
      MSG_AMF0_COMMAND,
      streamId,
      encodeAmf0(["onStatus", 0, null, { level, code, description }]),
    );
  }

  /** One message as chunks: a full header, then type 3 continuation headers. */
  private send(csid: number, typeId: number, streamId: number, payload: Buffer): void {
    if (this.closed) return;
    const parts: Buffer[] = [];
    const header = Buffer.alloc(12);
    header[0] = csid;
    header.writeUIntBE(payload.length, 4, 3);
    header[7] = typeId;
    header.writeUInt32LE(streamId, 8);
    parts.push(header);
    for (let offset = 0; offset < payload.length; offset += this.outChunkSize) {
      if (offset > 0) parts.push(Buffer.from([0xc0 | csid]));
      parts.push(payload.subarray(offset, offset + this.outChunkSize));
    }
    this.socket.write(Buffer.concat(parts));
  }

  /**
   * Half-closes after the answer and waits for the publisher to hang up. Destroying at once,
   * with its later bytes unread, would reset the connection, and a reset can drop the answer
   * before the publisher reads it.
   */
  private closeAfterWrite(reason?: CloseReason): void {
    this.ending = true;
    this.socket.end();
    setTimeout(() => this.destroy(reason), REFUSAL_LINGER_MS).unref();
  }
}
