/**
 * When Blender streams, and which tool row shows it.
 *
 * - **Start.** At a session's Blender call (`config.ts`: a tool of the Blender MCP server, a code
 *   mode script's nested call included), when it is not live yet.
 * - **Which row.** At each Blender call, the stream is named on the row of the session's running
 *   model-issued call (`showOnRunningCall`): the Blender call's own row, or the code mode row for
 *   a script's. The newest row that names it shows it.
 * - **Stop.** When the turn of the last session that made a Blender call ends, or `idleSeconds`
 *   after the last Blender call ended with none running. The view also stops by itself when the
 *   server ends the publish, ffmpeg exits, or Blender goes away (`live-view.ts`); the next Blender
 *   call starts it again. When Blender ends it (its 3D view changed size, which changes the
 *   frame size), it starts again at once while a call with Blender work runs.
 * - **Unavailable.** When it cannot start (Blender not running, Live Streams off, no ffmpeg), the
 *   reason goes to the server's log and to the details of the model-issued call it started for,
 *   and each later Blender call tries again. The Blender call itself is never held up or failed.
 */
import type { OppiSessionLiveStreams, OppiToolLiveStream } from "oppi/v1";
import { blenderCall, type LiveBlenderConfig } from "./config.ts";
import { BlenderLiveView, type LiveViewSettings } from "./live-view.ts";

export const LABEL = "Blender";
const RESTART_SPACING_MS = 3_000;

/** A tool call as the hooks see it. */
export interface Call {
  readonly id: string;
  readonly name: string;
  /** The calling call, for a call a running tool made (a code mode script's). */
  readonly parentCallId?: string;
}

/** What `callEnded` keeps in a model-issued call's stored result. */
export interface CallOutcome {
  /** The stream its row showed. */
  readonly liveStream?: OppiToolLiveStream;
  /** Why Blender could not stream during it. */
  readonly unavailable?: string;
}

interface Conversation {
  /** Blender calls running now, by call id. */
  readonly blender: Set<string>;
  /** Model-issued calls running now that are, or made, a Blender call. */
  readonly working: Set<string>;
  /** Rows this view named, by call id. */
  readonly shown: Map<string, OppiToolLiveStream>;
  /** Why streaming failed, by the model-issued call it was for. */
  readonly unavailable: Map<string, string>;
  streams?: OppiSessionLiveStreams;
}

export interface ControllerOptions {
  readonly config: () => LiveBlenderConfig;
  readonly ffmpeg: string | undefined;
}

export class LiveBlenderController {
  readonly view: BlenderLiveView;
  /** Sessions that made a Blender call this turn, by Oppi Session id. */
  private readonly conversations = new Map<string, Conversation>();
  private idle: NodeJS.Timeout | undefined;
  private startedAgainAt = 0;

  constructor(private readonly options: ControllerOptions) {
    this.view = new BlenderLiveView(options.ffmpeg, (byBlender) => {
      clearTimeout(this.idle);
      if (byBlender) this.startAgain();
    });
  }

  /**
   * A tool call starts (`beforeTool`). `streams` are the session's, which the hook finds for a
   * Blender call (`isBlenderCall`).
   */
  callStarted(conversationId: string, call: Call, streams?: OppiSessionLiveStreams): void {
    const config = this.options.config();
    if (!blenderCall(config, call.name)) return;
    const conversation = this.conversation(conversationId);
    if (streams) conversation.streams = streams;
    conversation.blender.add(call.id);
    conversation.working.add(call.parentCallId ?? call.id);
    clearTimeout(this.idle);
    void this.show(conversation, call.parentCallId ?? call.id, settingsOf(config));
  }

  /**
   * A tool call ends (`afterTool`). For a model-issued call, returns what its stored result
   * keeps: the stream its row showed, or why Blender could not stream.
   */
  callEnded(conversationId: string, call: Call): CallOutcome | undefined {
    const conversation = this.conversations.get(conversationId);
    if (!conversation) return undefined;
    if (conversation.blender.delete(call.id)) this.scheduleIdle();
    if (call.parentCallId) return undefined;
    conversation.working.delete(call.id);
    const liveStream = conversation.shown.get(call.id);
    const unavailable = conversation.unavailable.get(call.id);
    conversation.shown.delete(call.id);
    conversation.unavailable.delete(call.id);
    if (!liveStream && !unavailable) return undefined;
    return { ...(liveStream ? { liveStream } : {}), ...(unavailable ? { unavailable } : {}) };
  }

  /** The session's turn ended: stop once no session that made a Blender call is in a turn. */
  turnEnded(conversationId: string): void {
    if (!this.conversations.delete(conversationId)) return;
    if (this.conversations.size === 0) {
      clearTimeout(this.idle);
      void this.view.stop();
    } else this.scheduleIdle();
  }

  /** Stops the view; Blender stops drawing. */
  async dispose(): Promise<void> {
    clearTimeout(this.idle);
    this.conversations.clear();
    await this.view.stop();
  }

  /** Whether a call is Blender work by the configuration now. */
  isBlenderCall(name: string): boolean {
    return blenderCall(this.options.config(), name);
  }

