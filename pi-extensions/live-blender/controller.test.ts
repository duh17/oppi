import { mkdtempSync, rmSync } from "node:fs";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { OppiSessionLiveStreams, OppiToolLiveStream } from "oppi/v1";
import { LiveStreams } from "../../server/src/live-streams/live-streams.ts";
import { readMediaFrameHeader } from "../../server/src/live-streams/media-frame.ts";
import type { ViewerSocket } from "../../server/src/live-streams/relay.ts";
import { DEFAULT_CONFIG, type LiveBlenderConfig } from "./config.ts";
import { LiveBlenderController, LiveBlenders } from "./controller.ts";
import { FrameListener } from "./frames.ts";
import { findFfmpeg } from "./live-view.ts";
import { TestBlender, type TestBlenderOptions } from "./test-blender.ts";

// A stand-in for Blender's MCP add-on (`test-blender.ts`) and real ffmpeg, publishing through
// the server's own `LiveStreams`, the object `oppiHost().sessionLiveStreams` reaches.
const ffmpeg = findFfmpeg();
const STREAM = "blender-test";
const SCENE = { id: "call-1", name: "mcp__blender__get_scene_info" };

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

async function until(check: () => boolean, what: string, timeoutMs = 10_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`Timed out waiting for ${what}`);
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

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

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

async function setup(config: Partial<LiveBlenderConfig> = {}, blenderOptions?: TestBlenderOptions) {
  if (!ffmpeg) throw new Error("The live view needs ffmpeg installed");
  const blender = await TestBlender.launch(blenderOptions);
  cleanups.push(() => blender.close());
  const dataDir = mkdtempSync(join(tmpdir(), "live-blender-streams-"));
  const streams = new LiveStreams({
    dataDir,
    enabled: () => true,
    rtmpPort: () => 0,
  });
  cleanups.push(
    () => rmSync(dataDir, { recursive: true, force: true }),
    () => streams.stop(),
  );
  const settings: { -readonly [K in keyof LiveBlenderConfig]: LiveBlenderConfig[K] } = {
    ...DEFAULT_CONFIG,
    stream: STREAM,
    port: blender.port,
    ...config,
  };
  const controller = new LiveBlenderController({ config: () => settings, ffmpeg });
  cleanups.push(() => controller.dispose());
  let running: string | undefined;
  const chat = session(streams, () => running);
  const viewer = new Viewer();
  return {
    blender,
    settings,
    streams,
    controller,
    chat,
    viewer,
    run: (id?: string) => (running = id),
  };
}

