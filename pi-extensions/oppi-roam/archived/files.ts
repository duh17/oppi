// Pi Roam's own files, read for archived chats, and for other plugins (`../chats/`) open ones too: its index of what was
// said, its main store, and a session's file, which stays where it is when the session is archived. This is the one place
// that knows their shapes. They are Pi Roam's own, as 1.10 to 1.12 have them, and no contract, so each is checked before it
// is read. Nothing here asks whether somebody may: `rights.ts` does.
// It runs in a process of its own (`child.ts`): a common word takes SQLite seconds, a long chat's file is hundreds of MB.

import { existsSync, statSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { pathToFileURL } from "node:url";
import { GAP_BETWEEN, joined, joinedSql, partsOf, split, WORD_BETWEEN } from "./split.ts";

/** A file isn't there, is being closed, or has another shape than the one known here. */
export class Unreadable extends Error {}
/** Why a file can't be read while Pi Roam closes it, as it does with a chat just archived: a moment later it can be. */
export const CLOSING = "being closed";
/**
 * SQLite's codes for that: busy, while the last of its log goes into the file, and can't open, when its `-shm` went after
 * we looked. Its `-shm` goes first and its `-wal` after, so one without the other is that moment too.
 */
const CLOSING_CODES = [5, 14];

/** The tables and columns read, by file. */
const SHAPES = {
  index: { messages: ["rowid", "session", "conversation", "entry", "messageAt", "text"], message_search: ["text"] },
  main: { "pi.sessions.store:pi.sessions.agents": ["agentThing", "session", "main", "lastMessageAt"], "pi.sessions.store:pi.sessions.settings": ["agentThing", "conversation", "name"], "pi.sessions.store:pi.sessions.conversations": ["agentThing", "conversation", "lastActivityAt"] },
  places: { "pi.things.store:pi.things.workspaces": ["workspace", "kind", "private", "showsThings"], "pi.things.store:pi.things.places": ["thing", "workspace", "kind"], "pi.things.store:pi.things.switches": ["workspace", "itemKey", "shown"] },
  chat: { "pi.harness.durable:entries": ["id", "conversation_id", "record"], "pi.harness.durable:conversations": ["id", "record"] },
} as const;
/** The index's own versions known here: the text it takes in changes with it. 1 has it as it was said, 2 split (`split.ts`). */
const INDEX_VERSIONS: readonly unknown[] = [1, 2];
const versionOf = (db: DatabaseSync): unknown => db.prepare("PRAGMA user_version").get()?.user_version;
/** Whether the index has its text split. */
const isSplit = (db: DatabaseSync): boolean => versionOf(db) === 2;

/**
 * Reads `file` and makes nothing beside it: one that Pi Roam has open is read through that, a closed one as one that
 * doesn't change. A connection lasts one read, so a file that comes back to use is never held. It waits for no lock:
 * after the wait the file can be a closed one, beside which SQLite would then make a `-wal`. `reader.ts` asks again.
 */
function reading<T>(file: string, shape: keyof typeof SHAPES, work: (db: DatabaseSync) => T): T {
  if (!existsSync(file)) throw new Unreadable("missing");
  const open = existsSync(`${file}-shm`);
  if (!open && (statSync(`${file}-wal`, { throwIfNoEntry: false })?.size ?? 0) > 0) throw new Unreadable(CLOSING);
  let db: DatabaseSync | undefined;
  try {
    db = new DatabaseSync(`${pathToFileURL(file).href}?mode=ro&${open ? "readonly_shm=1" : "immutable=1"}`, { readOnly: true });
    for (const [table, columns] of Object.entries(SHAPES[shape])) {
      const has = new Set((db.prepare("SELECT name FROM pragma_table_info(?)").all(table) as { name: string }[]).map(({ name }) => name));
      if ((columns as readonly string[]).some((column) => column !== "rowid" && !has.has(column))) throw new Unreadable("another shape");
    }
    if (shape === "index" && !INDEX_VERSIONS.includes(versionOf(db))) throw new Unreadable("another shape");
    return work(db);
  } catch (error) {
    if (error instanceof Unreadable) throw error;
    const { code, errcode = 0 } = error as { code?: string; errcode?: number };
    throw new Unreadable(open && CLOSING_CODES.includes(errcode & 0xff) ? CLOSING : (code ?? "unreadable"));
  } finally {
    db?.close();
  }
}

/** The longest text SQLite cuts an excerpt from. */
const SHORT = 8_000;
/** `text` without its accents, which SQLite doesn't tell apart; as long as it was, but for rare letters. */
const plain = (text: string) => text.normalize("NFD").replace(/\p{M}/gu, "").normalize("NFC");
/** Cuts a long text around the first of `terms` in it, as the index has both: a gap only where the term has one. */
function placeOf(terms: readonly string[]): (text: string) => string {
  const pattern = (term: string) => partsOf(plain(term)).map((words) => words.join(WORD_BETWEEN)).join(GAP_BETWEEN);
  const first = new RegExp(`(?<![\\p{L}\\p{N}\\ue000])(?:${terms.map(pattern).join("|")})(?![\\p{L}\\p{N}\\ue000])`, "iu");
  return (text) => {
    const at = plain(text).search(first);
    const said = joined(text);
    const from = Math.max(0, joined(text.slice(0, Math.max(0, at))).length - 100);
    return `${from > 0 ? "…" : ""}${said.slice(from, from + 400).toWellFormed()}…`;
  };
}

/** Any of `ways`, all terms of it, as SQLite's search takes them. */
const matchOf = (ways: readonly (readonly string[])[]) => ways.map((terms) => `(${terms.map((term) => `"${term.replaceAll('"', " ")}"`).join(" AND ")})`).join(" OR ");
/** What is looked for in the index `db`, its terms as that has its text. */
function lookedFor(asked: readonly (readonly string[])[], db: DatabaseSync) {
  const ways = isSplit(db) ? asked.map((terms) => terms.map(split)) : asked;
  return { ways, match: matchOf(ways) };
}
const EXCERPT = "snippet(message_search, 0, '', '', '…', 24)";
/** The words around the match in each of messages `ids` of the index. */
function excerptsOf(db: DatabaseSync, match: string, ways: readonly (readonly string[])[], ids: readonly number[]): ReadonlyMap<number, string | undefined> {
  // SQLite's own excerpt takes the square of how often a word is in the text: 40 seconds for one long message.
  // The cast: a number comes as a decimal, and SQLite before 3.55, which Pi Roam's Node has, then takes any row.
  const words = db.prepare(`SELECT rowid AS id, substr(${isSplit(db) ? joinedSql(EXCERPT) : EXCERPT}, 1, 400) AS snippet FROM message_search WHERE message_search MATCH ? AND rowid = CAST(? AS INTEGER)`);
  const texts = db.prepare("SELECT CASE WHEN length(text) > ? THEN text END AS long FROM messages WHERE rowid = ?");
  const place = placeOf(ways.flat());
  return new Map(
    ids.map((id) => {
      const { long } = texts.get(SHORT, id) as { long: string | null };
      return [id, long === null ? (words.get(match, id) as { snippet: string } | undefined)?.snippet : place(long)];
    }),
  );
}

/** Something found: the best message of one conversation. */
export type Said = { readonly session: string; readonly conversation: string; readonly main: boolean; readonly snippet: string };
/** The newest message of one conversation that has the words, and which that is. `mate`: the subagent's name, undefined for the main one. */
export type Newest = { readonly session: string; readonly conversation: string; readonly entry: number; readonly at: number; readonly mate?: string; readonly snippet: string };
/** What is set on a chat itself: Private, nothing, or something else that closes it to agents. */
export type Own = { readonly session: string; readonly private: "yes" | "no" | "unknown" };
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
    search({ ways: asked, sessions, limit, ms }: { ways: readonly (readonly string[])[]; sessions: readonly string[]; limit: number; ms: number }): { said: Said[]; more: boolean } {
      const until = performance.now() + ms;
      const found = reading(join(dataDir, "server", "search.sqlite"), "index", (db) => {
        const { ways, match } = lookedFor(asked, db);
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
        const snippets = excerptsOf(db, match, ways, best.map(({ id }) => id));
        return { more, said: best.map(({ id, session, conversation }) => ({ session, conversation, snippet: snippets.get(id) ?? "" })) };
      });
      const mains = reading(main, "main", (db) => new Map((db.prepare('SELECT session, main FROM "pi.sessions.store:pi.sessions.agents" WHERE session IN (SELECT value FROM json_each(?))').all(JSON.stringify(found.said.map(({ session }) => session))) as { session: string; main: string }[]).map((row) => [row.session, row.main])));
      return { more: found.more, said: found.said.map((each) => ({ ...each, main: mains.get(each.session) === each.conversation })) };
    },
    /**
     * The conversations of `sessions`, open ones too, where `ways` was said, each by its newest message that has it, the
     * newest first. What it answers goes by these sessions' messages alone: no score, which counts all there are, and no
     * end but `limit`, after they were chosen.
     */
    said({ ways: asked, sessions, limit }: { ways: readonly (readonly string[])[]; sessions: readonly string[]; limit: number }): Newest[] {
      const found = reading(join(dataDir, "server", "search.sqlite"), "index", (db) => {
        const { ways, match } = lookedFor(asked, db);
        // One moment for both reads: a message that goes in between can leave its row's number to one of another chat.
        db.exec("BEGIN");
        const hits = db
          .prepare(
            `SELECT m.rowid AS id, m.session AS session, m.conversation AS conversation, m.entry AS entry, max(m.messageAt) AS at
             FROM message_search JOIN messages m ON m.rowid = message_search.rowid
             WHERE message_search MATCH ? AND m.session IN (SELECT value FROM json_each(?))
             GROUP BY m.session, m.conversation ORDER BY at DESC, m.session, m.conversation LIMIT ?`,
          )
          .all(match, JSON.stringify(sessions), limit) as { id: number; session: string; conversation: string; entry: number; at: number }[];
        const snippets = excerptsOf(db, match, ways, hits.map(({ id }) => id));
        return hits.map(({ id, ...hit }) => ({ ...hit, snippet: snippets.get(id) ?? "" }));
      });
      if (found.length === 0) return [];
      const [mains, names] = reading(main, "main", (db) => {
        const those = JSON.stringify(found.map(({ session }) => session));
        const agents = db.prepare('SELECT session, main FROM "pi.sessions.store:pi.sessions.agents" WHERE session IN (SELECT value FROM json_each(?))').all(those) as { session: string; main: string }[];
        const mates = db
          .prepare('SELECT a.session AS session, s.conversation AS conversation, s.name AS name FROM "pi.sessions.store:pi.sessions.agents" a JOIN "pi.sessions.store:pi.sessions.settings" s ON s.agentThing = a.agentThing WHERE a.session IN (SELECT value FROM json_each(?))')
          .all(those) as { session: string; conversation: string; name: string }[];
        return [new Map(agents.map((each) => [each.session, each.main])), new Map(mates.map(({ session, conversation, name }) => [`${session}.${conversation}`, name]))] as const;
      });
      return found.map((each) => (mains.get(each.session) === each.conversation ? each : { ...each, mate: names.get(`${each.session}.${each.conversation}`) || "subagent" }));
    },
    /**
     * What is set on chats `sessions` themselves, which Pi Roam tells nobody of an archived one: Private, or something else
     * that closes them to agents, as a `network` (Agent to agent) of their own, or things from above not shown.
     */
    own({ sessions, network }: { sessions: readonly string[]; network: string }): Own[] {
      return reading(main, "places", (db) =>
        (
          db
            .prepare(
              `SELECT w.workspace AS session, w.private AS private, w.showsThings = 1
               AND NOT EXISTS (SELECT 1 FROM "pi.things.store:pi.things.places" p WHERE p.workspace = w.workspace AND p.kind = ?)
               AND NOT EXISTS (SELECT 1 FROM "pi.things.store:pi.things.switches" s JOIN "pi.things.store:pi.things.places" p ON s.itemKey = 'thing/' || p.thing WHERE s.workspace = w.workspace AND s.shown = 0 AND p.kind = ?) AS plain
               FROM "pi.things.store:pi.things.workspaces" w WHERE w.workspace IN (SELECT value FROM json_each(?))`,
            )
            .all(network, network, JSON.stringify(sessions)) as { session: string; private: number; plain: number }[]
        ).map(({ session, private: closed, plain }) => ({ session, private: closed ? "yes" : plain ? "no" : "unknown" })),
      );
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
