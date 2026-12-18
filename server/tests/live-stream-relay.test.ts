import { describe, expect, it } from "vitest";

import { FlvStreamReader } from "../src/live-streams/flv-stream.js";
import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import {
  GOP_CACHE_MAX_BYTES,
  LiveStreamRelay,
  MAX_BACKLOG_BYTES,
  MIN_BACKLOG_BYTES,
  type PublishSink,
  type StreamReader,
  type ViewerSocket,
} from "../src/live-streams/relay.js";
import { ServerTelemetry } from "../src/telemetry/server-telemetry.js";
import type { LiveStreamReadEndReason, TelemetryEventRecord } from "../src/types.js";

/** A viewer socket whose backlog the test sets, as a slow network would. */
class FakeViewer implements ViewerSocket {
  readyState = 1;
  bufferedAmount = 0;
  readonly sent: (Buffer | string)[] = [];
  closed: { code?: number; reason?: string } | undefined;

  send(data: Buffer | string): void {
    this.sent.push(data);
  }

  close(code?: number, reason?: string): void {
    this.closed = { code, reason };
    this.readyState = 3;
  }

  /**
   * What arrived, in order: control frames by type, video by kind and sequence, audio as
   * `aconfig` and `A` with its sequence.
   */
  log(): string[] {
    return this.sent.map((item) => {
      if (typeof item === "string") {
        const message = JSON.parse(item) as {
          type: string;
          live?: boolean;
          reason?: string;
          audio?: boolean;
        };
        return message.type === "state"
          ? `state:${message.live}`
          : message.type === "ended"
            ? `ended:${message.reason}`
            : message.type === "tracks"
              ? `tracks:${message.audio}`
              : message.type;
      }
      const header = readMediaFrameHeader(item);
      if (header.codec === "aac") return header.config ? "aconfig" : `A${header.sequence}`;
      return header.config ? "config" : `${header.keyframe ? "K" : "P"}${header.sequence}`;
    });
  }

  mediaBytes(codec?: string): number {
    return this.sent.reduce(
      (total, item) =>
        total +
        (typeof item === "string" || (codec && readMediaFrameHeader(item).codec !== codec)
          ? 0
          : item.length),
      0,
    );
  }
}

const RECORD = Buffer.from([1, 0x64, 0, 0x1f, 0xff]);
/** AAC-LC, 44.1 kHz, stereo. */
const AUDIO_RECORD = Buffer.from([0x12, 0x10]);

function relayWith(clock: { now: number }): { relay: LiveStreamRelay; sink: PublishSink } {
  const relay = new LiveStreamRelay({ now: () => clock.now });
  relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
  const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {});
  if ("reason" in sink) throw new Error(sink.reason);
  return { relay, sink };
}

function frame(sink: PublishSink, keyframe: boolean, bytes = 100, dts = 0): void {
  sink.frame("h264", keyframe, dts, 0, Buffer.alloc(bytes, keyframe ? 0x65 : 0x41));
}

function sound(sink: PublishSink, dts = 0, bytes = 300): void {
  sink.audioFrame("aac", dts, Buffer.alloc(bytes, 0x21));
}

