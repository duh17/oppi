// The app's two sockets: the app event stream (session rows as they change) and one session's focused stream (the chat).

import { type Ctx, reportError, type SelectionRow, uuidv7, withAbortSignal, withTicks } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import { ConversationChoice, type Returned, type WhenBusy } from "@earendil-works/pi-roam/v1/sessions";
import { activeEntries, ChatStream, contextTokens, type Frame, isOwnQueuedItem, Projector, type View } from "./chat.ts";
import type { LocalMachine } from "./browse.ts";
import { requestOf } from "./cards.ts";
import { chatFolders, messageParts, slashCommands } from "./composer.ts";
import { type AiSharing, AiSharingRequiredError, type JsonRecord, parseConversationStreamAttach, readPromptContext, sharingRefusal } from "../core/oppi.js";
import { type Agents, followAgents } from "./agents.ts";
import { ArchivedChat } from "../archived/chat.ts";
import { orArchived } from "../archived/rights.ts";
import { answerCard, askedNow, type Cards, followCards, sentAs, Settled, settledLately } from "../inbox/asks.ts";
import { knownTo } from "../inbox/known.ts";
import { markSent, sentBefore } from "./consent.ts";
import { composition, type ContextParts, dropLedger, keepLedger, SessionContext, spent } from "./context.ts";
import { type ExtractedFileMention, type Folder, splitFileMentions } from "./entries.ts";
import { type AttachmentRef, consumeUploads, mentionsOf, restageUpload } from "./files.ts";
import { historyPage, PAGE_MAX, READ } from "./history.ts";
import { APART_MS, noticeOf, noticesNow } from "../inbox/due.ts";
import { READ_MS } from "../inbox/lasting.ts";
import { inboxOpen, openInbox, sessionsAsking } from "../inbox/requests.ts";
import { answers } from "./phones.ts";
import { opened, tellOpened } from "./opened.ts";
import { tellPins } from "./pins.ts";
import { explained, openPlaces, openSessions, placesOf, sessionNow, sessionReader, sessionView } from "./places.ts";
import { ChatApps, mcpCallsOf } from "../mcp-apps/server.ts";
import { type Plugins, SenderNames } from "./plugin-senders.ts";
import { SaidPaths } from "./said-paths.ts";
import { ownAgents, type OwnAgents } from "./senders.ts";
import { askedThings, type ChatThings, thingMentions } from "./things.ts";
import { dropTouched, tellTouched } from "./touched.ts";
import { checkLimit, inTime, requireAllowed, requireAnswerAllowed, sharingOf } from "./sharing.ts";
import { allowed, answeringModels, apart, type AsServer, defaultModelIn, type Model, type ModelChoice, modelsIn, modelsWhenComplete, type OpenSession, openSession, rename, type Root } from "./session.ts";
import { jsonOf } from "./text.ts";
import { writtenOnPhone } from "./writing.ts";

/** The commands a focused socket runs; the app hides what isn't here (`capabilities.sessionCommands`). */
export const SESSION_COMMANDS = [
  "attach", "detach", "older", "newer", "prompt", "steer", "follow_up", "stop", "abort", "stop_session", "get_state",
  "get_queue", "remove_queued_message", "get_returned", "take_returned", "get_commands", "get_session_stats",
  "get_prompt_section", "set_session_name", "set_model", "set_thinking_level", "compact", "extension_ui_response",
] as const;

/**
 * Commands that run beside the serialized command line so a prompt, queue action, or Stop never waits behind them.
 * `compact` is a long-running worker summarization whose concurrency is guarded on the worker itself; keeping
 * prompt/queue/stop serialized in `line` preserves their relative order while never stalling behind `compact`.
 */
const BESIDE: ReadonlySet<unknown> = new Set(["get_session_stats", "get_prompt_section", "get_commands", "compact"]);
/** Roam keeps no session process to end: each of these stops the turn. */
const STOPS: ReadonlySet<unknown> = new Set(["stop", "abort", "stop_session"]);
/** How long a session's worker may take to say what fills its context. The app itself waits 8 seconds. */
const PARTS_MS = 3000;
/** How long `remove_queued_message` may wait before starting (app timeout is 8 s). */
const QUEUE_WAIT_MAX_MS = 5_000;

const THINKING = ["off", "minimal", "low", "medium", "high", "xhigh", "max"];

/** A phone with more than this unsent beyond the largest frame being sent is cut off, as Roam cuts off its own pages: it connects again and gets what is newest. */
export const UNSENT_MAX = 4 * 1024 * 1024;

const unsentBySocket = new WeakMap<WebSocketHandle, Set<{ readonly bytes: number }>>();