describe("LiveBlenderController", () => {
  it("streams Blender from its first call, under the running row, until the turn ends", async () => {
    const { blender, streams, controller, chat, viewer, run } = await setup();
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await until(() => controller.view.name === STREAM, "the stream");
    expect(blender.drawing).toBe(true);
    await until(() => chat.named.length > 0, "the row");
    expect(chat.named).toEqual([{ callId: SCENE.id, stream: { name: STREAM, label: "Blender" } }]);
    streams.relay.watch(STREAM, viewer);
    await until(() => viewer.log().includes("K"), "a keyframe");

    // The call's stored result keeps the stream.
    expect(controller.callEnded("chat", SCENE)).toEqual({
      liveStream: { name: STREAM, label: "Blender" },
    });
    run(undefined);
    expect(controller.view.name).toBe(STREAM);

    // The final answer: Not live, and Blender stops drawing.
    controller.turnEnded("chat");
    await until(() => viewer.log().includes("state:false"), "Not live");
    await until(() => !blender.drawing, "Blender to stop drawing");
    expect(controller.view.name).toBeUndefined();
  });

  it("shows a code mode script's Blender work under the code mode row, and ignores other calls", async () => {
    const { blender, controller, chat, run } = await setup();
    run("code-1");
    controller.callStarted("chat", { id: "code-1", name: "code" }, chat.api);
    controller.callStarted("chat", { id: "n0", name: "bash", parentCallId: "code-1" });
    controller.callStarted("chat", { id: "n1", name: "mcp__chrome_devtools__click" });
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(controller.view.name).toBeUndefined();
    expect(blender.commands).toEqual([]);

    const nested = { id: "n2", name: "mcp__blender__execute_blender_code", parentCallId: "code-1" };
    controller.callStarted("chat", nested, chat.api);
    await until(() => chat.named.length > 0, "the row");
    expect(chat.named.map((entry) => entry.callId)).toEqual(["code-1"]);
    expect(controller.callEnded("chat", nested)).toBeUndefined();
    expect(controller.callEnded("chat", { id: "code-1", name: "code" })).toEqual({
      liveStream: { name: STREAM, label: "Blender" },
    });
    // One stream for every call of the turn: the next call is shown, not started again.
    run("call-2");
    controller.callStarted("chat", { id: "call-2", name: "mcp__blender__look" }, chat.api);
    await until(() => chat.named.length === 2, "the second row");
    expect(chat.named[1]?.callId).toBe("call-2");
    expect(blender.commands).toHaveLength(1);
  });

  it("stops the idle time after the last Blender call, and starts again at the next", async () => {
    const { blender, controller, chat, run } = await setup({ idleSeconds: 1 });
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await until(() => blender.drawing, "Blender drawing");
    controller.callEnded("chat", SCENE);
    run(undefined);
    await until(() => !blender.drawing && controller.view.name === undefined, "the idle stop");

    run("call-2");
    controller.callStarted("chat", { id: "call-2", name: "mcp__blender__look" }, chat.api);
    await until(() => blender.drawing, "Blender drawing again");
    expect(controller.view.name).toBe(STREAM);
  });

  it("does not show a stream that started after its call ended under another call's row", async () => {
    const { blender, controller, chat, run } = await setup({}, { delayMs: 300 });
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    expect(controller.callEnded("chat", SCENE)).toBeUndefined();
    // A bash call runs when Blender starts drawing: not Blender work, so not its row.
    run("bash-1");
    await until(() => blender.drawing && controller.view.name === STREAM, "the stream");
    expect(chat.named).toEqual([]);

    run("call-2");
    controller.callStarted("chat", { id: "call-2", name: "mcp__blender__look" }, chat.api);
    await until(() => chat.named.length > 0, "the row");
    expect(chat.named.map((entry) => entry.callId)).toEqual(["call-2"]);
  });

  it("starts again when Blender ends the stream during a Blender call, as at a view resize", async () => {
    const { blender, controller, chat, run } = await setup();
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await until(() => chat.named.length === 1, "the row");
    blender.endFrames();
    await until(() => blender.frames.length === 2 && blender.drawing, "a second start");
    await until(() => chat.named.length === 2, "the row again");
    expect(controller.view.name).toBe(STREAM);

    // Between Blender calls it waits for the next one.
    controller.callEnded("chat", SCENE);
    run(undefined);
    blender.endFrames();
    await until(() => controller.view.name === undefined, "the stop");
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(blender.frames).toHaveLength(2);
  });

  it("stops Blender while the owner has the stream stopped, and streams again once they resume it", async () => {
    const { blender, streams, controller, chat, viewer, run } = await setup();
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await until(() => blender.drawing, "Blender drawing");
    streams.relay.watch(STREAM, viewer);
    await until(() => viewer.log().includes("K"), "a keyframe");
    // The owner's Stop in the app.
    streams.setPaused(STREAM, true, true);
    await until(() => !blender.drawing, "Blender to stop drawing");
    expect(controller.view.name).toBe(STREAM);

    viewer.sent.length = 0;
    streams.setPaused(STREAM, false, true);
    await until(() => blender.frames.length === 2 && blender.capturing, "Blender drawing again");
    await until(() => viewer.log().includes("K"), "a keyframe after the resume");
  });

  it("draws only while someone watches, and a joiner after a pause sees the view within a second", async () => {
    const { blender, streams, controller, chat, viewer, run } = await setup();
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await until(() => blender.drawing, "Blender connected");
    // Nobody watches: Blender captures nothing.
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(blender.capturing).toBe(false);

    const unwatch = streams.relay.watch(STREAM, viewer)!;
    expect(await firstKeyframe(viewer)).toBeLessThan(1_500);
    expect(blender.capturing).toBe(true);
    unwatch();
    await until(() => !blender.capturing, "Blender to pause");

    // Nobody watches for a while. A joiner gets the picture from before at once, then Blender's
    // fresh keyframe.
    await new Promise((resolve) => setTimeout(resolve, 2_500));
    const joiner = new Viewer();
    streams.relay.watch(STREAM, joiner);
    expect(joiner.log().slice(0, 3)).toEqual(["hello", "config", "K"]);
    expect(await nextKeyframe(joiner)).toBeLessThan(1_500);
    // One connection all along: Blender was paused, never started again.
    expect(blender.frames).toHaveLength(1);
  });

  it("says why when Blender is not running, without a stream, and tries again at the next call", async () => {
    const { blender, settings, streams, controller, chat, run } = await setup();
    const port = blender.port;
    await blender.close();
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await new Promise((resolve) => setTimeout(resolve, 300));
    const outcome = controller.callEnded("chat", SCENE);
    expect(outcome?.unavailable).toBe(
      `Blender is not running, or its MCP add-on is not listening on 127.0.0.1:${port}`,
    );
    expect(controller.view.name).toBeUndefined();
    expect(chat.named).toEqual([]);
    // The publish it opened first was ended: the stream takes a new publisher.
    (await streams.publish(STREAM)).end();

    // Blender starts: the next Blender call streams.
    const started = await TestBlender.launch();
    cleanups.push(() => started.close());
    settings.port = started.port;
    run("call-2");
    controller.callStarted("chat", { id: "call-2", name: "mcp__blender__look" }, chat.api);
    await until(() => started.drawing && controller.view.name === STREAM, "the stream");
  });

  it("says why when Blender cannot draw", async () => {
    const blender = await TestBlender.launch({
      error: JSON.stringify({
        exception_type: "RuntimeError",
        message: "Blender shows no 3D viewport",
      }),
    });
    cleanups.push(() => blender.close());
    const { controller, chat, run } = await setup({ port: blender.port });
    run(SCENE.id);
    controller.callStarted("chat", SCENE, chat.api);
    await new Promise((resolve) => setTimeout(resolve, 300));
    expect(controller.callEnded("chat", SCENE)?.unavailable).toBe(
      "Blender: RuntimeError: Blender shows no 3D viewport",
    );
  });
});