describe("LiveStreamRelay", () => {
  it("starts a late joiner at the cached keyframe with the configuration first", () => {
    const clock = { now: 1_000 };
    const { relay, sink } = relayWith(clock);
    sink.config("h264", RECORD);
    frame(sink, true);
    frame(sink, false);
    frame(sink, true);
    frame(sink, false);
    frame(sink, false);

    const late = new FakeViewer();
    relay.watch("sim", late);
    // The group from the last keyframe only, so the first picture decodes at once.
    expect(late.log()).toEqual(["hello", "config", "K2", "P3", "P4"]);

    frame(sink, false);
    expect(late.log().at(-1)).toBe("P5");
  });

  it("counts viewers and local readers as a stream's watchers, and says each time that may change", () => {
    const heard: string[] = [];
    const relay = new LiveStreamRelay({ audience: (name) => heard.push(name) });
    relay.define([
      { name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" },
      { name: "other", key: "other-key-aaaaaaaaaaaaaaaaaaaa" },
    ]);
    const count = () => [relay.watchers("sim"), heard.splice(0)];
    const unwatch = relay.watch("sim", new FakeViewer())!;
    expect(count()).toEqual([1, ["sim"]]);
    const unread = relay.read("sim", new FakeReader())!;
    expect(count()).toEqual([2, ["sim"]]);
    relay.watch("other", new FakeViewer());
    expect(count()).toEqual([2, ["other"]]);
    unwatch();
    unwatch();
    expect(count()).toEqual([1, ["sim"]]);
    unread();
    expect(count()).toEqual([0, ["sim"]]);

    // The relay ending them counts too: the switch going off, and a removed stream.
    relay.watch("sim", new FakeViewer());
    relay.read("sim", new FakeReader());
    heard.splice(0);
    relay.endAll("off");
    expect(relay.watchers("sim")).toBe(0);
    expect(new Set(heard.splice(0))).toEqual(new Set(["sim", "other"]));
    relay.watch("sim", new FakeViewer());
    heard.splice(0);
    relay.define([{ name: "other", key: "other-key-aaaaaaaaaaaaaaaaaaaa" }]);
    expect([relay.watchers("sim"), heard]).toEqual([0, ["sim"]]);
  });

  it("holds a joiner with no cached group until the next keyframe", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    frame(sink, false);
    frame(sink, false);
    frame(sink, true);
    frame(sink, false);
    expect(viewer.log()).toEqual(["hello", "config", "K2", "P3"]);
  });

  it("drops a slow viewer to the next keyframe and never queues past its cap", () => {
    const clock = { now: 0 };
    const { relay, sink } = relayWith(clock);
    sink.config("h264", RECORD);
    const slow = new FakeViewer();
    const fast = new FakeViewer();
    relay.watch("sim", slow);
    relay.watch("sim", fast);
    frame(sink, true, 1000);
    frame(sink, false, 1000);

    // The network stalls: the socket holds nearly a backlog cap already.
    slow.bufferedAmount = MIN_BACKLOG_BYTES - 500;
    const sentBefore = slow.sent.length;
    frame(sink, false, 1000);
    frame(sink, false, 1000);
    expect(slow.sent.length).toBe(sentBefore);

    // It drains, but the P-frames it missed broke the chain: nothing until a keyframe.
    slow.bufferedAmount = 0;
    frame(sink, false, 1000);
    expect(slow.sent.length).toBe(sentBefore);
    frame(sink, true, 1000);
    frame(sink, false, 1000);
    expect(slow.log().slice(sentBefore)).toEqual(["K5", "P6"]);
    // The fast viewer saw every frame.
    expect(fast.log().filter((entry) => /^[KP]/.test(entry))).toHaveLength(7);
  });

  it("bounds every viewer's backlog by about a second of the stream", () => {
    const clock = { now: 0 };
    const { relay, sink } = relayWith(clock);
    sink.config("h264", RECORD);
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    // About 8 Mbit/s for three seconds to a viewer that never drains: all it is sent stays queued.
    const frameBytes = 33_000 + 24;
    const secondOfStream = 31 * frameBytes;
    let queued = 0;
    for (let index = 0; index < 90; index++) {
      clock.now = index * 33;
      const before = viewer.mediaBytes();
      frame(sink, index % 10 === 0, 33_000);
      queued += viewer.mediaBytes() - before;
      viewer.bufferedAmount = queued;
    }
    // Past the floor once the relay knows the rate, and never past a second of the stream.
    expect(queued).toBeGreaterThan(MIN_BACKLOG_BYTES);
    expect(queued).toBeLessThanOrEqual(Math.min(MAX_BACKLOG_BYTES, secondOfStream));
  });

  it("gives an idle viewer the next keyframe even when it is larger than the backlog cap", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    // A joiner with no cached group waits for a keyframe; a scene change makes it big, on a
    // stream that was static, so its cap is the floor.
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    frame(sink, true, MIN_BACKLOG_BYTES + 100_000);
    frame(sink, false, 1000);
    expect(viewer.log()).toEqual(["hello", "config", "K0", "P1"]);
  });

  it("lets a joiner drain its cached group without dropping the next frames", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    frame(sink, true, 600_000);
    frame(sink, false, 1000);
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    // Most of the burst is still queued when the next frame comes: over the plain cap.
    viewer.bufferedAmount = 590_000;
    frame(sink, false, 1000);
    expect(viewer.log()).toEqual(["hello", "config", "K0", "P1", "P2"]);
  });

  it("stops caching a group past its cap, so joiners wait for the next keyframe", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    frame(sink, true, 1000);
    for (let index = 0; index < 9; index++) frame(sink, false, GOP_CACHE_MAX_BYTES / 8);
    const late = new FakeViewer();
    relay.watch("sim", late);
    expect(late.log()).toEqual(["hello", "config"]);

    // A keyframe past the cap on its own is not kept either.
    frame(sink, true, GOP_CACHE_MAX_BYTES);
    const later = new FakeViewer();
    relay.watch("sim", later);
    expect(later.log()).toEqual(["hello", "config"]);
  });

  it("sends a new configuration to every viewer and restarts them at a keyframe", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    frame(sink, true);
    sink.config("h264", RECORD); // A repeated header changes nothing.
    frame(sink, false);
    sink.config("h264", Buffer.from([1, 0x64, 0, 0x28, 0xff]));
    frame(sink, false);
    frame(sink, true);
    expect(viewer.log()).toEqual(["hello", "config", "K0", "P1", "config", "K3"]);
  });

  it("refuses an unknown key and a second publisher, and reports the publisher leaving", () => {
    const relay = new LiveStreamRelay();
    relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
    expect(relay.publish("", "rtmp", () => {})).toEqual({ reason: "unknown_key" });
    expect(relay.publish("sim-key-wrong", "rtmp", () => {})).toEqual({ reason: "unknown_key" });
    const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {});
    expect("reason" in sink).toBe(false);
    expect(relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {})).toEqual({
      reason: "busy",
      name: "sim",
    });

    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    (sink as PublishSink).end("publisher_left");
    expect(viewer.log()).toEqual(["hello", "state:false"]);
    expect(relay.list()).toEqual([{ name: "sim", live: false, paused: false, viewers: 1 }]);
  });

  it("records each publish once when it ends: its frames, viewers, relayed bytes and skips", () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const clock = { now: 10_000 };
    const relay = new LiveStreamRelay({ now: () => clock.now, metrics });
    relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
    const early = new FakeViewer();
    relay.watch("sim", early);
    const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    sink.config("h264", RECORD);
    frame(sink, true, 1000);
    const late = new FakeViewer();
    relay.watch("sim", late);
    frame(sink, false, 1000);
    // The early viewer's link stalls past its cap: it skips to the next keyframe.
    early.bufferedAmount = MIN_BACKLOG_BYTES;
    frame(sink, false, 1000);
    clock.now += 4_000;
    sink.end("idle_timeout");
    sink.end("publisher_left");
    // The removal that follows has no publish left to record.
    relay.define([]);
    metrics.flush();

    const publishes = written.filter((record) => record.name === "server.live_stream_publish");
    expect(publishes).toHaveLength(1);
    expect(publishes[0]?.tags).toEqual({
      reason: "idle_timeout",
      ingest: "rtmp",
      video_codec: "h264",
    });
    expect(publishes[0]?.fields).toEqual({
      duration_ms: 4_000,
      frames: 3,
      ingest_bytes: 3_000,
      audio_frames: 0,
      audio_ingest_bytes: 0,
      viewer_joins: 2,
      viewers_peak: 2,
      sent_bytes: early.mediaBytes() + late.mediaBytes(),
      viewer_skips: 1,
      reader_joins: 0,
      readers_peak: 0,
      read_bytes: 0,
      reader_skips: 0,
    });
    expect(JSON.stringify(publishes[0])).not.toContain("sim");
  });

  it("records a publish the server closed when its stream is removed", () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const relay = new LiveStreamRelay({ metrics });
    relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
    relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "plugin", () => {});
    relay.define([]);
    metrics.flush();
    expect(written.map((record) => [record.name, record.tags.reason])).toEqual([
      ["server.live_stream_publish", "stream_closed"],
    ]);
  });

  it("ends viewers and drops the publisher when a stream is removed or the switch goes off", () => {
    const relay = new LiveStreamRelay();
    relay.define([
      { name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" },
      { name: "desk", key: "desk-key-aaaaaaaaaaaaaaaaaaaaa" },
    ]);
    let dropped = 0;
    relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => (dropped += 1));
    const simViewer = new FakeViewer();
    const deskViewer = new FakeViewer();
    relay.watch("sim", simViewer);
    relay.watch("desk", deskViewer);

    relay.define([{ name: "desk", key: "desk-key-aaaaaaaaaaaaaaaaaaaaa" }]);
    expect(dropped).toBe(1);
    expect(simViewer.log().at(-1)).toBe("ended:removed");
    expect(simViewer.closed).toEqual({ code: 1000, reason: "removed" });
    expect(relay.watch("sim", new FakeViewer())).toBeUndefined();

    relay.endAll("off");
    expect(deskViewer.log().at(-1)).toBe("ended:off");
    expect(deskViewer.closed?.code).toBe(1000);
  });
});

