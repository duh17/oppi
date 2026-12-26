// An archived chat on the phone, to read: its row, and its socket with the same frames as any chat's. It is made from the
// file Pi Roam left where it was; the chat itself stays archived, and nothing written here reaches it.

import type { Ctx } from "@earendil-works/pi-roam/v1";
import { type Entry, type JsonRecord, parseConversationStreamAttach, parseConversationStreamOlder } from "../core/oppi.js";
import { ChatStream, type Frame, Projector } from "../phone/chat.ts";
import { Gone, isGone } from "../phone/follow.ts";
import { madeAt } from "../phone/places.ts";
import { ChatApps } from "../mcp-apps/server.ts";
import { type Plugins, SenderNames } from "../phone/plugin-senders.ts";
import { FIRST, type OwnAgents, taskIn } from "../phone/senders.ts";
import { type ChatTarget, parseChatId } from "../phone/session.ts";
import type { Crew, Part } from "./files.ts";
import { ask, CANT_READ, CantRead } from "./reader.ts";
import { archivedAt, guarded } from "./rights.ts";

export const ARCHIVED = "Archived. Restore it on its project's page to go on.";
/** Entries of one page, and their weight but for a single one that weighs more: the app closes a frame over 16 MiB. */
const PAGE = 100;
const PAGE_BYTES = 4 * 1024 * 1024;
const TOTALS = { tokens: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 }, cost: 0 };

/** The conversation chat `target` is, and what it is called; throws `Gone` for one that is none of this session's. */
function conversationOf(target: ChatTarget, crew: Crew | undefined, session: string): { conversation: string; name: string; at: number } {
  if (crew === undefined) throw new Gone();
  if (target.kind === "session") return { conversation: crew.main, name: session, at: crew.at };
  const mate = crew.mates.find(({ conversation }) => conversation === target.conversation);
  if (mate === undefined) throw new Gone();
  return mate;
}

/** The conversations of chat `target`'s session. A session by itself is known by name when they can't be read. */
async function crewOf(ctx: Ctx, target: ChatTarget): Promise<Crew | undefined> {
  try {
    return await ask("crew", { session: target.session }, ctx);
  } catch (error) {
    if (error instanceof CantRead && target.kind === "session") return { main: "1", at: 0, mates: [] };
    throw error;
  }
}

/** What stands in an archived chat that can't be read: a card that says so. */
const UNREAD: Part = {
  entries: [{ id: 1, kind: "oppi.mobile.unread", data: { card: { kind: "custom", title: "Archived", body: CANT_READ, at: 0 } } }],
  more: false,
};

/** Archived chat `id` as the app lists it, or one of its session's subagents. `titleOf`: a place's name. */
export function archivedRow(ctx: Ctx, id: string, titleOf: (place: string) => string): Promise<JsonRecord> {
  const target = parseChatId(id);
  return guarded(ctx, target.session, async ({ parent, name: session }) => {
    const { name, at } = conversationOf(target, await crewOf(ctx, target), session);
    return {
      id,
      workspaceId: parent,
      workspaceName: titleOf(parent),
      ...(target.kind === "subagent" ? { parentSessionId: target.session, unlisted: true } : {}),
      name: `${name.trim() || "New session"} · Archived`,
      // Not "stopped": of such a chat the app opens no socket, and it would offer to resume it.
      status: "ready",
      mark: null,
      pendingAskCount: 0,
      createdAt: madeAt(target.session),
      lastActivity: at || madeAt(target.session),
      messageCount: 1,
      ...TOTALS,
      runtime: "oppi",
      engine: "durable",
    };
  });
}

/** The subagents of archived session `session`, those used last first, and what tells when they can't be read any more. */
export async function archivedCrew(ctx: Ctx, session: string): Promise<{ mates: Crew["mates"]; follow(lost: () => void): Promise<() => void> }> {
  const { follow } = await archivedAt(ctx, session);
  const crew = await guarded(ctx, session, () => ask("crew", { session }, ctx));
  if (crew === undefined) throw new Gone();
  return { mates: crew.mates, follow };
}

/** Reads something of archived chat `id`, or of one of its session's subagents, by `read`, which gets its conversation. */
export function inChat<T>(ctx: Ctx, id: string, read: (at: { session: string; conversation: string; parent: string }) => Promise<T>): Promise<T> {
  const target = parseChatId(id);
  return guarded(ctx, target.session, async ({ parent, name }) => {
    const { conversation } = conversationOf(target, await ask("crew", { session: target.session }, ctx), name);
    return read({ session: target.session, conversation, parent });
  });
}

/** The words for something done to chat `id` when it is an archived one the person may read; undefined for any other. */
export async function refusal(ctx: Ctx, id: string): Promise<string | undefined> {
  try {
    await archivedAt(ctx, parseChatId(id).session);
    return ARCHIVED;
  } catch (error) {
    if (isGone(error)) return undefined;
    throw error;
  }
}

