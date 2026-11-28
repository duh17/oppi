import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { LiveStreams } from "../../server/src/live-streams/live-streams.ts";
import { readMediaFrameHeader } from "../../server/src/live-streams/media-frame.ts";
import type { ViewerSocket } from "../../server/src/live-streams/relay.ts";
import { findChromium, LiveBrowser } from "./browser.ts";
import { findFfmpeg, LiveView } from "./live-view.ts";

// A real headless Chromium and ffmpeg (as `browser.test.ts`, it fails without them), publishing
// through the server's own `LiveStreams`, the object `oppiHost().liveStreams(env)` reaches.
const chrome = findChromium();
const ffmpeg = findFfmpeg();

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
      return header.config ? `config:${header.codec}` : header.keyframe ? "K" : "P";
    });
  }
  async until(entry: string): Promise<void> {
    const deadline = Date.now() + 15_000;
    while (!this.log().includes(entry)) {
      if (Date.now() > deadline) throw new Error(`no ${entry} in ${this.log().join(" ")}`);
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
  }
}

const cleanups: (() => Promise<void> | void)[] = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) await cleanup();
});

async function setup(switchOn = true) {
  if (!chrome || !ffmpeg) throw new Error("The live view needs Chromium and ffmpeg installed");
  const dataDir = mkdtempSync(join(tmpdir(), "live-browser-streams-"));
  const streams = new LiveStreams({ dataDir, enabled: () => switchOn, rtmpPort: () => 0 });
  cleanups.push(
    () => rmSync(dataDir, { recursive: true, force: true }),
    () => streams.stop(),
  );
  const browser = await LiveBrowser.launch(chrome);
  cleanups.push(() => browser.close());
  const view = new LiveView(browser, ffmpeg);
  cleanups.push(() => view.stop());
  return { streams, browser, view };
}

describe("LiveView", () => {
  it("streams the page while an action runs, and ends as Not live when stopped", async () => {
    const { streams, view } = await setup();
    const viewer = new Viewer();

    expect(await view.actionStarted(streams)).toEqual({ name: "browser", started: true });
    streams.relay.watch("browser", viewer);
    // The blank page's first frame arrives as H.264 a device decodes from its keyframe.
    await viewer.until("K");
    expect(viewer.log().slice(0, 3)).toEqual(["hello", "config:h264", "K"]);
    view.actionEnded();
    // A second action while it is live keeps the same stream.
    expect(await view.actionStarted(streams)).toEqual({ name: "browser", started: false });
    view.actionEnded();

    await view.stop();
    await viewer.until("state:false");
    // The stream stays for the next action, which starts it again.
    expect(streams.list(false).streams).toEqual([
      expect.objectContaining({ name: "browser", live: false }),
    ]);
    expect(await view.actionStarted(streams)).toEqual({ name: "browser", started: true });
  });

  it("waits for a device to watch, and stops waiting when none does in time", async () => {
    const { streams, view } = await setup();
    await view.actionStarted(streams);

    const started = Date.now();
    expect(await view.waitForViewer(streams, 400)).toBe(0);
    expect(Date.now() - started).toBeGreaterThanOrEqual(400);

    const waiting = view.waitForViewer(streams, 10_000);
    setTimeout(() => streams.relay.watch("browser", new Viewer()), 300);
    expect(await waiting).toBe(1);
  });

  it("takes the next stream name while another browser publishes", async () => {
    const first = await setup();
    const otherBrowser = await LiveBrowser.launch(chrome!);
    cleanups.push(() => otherBrowser.close());
    const second = new LiveView(otherBrowser, ffmpeg);
    cleanups.push(() => second.stop());

    expect(await first.view.actionStarted(first.streams)).toMatchObject({ name: "browser" });
    expect(await second.actionStarted(first.streams)).toMatchObject({ name: "browser-2" });
  });

  it("says why there is no live view", async () => {
    const off = await setup(false);
    expect(await off.view.actionStarted(off.streams)).toEqual({
      unavailable: "Live Streams is off on this server (Server Settings → Features)",
    });
    expect(await off.view.actionStarted(undefined)).toEqual({
      unavailable: "this Oppi server has no live streams",
    });
    expect(await new LiveView(off.browser, undefined).actionStarted(off.streams)).toEqual({
      unavailable: "ffmpeg is not installed (brew install ffmpeg)",
    });
  });
});
