/**
 * The defined live streams, their publish keys, and whether each is paused, in
 * `<dataDir>/live-streams.json` (0600). Only the owner adds and removes streams (`oppi stream
 * add|remove`, through the local socket); the owner and paired devices pause and resume them. A
 * damaged file is never rewritten from nothing: reads fail until it is repaired.
 *
 * Streams a plugin adds are not here: `LiveStreams` holds them in memory (`newLiveStream`), and
 * they count toward the names and the cap of every add.
 */
import { randomBytes } from "node:crypto";
import { existsSync, lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { HttpStatusError } from "../shared/http-status-error.js";
import { isRecord } from "../shared/json-shape.js";
import { writeFileAtomic } from "../storage/atomic-file.js";

export const LIVE_STREAM_NAME_PATTERN = /^[a-z0-9][a-z0-9-]{0,31}$/;
export const MAX_LIVE_STREAMS = 32;

/**
 * Who started a stream or a publish (`LiveStreamOrigin` without the names, which are read when
 * listed, so a renamed session shows its name now).
 */
export type StreamOrigin =
  | { kind: "owner" }
  | { kind: "session"; sessionId: string }
  | { kind: "plugin"; sessionId?: string };

export interface StoredLiveStream {
  name: string;
  /** `<name>-<22 base64url characters>`: the publish name a producer puts in its RTMP URL. */
  key: string;
  createdAt: number;
  /** Stopped: the key publishes nothing until the stream is resumed. */
  paused: boolean;
  /** Who added it; absent for a stream added before Oppi kept it. */
  origin?: StreamOrigin;
}

export class LiveStreamStoreError extends HttpStatusError {}

/** `value` as a stored origin, or undefined when it is not one. */
function storedOrigin(value: unknown): StreamOrigin | undefined {
  if (!isRecord(value)) return undefined;
  if (value.kind === "owner") return { kind: "owner" };
  if (value.kind === "session" && typeof value.sessionId === "string" && value.sessionId)
    return { kind: "session", sessionId: value.sessionId };
  return undefined;
}

/** A new stream named `name` beside `existing`, with a fresh key; throws when it may not be. */
export function newLiveStream(
  name: string,
  existing: readonly { name: string }[],
  origin: StreamOrigin,
): StoredLiveStream {
  if (!LIVE_STREAM_NAME_PATTERN.test(name)) {
    throw new LiveStreamStoreError(
      400,
      "A stream name is 1–32 lowercase letters, digits and hyphens, starting with a letter or digit",
    );
  }
  if (existing.some((stream) => stream.name === name)) {
    throw new LiveStreamStoreError(409, `Stream ${name} already exists`);
  }
  if (existing.length >= MAX_LIVE_STREAMS) {
    throw new LiveStreamStoreError(400, `A server keeps at most ${MAX_LIVE_STREAMS} streams`);
  }
  return {
    name,
    key: `${name}-${randomBytes(16).toString("base64url")}`,
    createdAt: Date.now(),
    paused: false,
    origin,
  };
}

export class LiveStreamStore {
  private readonly path: string;

  constructor(dataDir: string) {
    this.path = join(dataDir, "live-streams.json");
  }

  list(): StoredLiveStream[] {
    if (!existsSync(this.path)) return [];
    try {
      const stat = lstatSync(this.path);
      if (!stat.isFile()) throw Error();
      const value: unknown = JSON.parse(readFileSync(this.path, "utf8"));
      if (!isRecord(value) || value.version !== 1 || !Array.isArray(value.streams)) throw Error();
      const streams = value.streams.map((item: unknown): StoredLiveStream => {
        if (
          !isRecord(item) ||
          typeof item.name !== "string" ||
          !LIVE_STREAM_NAME_PATTERN.test(item.name) ||
          typeof item.key !== "string" ||
          item.key.length < 16 ||
          typeof item.createdAt !== "number" ||
          (item.paused !== undefined && typeof item.paused !== "boolean") ||
          (item.origin !== undefined && !storedOrigin(item.origin))
        ) {
          throw Error();
        }
        const origin = storedOrigin(item.origin);
        return {
          name: item.name,
          key: item.key,
          createdAt: item.createdAt,
          paused: item.paused === true,
          ...(origin ? { origin } : {}),
        };
      });
      if (new Set(streams.map((stream) => stream.name)).size !== streams.length) throw Error();
      return streams;
    } catch {
      throw new LiveStreamStoreError(503, "Live streams unavailable; repair live-streams.json");
    }
  }

  /**
   * Adds stream `name` for `origin`; `others` are the streams kept elsewhere, which its name and
   * the cap count.
   */
  add(
    name: string,
    origin: StreamOrigin,
    others: readonly { name: string }[] = [],
  ): StoredLiveStream {
    const streams = this.list();
    const stream = newLiveStream(name, [...streams, ...others], origin);
    this.persist([...streams, stream]);
    return stream;
  }

  /** Pauses or resumes stream `name`; undefined when no stream has that name. */
  setPaused(name: string, paused: boolean): StoredLiveStream | undefined {
    const streams = this.list();
    const stream = streams.find((candidate) => candidate.name === name);
    if (!stream || stream.paused === paused) return stream;
    const changed = { ...stream, paused };
    this.persist(streams.map((candidate) => (candidate.name === name ? changed : candidate)));
    return changed;
  }

  /** False when no stream has that name. */
  remove(name: string): boolean {
    const streams = this.list();
    const remaining = streams.filter((stream) => stream.name !== name);
    if (remaining.length === streams.length) return false;
    this.persist(remaining);
    return true;
  }

  private persist(streams: StoredLiveStream[]): void {
    try {
      writeFileAtomic(this.path, JSON.stringify({ version: 1, streams }), { durable: true });
    } catch {
      throw new LiveStreamStoreError(503, "Live streams unavailable; write failed");
    }
  }
}
