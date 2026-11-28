/**
 * A browser's live view: while the agent acts, the page's frames (CDP screencast JPEGs) go
 * through ffmpeg (x264 `zerolatency`, a keyframe every 2 s, no B-frames) into a live stream the
 * extension publishes through `oppiHost().liveStreams(env)`, which keeps the stream's key. It starts
 * with an action and stops `IDLE_STOP_MS` after the last one ends, or at once when the turn
 * ends, so nothing streams long when no one asked for it.
 *
 * Chromium sends a frame only when the page changes, and ffmpeg's MJPEG reader hands a frame on
 * only once the next one starts, so the last frame is sent again shortly after the page settles
 * and then once a second: the newest picture shows, and a device that joins gets a keyframe soon.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { accessSync, constants } from "node:fs";
import { delimiter, join } from "node:path";
import type { OppiLiveStreamPublisher, OppiLiveStreams } from "oppi/v1";
import type { LiveBrowser } from "./browser.ts";

export const IDLE_STOP_MS = 20_000;
/** The streams one server's browsers publish to: the first not in use. */
export const STREAM_NAMES = ["browser", "browser-2", "browser-3", "browser-4"] as const;
const REPEAT_AFTER_CHANGE_MS = 250;
const REPEAT_EVERY_MS = 1_000;

/** `LIVE_BROWSER_FFMPEG`, else `ffmpeg` on the PATH or in Homebrew's folders. */
export function findFfmpeg(env: NodeJS.ProcessEnv = process.env): string | undefined {
  if (env.LIVE_BROWSER_FFMPEG)
    return executable(env.LIVE_BROWSER_FFMPEG) ? env.LIVE_BROWSER_FFMPEG : undefined;
  const dirs = [
    ...(env.PATH ?? "").split(delimiter),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/usr/bin",
  ];
  return dirs
    .filter(Boolean)
    .map((dir) => join(dir, "ffmpeg"))
    .find(executable);
}