describe("LiveBlenders", () => {
  const call = (id: string) => ({ id, name: "mcp__blender__execute_blender_code" });

  async function setupBlenders() {
    const { streams } = await setup();
    const launch = async () => {
      const blender = await TestBlender.launch();
      cleanups.push(() => blender.close());
      return blender;
    };
    const shared = await launch();
    const config = { ...DEFAULT_CONFIG, stream: STREAM, port: shared.port };
    const blenders = new LiveBlenders({ config: () => config, ffmpeg });
    cleanups.push(() => blenders.dispose());
    return { streams, launch, shared, config, blenders };
  }

  it("streams each session's own Blender, under a name no other session's takes", async () => {
    const { streams, launch, shared, blenders } = await setupBlenders();
    const [first, second] = [await launch(), await launch()];
    const one = session(streams, () => "one-2");
    const two = session(streams, () => "two-2");

    // The call that opens the session's Blender names its port; the next one streams it.
    blenders.callStarted("one", call("one-1"), one.api);
    await until(() => shared.drawing, "the configured Blender");
    await until(() => one.named.length > 0, "the first call's row");
    // The first call's result keeps no stream of the configured Blender.
    expect(
      blenders.callEnded("one", call("one-1"), { result: "", port: first.port }),
    ).toBeUndefined();
    await until(() => !shared.drawing, "the configured Blender to be left");
    one.named.length = 0;
    blenders.callStarted("one", call("one-2"), one.api);
    await until(() => first.drawing && one.named.length > 0, "the first session's stream");

    // Its stream ends: another session's Blender does not take the name its rows hold.
    blenders.callEnded("one", call("one-2"), { result: "", port: first.port });
    blenders.turnEnded("one");
    await until(() => !first.drawing, "the first Blender to stop drawing");
    blenders.callStarted("two", call("two-1"), two.api);
    blenders.callEnded("two", call("two-1"), { result: "", port: second.port });
    await until(() => !shared.drawing, "the configured Blender to be left again");
    two.named.length = 0;
    blenders.callStarted("two", call("two-2"), two.api);
    await until(() => two.named.length > 0, "the second session's row");
    expect(one.named[0]?.stream.name).toBe(`${STREAM}-${first.port}`);
    expect(two.named[0]?.stream.name).toBe(`${STREAM}-${second.port}`);

    // One session's end leaves the other's stream on.
    blenders.callStarted("one", call("one-3"), one.api);
    await until(() => first.drawing, "the first Blender again");
    blenders.turnEnded("one");
    await until(() => !first.drawing, "the first Blender to stop drawing");
    expect(second.drawing).toBe(true);
    expect(shared.drawing).toBe(false);
  });

  it("stops a stream at the turn's end after the configured port was edited during a call", async () => {
    const { streams, launch, shared, config, blenders } = await setupBlenders();
    const other = await launch();
    const chat = session(streams, () => "call-1");
    blenders.callStarted("chat", call("call-1"), chat.api);
    await until(() => shared.drawing, "the stream");
    config.port = other.port;
    blenders.callEnded("chat", call("call-1"), { result: "" });
    blenders.turnEnded("chat");
    await until(() => !shared.drawing, "Blender to stop drawing");
  });
});

