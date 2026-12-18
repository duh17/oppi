import { readFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";

import { LiveStreams } from "../src/live-streams/live-streams.js";
import { readMediaFrameHeader } from "../src/live-streams/media-frame.js";
import type { ViewerSocket } from "../src/live-streams/relay.js";
import { ServerTelemetry } from "../src/telemetry/server-telemetry.js";
import type { TelemetryEventRecord } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

/**
 * `ffmpeg -f lavfi -i testsrc2=size=160x120:rate=10 -f lavfi -i sine=frequency=440:sample_rate=22050
 * -t 1 -c:v libx264 -preset ultrafast -tune zerolatency -g 5 -bf 0 -pix_fmt yuv420p -c:a aac -b:a 32k
 * -f flv` (ffmpeg 9.0.2): an `onMetaData` script tag, 23 AAC frames 46 ms apart from 0 ms, and 10
 * H.264 frames 100 ms apart from 46 ms, keyframes first and sixth, interleaved as an extension's
 * ffmpeg writes them to a pipe.
 */
const FLV = readFileSync(
  join(import.meta.dirname, "fixtures", "live-streams", "ffmpeg-h264-aac.flv"),
);
const FRAMES = ["K", "P", "P", "P", "P", "K", "P", "P", "P", "P"];
const DTS = [46, 146, 246, 346, 446, 546, 646, 746, 846, 946];
const AUDIO_FRAMES = 23;

class Viewer implements ViewerSocket {
  readyState = 1;
  bufferedAmount = 0;
  readonly sent: (Buffer | string)[] = [];

  send(data: Buffer | string): void {
    this.sent.push(data);
  }

  close(): void {
    this.readyState = 3;
  }

  log(): string[] {
    return this.sent.map((item) => {
      if (typeof item === "string") {
        const message = JSON.parse(item) as { type: string; live?: boolean };
        return message.type === "state" ? `state:${message.live}` : message.type;
      }
      const header = readMediaFrameHeader(item);
      if (header.config) return `config:${header.codec}`;
      return header.codec === "aac" ? "A" : header.keyframe ? "K" : "P";
    });
  }

  /** The decode times of its frames of `codec`. */
  dts(codec = "h264"): number[] {
    return this.sent.flatMap((item) => {
      if (typeof item === "string") return [];
      const header = readMediaFrameHeader(item);
      return header.config || header.codec !== codec ? [] : [header.dts];
    });
  }
}

const opened: LiveStreams[] = [];
afterEach(async () => {
  await Promise.all(opened.splice(0).map((streams) => streams.stop()));
});

function liveStreams(
  switchOn: { on: boolean } = { on: true },
  metrics?: ServerTelemetry,
): LiveStreams {
  const streams = new LiveStreams({
    dataDir: makeTempDir("oppi-live-stream-extension-"),
    enabled: () => switchOn.on,
    rtmpPort: () => 0,
    metrics,
  });
  opened.push(streams);
  return streams;
}

describe("an extension's publish into a live stream", () => {
  it("adds the stream it names, and a device gets the configuration and every frame at its time", async () => {
    const streams = liveStreams();
    const publish = await streams.publish("browser");
    // An added stream is listed like any other while it lasts.
    expect(streams.list(false).streams).toEqual([
      expect.objectContaining({ name: "browser", live: true }),
    ]);

    const viewer = new Viewer();
    streams.relay.watch("browser", viewer);
    publish.write(FLV);

    expect(viewer.log()).toEqual(["hello", "config:h264", "tracks", ...FRAMES]);
    expect(viewer.dts()).toEqual(DTS);
    // A device that joins now starts at the last keyframe.
    const late = new Viewer();
    streams.relay.watch("browser", late);
    expect(late.log()).toEqual(["hello", "config:h264", ...FRAMES.slice(5)]);
  });

  it("carries the publish's AAC, on the video's clock, to a device that subscribed", async () => {
    const streams = liveStreams();
    const publish = await streams.publish("browser");
    const viewer = new Viewer();
    streams.relay.watch("browser", viewer);
    streams.relay.subscribe("browser", viewer, { audio: true });
    publish.write(FLV);

    const log = viewer.log();
    expect(log.slice(0, 4)).toEqual(["hello", "config:h264", "tracks", "config:aac"]);
    expect(log.filter((entry) => entry === "A")).toHaveLength(AUDIO_FRAMES);
    expect(log.filter((entry) => entry === "K" || entry === "P")).toEqual(FRAMES);
    // 1024 samples at 22.05 kHz: about 46 ms a frame, from the publish's start.
    const audio = viewer.dts("aac");
    expect(audio[0]).toBe(0);
    expect(audio.at(-1)).toBe(1021);
  });

  it("reads tags split anywhere the same as whole", async () => {
    const streams = liveStreams();
    const publish = await streams.publish("browser");
    const viewer = new Viewer();
    streams.relay.watch("browser", viewer);
    // Pieces of 1 to 13 bytes, so every header field and boundary is split somewhere.
    for (let offset = 0, size = 1; offset < FLV.length; offset += size, size = (size % 13) + 1)
      publish.write(FLV.subarray(offset, offset + size));

    expect(viewer.log()).toEqual(["hello", "config:h264", "tracks", ...FRAMES]);
    expect(viewer.dts()).toEqual(DTS);
  });

  it("ends as Not live and leaves the stream for the next publish", async () => {
    const streams = liveStreams();
    const first = await streams.publish("browser");
    const viewer = new Viewer();
    streams.relay.watch("browser", viewer);
    first.write(FLV);
    first.end();

    await expect(first.ended).resolves.toEqual({ reason: "ended" });
    expect(viewer.log().at(-1)).toBe("state:false");
    expect(streams.list(false).streams).toEqual([
      expect.objectContaining({ name: "browser", live: false }),
    ]);
    // Writes after the end reach no one.
    first.write(FLV);
    expect(viewer.log().at(-1)).toBe("state:false");

    const second = await streams.publish("browser");
    second.write(FLV);
    expect(viewer.log().slice(-FRAMES.length)).toEqual(FRAMES);
  });

  it("records each extension publish and refusal like an RTMP one, marked as an extension", async () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const streams = liveStreams({ on: true }, metrics);
    const ended = await streams.publish("browser");
    ended.write(FLV);
    await expect(streams.publish("browser")).rejects.toThrow("already has a publisher");
    ended.end();
    const broken = await streams.publish("browser");
    broken.write(Buffer.from("not an FLV stream at all"));
    await broken.ended;
    streams.setPaused("browser", true, true);
    await expect(streams.publish("browser")).rejects.toThrow("is stopped");
    metrics.flush();

    expect(written.map((record) => [record.name, record.tags])).toEqual([
      ["server.live_stream_refused", { reason: "busy", ingest: "plugin" }],
      [
        "server.live_stream_publish",
        { reason: "publisher_left", ingest: "plugin", video_codec: "h264", stream_audio: "aac" },
      ],
      ["server.live_stream_publish", { reason: "protocol_error", ingest: "plugin" }],
      ["server.live_stream_refused", { reason: "paused", ingest: "plugin" }],
    ]);
    expect(written[1]?.fields.frames).toBe(FRAMES.length);
  });

  it("records a publish that a pause ended as paused", async () => {
    const written: TelemetryEventRecord[] = [];
    const metrics = new ServerTelemetry({ write: (_origin, batch) => written.push(...batch) });
    const streams = liveStreams({ on: true }, metrics);
    const publish = await streams.publish("browser");
    streams.setPaused("browser", true, true);
    await publish.ended;
    await Promise.resolve();
    metrics.flush();
    expect(written.map((record) => record.tags)).toEqual([{ reason: "paused", ingest: "plugin" }]);
  });

  it("takes one publisher per stream", async () => {
    const streams = liveStreams();
    await streams.publish("browser");
    await expect(streams.publish("browser")).rejects.toThrow(
      "Live stream browser already has a publisher",
    );
  });

  it("refuses while Live Streams is off, and a name that is not a stream name", async () => {
    const off = liveStreams({ on: false });
    await expect(off.publish("browser")).rejects.toThrow("Live Streams is off");
    expect(off.list(false).streams).toEqual([]);

    const on = liveStreams();
    await expect(on.publish("Browser Two")).rejects.toThrow("A stream name is");
  });

  it("ends removed when the stream is removed and off when the switch goes off", async () => {
    const switchOn = { on: true };
    const streams = liveStreams(switchOn);
    const removed = await streams.publish("browser");
    await streams.remove("browser");
    await expect(removed.ended).resolves.toEqual({ reason: "removed" });

    const switchedOff = await streams.publish("other");
    switchOn.on = false;
    await streams.sync();
    await expect(switchedOff.ended).resolves.toEqual({ reason: "off" });
  });

  it("ends closed when someone stops the stream, and publishes again only once it is resumed", async () => {
    const streams = liveStreams();
    const publish = await streams.publish("browser");

    streams.setPaused("browser", true, true);
    await expect(publish.ended).resolves.toEqual({ reason: "closed" });
    // A stopped stream stays stopped: the next publish is refused, never sent to another name.
    await expect(streams.publish("browser")).rejects.toThrow(
      "Live stream browser is stopped; it takes video again once someone resumes it",
    );

    streams.setPaused("browser", false, true);
    await expect(streams.publish("browser")).resolves.toMatchObject({ name: "browser" });
  });

  it("ends a publish whose bytes are not FLV", async () => {
    const streams = liveStreams();
    const publish = await streams.publish("browser");
    const viewer = new Viewer();
    streams.relay.watch("browser", viewer);
    publish.write(Buffer.from("GIF89a, not a video stream"));

    await expect(publish.ended).resolves.toEqual({
      reason: "invalid",
      detail: "not an FLV stream",
    });
    expect(viewer.log()).toEqual(["hello", "state:false"]);
  });

  it("keeps a stream it adds in memory only, until it has gone unwatched for ten minutes", async () => {
    vi.useFakeTimers({ toFake: ["setInterval", "clearInterval", "Date"] });
    try {
      const dataDir = makeTempDir("oppi-live-stream-plugin-");
      const streams = new LiveStreams({ dataDir, enabled: () => true, rtmpPort: () => 0 });
      opened.push(streams);
      await streams.create("sim", { kind: "owner" });
      const publish = await streams.publish("browser");
      expect(readFileSync(join(dataDir, "live-streams.json"), "utf8")).not.toContain("browser");
      const names = (): string[] => streams.list(true).streams.map((stream) => stream.name);

      // Live, then watched after the publish ends: it stays however long that lasts.
      vi.advanceTimersByTime(30 * 60_000);
      publish.end();
      const unwatch = streams.relay.watch("browser", new Viewer());
      vi.advanceTimersByTime(30 * 60_000);
      expect(names()).toEqual(["sim", "browser"]);

      unwatch?.();
      vi.advanceTimersByTime(9 * 60_000);
      expect(names()).toEqual(["sim", "browser"]);
      vi.advanceTimersByTime(2 * 60_000);
      // Gone, as removed: a pin or link to it reads missing. `oppi stream add`'s stays.
      expect(names()).toEqual(["sim"]);
      expect(streams.has("browser")).toBe(false);

      // Nor does a restart bring it back.
      await streams.publish("browser");
      const restarted = new LiveStreams({ dataDir, enabled: () => true, rtmpPort: () => 0 });
      opened.push(restarted);
      expect(restarted.list(true).streams.map((stream) => stream.name)).toEqual(["sim"]);
    } finally {
      vi.useRealTimers();
    }
  });

  it("counts the devices watching a stream", async () => {
    const streams = liveStreams();
    expect(streams.viewers("browser")).toBe(0);
    await streams.publish("browser");
    const unwatch = streams.relay.watch("browser", new Viewer());
    expect(streams.viewers("browser")).toBe(1);
    unwatch?.();
    expect(streams.viewers("browser")).toBe(0);
  });
});

