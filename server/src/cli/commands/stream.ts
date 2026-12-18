import * as c from "../../ansi.js";
import type {
  LiveStreamCreateResponse,
  LiveStreamIngestStatus,
  LiveStreamListResponse,
  LiveStreamOrigin,
  LiveStreamOwnerSummary,
  LiveStreamPauseResponse,
} from "../../types.js";
import { callerSessionIdFromEnvironment } from "../../session-caller-identity.js";
import { createLocalApiCommandContext } from "../command-support.js";
import { localApiStream, type LocalApiConnection } from "../local-api-client.js";
import { apiStatus } from "../resources.js";
import {
  captureHumanCliOutput,
  setCapturedCliExitCode,
  writeHumanLine,
  writeJsonEnvelope,
  writeStderrLine,
} from "../output.js";

const USAGE =
  "Usage: oppi stream add <name> | list | read <name> | watch <name> | pause <name> | resume <name> | remove <name> | show <name> [--label <text>] | hide <name> [--session <id>] [--json]";

/** Why the server ended a read, as its trailer names it; the first three are a whole read. */
const READ_ENDS: Readonly<Record<string, string | undefined>> = {
  ended: undefined,
  changed: undefined,
  paused: undefined,
  removed: "the stream was removed",
  off: "Live Streams went off",
  closed: "the server stopped",
};

/**
 * `oppi stream read`: the stream's FLV to stdout as it comes. Exits 0 when the publish ends; 1
 * when the server ends the read otherwise or the connection drops. A reader that closes stdout
 * (ffmpeg after one frame) ends the read quietly.
 */
async function readStream(connection: LocalApiConnection, name: string): Promise<void> {
  const response = await localApiStream(
    connection,
    `/media/v1/streams/${encodeURIComponent(name)}/flv`,
  );
  const stdoutClosed = await new Promise<boolean>((resolve) => {
    const stdoutError = (): void => {
      response.destroy();
      resolve(true);
    };
    process.stdout.once("error", stdoutError);
    response.on("error", () => resolve(false));
    response.on("end", () => {
      process.stdout.off("error", stdoutError);
      resolve(false);
    });
    response.pipe(process.stdout, { end: false });
  });
  if (stdoutClosed) return;
  const reason = response.trailers["x-oppi-read-end"];
  if (!response.complete || reason === undefined || !(reason in READ_ENDS)) {
    throw new Error(`The read of ${name} ended early: the connection to the server dropped`);
  }
  const failure = READ_ENDS[reason];
  if (failure) throw new Error(`The read of ${name} ended: ${failure}`);
}

/**
 * `oppi stream watch`: the stream's watchers as JSON lines on stdout (`{"name","watchers"}`), the
 * number now and then each change. It runs until the server goes away, then exits 1, so a
 * producer that idles on it falls back to running; a reader that closes stdout ends it quietly.
 */
async function watchWatchers(connection: LocalApiConnection, name: string): Promise<void> {
  const response = await localApiStream(
    connection,
    `/media/v1/streams/${encodeURIComponent(name)}/watchers`,
  );
  const stdoutClosed = await new Promise<boolean>((resolve) => {
    const stdoutError = (): void => {
      response.destroy();
      resolve(true);
    };
    process.stdout.once("error", stdoutError);
    response.on("error", () => resolve(false));
    response.on("end", () => {
      process.stdout.off("error", stdoutError);
      resolve(false);
    });
    response.pipe(process.stdout, { end: false });
  });
  if (stdoutClosed) return;
  throw new Error(`The watch of ${name} ended: the server stopped or the connection dropped`);
}

/**
 * Producer commands for a publish URL, each tuned for low latency: the encoder must not hold
 * frames, so ffmpeg encodes with x264 `zerolatency` and no B-frames, one keyframe a second, which
 * keeps joins and a slow viewer's skip short. Measured locally, render to decoded: ffmpeg's
 * VideoToolbox encoders held 5 to 12 frames (170 ms at 640×360, 400 ms at 1080p),
 * `-realtime 1 -prio_speed 1` or not, where x264 took 5 ms. The Simulator goes through idb as
 * MJPEG for the same reason: idb's own H.264 arrived 180–215 ms after the simulator drew it, with
 * a keyframe every 4 s, and MJPEG re-encoded by x264 in 77 ms, at about 0.6 of a core for a
 * 1206×2622 iPhone. `passthrough` keeps idb's frame rate; ffmpeg otherwise holds MJPEG to 25 fps.
 */
