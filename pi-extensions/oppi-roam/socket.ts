// The app's two sockets: the app event stream (session rows as they change) and one session's focused stream (the chat).

import { type Ctx, reportError, uuidv7, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import { ConversationChoice, type WhenBusy } from "@earendil-works/pi-roam/v1/sessions";
import { ChatStream, contextTokens, type Frame, Projector, type View } from "./chat.ts";
import { type JsonRecord, parseConversationStreamAttach, parseConversationStreamOlder } from "./core/oppi.js";
import { composition, type ContextParts, dropLedger, keepLedger, SessionContext, spent } from "./context.ts";
import { type AttachmentRef, mentionsOf } from "./files.ts";
import { rename } from "./rows.ts";
import { allowed, type AsServer, listing, type Model, modelsIn, type OpenSession, openLists, openSession, sessionView, workspaceIdOf } from "./sessions.ts";

/** The commands a focused socket runs; the app hides what isn't here (`capabilities.sessionCommands`). */
export const SESSION_COMMANDS = [
  "attach", "detach", "older", "prompt", "steer", "follow_up", "stop", "abort", "stop_session", "get_state",
  "get_queue", "get_commands", "get_session_stats", "get_prompt_section", "set_session_name", "set_model",
  "set_thinking_level", "compact",
] as const;

/** Commands that only read what may be slow to come. They run beside the others, so a prompt or Stop never waits for one. */
const BESIDE: ReadonlySet<unknown> = new Set(["get_session_stats", "get_prompt_section"]);
/** How long a session's worker may take to say what fills its context. The app itself waits 8 seconds. */
const PARTS_MS = 3000;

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
      send({ type, sessionId, workspaceId, emittedAt, summary: sessionView(row, { projects: projectRows }, ctx) });
    }
    // Only a row that left the whole list is gone: past its page a session may just be older.
    if (call.value.moreAfter !== true)
      for (const [sessionId, row] of known)
        if (!now.has(sessionId)) {
          dropLedger(ctx, sessionId);
          send({ type: "session_deleted", sessionId, workspaceId: workspaceIdOf(row, projectRows), emittedAt });
        }
    known = now;
  });
  projects.start(async (call) => {
    if (call.kind !== "value") return;
    projectRows = call.value.rows;
    send({ type: "workspaces_changed", emittedAt: Date.now() });
  });
  send({ type: "app_events_connected", serverTime: Date.now(), snapshotRequired: true });
}