/** An archived chat's socket: what a chat's does that only reads. */
export class ArchivedChat {
  readonly #session: string;
  readonly #conversation: string;
  readonly #row: () => Promise<JsonRecord>;
  readonly #send: (frame: JsonRecord | Frame) => void;
  readonly #ctx: Ctx;
  readonly #projector: Projector;
  readonly #apps: ChatApps;
  readonly #stream: ChatStream;
  #stop: () => void = () => {};

  private constructor(id: string, session: string, conversation: string, part: Part, own: OwnAgents, apps: ChatApps, row: () => Promise<JsonRecord>, send: (frame: JsonRecord | Frame) => void, ctx: Ctx, plugins: Plugins | undefined) {
    this.#session = session;
    this.#conversation = conversation;
    this.#row = row;
    this.#send = send;
    this.#ctx = ctx;
    const entries = part.entries as readonly Entry[];
    this.#projector = new Projector(id, (thing) => thing, undefined, undefined, undefined, own, new SenderNames(session, plugins, ctx), plugins?.things, apps);
    this.#apps = apps;
    this.#stream = new ChatStream(Number(conversation), { entries, ...(part.more && entries[0] ? { before: entries[0].id } : {}), docs: {} }, this.#projector, send);
  }

  /** Opens archived chat `id`. `lost` is called when it is restored, deleted or no more the person's to read. */
  static async open(ctx: Ctx, id: string, row: () => Promise<JsonRecord>, send: (frame: JsonRecord | Frame) => void, lost: () => void, plugins?: Plugins): Promise<ArchivedChat> {
    const target = parseChatId(id);
    const { follow } = await archivedAt(ctx, target.session);
    const { conversation, part, own } = await guarded(ctx, target.session, async ({ name }) => {
      const { conversation } = conversationOf(target, await crewOf(ctx, target), name);
      const part = await ask("page", { session: target.session, conversation, before: Number.MAX_SAFE_INTEGER, limit: PAGE, bytes: PAGE_BYTES }, ctx).catch((error: unknown) => {
        if (error instanceof CantRead) return UNREAD;
        throw error;
      });
      // Of a fork only a short one's start is read: a later one's task reads as a message.
      const first = target.kind === "subagent" && part !== UNREAD ? await ask("next", { session: target.session, conversation, after: 0, limit: FIRST, bytes: PAGE_BYTES }, ctx) : undefined;
      return { conversation, part, own: { main: name, task: first && taskIn(first.entries as readonly Entry[]) } };
    });
    const apps = new ChatApps(target.session, plugins?.apps, ctx);
    await apps.learn(part.entries as readonly Entry[]);
    const chat = new ArchivedChat(id, target.session, conversation, part, own, apps, row, send, ctx, plugins);
    chat.#stop = await follow(lost);
    return chat;
  }

  session(): Promise<JsonRecord> {
    return this.#row();
  }

  async close(): Promise<void> {
    this.#stream.detach();
    this.#stop();
  }

  async command(frame: JsonRecord): Promise<void> {
    const command = String(frame.type);
    const requestId = typeof frame.requestId === "string" ? frame.requestId : undefined;
    const quiet = (command === "attach" || command === "detach" || command === "older") && requestId === undefined;
    const answer = (result: JsonRecord) => {
      if (!quiet) this.#send({ type: "command_result", command, ...(requestId ? { requestId } : {}), ...result });
    };
    try {
      const data = await this.#run(command, frame);
      answer({ success: true, ...(data === undefined ? {} : { data }) });
    } catch (error) {
      answer({ success: false, error: error instanceof Error ? error.message : String(error) });
    }
  }

  async #run(command: string, frame: JsonRecord): Promise<JsonRecord | undefined> {
    switch (command) {
      case "attach": {
        const parsed = parseConversationStreamAttach(frame);
        if (!parsed.ok) throw new Error(parsed.error);
        const asked = parsed.message.conversationId;
        if (asked !== undefined && asked !== Number(this.#conversation)) throw new Error("Only this conversation streams here.");
        this.#stream.attach(parsed.message);
        return undefined;
      }
      case "detach":
        this.#stream.detach();
        return undefined;
      case "older": {
        const parsed = parseConversationStreamOlder(frame);
        if (!parsed.ok) throw new Error(parsed.error);
        const { beforeEntryId, limit = PAGE } = parsed.message;
        const { entries, more } = await guarded(this.#ctx, this.#session, () =>
          ask("page", { session: this.#session, conversation: this.#conversation, before: beforeEntryId, limit: Math.min(limit, PAGE), bytes: PAGE_BYTES }, this.#ctx),
        );
        await this.#apps.learn(entries as readonly Entry[]);
        const shown = (entries as readonly Entry[]).map((entry) => this.#projector.entry(entry));
        this.#send({ type: "older", conversationId: Number(this.#conversation), entries: shown, hasOlder: more });
        void this.#stream.named(shown);
        return undefined;
      }
      case "get_state":
        this.#send({ type: "state", session: await this.session() });
        return undefined;
      case "get_queue":
        this.#send({ type: "queue_state", queue: { version: 1, steering: [], followUp: [] } });
        return undefined;
      case "get_commands":
        return { commands: [] };
      case "get_session_stats":
        return { ...TOTALS, modelBreakdown: [] };
      default:
        throw new Error(ARCHIVED);
    }
  }
}
