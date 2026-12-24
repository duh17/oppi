// Pi Roam's own files, read for archived chats: its index of what was said, its main store, and a session's file, which
// stays where it is when the session is archived. This is the one place that knows their shapes. They are Pi Roam 1.11's
// own and no contract, so each is checked before it is read. Nothing here asks whether somebody may: `rights.ts` does.
// It runs in a process of its own (`child.ts`): a common word takes SQLite seconds, a long chat's file is hundreds of MB.

import { existsSync, statSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { pathToFileURL } from "node:url";

/** A file isn't there, is being closed, or has another shape than the one known here. */
export class Unreadable extends Error {}

/** The tables and columns read, by file. */
const SHAPES = {
  index: { messages: ["rowid", "session", "conversation", "messageAt", "text"], message_search: ["text"] },
  main: { "pi.sessions.store:pi.sessions.agents": ["agentThing", "session", "main", "lastMessageAt"], "pi.sessions.store:pi.sessions.settings": ["agentThing", "conversation", "name"], "pi.sessions.store:pi.sessions.conversations": ["agentThing", "conversation", "lastActivityAt"] },
  chat: { "pi.harness.durable:entries": ["id", "conversation_id", "record"], "pi.harness.durable:conversations": ["id", "record"] },
} as const;
/** The index's own version: the text it takes in changes with it. */
const INDEX_VERSION = 1;

/**
 * Reads `file` and makes nothing beside it: one that Pi Roam has open is read through that, a closed one as one that
 * doesn't change. A connection lasts one read, so a file that comes back to use is never held.
 */
function reading<T>(file: string, shape: keyof typeof SHAPES, work: (db: DatabaseSync) => T): T {
  if (!existsSync(file)) throw new Unreadable("missing");
  const open = existsSync(`${file}-shm`);
  if (!open && (statSync(`${file}-wal`, { throwIfNoEntry: false })?.size ?? 0) > 0) throw new Unreadable("not closed");
  let db: DatabaseSync | undefined;
  try {
    db = new DatabaseSync(`${pathToFileURL(file).href}?mode=ro&${open ? "readonly_shm=1" : "immutable=1"}`, { readOnly: true, timeout: 2_000 });
    for (const [table, columns] of Object.entries(SHAPES[shape])) {
      const has = new Set((db.prepare("SELECT name FROM pragma_table_info(?)").all(table) as { name: string }[]).map(({ name }) => name));
      if ((columns as readonly string[]).some((column) => column !== "rowid" && !has.has(column))) throw new Unreadable("another shape");
    }
    if (shape === "index" && db.prepare("PRAGMA user_version").get()?.user_version !== INDEX_VERSION) throw new Unreadable("another shape");
    return work(db);
  } catch (error) {
    throw error instanceof Unreadable ? error : new Unreadable((error as { code?: string }).code ?? "unreadable");
  } finally {
    db?.close();
  }
}

/** The longest text SQLite cuts an excerpt from. */
const SHORT = 8_000;
/** `text` without its accents, which SQLite doesn't tell apart; as long as it was, but for rare letters. */
const plain = (text: string) => text.normalize("NFD").replace(/\p{M}/gu, "").normalize("NFC");
/** Cuts a long text around the first of `terms` in it. */
function placeOf(terms: readonly string[]): (text: string) => string {
  const first = new RegExp(`(?<![\\p{L}\\p{N}])(?:${terms.map((term) => (plain(term).match(/[\p{L}\p{N}]+/gu) ?? []).join("[^\\p{L}\\p{N}]{1,20}")).join("|")})(?![\\p{L}\\p{N}])`, "iu");
  return (text) => {
    const from = Math.max(0, plain(text).search(first) - 100);
    return `${from > 0 ? "…" : ""}${text.slice(from, from + 400).toWellFormed()}…`;
  };
}

/** Something found: the best message of one conversation. */
export type Said = { readonly session: string; readonly conversation: string; readonly main: boolean; readonly snippet: string };
/** One of a session's subagents. */
export type Mate = { readonly conversation: string; readonly name: string; readonly at: number };
export type Crew = { readonly main: string; readonly at: number; readonly mates: readonly Mate[] };
/** An entry as Durable keeps it, but for its pictures' bytes. */
export type Stored = { readonly id: number; readonly kind: string; readonly [field: string]: unknown };
export type Part = { readonly entries: readonly Stored[]; readonly more: boolean };

type Parts = { readonly type: string; readonly [field: string]: unknown }[];
type Message = { readonly content: string | Parts; readonly [field: string]: unknown };

/** What can be asked, by name. */
export const reads = (dataDir: string) => {
  const main = join(dataDir, "server", "store.sqlite");
  const chatFile = (session: string) => {
    // Only ever an id Pi Roam has just answered for; a path is never made of anything else.
    if (!/^[\da-f-]{36}$/.test(session)) throw new Unreadable("missing");
    return join(dataDir, "workers", session, "store.sqlite");
  };
  return {
    /**
     * The conversations of `sessions` where `ways` (any of them, all its terms) was said, the best first. It looks from the
     * newest message back for `ms` at most: SQLite takes ten seconds over all that have a very common word. `more`: it
     * hadn't seen all by then.
     */
    search({ ways, sessions, limit, ms }: { ways: readonly (readonly string[])[]; sessions: readonly string[]; limit: number; ms: number }): { said: Said[]; more: boolean } {
      const until = performance.now() + ms;
      const match = ways.map((terms) => `(${terms.map((term) => `"${term.replaceAll('"', " ")}"`).join(" AND ")})`).join(" OR ");
      const found = reading(join(dataDir, "server", "search.sqlite"), "index", (db) => {
        const hits = db
          .prepare(
            `SELECT m.rowid AS id, m.session AS session, m.conversation AS conversation, rank AS score
             FROM message_search JOIN messages m ON m.rowid = message_search.rowid
             WHERE message_search MATCH ? AND m.session IN (SELECT value FROM json_each(?)) ORDER BY message_search.rowid DESC`,
          )
          .iterate(match, JSON.stringify(sessions)) as Iterable<{ id: number; session: string; conversation: string; score: number }>;
        const bests = new Map<string, { id: number; session: string; conversation: string; score: number }>();
        let more = false;
        for (const hit of hits) {
          const key = `${hit.session}.${hit.conversation}`;
          if (hit.score < (bests.get(key)?.score ?? Number.POSITIVE_INFINITY)) bests.set(key, hit);
          more = performance.now() > until;
          if (more) break;
        }
        const best = [...bests.values()].sort((a, b) => a.score - b.score).slice(0, limit);
        // SQLite's own excerpt takes the square of how often a word is in the text: 40 seconds for one long message.
        // The cast: a number comes as a decimal, and SQLite before 3.55, which Pi Roam's Node has, then takes any row.
        const words = db.prepare("SELECT rowid AS id, substr(snippet(message_search, 0, '', '', '…', 24), 1, 400) AS snippet FROM message_search WHERE message_search MATCH ? AND rowid = CAST(? AS INTEGER)");
        const texts = db.prepare("SELECT CASE WHEN length(text) > ? THEN text END AS long FROM messages WHERE rowid = ?");
        const place = placeOf(ways.flat());
        const snippets = new Map(
          best.map(({ id }) => {
            const { long } = texts.get(SHORT, id) as { long: string | null };
            return [id, long === null ? (words.get(match, id) as { snippet: string } | undefined)?.snippet : place(long)];
          }),
        );
        return { more, said: best.map(({ id, session, conversation }) => ({ session, conversation, snippet: snippets.get(id) ?? "" })) };
      });
      const mains = reading(main, "main", (db) => new Map((db.prepare('SELECT session, main FROM "pi.sessions.store:pi.sessions.agents" WHERE session IN (SELECT value FROM json_each(?))').all(JSON.stringify(found.said.map(({ session }) => session))) as { session: string; main: string }[]).map((row) => [row.session, row.main])));
      return { more: found.more, said: found.said.map((each) => ({ ...each, main: mains.get(each.session) === each.conversation })) };
    },
    /** A session's main conversation and its subagents, those used last first; undefined for no session. */
    crew({ session }: { session: string }): Crew | undefined {
      return reading(main, "main", (db) => {
        const agent = db.prepare('SELECT agentThing, main, lastMessageAt AS at FROM "pi.sessions.store:pi.sessions.agents" WHERE session = ?').get(session) as { agentThing: string; main: string; at: number } | undefined;
        if (agent === undefined) return undefined;
        const mates = db
          .prepare(
            `SELECT s.conversation AS conversation, s.name AS name, coalesce(c.lastActivityAt, 0) AS at
             FROM "pi.sessions.store:pi.sessions.settings" s LEFT JOIN "pi.sessions.store:pi.sessions.conversations" c ON c.agentThing = s.agentThing AND c.conversation = s.conversation
             WHERE s.agentThing = ? AND s.name <> '' AND s.conversation <> ? ORDER BY at DESC`,
          )
          .all(agent.agentThing, agent.main) as Mate[];
        return { main: agent.main, at: agent.at, mates };
      });
    },
    /**
     * Entries of a conversation before entry `before`, the oldest first: at most `limit`, and no more than `bytes` of
     * them but for the first. A fork goes on into the conversation it was made from. Pictures come as where they are.
     */
    page({ session, conversation, before, limit, bytes }: { session: string; conversation: string; before: number; limit: number; bytes: number }): Part {
      return reading(chatFile(session), "chat", (db) => {
        const rows = db.prepare('SELECT record FROM "pi.harness.durable:entries" WHERE conversation_id = ? AND id < ? ORDER BY id DESC');
        const entries: Stored[] = [];
        let size = 0;
        for (const at of lineOf(db, Number(conversation), before))
          for (const { record } of rows.iterate(at.id, at.before) as Iterable<{ record: string }>) {
            const entry = shown(JSON.parse(record) as Stored);
            size += JSON.stringify(entry).length;
            if (entries.length === limit || (size > bytes && entries.length > 0)) return { entries: entries.reverse(), more: true };
            entries.push(entry);
          }
        return { entries: entries.reverse(), more: false };
      });
    },
    /** Entries of a conversation after entry `after`, the oldest first, as `page` gives them. */
    next({ session, conversation, after, limit, bytes }: { session: string; conversation: string; after: number; limit: number; bytes: number }): Part {
      return reading(chatFile(session), "chat", (db) => {
        const rows = db.prepare('SELECT record FROM "pi.harness.durable:entries" WHERE conversation_id = ? AND id > ? AND id < ? ORDER BY id');
        const entries: Stored[] = [];
        let size = 0;
        for (const at of [...lineOf(db, Number(conversation), Number.MAX_SAFE_INTEGER)].reverse())
          for (const { record } of rows.iterate(at.id, after, at.before) as Iterable<{ record: string }>) {
            const entry = shown(JSON.parse(record) as Stored);
            size += JSON.stringify(entry).length;
            if (entries.length === limit || (size > bytes && entries.length > 0)) return { entries, more: true };
            entries.push(entry);
          }
        return { entries, more: false };
      });
    },
    /** The picture at a place in an entry of a conversation, undefined when there is none. */
    picture({ session, conversation, entry, message, part }: { session: string; conversation: string; entry: number; message: number; part: number }): { mimeType: string; bytes: Uint8Array } | undefined {
      return reading(chatFile(session), "chat", (db) => {
        const row = db.prepare('SELECT record FROM "pi.harness.durable:entries" WHERE conversation_id = ? AND id = ?');
        for (const { id, before } of lineOf(db, Number(conversation), entry + 1)) {
          const found = before > entry ? (row.get(id, entry) as { record: string } | undefined) : undefined;
          if (found === undefined) continue;
          const content = (JSON.parse(found.record) as { model?: readonly Message[] }).model?.[message]?.content;
          const image = typeof content === "string" ? undefined : content?.[part];
          return image?.type === "image" && typeof image.data === "string" ? { mimeType: String(image.mimeType), bytes: new Uint8Array(Buffer.from(image.data, "base64")) } : undefined;
        }
        return undefined;
      });
    },
    /** The message with the result of tool call `call` in a conversation, undefined when there is none. */
    output({ session, conversation, call }: { session: string; conversation: string; call: string }): Message | undefined {
      return reading(chatFile(session), "chat", (db) => {
        // Looked for as text first: a long chat's entries take seconds to parse.
        const rows = db.prepare('SELECT record FROM "pi.harness.durable:entries" WHERE conversation_id = ? AND id < ? AND instr(record, ?) > 0 ORDER BY id DESC');
        for (const at of lineOf(db, Number(conversation), Number.MAX_SAFE_INTEGER))
          for (const { record } of rows.iterate(at.id, at.before, JSON.stringify(call)) as Iterable<{ record: string }>) {
            const found = (JSON.parse(record) as { model?: readonly Message[] }).model?.find(({ role, toolCallId }) => role === "toolResult" && toolCallId === call);
            if (found) return found;
          }
        return undefined;
      });
    },
  };
};
export type Reads = ReturnType<typeof reads>;

/** Conversation `id` and those it was forked from, each with the entry its part ends before. */
function* lineOf(db: DatabaseSync, id: number, before: number): Generator<{ id: number; before: number }> {
  const conversation = db.prepare('SELECT record FROM "pi.harness.durable:conversations" WHERE id = ?');
  for (let at: { id: number; before: number } | undefined = { id, before }; at; ) {
    const found = conversation.get(at.id) as { record: string } | undefined;
    if (found === undefined) throw new Unreadable("missing");
    yield at;
    const from = (JSON.parse(found.record) as { parent?: { conversationId: number; at: number } }).parent;
    // A parent is always older, so this ends whatever the file holds.
    at = from && from.conversationId < at.id ? { id: from.conversationId, before: Math.min(at.before, from.at + 1) } : undefined;
  }
}

/** `entry` as Pi Roam gives it to a page: pictures as references, and no edits of the agent's context. */
function shown({ edits: _edits, ...entry }: Stored): Stored {
  const model = entry.model as readonly Message[] | undefined;
  if (!model?.some(({ content }) => typeof content !== "string" && content?.some(({ type }) => type === "image"))) return entry as Stored;
  return {
    ...entry,
    model: model.map((message, at) =>
      typeof message.content === "string"
        ? message
        : { ...message, content: message.content.map((part, index) => (part.type === "image" ? { type: "image", mimeType: part.mimeType, ref: { kind: "entry", entry: entry.id, message: at, part: index } } : part)) },
    ),
  } as Stored;
}