export function producerCommands(url: string): Record<string, string> {
  const target = `-f flv '${url}'`;
  const x264 = "-c:v libx264 -preset ultrafast -tune zerolatency -g 30 -bf 0 -pix_fmt yuv420p";
  return {
    simulator: `idb video-stream --udid <simulator-udid> --format mjpeg --fps 30 | ffmpeg -hide_banner -fflags nobuffer -flags low_delay -probesize 32 -analyzeduration 0 -use_wallclock_as_timestamps 1 -f mjpeg -i - -fps_mode passthrough ${x264} ${target}`,
    testPattern: `ffmpeg -hide_banner -re -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440 ${x264} -c:a aac ${target}`,
    anyInput: `ffmpeg -hide_banner -re -i <input> ${x264} -c:a aac ${target}`,
  };
}

function ingestLine(ingest: LiveStreamIngestStatus): string {
  if (!ingest.enabled) {
    return c.yellow(
      "  Live Streams is off. Turn it on in Server Settings, or: oppi config set features.liveStreams true",
    );
  }
  if (ingest.listening) return c.dim(`  RTMP ingest listening on 127.0.0.1:${ingest.port}`);
  if (!ingest.error) return c.dim("  RTMP ingest starts with the first stream");
  return c.yellow(`  RTMP ingest is not listening: ${ingest.error}`);
}

/** Who `origin` names, for a person: you, a session by name and id, or a plugin in one. */
function originText(origin: LiveStreamOrigin): string {
  if (origin.kind === "owner") return "you";
  const named = [origin.agentName, origin.sessionName].filter(Boolean).join(" · ");
  const session = origin.sessionId
    ? `session ${named ? `${named} (${origin.sessionId})` : origin.sessionId}`
    : undefined;
  if (origin.kind === "session") return session ?? "a session";
  return session ? `a plugin in ${session}` : "a plugin";
}

function streamLine(stream: LiveStreamOwnerSummary): string {
  const state = stream.paused
    ? c.yellow("paused")
    : stream.live
      ? c.green(`live${stream.codec ? ` ${stream.codec}` : ""}`)
      : c.dim("not live");
  const viewers = stream.viewers === 1 ? "1 viewer" : `${stream.viewers} viewers`;
  const readers = stream.readers === 1 ? "1 reader" : `${stream.readers} readers`;
  const added = stream.origin && originText(stream.origin);
  const publishing = stream.publisher && originText(stream.publisher);
  const started =
    publishing && publishing === added
      ? [`added and started by ${added}`]
      : [
          ...(publishing ? [`publish started by ${publishing}`] : []),
          ...(added ? [`added by ${added}`] : []),
        ];
  const startedLine = started.length > 0 ? `\n    ${c.dim(started.join("; "))}` : "";
  return `  ${c.bold(stream.name)}  ${state}  ${viewers}  ${readers}${startedLine}\n    ${stream.url}`;
}

/**
 * `oppi stream add|list|pause|resume|remove`: define live streams, print where producers push,
 * and stop or restart what they publish.
 */