  private conversation(id: string): Conversation {
    let conversation = this.conversations.get(id);
    if (!conversation)
      this.conversations.set(
        id,
        (conversation = {
          blender: new Set(),
          working: new Set(),
          shown: new Map(),
          unavailable: new Map(),
        }),
      );
    return conversation;
  }

  /** Starts the view if it is not live, and names it on the session's running call. */
  private async show(
    conversation: Conversation,
    modelCallId: string,
    settings: LiveViewSettings,
  ): Promise<void> {
    const live = await this.view.start(conversation.streams, settings);
    if ("unavailable" in live) {
      process.stderr.write(`[live-blender] no live view: ${live.unavailable}\n`);
      if (conversation.working.has(modelCallId))
        conversation.unavailable.set(modelCallId, live.unavailable);
      return;
    }
    // The turn ended while it started.
    if (![...this.conversations.values()].includes(conversation)) {
      if (this.conversations.size === 0) await this.view.stop();
      return;
    }
    conversation.unavailable.delete(modelCallId);
    // A quick call may have ended before Blender started drawing: the next Blender call shows
    // it, rather than the row of whatever runs now. Its end started the idle stop.
    if (!conversation.working.has(modelCallId)) return;
    const stream = { name: live.name, label: LABEL };
    const callId = conversation.streams?.showOnRunningCall(stream);
    if (callId) conversation.shown.set(callId, stream);
  }

  /**
   * Blender ended the stream, as it does when its 3D view changes size: start again at once while
   * a call with Blender work runs, else at the next Blender call. At most once in a few seconds,
   * so a Blender that keeps failing is not asked again and again.
   */
  private startAgain(): void {
    const now = Date.now();
    if (now - this.startedAgainAt < RESTART_SPACING_MS) return;
    for (const conversation of this.conversations.values()) {
      const modelCallId = [...conversation.working].at(-1);
      if (modelCallId === undefined) continue;
      this.startedAgainAt = now;
      void this.show(conversation, modelCallId, settingsOf(this.options.config()));
      return;
    }
  }

  /** Stops `idleSeconds` after the last Blender call ended, while none runs. */
  private scheduleIdle(): void {
    clearTimeout(this.idle);
    for (const conversation of this.conversations.values())
      if (conversation.blender.size > 0) return;
    this.idle = setTimeout(() => void this.view.stop(), this.options.config().idleSeconds * 1_000);
  }
}

/**
 * One controller per Blender, by its add-on's port. A session's Blender is on the configured port
 * until a Blender call's result names another: an MCP server that opens a Blender for each session
 * puts its `port` in `structuredContent`. Sessions that share a port share its stream. The app finds
 * a row's stream by name, so a Blender on another port than the configured one has a name of its
 * own, `<stream>-<port>`: a freed name another Blender took would show that one in the row.
 */
export class LiveBlenders {
  private readonly blenders = new Map<number, LiveBlenderController>();
  /** The port of a session's own Blender, by Oppi Session id. */
  private readonly ports = new Map<string, number>();

  constructor(private readonly options: ControllerOptions) {}

  isBlenderCall(name: string): boolean {
    return blenderCall(this.options.config(), name);
  }

  callStarted(session: string, call: Call, streams?: OppiSessionLiveStreams): void {
    this.blenderOf(session).callStarted(session, call, streams);
  }

  /** `output` is a script's value for the call: a Blender call's may name the session's port. */
  callEnded(session: string, call: Call, output?: unknown): CallOutcome | undefined {
    const named = this.isBlenderCall(call.name) ? portIn(output) : undefined;
    if (named !== undefined) this.ports.set(session, named);
    let outcome: CallOutcome | undefined;
    // Each controller: the port may have changed since the call started, by a result or an edit.
    for (const [port, blender] of this.blenders) {
      const ended = blender.callEnded(session, call);
      // The session has a Blender of its own: what another one showed for the call is not its.
      if (named !== undefined && port !== named) blender.turnEnded(session);
      else outcome = ended ?? outcome;
    }
    return outcome;
  }

  turnEnded(session: string): void {
    for (const blender of this.blenders.values()) blender.turnEnded(session);
  }

  /** Ends every stream now, for a process that is exiting. */
  kill(): void {
    for (const blender of this.blenders.values()) blender.view.kill();
  }

  async dispose(): Promise<void> {
    await Promise.all([...this.blenders.values()].map((blender) => blender.dispose()));
  }

  private blenderOf(session: string): LiveBlenderController {
    const port = this.ports.get(session) ?? this.options.config().port;
    let blender = this.blenders.get(port);
    if (!blender) {
      const config = (): LiveBlenderConfig => {
        const base = this.options.config();
        return port === base.port ? base : { ...base, port, stream: `${base.stream}-${port}` };
      };
      blender = new LiveBlenderController({ config, ffmpeg: this.options.ffmpeg });
      this.blenders.set(port, blender);
    }
    return blender;
  }
}

function portIn(output: unknown): number | undefined {
  const port = (output as { port?: unknown } | null | undefined)?.port;
  return typeof port === "number" && Number.isInteger(port) && port > 0 && port < 65_536
    ? port
    : undefined;
}

function settingsOf(config: LiveBlenderConfig): LiveViewSettings {
  return {
    stream: config.stream,
    port: config.port,
    fps: config.fps,
    width: config.width,
    capture: config.capture,
  };
}
