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
 *
 * It captures only while someone watches (`onWatchers`: devices and local readers). At 0 the
 * screencast stops and ffmpeg waits on its input, costing nothing, while the publish stays open;
 * at the next watcher the screencast starts again, and the first frame after a pause of 2 s or
 * more is a keyframe (the forced keyframes count from the last one, not from the start), so a
 * joiner sees the page within about a second. That keyframe is a fresh screencast frame: the JPEG
 * ffmpeg held from before the pause keeps the time it arrived, so it goes out as the old group's
 * last frame.
 *
 * A publish the server closed (the stream was stopped, the publish dropped) or an encoder that
 * died is published again with backoff, to the same stream, while the view is on; a stream that
 * was removed, or Live Streams going off, stops the view. `stop()` ends everything it started:
 * the screencast, its timer, ffmpeg (killed if it does not exit), and the watcher listener.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { accessSync, constants } from "node:fs";
import { delimiter, join } from "node:path";
import type { OppiLiveStreamEnd, OppiLiveStreamPublisher, OppiLiveStreams } from "oppi/v1";
import { FRAME_SIZE, type BrowserWatch } from "./watch.ts";

/** The streams one server's live views publish to: the first not in use. */
export const STREAM_NAMES = ["browser", "browser-2", "browser-3", "browser-4"] as const;
const REPEAT_AFTER_CHANGE_MS = 250;
const REPEAT_EVERY_MS = 1_000;
/** The first wait before publishing again, doubled at each failure in a row, up to the most. */
export const RETRY_FIRST_MS = 500;
export const RETRY_MOST_MS = 15_000;
/** A publish that ran this long was healthy: its end starts the backoff over. */
const HEALTHY_MS = 10_000;
const ENCODER_EXIT_MS = 1_500;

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
  // A keyframe first, then 2 s after the last forced one: after a pause, at once.
  "-c:v libx264 -preset veryfast -tune zerolatency -bf 0 -force_key_frames expr:if(isnan(prev_forced_t),1,gte(t,prev_forced_t+2))",
  "-b:v 2M -maxrate 2M -bufsize 1M -f flv pipe:1",
].flatMap((group) => group.split(" "));

/** One publish and the ffmpeg encoding into it. */
interface Publish {
  publisher: OppiLiveStreamPublisher;
  ffmpeg: ChildProcess;
  /** Settles once ffmpeg exited, or never started. */
  exited: Promise<void>;
  startedAt: number;
  /** Hands a frame to ffmpeg; one that cannot take it now drops it. */
  feed: (jpeg: Buffer) => void;
}

interface Running {
  name: string;
  /** Which start this is: a stream name comes back at the next start. */
  generation: number;
  streams: OppiLiveStreams;
  /** The publish now; undefined while it waits to publish again (`retry`). */
  publish: Publish | undefined;
  retry: NodeJS.Timeout | undefined;
  /** A publish again under way: a stop waits for it to let go of the stream. */
  republishing: Promise<void> | undefined;
  /** Failed publishes in a row, for the backoff. */
  failures: number;
  /** Devices and local readers watching (`onWatchers`); it captures only above 0. */
  watchers: number;
  stopWatchers: () => void;
}

interface Target {
  watch: BrowserWatch;
  targetId: string;
}

/** The screencast running now, and its timer that sends the last frame again. */
interface Capture extends Target {
  stop: () => Promise<void>;
  repeat: NodeJS.Timeout;
}

export type LiveViewStart = { name: string; started: boolean } | { unavailable: string };

export class LiveView {
  private running: Running | undefined;
  private starts = 0;
  private starting: Promise<LiveViewStart> | undefined;
  /** The tab it streams; it captures it while someone watches. */
  private target: Target | undefined;
  private capture: Capture | undefined;
  /** Screencast changes, one at a time. */
  private switching: Promise<void> = Promise.resolve();
  private last: Buffer | undefined;
  private lastFed = 0;
  private repeated = false;
  /** A stop ending its publish: the next start waits, so the stream is free again. */
  private stopping: Promise<void> | undefined;