describe("LiveStreamRelay audio", () => {
  /** A publish with video and AAC, interleaved as ffmpeg sends them. */
  function publishWithAudio(relay: LiveStreamRelay, sink: PublishSink, viewers: FakeViewer[]) {
    for (const viewer of viewers) relay.watch("sim", viewer);
    sink.config("h264", RECORD);
    sink.audioConfig("aac", AUDIO_RECORD);
    frame(sink, true, 1000, 0);
    sound(sink, 0);
    sound(sink, 23);
    frame(sink, false, 1000, 33);
    sound(sink, 46);
  }

  it("gives a viewer that never subscribes the video it always got, and no audio bytes", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const before = new FakeViewer();
    publishWithAudio(relay, sink, [before]);
    const late = new FakeViewer();
    relay.watch("sim", late);

    // An app that predates audio: the same frames as a video-only publish, and one control
    // frame it does not know, which it skips.
    expect(before.log()).toEqual(["hello", "config", "tracks:true", "K0", "P1"]);
    expect(late.log()).toEqual(["hello", "config", "K0", "P1"]);
    expect(before.mediaBytes("aac")).toBe(0);
    expect(late.mediaBytes("aac")).toBe(0);
    // Its hello says audio is there to subscribe to.
    expect(JSON.parse(late.sent[0] as string)).toMatchObject({ type: "hello", audio: true });
  });

  it("sends audio only to a viewer that subscribed, from the AAC configuration on", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const muted = new FakeViewer();
    const listening = new FakeViewer();
    publishWithAudio(relay, sink, [muted, listening]);

    relay.subscribe("sim", listening, { audio: true });
    sound(sink, 69);
    frame(sink, false, 1000, 66);
    // Unmuted, it starts at the configuration, then live frames: no cached audio.
    expect(listening.log().slice(-3)).toEqual(["aconfig", "A3", "P2"]);
    expect(muted.log().slice(-1)).toEqual(["P2"]);

    // Muted again: the next audio frame does not reach it, its video does.
    relay.subscribe("sim", listening, { audio: false });
    sound(sink, 92);
    frame(sink, false, 1000, 99);
    expect(listening.log().slice(-1)).toEqual(["P3"]);
    expect(muted.mediaBytes("aac")).toBe(0);
    // The payload is the publisher's, as it sent it.
    const config = listening.sent.find(
      (item) => typeof item !== "string" && readMediaFrameHeader(item).codec === "aac",
    ) as Buffer;
    expect(config.subarray(readMediaFrameHeader(config).payloadOffset)).toEqual(AUDIO_RECORD);
  });

  it("stops video to a listening viewer, and starts it again at the cached group", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const viewer = new FakeViewer();
    publishWithAudio(relay, sink, [viewer]);
    relay.subscribe("sim", viewer, { audio: true, video: false });
    const listened = viewer.sent.length;
    frame(sink, false, 1000, 66);
    sound(sink, 69);
    frame(sink, false, 1000, 99);
    sound(sink, 92);
    // Audio only: no video bytes while it listens, even a frame it needs.
    expect(viewer.log().slice(listened)).toEqual(["A3", "A4"]);

    relay.subscribe("sim", viewer, { video: true });
    frame(sink, false, 1000, 133);
    // Back on at the configuration and the cached group, video only, then live frames.
    expect(viewer.log().slice(listened + 2)).toEqual(["config", "K0", "P1", "P2", "P3", "P4"]);
  });

  it("waits for the next keyframe when video comes back with no cached group", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    relay.subscribe("sim", viewer, { video: false, audio: true });
    sink.config("h264", RECORD);
    sink.audioConfig("aac", AUDIO_RECORD);
    frame(sink, false, 100, 0);
    relay.subscribe("sim", viewer, { video: true });
    frame(sink, false, 100, 33);
    frame(sink, true, 100, 66);
    expect(viewer.log()).toEqual(["hello", "tracks:true", "aconfig", "config", "K2"]);
  });

  it("keeps a slow viewer's audio while its video skips, and drops only audio that does not fit", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const viewer = new FakeViewer();
    publishWithAudio(relay, sink, [viewer]);
    relay.subscribe("sim", viewer, { audio: true });
    // The link stalls near its cap: the next P-frame is dropped and video waits for a keyframe.
    viewer.bufferedAmount = MIN_BACKLOG_BYTES - 500;
    const stalled = viewer.sent.length;
    frame(sink, false, 1000, 66);
    sound(sink, 69, 300);
    // A frame past the cap is dropped on its own.
    sound(sink, 92, 600);
    viewer.bufferedAmount = 0;
    frame(sink, false, 1000, 99);
    sound(sink, 115, 300);
    frame(sink, true, 1000, 133);
    expect(viewer.log().slice(stalled)).toEqual(["A3", "A5", "K4"]);
  });

  it("announces audio once a publish, and forgets it when the publish ends", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const viewer = new FakeViewer();
    relay.watch("sim", viewer);
    relay.subscribe("sim", viewer, { audio: true });
    sink.config("h264", RECORD);
    sound(sink, 0); // Before its configuration: nothing to decode it with.
    sink.audioConfig("aac", AUDIO_RECORD);
    sink.audioConfig("aac", AUDIO_RECORD); // Repeated: nothing new.
    sound(sink, 23);
    sink.end("publisher_left");
    expect(viewer.log()).toEqual([
      "hello",
      "config",
      "tracks:true",
      "aconfig",
      "A0",
      "state:false",
    ]);
    const late = new FakeViewer();
    relay.watch("sim", late);
    expect(JSON.parse(late.sent[0] as string)).toMatchObject({ type: "hello", audio: false });
  });

  it("records a publish's audio apart, and audio it refused, logged once", () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const relay = new LiveStreamRelay({ metrics });
    relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
    const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    publishWithAudio(relay, sink, []);
    sink.end("publisher_left");
    const mp3 = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    mp3.config("h264", RECORD);
    mp3.audioRefused("MP3 audio");
    mp3.audioRefused("MP3 audio");
    frame(mp3, true);
    mp3.end("publisher_left");
    metrics.flush();

    expect(written.map((record) => record.tags.stream_audio)).toEqual(["aac", "unsupported"]);
    expect(written[0]?.fields).toMatchObject({
      frames: 2,
      ingest_bytes: 2_000,
      audio_frames: 3,
      audio_ingest_bytes: 900,
    });
    expect(written[1]?.fields).toMatchObject({ frames: 1, audio_frames: 0 });
  });
});