/** Sends `frame` as JSON while `socket` is open, or terminates it when its unsent queue beyond the largest frame being sent is past `UNSENT_MAX`. */
export function sendFrame(socket: WebSocketHandle, frame: JsonRecord | Frame): void {
  if (socket.readyState !== socket.OPEN) return;
  let unsent = unsentBySocket.get(socket);
  if (unsent === undefined) {
    unsent = new Set();
    unsentBySocket.set(socket, unsent);
  }
  let sending = 0;
  for (const pending of unsent) sending = Math.max(sending, pending.bytes);
  if (socket.bufferedAmount - sending > UNSENT_MAX) return socket.terminate();
  const words = jsonOf(frame);
  // The largest server frame header is 10 bytes.
  const pending = { bytes: Buffer.byteLength(words) + 10 };
  let done = false;
  unsent.add(pending);
  socket.send(words, (error: unknown) => {
    done = true;
    unsent.delete(pending);
    if (error) socket.terminate();
  });
  if (done || socket.bufferedAmount === 0) unsent.delete(pending);
}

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
export async function appEvents(socket: WebSocketHandle, _request: HttpRequest, ctx: Ctx, agents: Agents): Promise<void> {
  const send = (event: JsonRecord) => sendFrame(socket, event);
  if (socket.readyState !== socket.OPEN) return;
  const [sessionList, placeList, inbox] = await Promise.all([openSessions(ctx), openPlaces(ctx), openInbox(ctx)]);
  if (socket.readyState !== socket.OPEN) return;
  const [sessions, tree, requests] = await Promise.all([sessionList.watch(ctx), placeList.watch(ctx), inbox.revision.watch(ctx)]);
  let stopped = false;
  const stop = () => {
    if (stopped) return;
    stopped = true;
    void Promise.all([sessions.stop(), tree.stop(), requests.stop()]);
  };
  if (socket.readyState !== socket.OPEN) return stop();
  socket.once("close", stop);
  for (const watch of [sessions, tree, requests])
    void watch.closed.then(({ kind }) => {
      if (kind === "stopped" || kind === "aborted") return;
      stop();
      if (socket.readyState === socket.OPEN) socket.close(1011, "watch_ended");
    });
  let known = new Map(sessions.value.rows.map((row) => [row.row as string, row]));
  let needing = await sessionsAsking(inbox, ctx);
  if (socket.readyState !== socket.OPEN) return stop();
  let places = placesOf(tree.value.rows);
  /** The questions the app was told of: what a chat it never opened asks shows in its lists by these. */
  let asked = new Map<string, string>();
  /** What else waits: the app says so once, as it comes. What waited before is in the Inbox, or was pushed. */
  let noticed: ReadonlySet<string> | undefined;
  /** What was settled lately, which a banner from before may still tell of. */
  let ended: readonly string[] = [];
  /** By chat or place, when the app was last told: at most once a minute, as pushes are. The number and the Inbox say the rest. */
  const toldAt = new Map<string, number>();
  const tellNotices = async () => {
    const now = await noticesNow(inbox, ctx);
    const open = new Set<string>(now.map(({ view }) => view.request));
    const before = noticed;
    noticed = open;
    for (const id of before ?? ended) if (!open.has(id)) send({ type: "request_settled", id, emittedAt: Date.now() });
    if (before === undefined || inboxOpen.now((ctx.principal as { readonly signIn?: string } | undefined)?.signIn)) return;
    for (const notice of now) {
      const from = notice.chat ?? notice.view.workspace;
      if (before.has(notice.view.request) || performance.now() < (toldAt.get(from) ?? Number.NEGATIVE_INFINITY) + APART_MS) continue;
      toldAt.set(from, performance.now());
      send({ type: "request_waiting", ...(await noticeOf(notice, agents.host, ctx)), emittedAt: Date.now() });
    }
  };
  const phone = knownTo(ctx);
  let [due, told] = [false, false];
  const compareAsked = async () => {
    due = false;
    if (socket.readyState !== socket.OPEN) return;
    const now = await askedNow(inbox, ctx);
    const open = new Map(now.map(({ session, card }) => [String(card.id), session]));
    const at = (sessionId: string) => ({ emittedAt: Date.now(), sessionId, workspaceId: known.get(sessionId)?.parent });
    for (const [id, session] of asked) if (!open.has(id)) send({ type: "extension_ui_settled", id, ...at(session) });
    const fresh = now.filter(({ card }) => !asked.has(String(card.id)));
    for (const { session, card } of fresh) for (const each of await sentAs(session, [card], (work) => agents.host.root((root) => work(root as Ctx), ctx))) send({ type: "extension_ui_request", ...each, ...at(session) });
    const first = !told;
    told = true;
    asked = open;
    // The app has them once it answers what comes after them: a phone that is asleep has a stream open for minutes.
    if ((first || fresh.length > 0) && (await answers(socket))) phone.learn(open.keys());
    await tellNotices();
  };
  /** Those that come while one waits are in it. */
  const tellAsked = async () => {
    if (due) return;
    due = true;
    await phone.next(compareAsked);
  };
  /** `rows` with why each failed one did (`explained`), as they are where a session doesn't say in time. */
  const withWhy = async (rows: readonly SelectionRow[]): Promise<readonly SelectionRow[]> =>
    rows.some(({ attention }) => attention === "failed") ? apart(agents.host, (own) => explained(rows, own), ctx, AbortSignal.timeout(READ_MS)).catch(() => rows) : rows;
  const summarized = (row: Parameters<typeof sessionView>[0]) => ({ type: "session_summary", sessionId: row.row, workspaceId: row.parent, emittedAt: Date.now(), summary: sessionView(row, places, needing, ctx) });
  const askAgents = followAgents(socket, agents, {
    listed: () => [...known.keys()],
    tell: async (ids) => {
      const older = ids.filter((id) => !known.has(id));
      for (const row of await withWhy(ids.flatMap((id) => known.get(id) ?? []))) if (known.has(row.row)) send(summarized(row));
      if (older.length === 0) return;
      const read = await sessionReader(ctx);
      for (const id of older) {
        // One that went meanwhile has no row.
        const summary = await read(id).catch(() => undefined);
        if (summary) send({ type: "session_summary", sessionId: id, workspaceId: summary.workspaceId, emittedAt: Date.now(), summary });
      }
    },
  }, ctx);
  sessions.start(async (call) => {
    if (call.kind !== "value") return;
    const now = new Map(call.value.rows.map((row) => [row.row as string, row]));
    const emittedAt = Date.now();
    const changed = [...now.values()].filter((row) => known.get(row.row) !== row);
    for (const row of await withWhy(changed)) {
      const type = known.has(row.row) ? "session_summary" : "session_created";
      send({ type, sessionId: row.row, workspaceId: row.parent, emittedAt, summary: sessionView(row, places, needing, ctx) });
    }
    // Only a row that left the whole list is gone: past its page a session may just be older.
    if (call.value.moreAfter !== true)
      for (const [sessionId, row] of known)
        if (!now.has(sessionId)) {
          dropLedger(ctx, sessionId);
          dropTouched(ctx, sessionId);
          send({ type: "session_deleted", sessionId, workspaceId: row.parent, emittedAt });
        }
    known = now;
    askAgents(changed.map(({ row }) => row));
  });
  requests.start(async (call) => {
    if (call.kind !== "value") return;
    const before = needing;
    // Refused only while the socket closes.
    needing = await sessionsAsking(inbox, ctx).catch(() => before);
    for (const row of await withWhy([...known.values()].filter((row) => before.has(row.row) !== needing.has(row.row))))
      send(summarized(row));
    void tellAsked().catch(() => {});
  });
  tree.start(async (call) => {
    if (call.kind !== "value") return;
    const before = JSON.stringify([...places.values()]);
    places = placesOf(call.value.rows);
    // The list has the sessions too, which tell of themselves above.
    if (JSON.stringify([...places.values()]) !== before) send({ type: "workspaces_changed", emittedAt: Date.now() });
  });
  tellOpened(socket, send, ctx);
  // Before the app reads its pins, which it does once it is connected.
  await tellPins(socket, send, ctx);
  // Before the open ones: a phone that was away keeps what it was told of until it is told of its end.
  const lately = await settledLately(inbox, ctx);
  asked = new Map(lately.flatMap(({ id, session }) => (session === undefined ? [] : [[id, session] as const])));
  ended = lately.flatMap(({ id, session }) => (session === undefined ? [id] : []));
  if (socket.readyState !== socket.OPEN) return stop();
  send({ type: "app_events_connected", serverTime: Date.now(), snapshotRequired: true });
  askAgents([...known.keys()]);
  await tellAsked();
}

