/**
 * The live view: Blender's frames (`viewport.py`, raw RGBA through the frame listener) go through
 * ffmpeg (scaled to at most `width` wide, a viewport capture's scene-linear colour encoded as
 * sRGB, x264 `ultrafast` `zerolatency`, a keyframe every 2 s, no B-frames) into a live stream
 * published through `oppiHost().sessionLiveStreams`, which keeps the stream's key.
 *
 * It stops, and Blender stops drawing, when any part ends: `stop()`, ffmpeg exiting, the server
 * ending the publish (the stream stopped or removed, Live Streams off), or Blender closing the
 * connection (Blender quit, or drawing failed). Blender stops itself once the connection closes.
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
    ...`-c:v libx264 -preset ultrafast -tune zerolatency -bf 0 -g ${fps * 2} -force_key_frames expr:gte(t,n_forced*2)`.split(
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
  publisher: OppiLiveStreamPublisher;
  ffmpeg: ChildProcess;
  source: FrameSource;
}

export class BlenderLiveView {
  private running: Running | undefined;
  private starting: Promise<LiveViewStart> | undefined;

  constructor(
    private readonly ffmpegPath: string | undefined,
    /**
     * Called once the stream stops, whoever stopped it; `byBlender` when Blender ended it, as it
     * does when the 3D view changes size.
     */
    private readonly onStopped: (byBlender: boolean) => void = () => {},
  ) {}

  /** The stream it publishes to while live. */
  get name(): string | undefined {
    return this.running?.name;
  }

  /** Starts streaming when it is not live; resolves with the stream, or why there is none. */
  start(streams: OppiLiveStreams | undefined, settings: LiveViewSettings): Promise<LiveViewStart> {
    if (this.running) return Promise.resolve({ name: this.running.name, started: false });
    this.starting ??= this.publish(streams, settings).finally(() => (this.starting = undefined));
    return this.starting;
  }

  /** Stops now, after a start in progress: devices show Not live, and Blender stops drawing. */
  async stop(byBlender = false): Promise<void> {
    await this.starting;
    const running = this.running;
    if (!running) return;
    this.running = undefined;
    // Blender stops drawing at its next frame once the connection closes.
    running.source.socket.unpipe();
    running.source.socket.destroy();
    running.ffmpeg.stdin?.end();
    const exited =
      running.ffmpeg.exitCode !== null || running.ffmpeg.signalCode !== null
        ? Promise.resolve()
        : new Promise<void>((resolve) => running.ffmpeg.once("exit", () => resolve()));
    const killed = setTimeout(() => running.ffmpeg.kill("SIGKILL"), 1_500);
    await exited;
    clearTimeout(killed);
    running.publisher.end();
    this.onStopped(byBlender);
  }

  /** Kills ffmpeg and drops Blender's connection now, for a process that is exiting. */
  kill(): void {
    this.running?.source.socket.destroy();
    this.running?.ffmpeg.kill("SIGKILL");
  }

  private async publish(
    streams: OppiLiveStreams | undefined,
    settings: LiveViewSettings,
  ): Promise<LiveViewStart> {
    if (!streams) return { unavailable: "this Oppi server has no live streams" };
    if (!this.ffmpegPath) return { unavailable: "ffmpeg is not installed (brew install ffmpeg)" };
    const names = [
      settings.stream,
      ...Array.from({ length: SPARE_STREAMS }, (_, i) => `${settings.stream}-${i + 2}`),
    ];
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
    ffmpeg.once("exit", (code) => {
      if (this.running?.ffmpeg !== ffmpeg) return;
      process.stderr.write(`[live-blender] ffmpeg exited (${code}): ${stderr.trim()}\n`);
      void this.stop();
    });
    ffmpeg.once("error", (error) => {
      process.stderr.write(`[live-blender] ffmpeg: ${error.message}\n`);
    });
    // The server ended the publish: the stream was stopped or removed, or Live Streams went off.
    void publisher.ended.then(() => {
      if (this.running?.publisher === publisher) void this.stop();
    });
    // Blender quit, stopped capturing, or its 3D view changed size.
    source.socket.once("close", () => {
      if (this.running?.source === source) void this.stop(true);
    });
    source.socket.pipe(ffmpeg.stdin!);
    this.running = { name: publisher.name, publisher, ffmpeg, source };
    return { name: publisher.name, started: true };
  }
}