function executable(path: string): boolean {
  try {
    accessSync(path, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

const FFMPEG_ARGS = [
  // Start on the first frame instead of probing seconds of input.
  "-hide_banner -nostats -loglevel error -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0",
  "-use_wallclock_as_timestamps 1 -f mjpeg -i pipe:0",
  "-vf scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuv420p",
  "-c:v libx264 -preset veryfast -tune zerolatency -bf 0 -force_key_frames expr:gte(t,n_forced*2)",
  "-b:v 2M -maxrate 2M -bufsize 1M -f flv pipe:1",
].flatMap((group) => group.split(" "));

interface Running {
  name: string;
  publisher: OppiLiveStreamPublisher;
  ffmpeg: ChildProcess;
  stopScreencast: () => Promise<void>;
  repeat: NodeJS.Timeout;
}

export type LiveViewStart = { name: string; started: boolean } | { unavailable: string };

export class LiveView {
  private running: Running | undefined;
  private starting: Promise<LiveViewStart> | undefined;
  private idle: NodeJS.Timeout | undefined;
  private actions = 0;

  constructor(
    private readonly browser: LiveBrowser,
    private readonly ffmpegPath: string | undefined,
  ) {}

  /** The stream it publishes to while live. */
  get name(): string | undefined {
    return this.running?.name;
  }

  /**
   * Holds the stream open for one action: starts it when it is not live, and keeps it from the
   * idle stop until `actionEnded`. Resolves with the stream's name, or why there is no live view.
   */
  async actionStarted(streams: OppiLiveStreams | undefined): Promise<LiveViewStart> {
    this.actions++;
    clearTimeout(this.idle);
    if (this.running) return { name: this.running.name, started: false };
    this.starting ??= this.start(streams).finally(() => (this.starting = undefined));
    return this.starting;
  }

  /** The action is over: the stream stops `IDLE_STOP_MS` from now unless another starts. */
  actionEnded(): void {
    this.actions = Math.max(0, this.actions - 1);
    if (this.actions > 0 || !this.running) return;
    clearTimeout(this.idle);
    this.idle = setTimeout(() => void this.stop(), IDLE_STOP_MS);
  }

  /** Devices watching once one is, or when `timeoutMs` passes. */
  async waitForViewer(streams: OppiLiveStreams, timeoutMs: number): Promise<number> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const name = this.running?.name;
      const watching = name ? streams.viewers(name) : 0;
      if (watching > 0 || !name || Date.now() >= deadline) return watching;
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
  }

  /** Stops the stream now: devices show Not live. */
  async stop(): Promise<void> {
    clearTimeout(this.idle);
    const running = this.running;
    if (!running) return;
    this.running = undefined;
    clearInterval(running.repeat);
    await running.stopScreencast();
    // Its last frames reach the stream before it ends.
    running.ffmpeg.stdin?.end();
    const exited =
      running.ffmpeg.exitCode !== null
        ? Promise.resolve()
        : new Promise<void>((resolve) => running.ffmpeg.once("exit", () => resolve()));
    const killed = setTimeout(() => running.ffmpeg.kill("SIGKILL"), 1_500);
    await exited;
    clearTimeout(killed);
    running.publisher.end();
  }

  /** Kills ffmpeg now, for a process that is exiting. */
  kill(): void {
    this.running?.ffmpeg.kill("SIGKILL");
  }

  private async start(streams: OppiLiveStreams | undefined): Promise<LiveViewStart> {
    if (!streams) return { unavailable: "this Oppi server has no live streams" };
    if (!this.ffmpegPath) return { unavailable: "ffmpeg is not installed (brew install ffmpeg)" };
    let publisher: OppiLiveStreamPublisher | undefined;
    for (const name of STREAM_NAMES) {
      try {
        publisher = await streams.publish(name);
        break;
      } catch (error) {
        const message = (error as Error).message;
        if (!message.includes("already has a publisher")) return { unavailable: message };
      }
    }
    if (!publisher)
      return { unavailable: `every browser live stream (${STREAM_NAMES.join(", ")}) is in use` };

    const ffmpeg = spawn(this.ffmpegPath, FFMPEG_ARGS, { stdio: ["pipe", "pipe", "pipe"] });
    let stderr = "";
    ffmpeg.stderr?.on(
      "data",
      (chunk: Buffer) => (stderr = (stderr + chunk.toString()).slice(-2_000)),
    );
    ffmpeg.stdout?.on("data", (chunk: Buffer) => publisher.write(chunk));
    ffmpeg.stdin?.on("error", () => {});
    ffmpeg.once("exit", (code) => {
      if (this.running?.ffmpeg !== ffmpeg) return;
      process.stderr.write(`[live-browser] ffmpeg exited (${code}): ${stderr.trim()}\n`);
      void this.stop();
    });
    // The server ended the publish: the stream was stopped or removed, or Live Streams went off.
    void publisher.ended.then(() => {
      if (this.running?.publisher === publisher) void this.stop();
    });

    let last: Buffer | undefined;
    let lastWrite = 0;
    let repeated = false;
    let blocked = false;
    const feed = (jpeg: Buffer): void => {
      lastWrite = Date.now();
      if (blocked || !ffmpeg.stdin?.writable) return;
      if (!ffmpeg.stdin.write(jpeg)) {
        blocked = true;
        ffmpeg.stdin.once("drain", () => (blocked = false));
      }
    };
    const repeat = setInterval(() => {
      const quiet = Date.now() - lastWrite;
      if (!last || (repeated ? quiet < REPEAT_EVERY_MS : quiet < REPEAT_AFTER_CHANGE_MS)) return;
      repeated = true;
      feed(last);
    }, 100);
    let stopScreencast: () => Promise<void>;
    try {
      stopScreencast = await this.browser.startScreencast((jpeg) => {
        last = jpeg;
        repeated = false;
        feed(jpeg);
      });
    } catch (error) {
      clearInterval(repeat);
      ffmpeg.kill("SIGKILL");
      publisher.end();
      return { unavailable: `the browser could not stream: ${(error as Error).message}` };
    }
    this.running = { name: publisher.name, publisher, ffmpeg, stopScreencast, repeat };
    return { name: publisher.name, started: true };
  }
}