/** The model `view`'s conversation uses, as Roam names it. */
function modelOf({ docs }: View): string | undefined {
  const model = docs["pi.agent"]?.model as { provider: string; modelId: string } | undefined;
  return model && `${model.provider}/${model.modelId}`;
}

/** One session's chat. */
export async function sessionSocket(
  socket: WebSocketHandle,
  request: HttpRequest,
  ctx: Ctx,
  epoch: string,
  asServer: AsServer,
  local: LocalMachine,
  modelsWaitMs?: number,
  queueWaitMs = QUEUE_WAIT_MAX_MS,
  plugins?: Plugins,
  /** Begins what else the open chat tells, and answers how that ends. */
  more?: (send: (frame: JsonRecord) => void) => Promise<() => void>,
): Promise<void> {
  const sessionId = request.params.session ?? "";
  const send = (frame: JsonRecord | Frame) => sendFrame(socket, { ...frame, sessionId });
  // What the app says before the session is open waits for it, in order.
  let ready: (chat: Chat | ArchivedChat) => void = () => {};
  const opening = new Promise<Chat | ArchivedChat>((resolve) => {
    ready = resolve;
  });
  let line: Promise<void> = Promise.resolve();
  /** Aborted as a stop comes in: what came before it and is still being checked isn't sent, and the stop waits for no check. */
  let stops = new AbortController();
  socket.on("message", (raw: unknown) => {
    // A closed socket still delivers what its phone sends until the phone answers the close: none of it counts.
    const closed = () => socket.readyState !== socket.OPEN;
    if (closed() || renewalOf(raw) !== undefined) return;
    const arrivedAt = Date.now();
    const failed = (error: unknown) => send({ type: "error", error: text(error) });
    try {
      const frame = JSON.parse(String(raw)) as JsonRecord;
      if (STOPS.has(frame.type)) {
        stops.abort();
        stops = new AbortController();
      }
      const stopped = stops.signal;
      const run = async (passOn?: () => void) => {
        const chat = await opening;
        if (!closed()) await chat.command(frame, arrivedAt, passOn, stopped);
      };
      if (BESIDE.has(frame.type)) void run().catch(failed);
      // The next one waits until this one is done, or says that it needn't.
      else line = line.then(() => new Promise((next) => void run(next).catch(failed).finally(next)));
    } catch (error) {
      failed(error);
    }
  });
  if (socket.readyState !== socket.OPEN) return;
  const lost = () => {
    if (socket.readyState === socket.OPEN) socket.close(1011, "watch_ended");
  };
  // The app connects again to an archived one that was restored, and has the chat itself then.
  const chat = await openSession(ctx, sessionId).then(
    (open) => (socket.readyState === socket.OPEN ? Chat.open(open, send, lost, ctx, asServer, local, modelsWaitMs, queueWaitMs, plugins) : undefined),
    (error: unknown) => orArchived(error, () => ArchivedChat.open(ctx, sessionId, () => sessionNow(ctx, sessionId), send, lost, plugins)),
  );
  if (chat === undefined) return;
  socket.once("close", () => void chat.close());
  if (socket.readyState !== socket.OPEN) return void chat.close();
  let session: JsonRecord;
  try {
    session = await chat.session();
  } catch (error) {
    await chat.close();
    throw error;
  }
  if (socket.readyState !== socket.OPEN) return void chat.close();
  send({ type: "stream_connected", userName: "", serverDictationAvailable: false });
  send({ type: "connected", session, currentSeq: 0, runtimeEpoch: epoch });
  opened(session, ctx);
  ready(chat);
  if (chat instanceof ArchivedChat) return;
  void chat.touched();
  void more?.(send).then(
    (stop) => (socket.readyState === socket.OPEN ? void socket.once("close", stop) : stop()),
    (error: unknown) => void (socket.readyState === socket.OPEN && reportError("oppi.mobile: following a chat's comments", error, ctx)),
  );
  const cards = await followCards(sessionId, send, ctx, asServer, () => void chat.requestsChanged());
  chat.cards = cards;
  if (socket.readyState === socket.OPEN) socket.once("close", () => cards.stop());
  else cards.stop();
}