/** The model `view`'s conversation uses, as Roam names it. */
function modelOf({ docs }: View): string | undefined {
  const model = docs["pi.agent"]?.model as { provider: string; modelId: string } | undefined;
  return model && `${model.provider}/${model.modelId}`;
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
    const failed = (error: unknown) => send({ type: "error", error: text(error) });
    try {
      const frame = JSON.parse(String(raw)) as JsonRecord;
      const run = async () => {
        const chat = await opening;
        if (!closed()) await chat.command(frame);
      };
      if (BESIDE.has(frame.type)) void run().catch(failed);
      else line = line.then(run).catch(failed);
    } catch (error) {
      failed(error);
    }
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
  #context: number | undefined;
  #model: string | undefined;
  stop: () => Promise<void> = async () => {};

  private constructor(open: OpenSession, view: View, models: Model[], send: (frame: JsonRecord | Frame) => void, ctx: Ctx) {
    this.#open = open;
    this.#send = send;
    this.#ctx = ctx;
    this.#models = models;
    this.#view = view;
    this.#running = view.docs["pi.live"]?.run !== undefined;
    this.#context = contextTokens(view);
    this.#model = modelOf(view);
    keepLedger(ctx, open.session, view);
    this.#projector = new Projector(open.session, (thing) => this.#providerName(thing));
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

  #providerName(thing: string): string {
    return this.#models.find((model) => model.thing === thing)?.provider ?? thing;
  }

  async close(): Promise<void> {
    this.#stream.detach();
    await this.stop();
  }

  async #advance(view: View): Promise<void> {
    // Streamed words change no entry.
    const context = view.entries === this.#view.entries ? this.#context : contextTokens(view);
    const model = modelOf(view);
    this.#view = view;
    keepLedger(this.#ctx, this.#open.session, view);
    this.#stream.advance(view);
    const running = view.docs["pi.live"]?.run !== undefined;
    if (running === this.#running && context === this.#context && model === this.#model) return;
    this.#running = running;
    this.#context = context;
    this.#model = model;
    this.#send({ type: "state", session: await this.session() });
  }

  /** The session's record as the app shows it, with what only its conversation knows. */
  async session(): Promise<JsonRecord> {
    const lists = await listing(this.#ctx);
    const row = lists.sessions.find((each) => each.row === this.#open.session);
    const agent = this.#projector.docs(this.#view).get("pi.agent");
    const model = agent?.model as { provider: string; modelId: string } | undefined;
    const id = model && `${model.provider}/${model.modelId}`;
    // A session knows its choice before its conversation does.
    const chosen = this.#open.agent.model?.value;
    const window = this.#models.find((each) => (id ? each.id === id : each.thing === chosen?.provider && each.model === chosen.model))?.contextWindow;
    const { tokens, cost } = this.#spent();
    return {
      ...(row
        ? sessionView(row, lists, this.#ctx)
        : { id: this.#open.session, createdAt: 0, lastActivity: Date.now(), messageCount: 0, tokens: { input: 0, output: 0 }, cost: 0, engine: "durable", runtime: "oppi" }),
      status: this.#running ? "busy" : "ready",
      messageCount: this.#view.entries.length,
      tokens,
      cost,
      ...(this.#context === undefined ? {} : { contextTokens: this.#context }),
      ...(window === undefined ? {} : { contextWindow: window }),
      ...(id ? { model: id } : {}),
      ...(typeof agent?.thinkingLevel === "string" ? { thinkingLevel: agent.thinkingLevel } : {}),
    };
  }

  #spent() {
    return spent(this.#view, (thing) => this.#providerName(thing));
  }

  /**
   * What the prompt and tools are made of. Undefined for a person who may not configure the session, as in Roam, and
   * while its worker doesn't say: one from before this plugin came or changed, or where the plugin failed to load.
   */
  async #parts(): Promise<ContextParts | undefined> {
    const ctx = withAbortSignal(AbortSignal.timeout(PARTS_MS), this.#ctx);
    try {
      const context = await this.#ctx.get(SessionContext, { session: this.#open.session }, { readyTimeout: PARTS_MS });
      return (await withTicks(context, "configure")?.read({ conversation: this.#open.conversation }, ctx)) as ContextParts | undefined;
    } catch (error) {
      reportError("oppi.mobile: reading what fills a session's context", error, this.#ctx);
      return undefined;
    }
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
      case "get_session_stats": {
        const parts = await this.#parts();
        return { ...this.#spent(), ...(parts ? composition(parts) : {}) };
      }
      case "get_prompt_section": {
        const section = (await this.#parts())?.sections.find(({ key }) => key === frame.key);
        if (section === undefined) throw new Error("This part of the prompt can't be read.");
        return { key: section.key, text: section.text };
      }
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
    // As Roam's own picker: the conversation itself hears of a choice only later, maybe after the phone's next one.
    const { model } = await this.#ctx.get(ConversationChoice, { session: this.#open.session, conversation: this.#open.conversation });
    const now = model.value;
    const asked = typeof frame.model === "string" ? frame.model : frame.provider ? `${frame.provider}/${frame.modelId}` : undefined;
    const chosen = asked
      ? this.#models.find(({ id }) => id === asked)
      : this.#models.find((each) => each.thing === now?.provider && each.model === now.model);
    if (chosen === undefined) throw new Error(asked ? `This session can't use ${asked}.` : "Choose a model first.");
    const level = typeof frame.level === "string" ? frame.level : (now?.thinking ?? "medium");
    if (!THINKING.includes(level)) throw new Error(`No thinking level ${level}.`);
    await allowed(withTicks(this.#open.agent, "configure"), "change its model").setModel(
      // Without its conversation Roam changes only what new ones start with. The level stays for the next model, also
      // under one that doesn't think.
      { conversation: this.#open.conversation, model: { provider: chosen.thing, model: chosen.model, thinking: level } as never },
      this.#ctx,
    );
    this.#send({ type: "state", session: { ...(await this.session()), model: chosen.id, contextWindow: chosen.contextWindow, thinkingLevel: level } });
  }
}
