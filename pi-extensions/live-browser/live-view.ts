/**
 * The live view: a watched tab's frames (CDP screencast JPEGs) go through ffmpeg (x264
 * `zerolatency`, a keyframe every 2 s, no B-frames) into a live stream the extension publishes
 * through `oppiHost().liveStreams`, which keeps the stream's key. The stream keeps one frame size
 * (`FRAME_SIZE`, letterboxed) so it can follow the agent from tab to tab, and from browser to
 * browser, without restarting.
 *
 * Chromium sends a frame only when the page changes, and ffmpeg's MJPEG reader hands a frame on
 * only once the next one starts, so the last frame is sent again shortly after the page settles
 * and then once a second: the newest picture shows, and a device that joins gets a keyframe soon.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { accessSync, constants } from "node:fs";
import { delimiter, join } from "node:path";
import type { OppiLiveStreamPublisher, OppiLiveStreams } from "oppi/v1";
import { FRAME_SIZE, type BrowserWatch } from "./watch.ts";

/** The streams one server's live views publish to: the first not in use. */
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

const { width: W, height: H } = FRAME_SIZE;
const FFMPEG_ARGS = [
  // Start on the first frame instead of probing seconds of input.
  "-hide_banner -nostats -loglevel error -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0",
  "-use_wallclock_as_timestamps 1 -f mjpeg -i pipe:0",
  `-vf scale=${W}:${H}:force_original_aspect_ratio=decrease:force_divisible_by=2,pad=${W}:${H}:(ow-iw)/2:(oh-ih)/2,format=yuv420p`,
  "-c:v libx264 -preset veryfast -tune zerolatency -bf 0 -force_key_frames expr:gte(t,n_forced*2)",
  "-b:v 2M -maxrate 2M -bufsize 1M -f flv pipe:1",
].flatMap((group) => group.split(" "));

interface Running {
  name: string;
  /** Which start this is: a stream name comes back at the next start. */
  generation: number;
  publisher: OppiLiveStreamPublisher;
  ffmpeg: ChildProcess;
  repeat: NodeJS.Timeout;
  /** Hands a frame to ffmpeg. */
  feed: (jpeg: Buffer) => void;
}

interface Source {
  watch: BrowserWatch;
  targetId: string;
  stop: () => Promise<void>;
}

export type LiveViewStart = { name: string; started: boolean } | { unavailable: string };

export class LiveView {
  private running: Running | undefined;
  private starts = 0;
  private starting: Promise<LiveViewStart> | undefined;
  private source: Source | undefined;
  /** Source switches, one at a time. */
  private switching: Promise<void> = Promise.resolve();
  private last: Buffer | undefined;
  private repeated = false;

  constructor(
    private readonly ffmpegPath: string | undefined,
    /** Called once the stream stops, whoever stopped it (`stop`, ffmpeg, the server). */
    private readonly onStopped: () => void = () => {},
  ) {}

  /** The stream it publishes to while live. */
  get name(): string | undefined {
    return this.running?.name;
  }

  /** Which start is live: it differs from every earlier one, whatever stream it publishes to. */
  get generation(): number | undefined {
    return this.running?.generation;
  }

  /** The tab it streams now. */
  get following(): { watch: BrowserWatch; targetId: string } | undefined {
    return this.source;
  }

  /** Starts publishing when it is not live; resolves with the stream, or why there is none. */
  start(streams: OppiLiveStreams | undefined): Promise<LiveViewStart> {
    if (this.running) return Promise.resolve({ name: this.running.name, started: false });
    this.starting ??= this.publish(streams).finally(() => (this.starting = undefined));
    return this.starting;
  }

  /** Streams `targetId` of `watch` from now on, in place of the tab before. */
  follow(watch: BrowserWatch, targetId: string): Promise<void> {
    const next = this.switching.then(async () => {
      if (!this.running) return;
      if (this.source?.watch === watch && this.source.targetId === targetId) return;
      await this.source?.stop();
      this.source = undefined;
      this.last = undefined;
      try {
        const stop = await watch.screencast(targetId, (jpeg) => {
          this.last = jpeg;
          this.repeated = false;
          this.running?.feed(jpeg);
        });
        if (this.running) this.source = { watch, targetId, stop };
        else await stop();
      } catch (error) {
        process.stderr.write(
          `[live-browser] could not stream ${targetId}: ${(error as Error).message}\n`,
        );
      }
    });
    this.switching = next.catch(() => {});
    return next;
  }

  /** Stops the stream now: devices show Not live. The browser is left as it is. */
  async stop(): Promise<void> {
    const running = this.running;
    if (!running) return;
    this.running = undefined;
    clearInterval(running.repeat);
    await this.switching;
    await this.source?.stop();
    this.source = undefined;
    this.last = undefined;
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
    this.onStopped();
  }

  /** Kills ffmpeg now, for a process that is exiting. */
  kill(): void {
    this.running?.ffmpeg.kill("SIGKILL");
  }

  private async publish(streams: OppiLiveStreams | undefined): Promise<LiveViewStart> {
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

    let lastWrite = 0;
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
      const last = this.last;
      if (!last || (this.repeated ? quiet < REPEAT_EVERY_MS : quiet < REPEAT_AFTER_CHANGE_MS))
        return;
      this.repeated = true;
      feed(last);
    }, 100);
    this.running = {
      name: publisher.name,
      generation: ++this.starts,
      publisher,
      ffmpeg,
      repeat,
      feed,
    };
    return { name: publisher.name, started: true };
  }
}
