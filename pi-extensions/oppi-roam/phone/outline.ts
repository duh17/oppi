// The app's Outline of a chat (`GET …/trace-outline`): Oppi's own rows (`TraceOutlineRows`) of the entries as the chat
// shows them, so a row's id is that of its row in the chat. Roam lists no chat's messages (its search only finds words):
// the chat is read from its start by the person who asks, and later only what came since.

import { type Ctx, withTicks } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse } from "@earendil-works/pi-roam/v1/server";
import { inChat } from "../archived/chat.ts";
import { ask } from "../archived/reader.ts";
import { encodeJson, type Entry, type EntryView, type JsonRecord, TraceOutlineRows } from "../core/oppi.js";
import { shownEntry } from "./entries.ts";
import { isGone } from "./follow.ts";
import { sessionNow } from "./places.ts";
import { saidByPlugin } from "./cards.ts";
import { type PluginMessage, type Plugins, SenderNames } from "./plugin-senders.ts";
import { RoamRenderers } from "./senders.ts";
import { allowed, openSession } from "./session.ts";
import { cut, mended } from "./text.ts";

/** Entries in one read, as many as Roam's own search takes: a chat that goes on meanwhile waits some milliseconds at most. */
const READ = 32;
/** The weight of one read of an archived chat, which comes from another process. */
const READ_BYTES = 4 * 1024 * 1024;
/** How long one request reads. The app gives up after 15 seconds; the next request goes on where this one stopped. */
const READ_MS = 10_000;
/** The rows kept of all chats together, some 60 MB; past it the chats not asked for longest are read again. */
const ROWS_MAX = 50_000;

/** How long plugins may take to say who their messages are from: past it the rows have the stored names. */
const NAMES_MS = 300;
/** The longest summary of a row, as Oppi's own. */
const SUMMARY_MAX = 160;

/** What was read of a chat, up to entry `through`. `signed`: what plugins sent, with the name stored, by the row's id; `words`: how much that is. */
type Outline = { through: number; readonly rows: TraceOutlineRows; readonly signed: Map<string, PluginMessage & { readonly name: string }>; words: number };

/**
 * By conversation, the one asked for last at the end. Who may see it is not kept: Roam is asked at each request, and
 * reads the chat for that person at least once before they get a row. The rows hold nothing that differs by reader: what
 * a plugin's message is shown as from, which may, is asked for each answer (`signedRows`).
 */
const outlines = new Map<string, Outline>();
const renderers = new RoamRenderers();

/** `message` with comments as the chat shows it: without what is before `from`, for the agent alone; no words of its own, then the comments'. */
function ownWords(message: JsonRecord | undefined, comments: readonly { note?: string; quote?: string }[], from = 0): JsonRecord | undefined {
  const [first, ...others] = (message?.content ?? []) as JsonRecord[];
  const text = String(first?.text ?? "").slice(from).trim() || comments.map(({ note, quote }) => note || quote || "").join(" ");
  return message && { ...message, content: [{ type: "text", text }, ...others] };
}

/** Entry `view`, as the chat shows it, in the form Oppi's outline reads; undefined for one the chat doesn't show. */
function shown(view: EntryView): Parameters<TraceOutlineRows["add"]>[0] | undefined {
  const { card, model, context, textOffset } = view as {
    card?: { title: string; body?: string; at: number };
    model?: JsonRecord[];
    context?: { note?: string; quote?: string }[];
    textOffset?: number;
  };
  const message = context ? ownWords(model?.[0], context, textOffset) : model?.[0];
  const of = (type: string) => ({ type, id: String(view.id), timestamp: new Date(Number(card?.at ?? message?.timestamp) || 0).toISOString() });
  if (view.hidden) return undefined;
  if (card) return { ...of("custom_message"), content: [card.title, card.body].filter(Boolean).join(": ") };
  if (view.kind === "pi.compaction") return of("compaction");
  if (!message) return undefined;
  // Pictures alone: Oppi's outline leaves out what has no words.
  const wordless = message.role === "user" && Array.isArray(message.content) && (message.content as JsonRecord[]).every(({ text }) => !text);
  return { ...of("message"), message: wordless ? { role: "user", content: "Attachment" } : message };
}

