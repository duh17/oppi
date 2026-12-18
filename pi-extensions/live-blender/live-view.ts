/**
 * The live view: Blender's frames (`viewport.py`, raw RGBA through the frame listener) go through
 * ffmpeg (scaled to at most `width` wide, a viewport capture's scene-linear colour encoded as
 * sRGB, x264 `ultrafast` `zerolatency`, a keyframe every 2 s, no B-frames) into a live stream
 * published through `oppiHost().sessionLiveStreams`, which keeps the stream's key.
 *
 * Blender draws for it only while someone watches (`onWatchers`: devices and local readers): at
 * 0 it sends Blender `0` on the frame connection and Blender stops capturing and asking for
 * redraws, while ffmpeg waits on its input, costing nothing, and the publish stays open; at the
 * next watcher it sends `1`, and the first frame after a pause of 2 s or more is a keyframe (the
 * forced keyframes count from the last one), so a joiner sees the view within about a second.
 *
 * It stops, and Blender stops drawing, at `stop()`, when the server ends the publish because the
 * stream was removed or Live Streams went off, or when Blender closes the connection (Blender
 * quit, drawing failed, or the 3D view changed size). A publish the server closed otherwise (the
 * stream was stopped, the server is stopping) or an ffmpeg that exited stops Blender drawing and
 * starts again with backoff, on the same stream, until it publishes or `stop()`.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { randomBytes } from "node:crypto";
import { accessSync, constants } from "node:fs";
import { delimiter, join } from "node:path";
import type { OppiLiveStreamPublisher, OppiLiveStreams } from "oppi/v1";
import { runInBlender, startCode, type Capture } from "./blender.ts";
import { FrameListener, type FrameSource } from "./frames.ts";

/** How long Blender may take to start drawing: it answers between its other work. */
const START_TIMEOUT_MS = 15_000;
/** How long the frame connection's header may trail Blender's answer. */
const HEADER_WAIT_MS = 5_000;
const SPARE_STREAMS = 3;
/** The first wait before publishing again, doubled at each failure in a row, up to the most. */
export const RETRY_FIRST_MS = 500;
export const RETRY_MOST_MS = 15_000;
/** A publish that ran this long was healthy: its end starts the backoff over. */
const HEALTHY_MS = 10_000;
const ENCODER_EXIT_MS = 1_500;