describe("FrameListener", () => {
  it("takes only a connection that sends its token, then stops listening", async () => {
    const token = "0123456789abcdef0123456789abcdef";
    const listener = await FrameListener.open(token);
    cleanups.push(() => listener.close());
    const send = (line: string) => {
      const socket = connect({ host: "127.0.0.1", port: listener.port });
      socket.on("error", () => {});
      socket.write(line);
      cleanups.push(() => void socket.destroy());
      return new Promise<boolean>((resolve) => {
        socket.once("close", () => resolve(false));
        setTimeout(() => resolve(!socket.destroyed), 500);
      });
    };
    // A wrong token, or a bad size, is closed.
    expect(await send(`${"f".repeat(32)} 64 36 linear\n`)).toBe(false);
    expect(await send(`${token} 63 36 linear\n`)).toBe(false);
    expect(await send(`${token} 64 36 hdr\n`)).toBe(false);
    expect(await send(`${token} 64 36 linear extra\n`)).toBe(false);

    const accepted = send(`${token} 64 36 linear\nRGBA`);
    const source = await listener.accepted;
    expect(await accepted).toBe(true);
    expect({ width: source.width, height: source.height, transfer: source.transfer }).toEqual({
      width: 64,
      height: 36,
      transfer: "linear",
    });
    // The frames start right after the header.
    source.socket.resume();
    const first = await new Promise<Buffer>((resolve) => source.socket.once("data", resolve));
    expect(first.toString()).toBe("RGBA");
    // No second connection gets in.
    await expect(
      new Promise((resolve, reject) => {
        const socket = connect({ host: "127.0.0.1", port: listener.port });
        socket.once("connect", () => resolve(socket.destroy()));
        socket.once("error", reject);
      }),
    ).rejects.toThrow();
    source.socket.destroy();
  });
});
