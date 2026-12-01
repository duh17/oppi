import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";

import { BACKGROUND_CONTEXT as context } from "@earendil-works/chord/context";
import { ModelRuntime, SettingsManager } from "@earendil-works/pi-coding-agent";
import { fauxProvider } from "@earendil-works/pi-ai/providers/faux";
import { liveView } from "../plugins/live-streams/server.js";
import { announceViewListings, CHAT_INDEX_ID, serveViewSessions } from "../src/plugin-views.js";
import { ScreensStreamMux } from "../src/screens-stream.js";
import { SERVER_FEATURE_DEFAULTS } from "../src/server-features.js";
import { SessionManager } from "../src/sessions.js";
import { Storage } from "../src/storage.js";
import { bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS } from "./harness/durable-boot.js";
import { screensClient, type FakeScreensSocket } from "./harness/screens-client.js";
import { LiveStreams } from "../src/live-streams/live-streams.js";
import type { PublishSink } from "../src/live-streams/relay.js";
import {
  ENDED_PUBLISH_KEPT_MS,
  serveSessionStreamsToPlugins,
  SessionStreams,
} from "../src/live-streams/session-streams.js";
import type { ViewTarget } from "../src/plugin-views.js";
import type { LiveStreamOwnerSummary } from "../src/types.js";
import { makeTempDir } from "./harness/temp-dir.js";

// The Live chat view: which streams a chat's Session publishes, as real `LiveStreams` attribute
// them, and the pill and page the view draws from them.

beforeAll(bootDurablePlugins, DURABLE_BOOT_TIMEOUT_MS);

const opened: { streams: LiveStreams; sessions: SessionStreams }[] = [];
const managers: SessionManager[] = [];
const sockets: FakeScreensSocket[] = [];
afterEach(async () => {
  vi.useRealTimers();
  for (const ws of sockets.splice(0)) ws.terminate();
  serveViewSessions(undefined);
  announceViewListings(undefined);
  await Promise.all(managers.splice(0).map((manager) => manager.close()));
  vi.restoreAllMocks();
  for (const { streams, sessions } of opened.splice(0)) {
    await streams.stop();
    sessions.close();
  }
});

/** Live streams, with the server's wiring of Session streams to them, and a clock the test moves. */
function fixture({ fakeTimers = true } = {}) {
  if (fakeTimers) vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
  const clock = { now: 1_000_000 };
  const changes = { count: 0 };
  const streams: LiveStreams = new LiveStreams({
    dataDir: makeTempDir("oppi-live-chat-view-"),
    enabled: () => true,
    rtmpPort: () => 0,
    now: () => clock.now,
    changed: () => sessions.changed(),
  });
  const sessions = new SessionStreams(
    () => streams.list(false).streams,
    () => clock.now,
  );
  sessions.follow(() => changes.count++);
  serveSessionStreamsToPlugins(sessions);
  opened.push({ streams, sessions });
  /** A program publishing with the stream's key, as the RTMP ingest hands it to the relay. */
  const rtmp = (name: string): PublishSink => {
    const stream = streams.list(true).streams.find((candidate) => candidate.name === name);
    const key = (stream as LiveStreamOwnerSummary).url.split("/live/")[1]!;
    const sink = streams.relay.publish(key, "rtmp", () => {});
    if (!("config" in sink)) throw new Error(`refused: ${sink.reason}`);
    return sink;
  };
  /** Lets this turn's change reach the Session streams. */
  const settled = () => new Promise<void>((resolve) => queueMicrotask(resolve));
  /** What the chat of `sessionId` draws: undefined while it has no pill. */
  const page = async (sessionId: string) => {
    const target = { scope: "session", sessionId } as ViewTarget;
    const state = await liveView.load({ page: "", target }, undefined, context);
    return state === undefined ? undefined : liveView.page(state, { page: "", target });
  };
  const advance = (ms: number) => {
    clock.now += ms;
    vi.advanceTimersByTime(ms);
  };
  return { streams, sessions, changes, rtmp, settled, page, advance };
}

/** A durable chat's index on a server's views stream, as the app watches it. */
async function chatIndex() {
  const dir = makeTempDir("oppi-live-chat-index-");
  process.env.PI_CODING_AGENT_DIR = join(dir, "agent");
  const models = await ModelRuntime.create({
    authPath: join(dir, "auth.json"),
    modelsPath: null,
    modelsStorePath: join(dir, "models-cache.json"),
    refreshOnCreate: false,
  });
  const faux = fauxProvider();
  models.registerNativeProvider(faux.provider);
  await models.setRuntimeApiKey("faux", "test-only-faux-credential");
  await models.refresh({ allowNetwork: false });
  vi.spyOn(ModelRuntime, "create").mockResolvedValue(models);
  vi.spyOn(SettingsManager, "create").mockImplementation(() =>
    SettingsManager.inMemory({ defaultProvider: "faux", defaultModel: "faux-1" }),
  );
  const storage = new Storage(dir);
  storage.mutateConfig(() => ({ experimental: { serverDurable: true } }));
  const workspace = storage.createWorkspace({ name: "Live", hostMount: dir });
  const manager = new SessionManager(storage);
  managers.push(manager);
  serveViewSessions(manager.viewSessions());
  const screens = new ScreensStreamMux({
    views: () => manager.pluginViews(),
    features: () => ({ ...SERVER_FEATURE_DEFAULTS, liveStreams: true }),
    workspaceExists: () => true,
  });
  announceViewListings(() => screens.featuresChanged());
  await manager.resumeDurableSessions();
  const session = storage.createSession("Blender", "faux/faux-1");
  session.serverDurable = { storeId: session.id };
  session.workspaceId = workspace.id;
  storage.saveSession(session);
  // The app opens the chat, and its index, before the chat's session starts.
  const app = screensClient(screens);
  sockets.push(app.ws);
  app.send({
    type: "watch",
    watch: "i1",
    entry: CHAT_INDEX_ID,
    scope: `session:${session.id}`,
    page: "list",
    v: 1,
  });
  await vi.waitFor(() => expect(app.replica("i1")).toBeDefined());
  await manager.startSession(session.id, workspace);
  /** The chat's pills as `title · status`. */
  const pills = () =>
    (
      (
        app.replica("i1") as {
          sections?: { rows: { title?: string; status?: { text: string } }[] }[];
        }
      )?.sections?.[0]?.rows ?? []
    ).map((row) => [row.title, row.status?.text].filter(Boolean).join(" \u00b7 "));
  return { sessionId: session.id, pills };
}