/** One chat as a phone sends to it: over its socket, or by a single call (`share.ts`). */
export class Chat {
  readonly #open: OpenSession;
  readonly #send: (frame: JsonRecord | Frame) => void;
  readonly #ctx: Ctx;
  readonly #asServer: AsServer;
  readonly #local: LocalMachine;
  readonly #modelsWaitMs: number | undefined;
  readonly #queueWaitMs: number;
  readonly #stopModels = new AbortController();
  #models: Model[];
  readonly #projector: Projector;
  readonly #things: ChatThings | undefined;
  readonly #host: Root | undefined;
  readonly #stream: ChatStream;
  readonly #paths: SaidPaths;
  readonly #settled: Settled;
  readonly #apps: ChatApps;
  #view: View;
  #running: boolean;
  #context: number | undefined;
  #model: string | undefined;
  /** The model id last reported to the phone in `connected` or `state`, for consent consistency. */
  #reportedModel: string | undefined;
  #queueVersion = 0;
  /** Where a path in a waiting or returned message is looked for when the phone sends it again. */
  #folders: readonly Folder[] = [];
  stop: () => Promise<void> = async () => {};
  cards: Cards | undefined;
  #closed = false;
  /** Whether `touched` reads; `again`: more came meanwhile. */
  #touching: false | "once" | "again" = false;

