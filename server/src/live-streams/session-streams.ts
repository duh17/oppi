/**
 * Which live streams each Session publishes, for the built-in Live chat view
 * (`plugins/live-streams`). A stream is a Session's while its publish names that Session
 * (`publisher.sessionId`: its `oppi stream add` or `show`, or a plugin in it), and for
 * `ENDED_PUBLISH_KEPT_MS` after that publish ends, so a producer that restarts (at a new size, say)
 * keeps the chat's pill and an open drawer instead of closing them for a moment. A stream that
 * was stopped (paused) or removed goes at once.
 *
 * The server calls `changed` with each change `LiveStreams` reports, which comes once per turn.
 */
import type { LiveStreamSummary } from "../types.js";
import { SHOW_CLAIM_IDLE_MS } from "./live-streams.js";

/**
 * How long a Session keeps a stream whose publish ended: the minute in which the producer's
 * reconnect is still the Session's (`SHOW_CLAIM_IDLE_MS`).
 */
export const ENDED_PUBLISH_KEPT_MS = SHOW_CLAIM_IDLE_MS;

/** One stream of a Session: live, or its publish ended under `ENDED_PUBLISH_KEPT_MS` ago. */
export interface SessionStream {
  readonly name: string;
  readonly live: boolean;
}

/** `oppiHost().sessionStreams()`: the live streams each Session publishes. */
export interface OppiSessionStreams {
  /** The streams `sessionId` publishes, or published under a minute ago, by name. */
  of(sessionId: string): readonly SessionStream[];
  /** Calls `changed` whenever a stream's publish starts, ends, or changes Session. Returns its stop. */
  follow(changed: () => void): () => void;
}

export class SessionStreams implements OppiSessionStreams {
  /** Each live publish that names a Session, by stream. */
  private live = new Map<string, string>();
  /** Each Session publish that ended under `ENDED_PUBLISH_KEPT_MS` ago, by stream. */
  private readonly ended = new Map<string, { sessionId: string; at: number }>();
  private readonly followers = new Set<() => void>();
  private expiry: NodeJS.Timeout | undefined;

  constructor(
    private readonly list: () => readonly LiveStreamSummary[],
    private readonly now: () => number = Date.now,
  ) {}

  /** The streams changed: note whose each publish is, and tell the followers. */
  changed(): void {
    const now = this.now();
    const streams = new Map(this.list().map((stream) => [stream.name, stream]));
    const live = new Map<string, string>();
    for (const stream of streams.values())
      if (stream.live && stream.publisher?.sessionId)
        live.set(stream.name, stream.publisher.sessionId);
    for (const [name, sessionId] of this.live)
      if (!live.has(name)) this.ended.set(name, { sessionId, at: now });
    for (const name of this.ended.keys()) {
      const stream = streams.get(name);
      if (!stream || stream.paused || live.has(name)) this.ended.delete(name);
    }
    this.live = live;
    this.expire(now);
    for (const follower of this.followers) follower();
  }

  of(sessionId: string): readonly SessionStream[] {
    const now = this.now();
    const streams: SessionStream[] = [];
    for (const [name, owner] of this.live)
      if (owner === sessionId) streams.push({ name, live: true });
    for (const [name, ended] of this.ended)
      if (ended.sessionId === sessionId && now - ended.at < ENDED_PUBLISH_KEPT_MS)
        streams.push({ name, live: false });
    return streams.sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));
  }

  follow(changed: () => void): () => void {
    this.followers.add(changed);
    return () => {
      this.followers.delete(changed);
    };
  }

  /** Server shutdown: no timer outlives it. */
  close(): void {
    clearTimeout(this.expiry);
    this.expiry = undefined;
    this.followers.clear();
  }

  /** Drops what ended long enough ago, and wakes to drop the rest, telling the followers then. */
  private expire(now: number): void {
    for (const [name, ended] of this.ended)
      if (now - ended.at >= ENDED_PUBLISH_KEPT_MS) this.ended.delete(name);
    clearTimeout(this.expiry);
    this.expiry = undefined;
    if (this.ended.size === 0) return;
    const next =
      Math.min(...[...this.ended.values()].map((ended) => ended.at)) + ENDED_PUBLISH_KEPT_MS;
    this.expiry = setTimeout(
      () => {
        this.expiry = undefined;
        this.expire(this.now());
        for (const follower of this.followers) follower();
      },
      Math.max(0, next - now),
    );
    this.expiry.unref?.();
  }
}

/** The running server's, for plugins; one process-wide slot like the Usage one. */
let served: OppiSessionStreams | undefined;

export function sessionStreamsForPlugins(): OppiSessionStreams | undefined {
  return served;
}

/** Serves `streams` to plugins (`oppiHost().sessionStreams()`). */
export function serveSessionStreamsToPlugins(streams: OppiSessionStreams): void {
  served = streams;
}