/** A local reader that takes everything at once. */
const READER = { backlog: 0, write: () => {}, end: () => {} };

/** Lets the turn's watcher changes reach the listeners. */
const settle = () => new Promise((resolve) => setImmediate(resolve));

describe("the watchers of a live stream, for a producer that idles while nobody watches", () => {
  it("tells a listener the devices and readers soon after it listens, then each change, until it stops", async () => {
    const streams = liveStreams();
    await streams.publish("browser");
    const heard: number[] = [];
    const stop = streams.onWatchers("browser", (watchers) => heard.push(watchers));
    // Never during the call: a producer may hold its own state half made there.
    expect(heard).toEqual([]);
    await settle();
    expect(heard).toEqual([0]);

    // A device and a reader in one turn: one change, to the number then.
    const unwatch = streams.relay.watch("browser", new Viewer())!;
    const unread = streams.read("browser", READER)!;
    await settle();
    expect(heard).toEqual([0, 2]);
    // A device that leaves and one that comes in the same turn change nothing.
    unwatch();
    const second = streams.relay.watch("browser", new Viewer())!;
    await settle();
    expect(heard).toEqual([0, 2]);
    second();
    await settle();
    expect(heard).toEqual([0, 2, 1]);

    stop();
    unread();
    await settle();
    expect(heard).toEqual([0, 2, 1]);
  });

  it("follows the stream's name through a publish that ends, a pause, a new publish and its removal", async () => {
    const streams = liveStreams();
    const first = await streams.publish("browser");
    const heard: number[] = [];
    streams.onWatchers("browser", (watchers) => heard.push(watchers));
    streams.relay.watch("browser", new Viewer());
    await settle();
    expect(heard).toEqual([1]);

    // The producer's publish drops, the owner stops and resumes the stream: the device stays.
    first.end();
    streams.setPaused("browser", true, true);
    streams.setPaused("browser", false, true);
    const again = await streams.publish("browser");
    await settle();
    expect(heard).toEqual([1]);

    // Removed: its device is ended, and the listener hears 0; a stream of the name back counts.
    await streams.remove("browser");
    await again.ended;
    await settle();
    expect(heard).toEqual([1, 0]);
    await streams.publish("browser");
    streams.relay.watch("browser", new Viewer());
    await settle();
    expect(heard).toEqual([1, 0, 1]);
  });

  it("keeps telling the others when a listener throws, and ends them all when the server stops", async () => {
    const streams = liveStreams();
    await streams.publish("browser");
    const heard: number[] = [];
    let ended = 0;
    streams.onWatchers("browser", () => {
      throw new Error("a broken plugin");
    });
    streams.onWatchers(
      "browser",
      (watchers) => heard.push(watchers),
      () => (ended += 1),
    );
    streams.relay.watch("browser", new Viewer());
    await settle();
    expect(heard).toEqual([1]);

    await streams.stop();
    expect(ended).toBe(1);
  });
});
