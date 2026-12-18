// Live streams: a local program publishes RTMP to the server's loopback ingest, and paired
// devices watch it over `WS /media/v1/streams/{name}`. View only. Fixtures:
// `protocol/live-streams.json` (server `live-streams-fixtures.test.ts`, Apple
// `LiveStreamProtocolTests`).

/** Lowercase letters, digits and hyphens, 1–32 characters, starting with a letter or digit. */
export type LiveStreamName = string;

/** A video codec a stream carries; the media header names it by number (`live-streams/media-frame.ts`). */
export type LiveStreamCodec = "h264" | "hevc";

/** The audio codec a stream may carry beside its video: AAC, as standard RTMP carries it. */
export type LiveStreamAudioCodec = "aac";

/**
 * Who started a stream, or the publish into it now, so the owner always knows what the Mac
 * streams. Attribution, not authentication: the CLI reports the session it runs in from the
 * environment Oppi sets in a tool call's shell (`OPPI_CALLER_SESSION_ID`).
 * - `owner`: the owner, from the app or `oppi stream` outside any session.
 * - `session`: a session's tool call ran `oppi stream add`, or `oppi stream show`.
 * - `plugin`: a plugin published into it (`oppiHost().liveStreams`), from a session's tool call
 *   or hook when `sessionId` is present.
 */
export interface LiveStreamOrigin {
  kind: "owner" | "session" | "plugin";
  sessionId?: string;
  /** The session's name now; absent when it has none or is gone. */
  sessionName?: string;
  /** The name of the Agent the session runs; absent for a session without one. */
  agentName?: string;
}

/** What a paired device sees of one stream (`GET /media/v1/streams`). */
export interface LiveStreamSummary {
  name: LiveStreamName;
  /** A publisher is connected. */
  live: boolean;
  /**
   * Stopped (Stop stream in the app, `oppi stream pause`): its publish ended, and its key
   * publishes nothing until it is resumed. Kept across restarts.
   */
  paused: boolean;
  /** The codec of the last configuration the publisher sent; absent before one. */
  codec?: LiveStreamCodec;
  /** Devices watching now. */
  viewers: number;
  /** Who added the stream; absent for one added before Oppi kept it. */
  origin?: LiveStreamOrigin;
  /**
   * While `live`: who started this publish. A plugin's publish is the plugin's; a program's
   * (RTMP) counts as the session that showed the stream (`oppi stream show`) just before or
   * during it, else as `origin`.
   */
  publisher?: LiveStreamOrigin;
}

/**
 * What the owner sees (the local socket: `oppi stream list`): the publish URL too. The key is a
 * local publish name, not an Oppi credential: it grants no read access and never goes to a
 * device.
 */
export interface LiveStreamOwnerSummary extends LiveStreamSummary {
  /** `rtmp://127.0.0.1:<port>/live/<key>`. */
  url: string;
  createdAt: number;
  /** Local programs reading it now (`oppi stream read`); not counted in `viewers`. */
  readers: number;
}

/**
 * Why the server ended a local read (`GET /media/v1/streams/{name}/flv`), in its
 * `X-Oppi-Read-End` trailer. `ended`: the publish ended; `paused`: it was stopped; `changed`: the
 * publisher sent a new configuration (a new resolution or codec), so one read stays one coherent
 * file. `removed`, `off`: as for a viewer; `closed`: the server is stopping.
 */
export type LiveStreamReadEndReason = "ended" | "paused" | "changed" | "removed" | "off" | "closed";

/**
 * One line of `GET /media/v1/streams/{name}/watchers` (owner, `oppi stream watch`), JSON lines:
 * the stream's watchers now, then again at each change. Watchers are the devices watching it and
 * the local programs reading it.
 */
export interface LiveStreamWatchersLine {
  name: LiveStreamName;
  watchers: number;
}

/** The loopback RTMP listener, as the owner sees it. */
export interface LiveStreamIngestStatus {
  /** The Live Streams switch is on. */
  enabled: boolean;
  /** The listener is bound. It binds only while the switch is on and a stream exists. */
  listening: boolean;
  port: number;
  /** Why it is not listening while it should, such as a port in use. */
  error?: string;
}

/** `GET /media/v1/streams`. `ingest` is present for the owner only. */
export interface LiveStreamListResponse {
  streams: LiveStreamSummary[] | LiveStreamOwnerSummary[];
  ingest?: LiveStreamIngestStatus;
}

/** `POST /media/v1/streams` (owner): `{ name }` answers 201 with the new stream. */
export interface LiveStreamCreateResponse {
  stream: LiveStreamOwnerSummary;
  ingest: LiveStreamIngestStatus;
}

/**
 * `POST /media/v1/streams/{name}/pause` and `/resume` (the owner and paired devices): the
 * stream after the change, as the caller may see it, so a device's answer has no publish URL.
 */
export interface LiveStreamPauseResponse {
  stream: LiveStreamSummary | LiveStreamOwnerSummary;
}

/** Why the server ends a viewer's socket for good: the stream was removed, or the switch is off. */
export type LiveStreamEndReason = "removed" | "off";

/**
 * Server → app control frames on `WS /media/v1/streams/{name}` (text). Media are binary frames:
 * a 24-byte header, then a decoder configuration record or one access unit
 * (`live-streams/media-frame.ts`). A socket that closes without `ended` is transient: the app
 * reconnects. A paused stream keeps its viewers: they hear the pause and the resume as `state`.
 *
 * A viewer gets video and no audio until it says otherwise (`LiveStreamClientMessage`), so an
 * app that predates audio gets what it always got.
 */
export type LiveStreamServerMessage =
  /**
   * First frame. `live`: a publisher is connected; its configuration and frames follow.
   * `paused`: the stream is stopped, so nothing publishes until it is resumed. `audio`: the
   * publish carries audio a viewer can subscribe to; absent from a server that predates audio.
   */
  | { type: "hello"; v: 1; name: LiveStreamName; live: boolean; paused: boolean; audio: boolean }
  /**
   * The publish's audio came (`audio: true`, its publisher sent an AAC configuration) after
   * `hello` or the `state` that said it went live. A publish starts without audio, and ends with
   * its `state`.
   */
  | { type: "tracks"; audio: boolean }
  /**
   * The publisher connected (`live: true`) or left (`live: false`), or the stream was paused
   * (`paused: true`, its publish ended with it) or resumed.
   */
  | { type: "state"; live: boolean; paused: boolean }
  /** Terminal: the socket closes next and the app does not reconnect. */
  | { type: "ended"; reason: LiveStreamEndReason };

/**
 * App → server control frames on `WS /media/v1/streams/{name}` (text), besides `auth_renew`.
 * `subscribe` says which tracks this viewer gets from now on; a field left out keeps its value.
 * Before any, a viewer gets video and no audio. Video turned on again starts at the stream's
 * configuration and cached keyframe group, as a join does; audio starts at its configuration.
 */
export type LiveStreamClientMessage = { type: "subscribe"; video?: boolean; audio?: boolean };