  constructor(
    private readonly ffmpegPath: string | undefined,
    /** Called once the stream stops, whoever stopped it (`stop`, the server). */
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
  get following(): Target | undefined {
    return this.target;
  }

  /** Starts publishing when it is not live; resolves with the stream, or why there is none. */
  start(streams: OppiLiveStreams | undefined): Promise<LiveViewStart> {
    if (this.running) return Promise.resolve({ name: this.running.name, started: false });
    this.starting ??= this.publish(streams).finally(() => (this.starting = undefined));
    return this.starting;
  }

  /** Streams `targetId` of `watch` from now on, in place of the tab before. */
  follow(watch: BrowserWatch, targetId: string): Promise<void> {
    if (!this.running) return this.switching;
    if (this.target?.watch !== watch || this.target.targetId !== targetId)
      this.target = { watch, targetId };
    return this.sync();
  }

  /** Stops the stream now: devices show Not live. The browser is left as it is. */
  async stop(): Promise<void> {
    const running = this.running;
    if (!running) return;
    this.running = undefined;
    clearTimeout(running.retry);
    running.stopWatchers();
    this.target = undefined;
    const ending = (this.stopping = Promise.all([
      this.sync().then(() => running.publish && endPublish(running.publish)),
      running.republishing,
    ]).then(() => {}));
    await ending;
    if (this.stopping === ending) this.stopping = undefined;
    this.onStopped();
  }

  /** Kills ffmpeg now, for a process that is exiting. */
  kill(): void {
    this.running?.publish?.ffmpeg.kill("SIGKILL");
  }

  private async publish(streams: OppiLiveStreams | undefined): Promise<LiveViewStart> {
    if (!streams) return { unavailable: "this Oppi server has no live streams" };
    if (!this.ffmpegPath) return { unavailable: "ffmpeg is not installed (brew install ffmpeg)" };
    await this.stopping;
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

    const running: Running = {
      name: publisher.name,
      generation: ++this.starts,
      streams,
      publish: undefined,
      retry: undefined,
      republishing: undefined,
      failures: 0,
      watchers: 0,
      stopWatchers: () => {},
    };
    this.running = running;
    running.publish = this.encode(running, publisher);
    running.stopWatchers = streams.onWatchers(running.name, (watchers) => {
      running.watchers = watchers;
      if (this.running === running) void this.sync();
    });
    return { name: running.name, started: true };
  }

  /** Starts ffmpeg into `publisher` for `running`, and follows how either ends. */
  private encode(running: Running, publisher: OppiLiveStreamPublisher): Publish {
    const ffmpeg = spawn(this.ffmpegPath!, FFMPEG_ARGS, { stdio: ["pipe", "pipe", "pipe"] });
    let stderr = "";
    ffmpeg.stderr?.on(
      "data",
      (chunk: Buffer) => (stderr = (stderr + chunk.toString()).slice(-2_000)),
    );
    ffmpeg.stdout?.on("data", (chunk: Buffer) => publisher.write(chunk));
    ffmpeg.stdin?.on("error", () => {});
    let blocked = false;
    const publish: Publish = {
      publisher,
      ffmpeg,
      exited: new Promise((resolve) => {
        ffmpeg.once("exit", () => resolve());
        ffmpeg.once("error", (error) => {
          process.stderr.write(`[live-browser] ffmpeg: ${error.message}\n`);
          resolve();
        });
      }),
      startedAt: Date.now(),
      feed: (jpeg) => {
        if (blocked || !ffmpeg.stdin?.writable) return;
        if (!ffmpeg.stdin.write(jpeg)) {
          blocked = true;
          ffmpeg.stdin.once("drain", () => (blocked = false));
        }
      },
    };
    void publish.exited.then(() => {
      // Not one `stop` or a server's end let go of: it died.
      if (this.running !== running || running.publish !== publish) return;
      process.stderr.write(`[live-browser] ffmpeg exited (${ffmpeg.exitCode}): ${stderr.trim()}\n`);
      void this.publishEnded(running, publish, "encoder");
    });
    // The server ended the publish: the stream was stopped or removed, Live Streams went off, or
    // the server is stopping.
    void publisher.ended.then((end) => this.publishEnded(running, publish, end.reason));
    return publish;
  }

  /**
   * `publish` of `running` ended by `reason`: publish again with backoff, or, for a stream that
   * was removed or Live Streams going off, stop.
   */
  private async publishEnded(
    running: Running,
    publish: Publish,
    reason: OppiLiveStreamEnd["reason"] | "encoder",
  ): Promise<void> {
    if (this.running !== running || running.publish !== publish) return;
    running.publish = undefined;
    if (reason === "removed" || reason === "off") {
      await this.stop();
      await endPublish(publish);
      return;
    }
    process.stderr.write(`[live-browser] the publish to ${running.name} ended (${reason})\n`);
    if (Date.now() - publish.startedAt >= HEALTHY_MS) running.failures = 0;
    this.scheduleRetry(running);
    await this.sync();
    await endPublish(publish);
  }

  private scheduleRetry(running: Running): void {
    const delay = Math.min(RETRY_MOST_MS, RETRY_FIRST_MS * 2 ** running.failures);
    running.failures += 1;
    running.retry = setTimeout(() => {
      const republishing = (running.republishing = this.republish(running).finally(() => {
        if (running.republishing === republishing) running.republishing = undefined;
      }));
    }, delay);
  }

  /** Publishes to `running`'s stream again; another failure waits longer. */
  private async republish(running: Running): Promise<void> {
    running.retry = undefined;
    let publisher: OppiLiveStreamPublisher;
    try {
      publisher = await running.streams.publish(running.name);
    } catch (error) {
      if (this.running !== running) return;
      process.stderr.write(
        `[live-browser] could not publish to ${running.name} again: ${(error as Error).message}\n`,
      );
      this.scheduleRetry(running);
      return;
    }
    // Stopped while it published.
    if (this.running !== running) {
      publisher.end();
      return;
    }
    running.publish = this.encode(running, publisher);
    await this.sync();
  }

  /** Matches the screencast to what is wanted now: the tab, while a publish runs and someone watches. */
  private sync(): Promise<void> {
    const next = this.switching.then(() => this.syncNow());
    this.switching = next.catch(() => {});
    return next;
  }

  private async syncNow(): Promise<void> {
    const running = this.running;
    const want = running?.publish && running.watchers > 0 ? this.target : undefined;
    const capture = this.capture;
    if (capture && capture.watch === want?.watch && capture.targetId === want.targetId) return;
    if (capture) {
      this.capture = undefined;
      clearInterval(capture.repeat);
      await capture.stop();
    }
    if (!want) return;
    // Nothing from before: the screencast's first frame is the page as it is now.
    this.last = undefined;
    try {
      const stop = await want.watch.screencast(want.targetId, (jpeg) => this.frame(jpeg));
      const repeat = setInterval(() => this.repeat(), 100);
      this.capture = { ...want, stop, repeat };
    } catch (error) {
      process.stderr.write(
        `[live-browser] could not stream ${want.targetId}: ${(error as Error).message}\n`,
      );
    }
  }

  private frame(jpeg: Buffer): void {
    this.last = jpeg;
    this.repeated = false;
    this.feed(jpeg);
  }

  /** Sends the last frame again once the page settles, then once a second. */
  private repeat(): void {
    const quiet = Date.now() - this.lastFed;
    const last = this.last;
    if (!last || (this.repeated ? quiet < REPEAT_EVERY_MS : quiet < REPEAT_AFTER_CHANGE_MS))
      return;
    this.repeated = true;
    this.feed(last);
  }

  private feed(jpeg: Buffer): void {
    this.lastFed = Date.now();
    this.running?.publish?.feed(jpeg);
  }
}

/** Ends ffmpeg, its last frames reaching the stream first, then the publish. */
async function endPublish(publish: Publish): Promise<void> {
  const { ffmpeg } = publish;
  ffmpeg.stdin?.end();
  const killed = setTimeout(() => ffmpeg.kill("SIGKILL"), ENCODER_EXIT_MS);
  await publish.exited;
  clearTimeout(killed);
  publish.publisher.end();
}