/** Adds `entries`, oldest first; those another request has read meanwhile are there already. */
function add(outline: Outline, key: string, entries: readonly Entry[]): void {
  for (const entry of entries) {
    if (entry.id <= outline.through) continue;
    outline.through = entry.id;
    try {
      const view = shownEntry(entry, key, renderers);
      const read = shown(view);
      if (read) outline.rows.add(read);
      const { name, source } = (view.origin ?? {}) as { name?: string; source?: string };
      const said = source === undefined ? undefined : saidByPlugin(entry);
      if (said && name !== undefined) {
        outline.signed.set(String(entry.id), { id: entry.id, plugin: said.plugin, words: said.words, name });
        outline.words += said.words.length;
      }
    } catch {
      // One entry of another plugin's that can't be read must not take the outline of the whole chat.
      outline.rows.add({ type: "custom_message", id: String(entry.id), timestamp: "", content: "This entry can't be listed." });
    }
  }
}

/** Forgets the chats not asked for longest until the rest have at most `ROWS_MAX` rows; the last one stays. */
function trim(): void {
  let held = 0;
  for (const [key, { rows, words }] of [...outlines].reverse()) {
    // A row takes about as much as a thousand characters.
    const size = rows.entries.length + Math.ceil(words / 1000) + 1;
    if (held > 0 && held + size > ROWS_MAX) outlines.delete(key);
    else held += size;
  }
}

/** The app's request, answered compressed: the rows of 20,000 entries are 6 MB, and Roam sends JSON as it is. */
export async function outline(request: HttpRequest, ctx: Ctx, plugins: Plugins): Promise<HttpResponse> {
  const id = request.params.session ?? "";
  const answer = { outline: await outlineOf(id, ctx, READ_MS, plugins), session: await sessionNow(ctx, id) };
  const { body, coding } = encodeJson(mended(answer), request.headers.get("accept-encoding") ?? undefined);
  return {
    kind: "bytes",
    mime: "application/json",
    size: body.length,
    read: async (offset, length) => body.subarray(offset, offset + length),
    ...(coding ? { headers: { "Content-Encoding": coding } } : {}),
  };
}

type Next = (after: number) => Promise<{ entries: readonly Entry[]; more: boolean }>;

/** The outline of chat `id`, a session's or a subagent's, as the app reads it. */
export async function outlineOf(id: string, ctx: Ctx, readMs = READ_MS, plugins?: Plugins): Promise<JsonRecord> {
  const open = await openSession(ctx, id).catch((error: unknown) => {
    if (!isGone(error)) throw error;
    return undefined;
  });
  if (open === undefined)
    return inChat(ctx, id, ({ session, conversation }) =>
      read(`${session}.${conversation}`, async (after) => (await ask("next", { session, conversation, after, limit: READ, bytes: READ_BYTES }, ctx)) as Awaited<ReturnType<Next>>, readMs, new SenderNames(session, plugins, ctx, NAMES_MS)),
    );
  const { session, conversation, feed } = open;
  const held = allowed(withTicks(feed, "read"), "read it");
  return read(`${session}.${conversation}`, async (after) => {
    const page = await held.entries({ minEntry: (after + 1) as never, order: "ascending", limit: READ }, ctx);
    return { entries: page.items as Entry[], more: page.more };
  }, readMs, new SenderNames(session, plugins, ctx, NAMES_MS));
}

/** The rows of `outline`, a plugin's message with the sender's name before it, as this reader's chat has it, and whose plugin's it is where the name doesn't say. */
async function signedRows({ rows, signed }: Outline, names: SenderNames): Promise<readonly JsonRecord[]> {
  if (signed.size === 0) return rows.entries;
  await names.learn([...signed.values()]);
  return rows.entries.map((row) => {
    const sent = signed.get(String(row.id));
    if (sent === undefined) return row;
    const [name, source] = [names.given(sent.id)?.name ?? sent.name, names.sourceOf(sent.plugin)];
    const summary = `${name === source ? name : `${name}, ${source}`}: ${row.summary}`;
    return { ...row, summary: summary.length > SUMMARY_MAX ? `${cut(summary, SUMMARY_MAX - 1)}…` : summary };
  });
}

/** Conversation `key`'s outline, with what `next` gives after what was read before. */
async function read(key: string, next: Next, readMs: number, names: SenderNames): Promise<JsonRecord> {
  const kept = outlines.get(key) ?? { through: 0, rows: new TraceOutlineRows({ mobileRenderers: renderers }), signed: new Map(), words: 0 };
  outlines.delete(key);
  outlines.set(key, kept);
  const until = Date.now() + readMs;
  try {
    for (let more = true; more; ) {
      if (Date.now() > until) throw new Error("This chat is very long and still being read. Open the outline again in a moment.");
      const page = await next(kept.through);
      add(kept, key, page.entries);
      more = page.more;
    }
  } finally {
    trim();
  }
  const entries = await signedRows(kept, names);
  return { traceVersion: String(kept.through), entries, itemCount: entries.length, sourceCount: 1, jsonlBytes: 0 };
}