describe("the Live chat view", () => {
  it("puts a pill by a chat opened before its session started, once its stream goes live", async () => {
    // The server serves its streams before any chat opens.
    const f = fixture({ fakeTimers: false });
    const chat = await chatIndex();
    await vi.waitFor(() => expect(chat.pills()).toEqual([]));
    await f.streams.create("blender", { kind: "session", sessionId: chat.sessionId });
    const publish = f.rtmp("blender");
    await vi.waitFor(() => expect(chat.pills()).toEqual(["blender \u00b7 live"]));
    publish.end("publisher_left");
    await vi.waitFor(() => expect(chat.pills()).toEqual(["blender \u00b7 paused"]));
  });

  it("shows a chat the streams its Session publishes, playing each in its drawer", async () => {
    const f = fixture();
    await f.streams.create("blender", { kind: "session", sessionId: "s-a" });
    await f.streams.create("sim", { kind: "session", sessionId: "s-b" });
    await f.streams.create("desk", { kind: "owner" });
    expect(await f.page("s-a")).toBeUndefined();

    f.rtmp("blender");
    f.rtmp("sim");
    f.rtmp("desk");
    await f.settled();
    expect(f.changes.count).toBeGreaterThan(0);

    expect(await f.page("s-a")).toEqual({
      title: "Live",
      summary: {
        title: "blender",
        symbol: "circle.fill",
        status: { text: "live", tone: "danger" },
      },
      sections: [
        {
          id: "blender",
          header: "blender",
          rows: [
            { kind: "markdown", id: "blender.stream", markdown: "![blender](stream:blender)" },
          ],
        },
      ],
    });
    // Another Session's stream and the owner's are not this chat's.
    expect((await f.page("s-b"))?.sections.map((section) => section.id)).toEqual(["sim"]);
    expect(await f.page("s-owner")).toBeUndefined();

    // A show takes the owner's live publish for the showing Session: two streams, by name.
    f.streams.claim("desk", { kind: "session", sessionId: "s-a" });
    await f.settled();
    const both = await f.page("s-a");
    expect(both?.summary?.title).toBe("2 streams");
    expect(both?.sections.map((section) => section.id)).toEqual(["blender", "desk"]);
  });

  it("keeps a stream for a minute after its publish ends, so a restart keeps the pill", async () => {
    const f = fixture();
    await f.streams.create("blender", { kind: "session", sessionId: "s-a" });
    const first = f.rtmp("blender");
    await f.settled();
    first.end("publisher_left");
    await f.settled();
    expect((await f.page("s-a"))?.summary?.status).toEqual({ text: "paused", tone: "secondary" });

    // The producer starts again at a new size: live, and its minute starts over when it ends.
    f.advance(ENDED_PUBLISH_KEPT_MS - 1);
    const again = f.rtmp("blender");
    await f.settled();
    expect((await f.page("s-a"))?.summary?.status).toEqual({ text: "live", tone: "danger" });
    again.end("publisher_left");
    await f.settled();
    f.advance(ENDED_PUBLISH_KEPT_MS - 1);
    expect(await f.page("s-a")).toBeDefined();

    // A minute on, the pill goes, and the chat hears of it without another stream change.
    const heard = f.changes.count;
    f.advance(1);
    expect(f.changes.count).toBe(heard + 1);
    expect(await f.page("s-a")).toBeUndefined();
  });

  it("drops a stopped or removed stream at once", async () => {
    const f = fixture();
    await f.streams.create("blender", { kind: "session", sessionId: "s-a" });
    await f.streams.create("sim", { kind: "session", sessionId: "s-a" });
    f.rtmp("blender");
    f.rtmp("sim");
    await f.settled();
    expect(f.sessions.of("s-a")).toEqual([
      { name: "blender", live: true },
      { name: "sim", live: true },
    ]);

    f.streams.setPaused("blender", true, true);
    await f.streams.remove("sim");
    await f.settled();
    expect(f.sessions.of("s-a")).toEqual([]);
    expect(await f.page("s-a")).toBeUndefined();
  });
});
