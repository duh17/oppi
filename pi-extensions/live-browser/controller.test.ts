import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { OppiSessionLiveStreams, OppiToolLiveStream } from "oppi/v1";
import { LiveStreams } from "../../server/src/live-streams/live-streams.ts";
import { readMediaFrameHeader } from "../../server/src/live-streams/media-frame.ts";
import type { ViewerSocket } from "../../server/src/live-streams/relay.ts";
import { ServerTelemetry } from "../../server/src/telemetry/server-telemetry.ts";
import type { TelemetryEventRecord } from "../../server/src/types.ts";
import { DEFAULT_CONFIG } from "./config.ts";
import { LiveBrowserController } from "./controller.ts";
import { findFfmpeg } from "./live-view.ts";
import { Driver, TestBrowser, until } from "./test-browser.ts";

// A throwaway headless Chromium on its own port and real ffmpeg, publishing through the server's
// own `LiveStreams`, the object `oppiHost().sessionLiveStreams` reaches.
const ffmpeg = findFfmpeg();
const IDLE = 1_500;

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
      return header.config ? "config" : header.keyframe ? "K" : "P";
    });
  }
}

/** A Session's live streams as the server hands them to a hook: it records which rows it named. */
function session(streams: LiveStreams, running: () => string | undefined) {
  const named: { callId: string; stream: OppiToolLiveStream }[] = [];
  const api: OppiSessionLiveStreams = {
    publish: (name) => streams.publish(name),
    viewers: (name) => streams.viewers(name),
    onWatchers: (name, listener) => streams.onWatchers(name, listener),
    showOnRunningCall(stream) {
      const callId = running();
      if (callId) named.push({ callId, stream });
      return callId;
    },
  };
  return { api, named };
}

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

/** Each publish's `server.live_stream_publish` event, once it ends. */
const publishes: TelemetryEventRecord[] = [];

async function setup() {
  if (!ffmpeg) throw new Error("The live view needs ffmpeg installed");
  publishes.length = 0;
  const metrics = new ServerTelemetry({ write: (_origin, batch) => publishes.push(...batch) });
  const browser = await TestBrowser.launch();
  cleanups.push(() => browser.close());
  const agent = await Driver.connect(browser.socketUrl);
  cleanups.push(() => agent.close());
  const dataDir = mkdtempSync(join(tmpdir(), "live-browser-streams-"));
  const streams = new LiveStreams({
    dataDir,
    enabled: () => true,
    rtmpPort: () => 0,
    metrics,
  });
  cleanups.push(
    () => rmSync(dataDir, { recursive: true, force: true }),
    () => streams.stop(),
  );
  const controller = new LiveBrowserController({
    config: () => ({ ...DEFAULT_CONFIG, endpoints: [browser.endpoint] }),
    ffmpeg,
    agentBrowser: () => undefined,
    idleStopMs: IDLE,
  });
  cleanups.push(() => controller.dispose());
  let running: string | undefined;
  const chat = session(streams, () => running);
  const viewer = new Viewer();
  return {
    browser,
    agent,
    streams,
    controller,
    chat,
    viewer,
    metrics,
    run: (id: string | undefined) => (running = id),
  };
}

/** Video frames a viewer got. */
const frames = (viewer: Viewer): number =>
  viewer.log().filter((entry) => entry === "K" || entry === "P").length;

/** How long until `viewer`, just joined, gets a keyframe, in ms. */
async function firstKeyframe(viewer: Viewer): Promise<number> {
  const joined = Date.now();
  await until(() => viewer.log().includes("K"), "a keyframe");
  return Date.now() - joined;
}

/** How long until `viewer` gets a keyframe after the ones it has, in ms. */
async function nextKeyframe(viewer: Viewer): Promise<number> {
  const since = Date.now();
  const had = viewer.log().filter((entry) => entry === "K").length;
  await until(() => viewer.log().filter((entry) => entry === "K").length > had, "a keyframe");
  return Date.now() - since;
}

/** A page that animates without end: Chromium sends a frame at each of its paints. */
const SPINNER =
  "<title>Spinner</title><div id=d style='width:200px;height:200px;background:red'></div>" +
  "<script>let a=0;(function f(){d.style.transform='rotate('+(a+=3)+'deg)';requestAnimationFrame(f)})()</script>";