/** A local reader whose backlog the test sets; what it got, parsed back from FLV. */
class FakeReader implements StreamReader {
  backlog = 0;
  readonly chunks: Buffer[] = [];
  ended: LiveStreamReadEndReason | undefined;

  write(chunks: readonly Buffer[]): void {
    for (const chunk of chunks) this.chunks.push(Buffer.from(chunk));
  }

  end(reason: LiveStreamReadEndReason): void {
    this.ended = reason;
  }

  /**
   * Tags in order: `config`, then each frame as K or P and its decode time; audio as `aconfig`
   * and `A` with its decode time.
   */
  log(): string[] {
    const entries: string[] = [];
    const reader = new FlvStreamReader({
      name: "read",
      config: () => entries.push("config"),
      frame: (_codec, keyframe, dts) => entries.push(`${keyframe ? "K" : "P"}${dts}`),
      audioConfig: () => entries.push("aconfig"),
      audioFrame: (_codec, dts) => entries.push(`A${dts}`),
      audioRefused: (detail) => entries.push(`refused:${detail}`),
      end: () => {},
    });
    const invalid = reader.write(Buffer.concat(this.chunks));
    if (invalid) throw new Error(invalid);
    return entries;
  }

  /** The FLV header's flags: 1 video, 5 video and audio. */
  headerFlags(): number | undefined {
    return this.chunks[0]?.[4];
  }
}

