// The app's two sockets: the app event stream (session rows as they change) and one session's focused stream (the chat).

import { type Ctx, uuidv7, withTicks } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import type { WhenBusy } from "@earendil-works/pi-roam/v1/sessions";
import { ChatStream, type Frame, Projector, type View } from "./chat.ts";
import { type JsonRecord, parseConversationStreamAttach, parseConversationStreamOlder } from "./core/oppi.js";
import { type AttachmentRef, mentionsOf } from "./files.ts";
import { rename } from "./rows.ts";
import { allowed, type AsServer, listing, type Model, modelsIn, type OpenSession, openLists, openSession, sessionView, workspaceIdOf } from "./sessions.ts";

/** The commands a focused socket runs; the app hides what isn't here (`capabilities.sessionCommands`). */
export const SESSION_COMMANDS = [
  "attach", "detach", "older", "prompt", "steer", "follow_up", "stop", "abort", "stop_session", "get_state",
  "get_queue", "get_commands", "set_session_name", "set_model", "set_thinking_level", "compact",
] as const;

const THINKING = ["off", "minimal", "low", "medium", "high", "xhigh", "max"];

/** The token of an `auth_renew` frame (`server.ts` answers it); undefined for any other frame. */
export function renewalOf(raw: unknown): string | undefined {
  const words = String(raw);
  // Larger than any renewal: a prompt is not parsed twice.
  if (words.length > 1024 || !words.includes('"auth_renew"')) return undefined;
  try {
    const frame = JSON.parse(words) as JsonRecord;
    return frame.type === "auth_renew" ? String(frame.token ?? "") : undefined;
  } catch {
    return undefined;
  }
}

const text = (error: unknown) => (error instanceof Error ? error.message : String(error));

/** Rows as they change, for the app's lists. */
export async function appEvents(socket: WebSocketHandle, _request: HttpRequest, ctx: Ctx): Promise<void> {
  const send = (event: JsonRecord) => socket.send(JSON.stringify(event));
  const lists = await openLists(ctx);
  const [sessions, projects] = await Promise.all([lists.sessions.watch(ctx), lists.projects.watch(ctx)]);
  socket.once("close", () => void Promise.all([sessions.stop(), projects.stop()]));
  let known = new Map(sessions.value.rows.map((row) => [row.row as string, row]));
  let projectRows = projects.value.rows;
  sessions.start(async (call) => {
    if (call.kind !== "value") return;
    const now = new Map(call.value.rows.map((row) => [row.row as string, row]));
    const emittedAt = Date.now();
    for (const [sessionId, row] of now) {
      const before = known.get(sessionId);
      if (before === row) continue;
      const workspaceId = workspaceIdOf(row, projectRows);
      const type = before === undefined ? "session_created" : "session_summary";
      send({ type, sessionId, workspaceId, emittedAt, summary: sessionView(row, { projects: projectRows }) });
    }
    // Only a row that left the whole list is gone: past its page a session may just be older.
    if (call.value.moreAfter !== true)
      for (const [sessionId, row] of known)
        if (!now.has(sessionId))
          send({ type: "session_deleted", sessionId, workspaceId: workspaceIdOf(row, projectRows), emittedAt });
    known = now;
  });
  projects.start(async (call) => {
    if (call.kind !== "value") return;
    projectRows = call.value.rows;
    send({ type: "workspaces_changed", emittedAt: Date.now() });
  });
  send({ type: "app_events_connected", serverTime: Date.now(), snapshotRequired: true });
}

/** One session's chat. */
export async function sessionSocket(socket: WebSocketHandle, request: HttpRequest, ctx: Ctx, epoch: string, asServer: AsServer): Promise<void> {
  const sessionId = request.params.session ?? "";
  const send = (frame: JsonRecord | Frame) => {
    if (socket.readyState === socket.OPEN) socket.send(JSON.stringify({ ...frame, sessionId }));
  };
  // What the app says before the session is open waits for it, in order.
  let ready: (chat: Chat) => void = () => {};
  const opening = new Promise<Chat>((resolve) => {
    ready = resolve;
  });
  let line: Promise<void> = Promise.resolve();
  socket.on("message", (raw: unknown) => {
    // A closed socket still delivers what its phone sends until the phone answers the close: none of it counts.
    const closed = () => socket.readyState !== socket.OPEN;
    if (closed() || renewalOf(raw) !== undefined) return;
    line = line
      .then(async () => {
        const chat = await opening;
        if (!closed()) await chat.command(JSON.parse(String(raw)) as JsonRecord);
      })
      .catch((error) => send({ type: "error", error: text(error) }));
  });
  const open = await openSession(ctx, sessionId);
  const chat = await Chat.open(open, send, ctx, asServer);
  socket.once("close", () => void chat.close());
  if (socket.readyState !== socket.OPEN) return void chat.close();
  send({ type: "stream_connected", userName: "", serverDictationAvailable: false });
  send({ type: "connected", session: await chat.session(), currentSeq: 0, runtimeEpoch: epoch });
  ready(chat);
}

