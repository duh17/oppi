import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";

import {
  LiveStreams,
  SHOW_CLAIM_IDLE_MS,
  type SessionStreamOrigin,
} from "../src/live-streams/live-streams.js";
import type { PublishSink } from "../src/live-streams/relay.js";
import type { LiveStreamOwnerSummary } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

const opened: LiveStreams[] = [];
afterEach(async () => {
  await Promise.all(opened.splice(0).map((streams) => streams.stop()));
});

const NAMES: Record<string, { sessionName?: string; agentName?: string }> = {
  "s-fix": { sessionName: "Fix flaky test", agentName: "Coder" },
  "s-docs": { sessionName: "Write docs" },
};

/** Live streams on `dataDir`, with a clock the test moves and the publish starts it heard of. */
function liveStreams(dataDir = makeTempDir("oppi-live-stream-origins-")) {
  const clock = { now: 1_000_000 };
  const started: [string, SessionStreamOrigin][] = [];
  const streams = new LiveStreams({
    dataDir,
    enabled: () => true,
    rtmpPort: () => 0,
    now: () => clock.now,
    describeSession: (sessionId) => NAMES[sessionId],
    publishStarted: (stream, origin) => started.push([stream, origin]),
  });
  opened.push(streams);
  /** A program publishing with the stream's key, as the RTMP ingest hands it to the relay. */
  const rtmp = (name: string): PublishSink => {
    const stream = streams.list(true).streams.find((candidate) => candidate.name === name);
    const key = (stream as LiveStreamOwnerSummary).url.split("/live/")[1]!;
    const sink = streams.relay.publish(key, "rtmp", () => {});
    if (!("config" in sink)) throw new Error(`refused: ${sink.reason}`);
    return sink;
  };
  const stream = (name: string, owner = false) =>
    streams.list(owner).streams.find((candidate) => candidate.name === name);
  /** Lets the announcements of this turn run. */
  const settled = () => new Promise<void>((resolve) => queueMicrotask(resolve));
  return { streams, clock, started, rtmp, stream, settled, dataDir };
}

describe("who started a live stream", () => {
  it("lists who added each stream to the owner and to devices, and keeps it across a restart", async () => {
    const f = liveStreams();
    await f.streams.create("sim", { kind: "session", sessionId: "s-fix" });
    await f.streams.create("desk", { kind: "owner" });

    const session = {
      kind: "session",
      sessionId: "s-fix",
      sessionName: "Fix flaky test",
      agentName: "Coder",
    };
    expect(f.stream("sim", true)).toMatchObject({ origin: session });
    expect(f.stream("sim")).toEqual({
      name: "sim",
      live: false,
      paused: false,
      viewers: 0,
      origin: session,
    });
    expect(f.stream("desk")).toMatchObject({ origin: { kind: "owner" } });

    const again = liveStreams(f.dataDir);
    expect(again.stream("sim")).toMatchObject({ origin: session });
    expect(again.stream("desk")).toMatchObject({ origin: { kind: "owner" } });
  });

  it("counts a program's publish as the stream's starter's, and tells only of a session's", async () => {
    const f = liveStreams();
    await f.streams.create("sim", { kind: "session", sessionId: "s-docs" });
    await f.streams.create("desk", { kind: "owner" });

    const sim = f.rtmp("sim");
    const desk = f.rtmp("desk");
    await f.settled();
    expect(f.stream("sim")).toMatchObject({
      live: true,
      publisher: { kind: "session", sessionId: "s-docs", sessionName: "Write docs" },
    });
    expect(f.stream("desk")).toMatchObject({ live: true, publisher: { kind: "owner" } });
    expect(f.started).toEqual([["sim", { kind: "session", sessionId: "s-docs" }]]);

    sim.end("publisher_left");
    desk.end("publisher_left");
    expect(f.stream("sim")).not.toHaveProperty("publisher");
    expect(f.stream("desk")).not.toHaveProperty("publisher");
  });

  it("gives a show the stream's live publish, its reconnects, and a publish just after it", async () => {
    const f = liveStreams();
    await f.streams.create("desk", { kind: "owner" });
    const docs = { kind: "session", sessionId: "s-docs" } as const;

    // The producer started first; the session's show takes the publish and tells the owner.
    const first = f.rtmp("desk");
    f.streams.claim("desk", docs);
    await f.settled();
    expect(f.stream("desk")).toMatchObject({ publisher: { kind: "session", sessionId: "s-docs" } });
    expect(f.started).toEqual([["desk", docs]]);

    // Its producer reconnects: still the session's.
    first.end("publisher_left");
    f.clock.now += SHOW_CLAIM_IDLE_MS - 1;
    const second = f.rtmp("desk");
    expect(f.stream("desk")).toMatchObject({ publisher: { kind: "session", sessionId: "s-docs" } });

    // A minute after the session's last publish ended, a publish is the owner's again.
    second.end("publisher_left");
    f.clock.now += SHOW_CLAIM_IDLE_MS;
    const later = f.rtmp("desk");
    expect(f.stream("desk")).toMatchObject({ publisher: { kind: "owner" } });
    later.end("publisher_left");

    // Shown before its producer starts, the next publish is the session's from the start.
    f.streams.claim("desk", { kind: "session", sessionId: "s-fix" });
    f.clock.now += 5_000;
    f.rtmp("desk");
    await f.settled();
    expect(f.stream("desk")).toMatchObject({ publisher: { kind: "session", sessionId: "s-fix" } });
    expect(f.started.at(-1)).toEqual(["desk", { kind: "session", sessionId: "s-fix" }]);
  });

  it("keeps a plugin's publish the plugin's, in the session it published from", async () => {
    const f = liveStreams();
    const publish = await f.streams.publish("browser", { kind: "plugin", sessionId: "s-fix" });
    f.streams.claim("browser", { kind: "session", sessionId: "s-docs" });
    await f.settled();

    const plugin = {
      kind: "plugin",
      sessionId: "s-fix",
      sessionName: "Fix flaky test",
      agentName: "Coder",
    };
    // The stream it added is the plugin's too.
    expect(f.stream("browser")).toMatchObject({ origin: plugin, publisher: plugin });
    expect(f.started).toEqual([["browser", { kind: "plugin", sessionId: "s-fix" }]]);
    publish.end();
  });

  it("names no one for a stream added before Oppi kept who added it, until a session shows it", async () => {
    const dataDir = makeTempDir("oppi-live-stream-origins-");
    writeFileSync(
      join(dataDir, "live-streams.json"),
      JSON.stringify({
        version: 1,
        streams: [{ name: "old", key: "old-AAAAAAAAAAAAAAAAAAAAAA", createdAt: 1 }],
      }),
    );
    const f = liveStreams(dataDir);
    f.rtmp("old");
    await f.settled();
    expect(f.stream("old")).toEqual({ name: "old", live: true, paused: false, viewers: 0 });
    expect(f.started).toEqual([]);

    // Its live publish is the showing session's at once.
    f.streams.claim("old", { kind: "session", sessionId: "s-docs" });
    await f.settled();
    expect(f.stream("old")).toMatchObject({ publisher: { kind: "session", sessionId: "s-docs" } });
    expect(f.started).toEqual([["old", { kind: "session", sessionId: "s-docs" }]]);
  });
});