describe("LiveBrowserController", () => {
  it("starts at browser work, follows the tab it opens, names that row, and stops when the browser goes quiet", async () => {
    const { agent, browser, streams, controller, chat, viewer, run } = await setup();
    const pagesBefore = (await browser.pages()).length;
    const call = { id: "bash-1", name: "bash", arguments: { command: "agent-browser open x" } };

    run("bash-1");
    controller.callStarted("chat", call, chat.api);
    // The call opens a page: the view follows that tab, under the call's row.
    const tab = await agent.open("<title>Work</title><h1>work</h1>");
    await until(() => controller.view.following?.targetId === tab, "the view on the new tab");
    expect(controller.view.name).toBe("browser");
    expect(chat.named).toContainEqual({
      callId: "bash-1",
      stream: { name: "browser", label: "Browser" },
    });
    streams.relay.watch("browser", viewer);
    await until(() => viewer.log().includes("K"), "a keyframe");

    // The call ends: its stored result keeps the stream.
    expect(controller.callEnded("chat", call)).toEqual({
      name: "browser",
      label: "Browser",
    });
    run(undefined);

    // Quiet for the idle time: Not live, and the browser is as the agent left it.
    await until(() => viewer.log().includes("state:false"), "Not live", IDLE + 5_000);
    expect(controller.view.name).toBeUndefined();
    expect(browser.running).toBe(true);
    expect((await browser.pages()).length).toBe(pagesBefore + 1);
  });

  it("ignores the browser while no call runs", async () => {
    const { agent, controller, chat, run } = await setup();
    run("bash-1");
    controller.callStarted(
      "chat",
      { id: "bash-1", name: "bash", arguments: { command: "ls" } },
      chat.api,
    );
    controller.callEnded("chat", { id: "bash-1", name: "bash", arguments: { command: "ls" } });
    run(undefined);
    // The browser is still watched for a while, but activity nobody's call explains is ignored.
    await agent.open("<title>Mine</title>mine");
    await new Promise((resolve) => setTimeout(resolve, 600));
    expect(controller.view.name).toBeUndefined();
    expect(chat.named).toEqual([]);
  });

  it("never shows a session the browser that another session or program drives", async () => {
    const { agent, streams, controller, chat, run } = await setup();
    // The browser is shared: another session's browser work, a search tool, or the user.
    let otherRunning: string | undefined;
    const other = session(streams, () => otherRunning);
    run("bash-1");
    controller.callStarted(
      "chat",
      { id: "bash-1", name: "bash", arguments: { command: "oppi session list" } },
      chat.api,
    );
    // Let the watch connect, so the new tab and its load are events it sees.
    await new Promise((resolve) => setTimeout(resolve, 500));
    const search = await agent.open("<title>Search</title>results");
    await agent.navigate(search, "<title>Search</title>more results");
    await new Promise((resolve) => setTimeout(resolve, 1_200));
    expect(controller.view.name).toBeUndefined();
    expect(chat.named).toEqual([]);

    // Another session works in the browser: only its row shows it.
    otherRunning = "bash-9";
    controller.callStarted(
      "other",
      { id: "bash-9", name: "bash", arguments: { command: "agent-browser open x" } },
      other.api,
    );
    const tab = await agent.open("<title>Theirs</title>theirs");
    await until(() => controller.view.following?.targetId === tab, "the other session's tab");
    expect(other.named.map((entry) => entry.callId)).toContain("bash-9");
    expect(chat.named).toEqual([]);
  });

  it("does not name a restarted view on the row of a call that showed an earlier view", async () => {
    const { agent, streams, controller, chat, run } = await setup();
    await agent.open("<title>First</title>first");
    // This session's long-running script shows the view, then the view stops while idle.
    run("code-1");
    controller.callStarted("chat", { id: "code-1", name: "code" }, chat.api);
    const nested = {
      id: "n1",
      name: "mcp__chrome_devtools__take_snapshot",
      parentCallId: "code-1",
    };
    controller.callStarted("chat", nested);
    await until(() => chat.named.length === 1, "the script's row named");
    controller.callEnded("chat", nested);
    await until(() => controller.view.name === undefined, "the idle stop", IDLE + 5_000);
    const namedBefore = chat.named.length;

    // Another session's browser work starts the view again, and its call ends.
    let otherRunning: string | undefined = "bash-9";
    const other = session(streams, () => otherRunning);
    const work = { id: "bash-9", name: "bash", arguments: { command: "agent-browser open x" } };
    controller.callStarted("other", work, other.api);
    const tab = await agent.open("<title>Theirs</title>theirs");
    await until(() => controller.view.following?.targetId === tab, "the other session's tab");
    controller.callEnded("other", work);
    otherRunning = undefined;

    // Its page keeps loading: the script still runs, but this view is not its.
    await agent.open("<title>Late</title>late");
    await new Promise((resolve) => setTimeout(resolve, 600));
    expect(controller.view.name).toBeDefined();
    expect(chat.named).toHaveLength(namedBefore);
  });

  it("starts for a configured browser tool a script calls, and follows the agent to another tab", async () => {
    const { agent, controller, chat, run } = await setup();
    const first = await agent.open("<title>First</title>first");
    run("code-1");
    controller.callStarted("chat", { id: "code-1", name: "code" }, chat.api);
    // The script's nested DevTools MCP call reads the page: no browser event, but browser work.
    const nested = {
      id: "n1",
      name: "mcp__chrome_devtools__take_snapshot",
      parentCallId: "code-1",
    };
    controller.callStarted("chat", nested);
    await until(() => controller.view.following?.targetId === first, "the view on the front tab");
    expect(chat.named.map((entry) => entry.callId)).toEqual(["code-1"]);
    expect(controller.callEnded("chat", nested)).toBeUndefined();

    const second = await agent.open("<title>Second</title>second");
    await until(() => controller.view.following?.targetId === second, "the second tab");
    // Let the once-a-second read of the tab order see the second tab in front first.
    await new Promise((resolve) => setTimeout(resolve, 1_500));
    await agent.activate(first);
    await until(
      () => controller.view.following?.targetId === first,
      "back on the first tab",
      5_000,
    );

    // The turn's final answer stops it at once.
    controller.turnEnded("chat");
    await until(() => controller.view.name === undefined, "the stop");
  });

  it("captures and encodes only while someone watches, and a joiner after a pause sees the page within a second", async () => {
    const { agent, streams, controller, viewer, metrics } = await setup();
    await agent.open(SPINNER);
    expect(await controller.startByHand("chat", streams, "Spinner")).toMatchObject({
      name: "browser",
      started: true,
    });
    // Nobody watches the animating page: nothing reaches ffmpeg, so it has not even begun.
    await new Promise((resolve) => setTimeout(resolve, 1_000));
    const [stream] = streams.list(true).streams;
    expect(stream).toMatchObject({ name: "browser", live: true });
    expect(stream?.codec).toBeUndefined();

    const unwatch = streams.relay.watch("browser", viewer)!;
    expect(await firstKeyframe(viewer)).toBeLessThan(1_500);
    await until(() => frames(viewer) > 10, "the page animating");
    unwatch();

    // Nobody watches for a while: the capture stops. A joiner gets the picture from before at
    // once, then the producer's fresh keyframe.
    await new Promise((resolve) => setTimeout(resolve, 2_500));
    const joiner = new Viewer();
    streams.relay.watch("browser", joiner);
    expect(joiner.log().slice(0, 3)).toEqual(["hello", "config", "K"]);
    const cached = frames(joiner);
    expect(await nextKeyframe(joiner)).toBeLessThan(1_500);

    await controller.stopByHand("chat");
    metrics.flush();
    // What went into the stream is what the viewers got, give or take the frames on their way
    // when the first one left: 2.5 s of an animating page went nowhere.
    const published = publishes.find((event) => event.name === "server.live_stream_publish");
    const ingested = published?.fields.frames ?? 0;
    const live = frames(viewer) + frames(joiner) - cached;
    expect(ingested).toBeGreaterThanOrEqual(live);
    expect(ingested - live).toBeLessThanOrEqual(5);
  });

  it("publishes again once the owner resumes a stream they stopped, without a new start", async () => {
    const { agent, streams, controller, viewer } = await setup();
    await agent.open(SPINNER);
    await controller.startByHand("chat", streams, "Spinner");
    streams.relay.watch("browser", viewer);
    await until(() => viewer.log().includes("K"), "a keyframe");

    // The owner's Stop in the app: the publish ends, the view waits to publish again.
    streams.setPaused("browser", true, true);
    await until(() => viewer.log().includes("state:false"), "Not live");
    expect(controller.view.name).toBe("browser");
    viewer.sent.length = 0;
    streams.setPaused("browser", false, true);
    await until(() => viewer.log().includes("state:true"), "live again");
    await until(() => viewer.log().includes("K"), "a keyframe after the resume");
  });

  it("lets go of the stream it was publishing to again when stopped, so the next start gets the same name", async () => {
    const { agent, streams, controller } = await setup();
    await agent.open(SPINNER);
    await controller.startByHand("chat", streams, "Spinner");
    // Publishing again takes a while after it has the stream.
    const publish = streams.publish.bind(streams);
    let holding = false;
    streams.publish = async (name) => {
      const publisher = await publish(name);
      holding = true;
      await new Promise((resolve) => setTimeout(resolve, 300));
      return publisher;
    };
    // The owner's Stop and Resume end the publish; the view publishes again.
    streams.setPaused("browser", true, true);
    streams.setPaused("browser", false, true);
    await until(() => holding, "the publish again under way");

    await controller.stopByHand("chat");
    expect(await controller.startByHand("chat", streams, "Spinner")).toMatchObject({
      name: "browser",
      started: true,
    });
  });

  it("starts and stops by hand; a stop holds until the turn ends", async () => {
    const { agent, streams, controller, chat, run } = await setup();
    const tab = await agent.open("<title>Pricing page</title>prices");
    await agent.open("<title>Other</title>other");

    const started = await controller.startByHand("chat", streams, "pricing");
    expect(started).toMatchObject({ name: "browser", started: true });
    expect(controller.view.following?.targetId).toBe(tab);

    expect(await controller.stopByHand("chat")).toBe(true);
    run("code-1");
    controller.callStarted("chat", { id: "code-1", name: "code" }, chat.api);
    await agent.open("<title>Third</title>third");
    await new Promise((resolve) => setTimeout(resolve, 600));
    expect(controller.view.name).toBeUndefined();

    controller.turnEnded("chat");
    run("bash-2");
    controller.callStarted(
      "chat",
      { id: "bash-2", name: "bash", arguments: { command: "agent-browser open x" } },
      chat.api,
    );
    await until(() => controller.view.name === "browser", "the view in the next turn");
  });
});