class Chat {
  readonly #open: OpenSession;
  readonly #send: (frame: JsonRecord | Frame) => void;
  readonly #ctx: Ctx;
  readonly #models: Model[];
  readonly #projector: Projector;
  readonly #stream: ChatStream;
  #view: View;
  #running: boolean;
  stop: () => Promise<void> = async () => {};

  private constructor(open: OpenSession, view: View, models: Model[], send: (frame: JsonRecord | Frame) => void, ctx: Ctx) {
    this.#open = open;
    this.#send = send;
    this.#ctx = ctx;
    this.#models = models;
    this.#view = view;
    this.#running = view.docs["pi.live"]?.run !== undefined;
    this.#projector = new Projector(open.session, (thing) => models.find((model) => model.thing === thing)?.provider ?? thing);
    this.#stream = new ChatStream(Number(open.conversation), view, this.#projector, send);
  }

  static async open(open: OpenSession, send: (frame: JsonRecord | Frame) => void, ctx: Ctx, asServer: AsServer): Promise<Chat> {
    const watch = await allowed(withTicks(open.feed, "read"), "read it").view.watch(ctx);
    const models = await asServer((root) => modelsIn(root, open.session, "own"));
    const chat = new Chat(open, (watch.value as View | null) ?? { entries: [], docs: {} }, models, send, ctx);
    watch.start(async (call) => {
      if (call.kind === "value" && call.value !== null) await chat.#advance(call.value as View);
    });
    chat.stop = async () => void (await watch.stop());
    return chat;
  }

  async close(): Promise<void> {
    this.#stream.detach();
    await this.stop();
  }

  async #advance(view: View): Promise<void> {
    this.#view = view;
    this.#stream.advance(view);
    const running = view.docs["pi.live"]?.run !== undefined;
    if (running === this.#running) return;
    this.#running = running;
    this.#send({ type: "state", session: await this.session() });
  }