  private constructor(
    open: OpenSession,
    view: View,
    settled: Settled,
    apps: ChatApps,
    own: OwnAgents,
    models: Model[],
    send: (frame: JsonRecord | Frame) => void,
    onLost: () => void,
    ctx: Ctx,
    asServer: AsServer,
    local: LocalMachine,
    modelsWaitMs: number | undefined,
    queueWaitMs: number,
    plugins: Plugins | undefined,
  ) {
    this.#settled = settled;
    this.#apps = apps;
    this.#open = open;
    this.#send = send;
    this.#ctx = ctx;
    this.#asServer = asServer;
    this.#local = local;
    this.#modelsWaitMs = modelsWaitMs;
    this.#queueWaitMs = queueWaitMs;
    this.#models = models;
    this.#view = view;
    this.#running = view.docs["pi.live"]?.run !== undefined;
    this.#context = contextTokens(view);
    this.#model = modelOf(view);
    keepLedger(ctx, open.id, view);
    const principal = ctx.principal as { kind?: string; person?: string } | undefined;
    const person = principal?.kind === "person" ? principal.person : undefined;
    this.#projector = new Projector(
      open.id,
      (thing) => this.#providerName(thing),
      settled.about,
      (item) => withTicks(open.feed, "send") !== undefined && isOwnQueuedItem(item, person),
      () => this.#folders,
      own,
      new SenderNames(open.session, plugins, ctx),
      plugins?.things,
      apps,
    );
    this.#things = plugins?.things;
    this.#host = plugins?.host;
    this.#paths = SaidPaths.of(ctx, open.id, local);
    this.#paths.begin(activeEntries(view).entries.map((entry) => this.#projector.entry(entry)));
    this.#stream = new ChatStream(Number(open.conversation), view, this.#projector, send, (error) => {
      reportError("oppi.mobile: updating a chat", error, ctx);
      void this.close();
      onLost();
    }, this.#paths);
  }

  static async open(
    open: OpenSession,
    send: (frame: JsonRecord | Frame) => void,
    onLost: () => void,
    ctx: Ctx,
    asServer: AsServer,
    local: LocalMachine,
    modelsWaitMs?: number,
    queueWaitMs = QUEUE_WAIT_MAX_MS,
    plugins?: Plugins,
  ): Promise<Chat> {
    const watch = await allowed(withTicks(open.feed, "read"), "read it").view.watch(ctx);
    let complete = true;
    const folders = chatFolders(ctx, open.id);
    const [models, own] = await Promise.all([
      asServer((root) =>
        modelsIn(root, open.session, "own", modelsWaitMs, () => {
          complete = false;
        }),
      ),
      ownAgents(open, ctx),
    ]);
    const view = (watch.value as View | null) ?? { entries: [], docs: {} };
    const settled = new Settled();
    const apps = new ChatApps(open.session, plugins?.apps, ctx);
    /** Heard from before the first are read, so that none is missed. */
    const late = { heard: (_call: string) => {} };
    const deaf = apps.hear((call) => late.heard(call));
    ctx.abortSignal?.addEventListener("abort", deaf, { once: true });
    await Promise.all([settled.learn(view.entries, ctx), apps.learn(view.entries)]);
    const chat = new Chat(open, view, settled, apps, own, models, send, onLost, ctx, asServer, local, modelsWaitMs, queueWaitMs, plugins);
    chat.#folders = await folders;
    if (!complete) {
      void asServer((root) => modelsWhenComplete(root, open.session, "own", chat.#stopModels.signal))
        .then((fresh) => {
          if (!chat.#stopModels.signal.aborted) chat.#models = fresh;
        })
        .catch((error: unknown) => {
          if (!chat.#stopModels.signal.aborted && !ctx.abortSignal?.aborted) {
            reportError("oppi.mobile: refreshing models", error, ctx);
          }
        });
    }
    watch.start(async (call) => {
      if (call.kind === "value" && call.value !== null) await chat.#advance(call.value as View);
    });
    void watch.closed.then(({ kind }) => {
      if (kind === "stopped" || kind === "aborted") return;
      void chat.close();
      onLost();
    });
    late.heard = (call) => void chat.#appCame(call);
    chat.stop = async () => {
      deaf();
      await watch.stop();
    };
    return chat;
  }

  #providerName(thing: string): string {
    return this.#models.find((model) => model.thing === thing)?.provider ?? thing;
  }

  /** Reads what the chat's own calls touched, and tells the phone when that changed. The first time reads the whole chat. */
  async touched(): Promise<void> {
    if (this.#touching) return void (this.#touching = "again");
    try {
      do {
        this.#touching = "once";
        if (await tellTouched(this.#open, this.#ctx)) this.#send({ type: "state", session: await this.session() });
      } while ((this.#touching as string) === "again" && !this.#closed);
    } catch (error) {
      if (!this.#closed) reportError("oppi.mobile: reading what a chat touched", error, this.#ctx);
    } finally {
      this.#touching = false;
    }
  }

  /** Draws the cards of the requests that stand otherwise now. */
  async requestsChanged(): Promise<void> {
    try {
      const changed = await this.#settled.renew();
      if (changed.size === 0 || this.#closed) return;
      for (const entry of this.#view.entries) if (changed.has(requestOf(entry) ?? "")) this.#stream.again(entry);
    } catch (error) {
      if (!this.#closed) reportError("oppi.mobile: a chat's requests", error, this.#ctx);
    }
  }

  async close(): Promise<void> {
    this.#closed = true;
    this.#stopModels.abort();
    this.#stream.detach();
    this.#paths.close();
    this.cards?.stop();
    await this.stop();
  }

  /** A call's view is found out while the chat goes on: the result it is in may be on the phone already. */
  async #appCame(call: string): Promise<void> {
    const entry = this.#view.entries.findLast((each) => mcpCallsOf(each).includes(call));
    if (entry === undefined) return;
    await this.#apps.learn([entry]);
    if (!this.#closed) this.#stream.again(entry);
  }

  async #advance(view: View): Promise<void> {
    // Streamed words change no entry.
    const fresh = view.entries !== this.#view.entries;
    const context = fresh ? contextTokens(view) : this.#context;
    const model = modelOf(view);
    this.#view = view;
    if (fresh) await Promise.all([this.#settled.learn(view.entries, this.#ctx), this.#apps.learn(view.entries)]);
    // A newer one came while this one's questions were read.
    if (this.#view !== view) return;
    keepLedger(this.#ctx, this.#open.id, view);
    this.#stream.advance(view);
    if (fresh) {
      void this.touched();
      // One may have ended while it was read.
      void this.requestsChanged();
    }
    const running = view.docs["pi.live"]?.run !== undefined;
    if (running === this.#running && context === this.#context && model === this.#model) return;
    this.#running = running;
    this.#context = context;
    this.#model = model;
    this.#send({ type: "state", session: await this.session() });
  }

  /**
   * Resolves the model this conversation will use before `pi.agent` records one: the conversation's own
   * `ConversationChoice` if set, else the session's nearest default (`defaultModelIn`), named by `models`.
   */
  async #resolvedChoice(models: readonly Model[]) {
    const { model } = await this.#ctx.get(ConversationChoice, { session: this.#open.session, conversation: this.#open.conversation });
    const chosen = model.value;
    if (chosen !== null) {
      const info = models.find((each) => each.thing === chosen.provider && each.model === chosen.model);
      return {
        choice: chosen,
        id: info?.id ?? `${this.#providerName(chosen.provider)}/${chosen.model}`,
        contextWindow: info?.contextWindow,
        thinking: chosen.thinking,
        fromAgent: true,
      };
    }
    const fallback = await this.#asServer((root) => defaultModelIn(root, this.#open.session, models));
    if (!fallback) return undefined;
    return {
      choice: fallback.choice,
      id: fallback.model?.id ?? `${this.#providerName(fallback.choice.provider)}/${fallback.choice.model}`,
      contextWindow: fallback.model?.contextWindow,
      thinking: fallback.choice.thinking,
      fromAgent: false,
    };
  }

  /** The session's record as the app shows it, with what only its conversation knows. */
  async session(): Promise<JsonRecord> {
    const read = (ctx: Ctx) => sessionNow(ctx, this.#open.id);
    const row = await (this.#host ? apart(this.#host, read, this.#ctx) : read(this.#ctx));
    const agent = this.#projector.docs(this.#view).get("pi.agent");
    const model = agent?.model as { provider: string; modelId: string } | undefined;
    const id = model && `${model.provider}/${model.modelId}`;
    // By the list the chat has: read again here, it could hold the chat's first frame back twice while providers load.
    const resolved = id ? undefined : await this.#resolvedChoice(this.#models);
    const reportedId = id ?? resolved?.id;
    this.#reportedModel = reportedId;
    const window = id
      ? this.#models.find((each) => each.id === id)?.contextWindow
      : resolved?.contextWindow;
    const thinking = typeof agent?.thinkingLevel === "string" ? agent.thinkingLevel : resolved?.thinking;
    const { tokens, cost } = this.#spent();
    return {
      ...row,
      status: this.#running ? "busy" : "ready",
      messageCount: this.#view.entries.length,
      tokens,
      cost,
      ...(this.#context === undefined ? {} : { contextTokens: this.#context }),
      ...(window === undefined ? {} : { contextWindow: window }),
      ...(reportedId ? { model: reportedId } : {}),
      ...(thinking ? { thinkingLevel: thinking } : {}),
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

  /** `passOn`: called by a command that goes on beside those after it. */
  async command(frame: JsonRecord, arrivedAt = Date.now(), passOn?: () => void, stopped?: AbortSignal): Promise<void> {
    const command = String(frame.type);
    const requestId = typeof frame.requestId === "string" ? frame.requestId : undefined;
    const isStream = command === "attach" || command === "detach" || command === "older" || command === "newer";
    const answer = (result: JsonRecord) => {
      if (!isStream || requestId !== undefined)
        this.#send({ type: "command_result", command, ...(requestId ? { requestId } : {}), ...result });
    };
    try {
      const data = await this.#run(command, frame, arrivedAt, passOn, stopped);
      answer({ success: true, ...(data === undefined ? {} : { data }) });
    } catch (error) {
      answer({ success: false, ...(error instanceof AiSharingRequiredError ? sharingRefusal(error) : { error: text(error) }) });
    }
  }

  async #run(command: string, frame: JsonRecord, arrivedAt: number, passOn?: () => void, stopped?: AbortSignal): Promise<JsonRecord | undefined> {
    const ctx = this.#ctx;
    switch (command) {
      case "attach": {
        const parsed = parseConversationStreamAttach(frame);
        if (!parsed.ok) throw new Error(parsed.error);
        const asked = parsed.message.conversationId;
        if (asked !== undefined && asked !== Number(this.#open.conversation)) throw new Error("Only this conversation streams here.");
        this.#stream.attach(parsed.message);
        await this.#stream.sent();
        return undefined;
      }
      case "detach":
        this.#stream.detach();
        return undefined;
      case "older":
      case "newer":
        return this.#history(command, frame);
      case "prompt":
      case "steer":
      case "follow_up":
        return this.#prompt(command, frame, stopped);
      // Roam keeps no session process to end: stopping a session stops its turn.
      case "stop":
      case "abort":
      case "stop_session":
        this.#send({ type: "stop_requested", source: "user" });
        try {
          await allowed(withTicks(this.#open.feed, "stop"), "stop it").abort(ctx);
          this.#send({ type: "stop_confirmed", source: "user" });
          this.cards?.again();
        } catch (error) {
          this.#send({ type: "stop_failed", source: "user", reason: text(error) });
          throw error;
        }
        return undefined;
      case "get_state":
        this.#send({ type: "state", session: await this.session() });
        return undefined;
      case "get_queue": {
        this.#folders = await chatFolders(ctx, this.#open.id);
        const queue = { version: ++this.#queueVersion, ...this.#projector.queue(this.#view) };
        this.#send({ type: "queue_state", queue });
        return queue;
      }
      case "remove_queued_message":
        return this.#removeQueued(frame, arrivedAt);
      case "get_returned":
        return this.#getReturned();
      case "take_returned":
        return this.#takeReturned(frame);
      case "get_commands":
        return { commands: await slashCommands(ctx, this.#open.id) };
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
        await rename(ctx, this.#open.id, String(frame.name ?? ""));
        this.#send({ type: "state", session: await this.session() });
        return undefined;
      case "set_model":
      case "set_thinking_level":
        await this.#setModel(frame, stopped);
        return undefined;
      case "extension_ui_response":
        try {
          await requireAnswerAllowed(this.#asServer, this.#open.id, frame, ctx, stopped);
          await answerCard(this.#open.id, frame, ctx, passOn);
        } finally {
          this.cards?.again();
        }
        return undefined;
      case "compact": {
        const configure = allowed(withTicks(this.#open.feed, "configure"), "compact it");
        // The whole conversation goes to its model.
        await this.#check(sharingOf(frame.sharing), checkLimit(stopped));
        await configure.compact(
          typeof frame.customInstructions === "string" && frame.customInstructions ? { instructions: frame.customInstructions } : {},
          ctx,
        );
        return undefined;
      }
      default:
        throw new Error("Pi Roam sessions don't support this yet.");
    }
  }

  /** Refuses what the phone hasn't allowed to go to the model that answers here, or to `choice`, the default it is about to get. */
  async #check(sharing: AiSharing, limit: AbortSignal, choice?: ModelChoice): Promise<void> {
    const { session, agent, conversation } = this.#open;
    await requireAllowed(this.#asServer, sharing, { workspace: session, agents: "own" }, (root) => answeringModels(root, { session, agent }, conversation, choice), this.#ctx, limit);
  }

  #restagedAttachments(itemId: number, files: readonly ExtractedFileMention[]): JsonRecord[] {
    return files.map((file) => restageUpload(this.#open.id, file.label, file.subject, file.mimeType, `item:${itemId}:${file.index}`));
  }

  #assertFreshQueueCommand(arrivedAt: number): void {
    if (Date.now() - arrivedAt > this.#queueWaitMs) {
      throw new Error("That queue request timed out before it could run.");
    }
  }

  async #removeQueued(frame: JsonRecord, arrivedAt: number): Promise<JsonRecord> {
    this.#assertFreshQueueCommand(arrivedAt);
    const send = allowed(withTicks(this.#open.feed, "send"), "change the queue");
    const rawId = typeof frame.itemId === "string" || typeof frame.itemId === "number" ? Number(frame.itemId) : Number.NaN;
    if (!Number.isInteger(rawId) || rawId < 1) throw new Error("That message is not in the queue.");
    const outcome = await send.withdraw({ item: rawId }, this.#ctx);
    if (outcome === "gone") throw new Error("That message was already sent.");
    const queue = { version: ++this.#queueVersion, ...this.#projector.queue(this.#view, new Set([rawId])) };
    this.#send({ type: "queue_state", queue });
    return queue;
  }

  async #getReturned(): Promise<JsonRecord> {
    const send = allowed(withTicks(this.#open.feed, "send"), "change the queue");
    const watch = await send.returned.watch(this.#ctx);
    let rows: readonly Returned[];
    try {
      rows = watch.value;
    } finally {
      await watch.stop();
    }
    this.#folders = await chatFolders(this.#ctx, this.#open.id);
    const items = rows.map((row) => {
      const { raw, text: message, files, comments, lossless } = splitFileMentions(row.said, row.mentions, this.#folders);
      if (!lossless) return { id: String(row.item), message: raw, carried: false };
      const attachments = this.#restagedAttachments(row.item, files);
      return {
        id: String(row.item),
        message,
        ...(attachments.length > 0 ? { attachments } : {}),
        ...(comments.length > 0 ? { context: comments } : {}),
        carried: true,
      };
    });
    return { items };
  }

  async #takeReturned(frame: JsonRecord): Promise<JsonRecord> {
    const send = allowed(withTicks(this.#open.feed, "send"), "change the queue");
    const rawId = typeof frame.itemId === "string" || typeof frame.itemId === "number" ? Number(frame.itemId) : Number.NaN;
    if (!Number.isInteger(rawId) || rawId < 1) throw new Error("That message is not in the queue.");
    const taken = await send.take({ item: rawId }, this.#ctx);
    return { taken };
  }

  async #history(type: "older" | "newer", frame: JsonRecord): Promise<undefined> {
    // A page somebody scrolls to has its outputs whole; one of the long pages of a jump is mostly passed by.
    const previewBytes = Number(frame.limit) > READ ? this.#stream.previewBytes : undefined;
    const show = async (entries: View["entries"]) => {
      await Promise.all([this.#settled.learn(entries, this.#ctx), this.#apps.learn(entries)]);
      return entries.map((entry) => this.#projector.entry(entry, previewBytes));
    };
    const { entries, more } = await historyPage(this.#open.feed, frame, { longest: previewBytes === undefined ? READ : PAGE_MAX, show }, this.#ctx);
    await this.#stream.send({ type, conversationId: Number(this.#open.conversation), entries, [type === "older" ? "hasOlder" : "hasNewer"]: more });
    void this.#stream.named(entries);
    return undefined;
  }

  /** Refuses what the phone hasn't allowed to go to the model that answers here, and gives a chat without one the model it starts with. */
  async allow(sharing: AiSharing, stopped?: AbortSignal): Promise<void> {
    const limit = checkLimit(stopped);
    // Roam would keep it unanswered and say why only on its own page. Before pi.agent records a model,
    // resolve the conversation's choice (or nearest default), and tell the phone when it is another than it last heard.
    const { model } = this.#view.docs["pi.agent"] ?? {};
    if (!model) {
      const resolve = async () => {
        const known = await this.#resolvedChoice(this.#models);
        // A message that is checked waits for no other provider once its own is listed; the check reads that one anew.
        if (known && this.#models.some(({ id }) => id === known.id)) return known;
        this.#models = await this.#asServer((root) => modelsIn(root, this.#open.session, "own", this.#modelsWaitMs));
        return this.#resolvedChoice(this.#models);
      };
      const resolved = await inTime(limit, resolve(), this.#ctx);
      if (!resolved) throw new Error("Choose a model first.");
      if (this.#reportedModel !== resolved.id) this.#send({ type: "state", session: await this.session() });
      // Before anything is stored, the model included.
      await this.#check(sharing, limit, resolved.fromAgent ? undefined : resolved.choice);
      if (!resolved.fromAgent) {
        await allowed(withTicks(this.#open.agent, "configure"), "change its model").setModel(
          { conversation: this.#open.conversation, model: resolved.choice as never },
          this.#ctx,
        );
        this.#send({
          type: "state",
          session: {
            ...(await this.session()),
            model: resolved.id,
            ...(resolved.contextWindow === undefined ? {} : { contextWindow: resolved.contextWindow }),
            thinkingLevel: resolved.thinking,
          },
        });
      }
    } else await this.#check(sharing, limit);
  }

  async #prompt(command: string, frame: JsonRecord, stopped?: AbortSignal): Promise<undefined> {
    // First of all: nobody who may not send has the Pi read their text.
    const send = allowed(withTicks(this.#open.feed, "send"), "send to it");
    const message = typeof frame.message === "string" ? frame.message : "";
    const attachments = (frame.attachments as AttachmentRef[] | undefined) ?? [];
    const comments = readPromptContext(frame.context);
    const asked = askedThings(frame.mentions, this.#things?.server());
    if (message.trim() === "" && attachments.length === 0 && comments === undefined && asked.length === 0) throw new Error("The message is empty.");
    const turn = typeof frame.clientTurnId === "string" ? frame.clientTurnId : undefined;
    const sharing = sharingOf(frame.sharing);
    const ack = (stage: string) => {
      if (turn) this.#send({ type: "turn_ack", command, clientTurnId: turn, stage, ...(frame.requestId ? { requestId: frame.requestId } : {}) });
    };
    // Its answer was lost: the chat has it. What it carried may be gone since, and its uploads are.
    if (sentBefore(this.#ctx, this.#open.id, this.#open.conversation, turn)) return void ack("dispatched");
    await this.allow(sharing, stopped);
    // As the person, at this moment. One that is gone refuses the message, which the app then still has.
    const things = this.#things ? await thingMentions(asked, this.#open, this.#things, this.#ctx) : [];
    const parts = await messageParts(this.#ctx, this.#open, { message, things, comments, uploads: mentionsOf(this.#open.id, attachments) }, this.#local);
    const steers = command === "steer" || (command === "prompt" && frame.streamingBehavior === "steer");
    const whenBusy: WhenBusy = steers ? "steer" : "followUp";
    ack("accepted");
    await writtenOnPhone(this.#asServer, this.#open);
    await send.submit({ parts, whenBusy, requestId: turn ?? uuidv7() }, this.#ctx);
    if (turn) markSent(this.#ctx, this.#open.id, this.#open.conversation, turn);
    consumeUploads(attachments);
    ack("dispatched");
    return undefined;
  }

  async #setModel(frame: JsonRecord, stopped?: AbortSignal): Promise<void> {
    const configure = allowed(withTicks(this.#open.agent, "configure"), "change its model");
    const limit = checkLimit(stopped);
    let complete = true;
    const reading = this.#asServer((root) =>
      modelsIn(root, this.#open.session, "own", this.#modelsWaitMs, () => {
        complete = false;
      }),
    );
    this.#models = await (frame.sharing === undefined ? reading : inTime(limit, reading, this.#ctx));
    if (complete) this.#stopModels.abort();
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
    // What waits or runs here goes to the new one too, unasked. A level alone changes nobody who gets it, and the app says nothing with it.
    if (!(chosen.thing === now?.provider && chosen.model === now.model)) {
      const sharing = sharingOf(frame.sharing);
      const choice = { provider: chosen.thing, model: chosen.model };
      await requireAllowed(this.#asServer, sharing, { workspace: this.#open.session, agents: "own" }, () => [choice], this.#ctx, limit);
    }
    await configure.setModel(
      // Without its conversation Roam changes only what new ones start with. The level stays for the next model, also
      // under one that doesn't think.
      { conversation: this.#open.conversation, model: { provider: chosen.thing, model: chosen.model, thinking: level } as never },
      this.#ctx,
    );
    const session = await this.session();
    this.#reportedModel = chosen.id;
    this.#send({ type: "state", session: { ...session, model: chosen.id, contextWindow: chosen.contextWindow, thinkingLevel: level } });
  }
}