/** `LIVE_BLENDER_FFMPEG`, else `ffmpeg` on the PATH or in Homebrew's folders. */
export function findFfmpeg(env: NodeJS.ProcessEnv = process.env): string | undefined {
  if (env.LIVE_BLENDER_FFMPEG)
    return executable(env.LIVE_BLENDER_FFMPEG) ? env.LIVE_BLENDER_FFMPEG : undefined;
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

/** The sRGB encoding of an 8-bit linear value, for `lutrgb`, quoted for the filter graph. */
const SRGB = "'if(lt(val,0.798),val*12.92,255*(1.055*pow(val/255,1/2.4)-0.055))'";

/** The stream's frame size: at most `maxWidth` wide, in the source's shape, even. */
export function outputSize(
  source: { width: number; height: number },
  maxWidth: number,
): { width: number; height: number } {
  const width = Math.max(2, Math.floor(Math.min(maxWidth, source.width) / 2) * 2);
  const height = Math.max(2, Math.round((width * source.height) / source.width / 2) * 2);
  return { width, height };
}

/**
 * What shows where a viewport capture is transparent (no world drawn there), out of 1: Blender's
 * default theme background (#303030), which the viewport adds only when it puts the frame on
 * screen.
 */
const BACKGROUND = (0x30 / 255).toFixed(4);

function ffmpegArgs(source: FrameSource, maxWidth: number, fps: number): string[] {
  const { width, height } = outputSize(source, maxWidth);
  // OpenGL rows come bottom first. A viewport capture is scene-linear with premultiplied alpha:
  // encoded for display, then over the background (colour + background × (1 − alpha), with the
  // alpha inverted first).
  const filters = [
    `scale=${width}:${height}`,
    "vflip",
    ...(source.transfer === "linear"
      ? [
          `lutrgb=r=${SRGB}:g=${SRGB}:b=${SRGB}:a=negval`,
          `colorchannelmixer=ra=${BACKGROUND}:ga=${BACKGROUND}:ba=${BACKGROUND}`,
        ]
      : []),
    "format=yuv420p",
  ];
  return [
    // Start on the first frame instead of probing seconds of input.
    ..."-hide_banner -nostats -loglevel error -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0".split(
      " ",
    ),
    ...`-use_wallclock_as_timestamps 1 -f rawvideo -pix_fmt rgba -s ${source.width}x${source.height} -i pipe:0`.split(
      " ",
    ),
    "-vf",
    filters.join(","),
    ..."-fps_mode passthrough".split(" "),
    // A keyframe first, then 2 s after the last forced one: after a pause, at once.
    ...`-c:v libx264 -preset ultrafast -tune zerolatency -bf 0 -g ${fps * 2} -force_key_frames expr:if(isnan(prev_forced_t),1,gte(t,prev_forced_t+2))`.split(
      " ",
    ),
    ..."-b:v 2M -maxrate 2M -bufsize 1M -f flv pipe:1".split(" "),
  ];
}

/** Where and how to stream: `config.ts`'s keys. */
export interface LiveViewSettings {
  readonly stream: string;
  /** The Blender MCP add-on's port. */
  readonly port: number;
  readonly fps: number;
  readonly width: number;
  readonly capture: Capture;
}

export type LiveViewStart = { name: string; started: boolean } | { unavailable: string };

interface Running {
  name: string;
  streams: OppiLiveStreams;
  settings: LiveViewSettings;
  publisher: OppiLiveStreamPublisher;
  ffmpeg: ChildProcess;
  /** Settles once ffmpeg exited, or never started. */
  exited: Promise<void>;
  source: FrameSource;
  startedAt: number;
  /** Failed publishes in a row before this one, for the backoff. */
  failures: number;
  stopWatchers: () => void;
}

/** A view whose publish ended: it publishes to `name` again when `timer` fires. */
interface Retry {
  name: string;
  streams: OppiLiveStreams;
  settings: LiveViewSettings;
  failures: number;
  timer: NodeJS.Timeout | undefined;
}

export class BlenderLiveView {
  private running: Running | undefined;
  private starting: Promise<LiveViewStart> | undefined;
  private retry: Retry | undefined;
  /** A stop ending its publish: the next start waits, so the stream is free again. */
  private stopping: Promise<void> | undefined;

  constructor(
    private readonly ffmpegPath: string | undefined,
    /**
     * Called once the stream stops, whoever stopped it; `byBlender` when Blender ended it, as it
     * does when the 3D view changes size.
     */
    private readonly onStopped: (byBlender: boolean) => void = () => {},
  ) {}

  /** The stream it publishes to while on, and while it waits to publish again. */
  get name(): string | undefined {
    return this.running?.name ?? this.retry?.name;
  }

  /** Starts streaming when it is not on; resolves with the stream, or why there is none. */
  start(streams: OppiLiveStreams | undefined, settings: LiveViewSettings): Promise<LiveViewStart> {
    const name = this.name;
    if (name !== undefined) return Promise.resolve({ name, started: false });
    this.starting ??= this.publish(streams, settings).finally(() => (this.starting = undefined));
    return this.starting;
  }

  /** Stops now, after a start in progress: devices show Not live, and Blender stops drawing. */
  async stop(byBlender = false): Promise<void> {
    const retry = this.retry;
    this.retry = undefined;
    clearTimeout(retry?.timer);
    await this.starting;
    const running = this.running;
    this.running = undefined;
    if (running) {
      const ending = (this.stopping = this.end(running));
      await ending;
      if (this.stopping === ending) this.stopping = undefined;
    }
    if (running || retry) this.onStopped(byBlender);
  }

  /** Kills ffmpeg and drops Blender's connection now, for a process that is exiting. */
  kill(): void {
    this.running?.source.socket.destroy();
    this.running?.ffmpeg.kill("SIGKILL");
  }

  /** Ends what `running` started: Blender's drawing, then ffmpeg, then the publish. */
  private async end(running: Running): Promise<void> {
    running.stopWatchers();
    // Blender stops drawing at its next frame once the connection closes.
    running.source.socket.unpipe();
    running.source.socket.destroy();
    running.ffmpeg.stdin?.end();
    const killed = setTimeout(() => running.ffmpeg.kill("SIGKILL"), ENCODER_EXIT_MS);
    await running.exited;
    clearTimeout(killed);
    running.publisher.end();
  }

  /**
   * `running`'s publish ended by the server or its encoder (`reason`): a stream that was removed
   * or Live Streams going off stops the view; anything else publishes again with backoff.
   */
  private async publishEnded(running: Running, reason: string): Promise<void> {
    if (this.running !== running) return;
    if (reason === "removed" || reason === "off") {
      await this.stop();
      return;
    }
    process.stderr.write(`[live-blender] the publish to ${running.name} ended (${reason})\n`);
    this.running = undefined;
    const retry: Retry = {
      name: running.name,
      streams: running.streams,
      settings: running.settings,
      failures: Date.now() - running.startedAt >= HEALTHY_MS ? 0 : running.failures,
      timer: undefined,
    };
    this.retry = retry;
    this.scheduleRetry(retry);
    await this.end(running);
  }

  private scheduleRetry(retry: Retry): void {
    const delay = Math.min(RETRY_MOST_MS, RETRY_FIRST_MS * 2 ** retry.failures);
    retry.failures += 1;
    retry.timer = setTimeout(() => void this.republish(retry), delay);
  }

  /** Publishes to `retry`'s stream again, Blender drawing; another failure waits longer. */
  private async republish(retry: Retry): Promise<void> {
    retry.timer = undefined;
    if (this.retry !== retry) return;
    this.starting = this.publish(retry.streams, retry.settings, [retry.name], retry.failures);
    const started = await this.starting.finally(() => (this.starting = undefined));
    // Stopped meanwhile: `stop` ended what it started.
    if (this.retry !== retry) return;
    if ("unavailable" in started) {
      process.stderr.write(
        `[live-blender] could not publish to ${retry.name} again: ${started.unavailable}\n`,
      );
      this.scheduleRetry(retry);
      return;
    }
    this.retry = undefined;
  }

  private async publish(
    streams: OppiLiveStreams | undefined,
    settings: LiveViewSettings,
    names = [
      settings.stream,
      ...Array.from({ length: SPARE_STREAMS }, (_, i) => `${settings.stream}-${i + 2}`),
    ],
    failures = 0,
  ): Promise<LiveViewStart> {
    if (!streams) return { unavailable: "this Oppi server has no live streams" };
    if (!this.ffmpegPath) return { unavailable: "ffmpeg is not installed (brew install ffmpeg)" };
    await this.stopping;
    let publisher: OppiLiveStreamPublisher | undefined;
    for (const name of names) {
      try {
        publisher = await streams.publish(name);
        break;
      } catch (error) {
        const message = (error as Error).message;
        if (!message.includes("already has a publisher")) return { unavailable: message };
      }
    }
    if (!publisher) return { unavailable: `every Blender stream (${names.join(", ")}) is in use` };

    let listener: FrameListener | undefined;
    let source: FrameSource;
    try {
      const token = randomBytes(16).toString("hex");
      listener = await FrameListener.open(token);
      const code = startCode({
        port: listener.port,
        token,
        fps: settings.fps,
        width: settings.width,
        capture: settings.capture,
      });
      // `start` connects and sends its header before it answers: the header is on its way.
      await runInBlender(settings.port, code, START_TIMEOUT_MS);
      const late = setTimeout(() => listener?.close(), HEADER_WAIT_MS);
      source = await listener.accepted.finally(() => clearTimeout(late));
    } catch (error) {
      listener?.close();
      publisher.end();
      return { unavailable: (error as Error).message };
    }

    const ffmpeg = spawn(this.ffmpegPath, ffmpegArgs(source, settings.width, settings.fps), {
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stderr = "";
    ffmpeg.stderr?.on(
      "data",
      (chunk: Buffer) => (stderr = (stderr + chunk.toString()).slice(-2_000)),
    );
    ffmpeg.stdout?.on("data", (chunk: Buffer) => publisher.write(chunk));
    ffmpeg.stdin?.on("error", () => {});
    const exited = new Promise<void>((resolve) => {
      ffmpeg.once("exit", () => resolve());
      ffmpeg.once("error", (error) => {
        process.stderr.write(`[live-blender] ffmpeg: ${error.message}\n`);
        resolve();
      });
    });
    const running: Running = {
      name: publisher.name,
      streams,
      settings,
      publisher,
      ffmpeg,
      exited,
      source,
      startedAt: Date.now(),
      failures,
      stopWatchers: () => {},
    };
    void exited.then(() => {
      if (this.running !== running) return;
      process.stderr.write(`[live-blender] ffmpeg exited (${ffmpeg.exitCode}): ${stderr.trim()}\n`);
      void this.publishEnded(running, "encoder");
    });
    // The server ended the publish: the stream was stopped or removed, Live Streams went off, or
    // the server is stopping.
    void publisher.ended.then((end) => this.publishEnded(running, end.reason));
    // Blender quit, stopped capturing, or its 3D view changed size.
    source.socket.once("close", () => {
      if (this.running === running) void this.stop(true);
    });
    source.socket.pipe(ffmpeg.stdin!);
    this.running = running;
    running.stopWatchers = streams.onWatchers(running.name, (watchers) => {
      if (this.running === running && !source.socket.destroyed)
        source.socket.write(watchers > 0 ? "1" : "0");
    });
    return { name: publisher.name, started: true };
  }
}