  /** The session's record as the app shows it, with what only its conversation knows. */
  async session(): Promise<JsonRecord> {
    const lists = await listing(this.#ctx);
    const row = lists.sessions.find((each) => each.row === this.#open.session);
    const agent = this.#projector.docs(this.#view).get("pi.agent");
    const model = agent?.model as { provider: string; modelId: string } | undefined;
    return {
      ...(row
        ? sessionView(row, lists)
        : { id: this.#open.session, createdAt: 0, lastActivity: Date.now(), messageCount: 0, tokens: { input: 0, output: 0 }, cost: 0, engine: "durable", runtime: "oppi" }),
      status: this.#running ? "busy" : "ready",
      messageCount: this.#view.entries.length,
      ...(model ? { model: `${model.provider}/${model.modelId}` } : {}),
      ...(typeof agent?.thinkingLevel === "string" ? { thinkingLevel: agent.thinkingLevel } : {}),
    };
  }

  async command(frame: JsonRecord): Promise<void> {
    const command = String(frame.type);
    const requestId = typeof frame.requestId === "string" ? frame.requestId : undefined;
    const isStream = command === "attach" || command === "detach" || command === "older";
    const answer = (result: JsonRecord) => {
      if (!isStream || requestId !== undefined)
        this.#send({ type: "command_result", command, ...(requestId ? { requestId } : {}), ...result });
    };
    try {
      const data = await this.#run(command, frame);
      answer({ success: true, ...(data === undefined ? {} : { data }) });
    } catch (error) {
      answer({ success: false, error: text(error) });
    }
  }

  async #run(command: string, frame: JsonRecord): Promise<JsonRecord | undefined> {
    const ctx = this.#ctx;
    switch (command) {
      case "attach": {
        const parsed = parseConversationStreamAttach(frame);
        if (!parsed.ok) throw new Error(parsed.error);
        const asked = parsed.message.conversationId;
        if (asked !== undefined && asked !== Number(this.#open.conversation)) throw new Error("Only the main conversation streams here.");
        this.#stream.attach(parsed.message);
        return undefined;
      }
      case "detach":
        this.#stream.detach();
        return undefined;
      case "older":
        return this.#older(frame);
      case "prompt":
      case "steer":
      case "follow_up":
        return this.#prompt(command, frame);
      // Roam keeps no session process to end: stopping a session stops its turn.
      case "stop":
      case "abort":
      case "stop_session":
        this.#send({ type: "stop_requested", source: "user" });
        try {
          await allowed(withTicks(this.#open.feed, "stop"), "stop it").abort(ctx);
          this.#send({ type: "stop_confirmed", source: "user" });
        } catch (error) {
          this.#send({ type: "stop_failed", source: "user", reason: text(error) });
          throw error;
        }
        return undefined;
      case "get_state":
        this.#send({ type: "state", session: await this.session() });
        return undefined;
      case "get_queue":
        this.#send({ type: "queue_state", queue: { version: 1, ...this.#projector.queue(this.#view) } });
        return undefined;
      case "get_commands":
        return { commands: [] };
      case "set_session_name":
        await rename(ctx, this.#open.session, String(frame.name ?? ""));
        this.#send({ type: "state", session: await this.session() });
        return undefined;
      case "set_model":
      case "set_thinking_level":
        await this.#setModel(frame);
        return undefined;
      case "compact":
        await allowed(withTicks(this.#open.feed, "configure"), "compact it").compact(
          typeof frame.customInstructions === "string" && frame.customInstructions ? { instructions: frame.customInstructions } : {},
          ctx,
        );
        return undefined;
      default:
        throw new Error("Pi Roam sessions don't support this yet.");
    }
  }

  async #older(frame: JsonRecord): Promise<undefined> {
    const parsed = parseConversationStreamOlder(frame);
    if (!parsed.ok) throw new Error(parsed.error);
    const { beforeEntryId, limit } = parsed.message;
    const page =
      beforeEntryId <= 1
        ? { items: [], more: false }
        : await allowed(withTicks(this.#open.feed, "read"), "read it").entries(
            { maxEntry: (beforeEntryId - 1) as never, order: "descending", limit: Math.min(limit ?? 100, 100) },
            this.#ctx,
          );
    const entries = (page.items as View["entries"]).map((entry) => this.#projector.entry(entry));
    this.#send({ type: "older", conversationId: Number(this.#open.conversation), entries, hasOlder: page.more });
    return undefined;
  }

  async #prompt(command: string, frame: JsonRecord): Promise<undefined> {
    const message = typeof frame.message === "string" ? frame.message : "";
    const mentions = mentionsOf((frame.attachments as AttachmentRef[] | undefined) ?? []);
    if (message.trim() === "" && mentions.length === 0) throw new Error("The message is empty.");
    const turn = typeof frame.clientTurnId === "string" ? frame.clientTurnId : undefined;
    const ack = (stage: string) => {
      if (turn) this.#send({ type: "turn_ack", command, clientTurnId: turn, stage, ...(frame.requestId ? { requestId: frame.requestId } : {}) });
    };
    const steers = command === "steer" || (command === "prompt" && frame.streamingBehavior === "steer");
    const whenBusy: WhenBusy = steers ? "steer" : "followUp";
    ack("accepted");
    await allowed(withTicks(this.#open.feed, "send"), "send to it").submit(
      // Each mention's words need a space before them, as the composer puts one.
      { parts: [...(message ? [message] : []), ...mentions.flatMap((mention) => [" ", mention])], whenBusy, requestId: turn ?? uuidv7() },
      this.#ctx,
    );
    ack("dispatched");
    return undefined;
  }

  async #setModel(frame: JsonRecord): Promise<void> {
    const agent = this.#view.docs["pi.agent"] as { model?: { provider: string; modelId: string }; thinkingLevel?: string } | undefined;
    const asked = typeof frame.model === "string" ? frame.model : frame.provider ? `${frame.provider}/${frame.modelId}` : undefined;
    const chosen = asked
      ? this.#models.find(({ id }) => id === asked)
      : this.#models.find(({ thing, model }) => thing === agent?.model?.provider && model === agent.model.modelId);
    if (chosen === undefined) throw new Error(asked ? `This session can't use ${asked}.` : "Choose a model first.");
    const level = typeof frame.level === "string" ? frame.level : (agent?.thinkingLevel ?? "medium");
    if (!THINKING.includes(level)) throw new Error(`No thinking level ${level}.`);
    await allowed(withTicks(this.#open.agent, "configure"), "change its model").setModel(
      { model: { provider: chosen.thing, model: chosen.model, thinking: chosen.reasoning ? level : "off" } as never },
      this.#ctx,
    );
    this.#send({ type: "state", session: { ...(await this.session()), model: chosen.id, thinkingLevel: level } });
  }
}