export async function cmdStream(
  connection: LocalApiConnection,
  action: string | undefined,
  args: string[],
  flags: Record<string, string>,
): Promise<void> {
  const json = flags.json === "true";
  const { call, output } = createLocalApiCommandContext(connection, json);
  try {
    switch (action ?? "list") {
      case "list": {
        const result = await call<LiveStreamListResponse>("/media/v1/streams");
        const streams = result.streams as LiveStreamOwnerSummary[];
        output({ ...result }, () => {
          if (result.ingest) writeHumanLine(ingestLine(result.ingest));
          if (streams.length === 0) writeHumanLine("  No streams. Add one: oppi stream add <name>");
          for (const stream of streams) writeHumanLine(streamLine(stream));
        });
        return;
      }
      case "add": {
        const name = args[0];
        if (!name) throw new Error(USAGE);
        // A session's tool call adds the stream as that session's, not the owner's.
        const callerSessionId = callerSessionIdFromEnvironment();
        const result = await call<LiveStreamCreateResponse>("/media/v1/streams", {
          method: "POST",
          body: { name, ...(callerSessionId ? { callerSessionId } : {}) },
        });
        const commands = producerCommands(result.stream.url);
        // Where the app shows it: a link, a reply's or note's embed, and under a running call.
        const watch = {
          link: `oppi://stream/${name}`,
          embed: `![${name}](stream:${name})`,
          show: `oppi stream show ${name}`,
        };
        output({ ...result, commands, watch }, () => {
          writeHumanLine(c.green(`  ✓ Stream ${name} added`));
          writeHumanLine(`  Push URL: ${result.stream.url}`);
          writeHumanLine(ingestLine(result.ingest));
          writeHumanLine(`  Watch in the app: ${watch.link} · in Markdown: ${watch.embed}`);
          writeHumanLine(`  Show it under this tool call: ${watch.show}`);
          writeHumanLine("");
          writeHumanLine("  Simulator (idb, no screen recording grant):");
          writeHumanLine(`    ${commands.simulator}`);
          writeHumanLine("  Test pattern with a tone (x264, zero latency, AAC):");
          writeHumanLine(`    ${commands.testPattern}`);
          writeHumanLine("  A file or URL with its sound (x264, zero latency, AAC):");
          writeHumanLine(`    ${commands.anyInput}`);
        });
        return;
      }
      case "read": {
        const name = args[0];
        if (!name) throw new Error(USAGE);
        if (json)
          throw new Error("oppi stream read writes FLV video to stdout; it takes no --json");
        await readStream(connection, name);
        return;
      }
      case "watch": {
        const name = args[0];
        if (!name) throw new Error(USAGE);
        // Its lines are JSON either way.
        await watchWatchers(connection, name);
        return;
      }
      case "pause":
      case "resume": {
        const name = args[0];
        if (!name) throw new Error(USAGE);
        const result = await call<LiveStreamPauseResponse>(
          `/media/v1/streams/${encodeURIComponent(name)}/${action}`,
          { method: "POST" },
        );
        output({ ...result }, () =>
          writeHumanLine(
            action === "pause"
              ? c.green(
                  `  ✓ Stream ${name} paused: its publisher is disconnected and refused until you resume it`,
                )
              : c.green(`  ✓ Stream ${name} resumed: its producer can publish again`),
          ),
        );
        return;
      }
      case "show":
      case "hide": {
        const name = args[0];
        if (!name) throw new Error(USAGE);
        // The calling session, from the tool call this runs in, unless `--session` names one.
        // Its publish counts as the caller's, the one this runs in, whichever row shows it.
        const callerSessionId = callerSessionIdFromEnvironment();
        const sessionId = flags.session || callerSessionId;
        if (!sessionId)
          throw new Error(
            `oppi stream ${action} runs inside a session's tool call (OPPI_CALLER_SESSION_ID), or takes --session <id>`,
          );
        const result = await call<{ stream: string; sessionId: string; toolCallId?: string }>(
          `/media/v1/streams/${encodeURIComponent(name)}/${action}`,
          {
            method: "POST",
            body: {
              sessionId,
              ...(flags.label ? { label: flags.label } : {}),
              ...(callerSessionId ? { callerSessionId } : {}),
            },
          },
        );
        output(result, () =>
          writeHumanLine(
            action === "show"
              ? c.green(`  ✓ Stream ${name} shows under this tool call until it ends`)
              : c.green(`  ✓ Stream ${name} hidden`),
          ),
        );
        return;
      }
      case "remove": {
        const name = args[0];
        if (!name) throw new Error(USAGE);
        const result = await call<{ removed: string }>(
          `/media/v1/streams/${encodeURIComponent(name)}`,
          { method: "DELETE" },
        );
        output(result, () => writeHumanLine(c.green(`  ✓ Stream ${name} removed`)));
        return;
      }
      default:
        throw new Error(USAGE);
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : "Stream request failed";
    if (json) {
      writeJsonEnvelope({
        ok: false,
        error: { message, ...(apiStatus(error) ? { status: apiStatus(error) } : {}) },
      });
    }
    writeStderrLine(c.red(`  Error: ${message}`));
    captureHumanCliOutput(() => writeHumanLine(c.red(`  Error: ${message}`)));
    setCapturedCliExitCode(1);
  }
}