describe("LiveStreamRelay local readers", () => {
  /** Frame `dts` of the publish, so a reader's log names each one. */
  function at(sink: PublishSink, keyframe: boolean, dts: number, bytes = 100): void {
    frame(sink, keyframe, bytes, dts);
  }

  it("starts a late reader at the cached keyframe, and does not count it as a viewer", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    at(sink, true, 0);
    at(sink, false, 33);
    at(sink, true, 66);
    at(sink, false, 100);
    const reader = new FakeReader();
    relay.read("sim", reader);
    at(sink, false, 133);
    expect(reader.log()).toEqual(["config", "K66", "P100", "P133"]);
    // Devices watching stays devices: live-browser waits on it.
    expect(relay.list()).toEqual([
      { name: "sim", live: true, paused: false, codec: "h264", viewers: 0 },
    ]);
    expect(relay.readers("sim")).toBe(1);
  });

  it("waits for a publish, then ends with it; a reader that got nothing waits for the next", () => {
    const relay = new LiveStreamRelay();
    relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
    const reader = new FakeReader();
    relay.read("sim", reader);

    // A publish that ends before its configuration gave the reader nothing to end.
    const empty = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    empty.end("publisher_left");
    expect(reader.ended).toBeUndefined();

    const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    sink.config("h264", RECORD);
    at(sink, false, 0); // Not decodable without its keyframe: skipped.
    at(sink, true, 33);
    at(sink, false, 66);
    sink.end("publisher_left");
    expect(reader.ended).toBe("ended");
    expect(reader.log()).toEqual(["config", "K33", "P66"]);
    expect(relay.readers("sim")).toBe(0);
  });

  it("ends a read at a new configuration, so one read is one coherent stream", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    at(sink, true, 0);
    const reader = new FakeReader();
    relay.read("sim", reader);
    sink.config("h264", RECORD); // A repeated header changes nothing.
    at(sink, false, 33);
    sink.config("h264", Buffer.from([1, 0x64, 0, 0x28, 0xff]));
    at(sink, true, 66);
    expect(reader.ended).toBe("changed");
    expect(reader.log()).toEqual(["config", "K0", "P33"]);
  });

  it("skips a slow reader to the next keyframe", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    const reader = new FakeReader();
    relay.read("sim", reader);
    at(sink, true, 0, 1000);
    at(sink, false, 33, 1000);
    // The reading program stalls with nearly a backlog cap unread.
    reader.backlog = MIN_BACKLOG_BYTES - 500;
    at(sink, false, 66, 1000);
    reader.backlog = 0;
    at(sink, false, 100, 1000);
    at(sink, true, 133, 1000);
    at(sink, false, 166, 1000);
    expect(reader.log()).toEqual(["config", "K0", "P33", "K133", "P166"]);
  });

  it("ends readers when the stream is paused, removed, or the switch goes off", () => {
    const relay = new LiveStreamRelay();
    relay.define([
      { name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" },
      { name: "desk", key: "desk-key-aaaaaaaaaaaaaaaaaaaaa" },
    ]);
    const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    sink.config("h264", RECORD);
    const paused = new FakeReader();
    relay.read("sim", paused);
    at(sink, true, 0);
    relay.define([
      { name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa", paused: true },
      { name: "desk", key: "desk-key-aaaaaaaaaaaaaaaaaaaaa" },
    ]);
    expect(paused.ended).toBe("paused");

    // Waiting readers end too: nothing will come.
    const removed = new FakeReader();
    const off = new FakeReader();
    relay.read("sim", removed);
    relay.read("desk", off);
    relay.define([{ name: "desk", key: "desk-key-aaaaaaaaaaaaaaaaaaaaa" }]);
    expect(removed.ended).toBe("removed");
    expect(relay.read("sim", new FakeReader())).toBeUndefined();
    relay.endAll("off");
    expect(off.ended).toBe("off");
  });

  it("writes a publish's audio with its video from the keyframe the read starts at", () => {
    const { relay, sink } = relayWith({ now: 0 });
    const waiting = new FakeReader();
    relay.read("sim", waiting);
    sink.config("h264", RECORD);
    sink.audioConfig("aac", AUDIO_RECORD);
    sound(sink, 0); // Before the read's first keyframe: not in it.
    at(sink, true, 10);
    sound(sink, 23);
    at(sink, false, 43);
    sound(sink, 46);
    const late = new FakeReader();
    relay.read("sim", late);
    sound(sink, 69);

    // The header says audio follows, so ffmpeg sets up both streams; the cached group keeps the
    // publish's audio in order for a late reader.
    expect(waiting.headerFlags()).toBe(5);
    expect(waiting.log()).toEqual(["config", "aconfig", "K10", "A23", "P43", "A46", "A69"]);
    expect(late.headerFlags()).toBe(5);
    expect(late.log()).toEqual(["config", "aconfig", "K10", "A23", "P43", "A46", "A69"]);
  });

  it("says video only in a read of a publish without audio", () => {
    const { relay, sink } = relayWith({ now: 0 });
    sink.config("h264", RECORD);
    at(sink, true, 0);
    const reader = new FakeReader();
    relay.read("sim", reader);
    expect(reader.headerFlags()).toBe(1);
    expect(reader.log()).toEqual(["config", "K0"]);
  });

  it("counts readers in the publish's totals apart from viewers", () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const relay = new LiveStreamRelay({ metrics });
    relay.define([{ name: "sim", key: "sim-key-aaaaaaaaaaaaaaaaaaaaaa" }]);
    const early = new FakeReader();
    relay.read("sim", early);
    const sink = relay.publish("sim-key-aaaaaaaaaaaaaaaaaaaaaa", "rtmp", () => {}) as PublishSink;
    sink.config("h264", RECORD);
    at(sink, true, 0, 1000);
    const late = new FakeReader();
    relay.read("sim", late);
    // The early reader stalls past its cap: it skips to the next keyframe.
    early.backlog = MIN_BACKLOG_BYTES;
    at(sink, false, 33, 1000);
    sink.end("publisher_left");
    metrics.flush();

    const read = (r: FakeReader) => r.chunks.reduce((total, chunk) => total + chunk.length, 0);
    expect(written[0]?.fields).toMatchObject({
      viewer_joins: 0,
      reader_joins: 2,
      readers_peak: 2,
      reader_skips: 1,
      read_bytes: read(early) + read(late),
    });
  });
});
