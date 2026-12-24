// `GET /sessions/search`: the chats whose name or whose words match, as the person whose phone asks. Names come from the
// places they have a role in, words from Pi Roam's own search, which decides what they may read and wakes no session.

import { awaitWithContext, type Context, type Ctx, isChordError, PI_WORKSPACE, QUERY_MAX, reportError, sleep, until, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { type SearchHit, SessionSearch } from "@earendil-works/pi-roam/v1/search";
import { ConversationChoice, SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import type { JsonRecord } from "../core/oppi.js";
import { withoutData } from "./cards.ts";
import { isGone, refused } from "./follow.ts";
import { openPlaces, sessionReader } from "./places.ts";
import { edgesOf } from "./text.ts";

/** The most messages Pi Roam's search gives at once: many can be of one chat. */
const MESSAGES = 100;
const CHATS = 20;
/** How long what was said is searched: the app gives a request up after 15 seconds, and then has no names either. */
const LONGEST_MS = 10_000;
const UNSEARCHED = "Pi Roam can't search what was said right now, only names. Try again later.";

/** A chat found, by its id; `snippet`: what was said in it. */
type Found = { readonly chat: string; readonly snippet?: string };
/** Whether a chat is gone, archived or no more the person's since it was found: only it is left out. */
const lost = (error: unknown) => isGone(error) || refused(error) || isChordError(error, "gone");

export async function searchSessions(query: URLSearchParams, ctx: Ctx, longest = LONGEST_MS): Promise<JsonRecord> {
  const asked = (query.get("q") ?? "").trim();
  const limit = Math.min(Math.max(Math.trunc(Number(query.get("limit"))) || CHATS, 1), MESSAGES);
  // App builds from before `capabilities.places` know Global as `global`.
  const within = query.get("workspaceId") || undefined;
  const place = within === "global" ? PI_WORKSPACE : within;
  const [named, said] = await Promise.all([
    byName(asked, place, ctx),
    byWords(asked, place, longest, ctx).catch((error: unknown) => {
      ctx.abortSignal?.throwIfAborted();
      // Never its message, which may have what the person asked for.
      reportError("oppi.mobile: searching what was said", new Error(isChordError(error) ? error.code : "search failed"), ctx);
      return undefined;
    }),
  ]);
  if (said === undefined && named.length === 0) throw new Error(UNSEARCHED);
  // A name's place in the list stays when its chat was also said something in.
  const chats = new Map<string, string | undefined>(named.map((chat) => [chat, undefined]));
  for (const { chat, snippet } of said ?? []) if (chats.get(chat) === undefined) chats.set(chat, snippet);
  // The app shows no error of a search, so the first name found says it.
  if (said === undefined) chats.set(named[0]!, UNSEARCHED);
  const read = await sessionReader(ctx);
  const results = await Promise.all(
    [...chats].slice(0, limit).map(async ([chat, snippet], rank) => {
      try {
        const session = await read(chat);
        return [{ sessionId: chat, workspaceId: session.workspaceId, title: session.name, ...(snippet ? { snippet } : {}), rank, session }];
      } catch (error) {
        if (lost(error)) return [];
        throw error;
      }
    }),
  );
  return { query: asked, totalResults: results.flat().length, results: results.flat() };
}

/** Letters and digits alone: a phone types other quotes and dashes than a name was given. */
const WORD = /[\p{L}\p{N}]+/gu;
const folded = (text: string) => text.normalize("NFKD").replace(/\p{M}/gu, "").toLowerCase();
const wordsOf = (text: string): readonly string[] => folded(text).match(WORD) ?? [];

/** The most things to search for at once with `OR`: each is a search of its own. */
const WAYS = 4;
/**
 * What `asked` looks for, as an Oppi server reads it: one of the ways between `OR`, all terms of it, a term being a word or
 * a phrase in quotes. Each term once: SQLite takes minutes over a word said fifty times, and all of Pi Roam waits for it.
 */
function waysOf(asked: string): readonly (readonly string[])[] {
  const ways: string[][] = [[]];
  for (const [term, , phrase] of asked.matchAll(/(["“”])([^"“”]*)(?:["“”]|$)|[^\s"“”]+/gu)) {
    if (term === "OR") ways.push([]);
    // As written: Pi Roam folds letters its own way.
    else ways.at(-1)!.push((phrase ?? term).match(/[\p{L}\p{N}\p{M}]+/gu)?.join(" ") ?? "");
  }
  return ways.map((terms) => [...new Map(terms.map((term) => [folded(term), term])).values()].filter(Boolean)).filter((terms) => terms.length > 0);
}
/** The terms as Pi Roam's search takes them, as many as fit. It splits at spaces alone, so a phrase is one with dashes. */
function queryOf(terms: readonly string[]): string {
  let query = "";
  for (const term of terms) {
    const next = `${query && " "}${term.replaceAll(" ", "-")}`;
    if (query.length + next.length > QUERY_MAX) break;
    query += next;
  }
  return query;
}

/** The sessions whose name has every word of `asked`: that very name first, then the closest, then the one used last. */
async function byName(asked: string, place: string | undefined, ctx: Ctx): Promise<string[]> {
  if (asked === "") return [];
  const phrase = wordsOf(asked).join(" ");
  const ways = waysOf(asked);
  const how = (name: string) => {
    const plain = wordsOf(name).join(" ");
    const fits = phrase
      ? [name.trim() === asked, plain === phrase, plain.startsWith(phrase), plain.includes(phrase), ways.some((terms) => terms.every((term) => plain.includes(wordsOf(term).join(" "))))]
      : [name.trim() === asked, folded(name).includes(folded(asked))];
    return fits.indexOf(true);
  };
  const { rows } = await until(await openPlaces(ctx, true), () => true, ctx);
  return rows
    .filter(({ kind, path }) => kind === SessionWorkspace.name && (place === undefined || path.at(-2)?.workspace === place))
    .map(({ workspace, name, activity }) => ({ workspace, at: activity?.touchedAt ?? 0, how: how(name) }))
    .filter(({ how }) => how >= 0)
    .sort((a, b) => a.how - b.how || b.at - a.at)
    .map(({ workspace }) => workspace);
}

/** Long enough to hear that a phone hung up while SQLite kept all of Pi Roam waiting. */
const HEAR_MS = 20;
let turn: Promise<unknown> = Promise.resolve();
/** Runs one search of Pi Roam's at a time: a phone asks anew at each letter, and what it gave up meanwhile never starts. */
function inTurn<T>(search: () => Promise<T>, context: Context): Promise<T> {
  const mine = turn.then(() => sleep(HEAR_MS, context)).then(search);
  turn = mine.catch(() => {});
  return awaitWithContext(mine, context);
}

/** The chats something like `asked` was said in, in the order of Pi Roam's search, each once. */
async function byWords(asked: string, place: string | undefined, longest: number, ctx: Ctx): Promise<Found[]> {
  const queries = waysOf(asked).slice(0, WAYS).flatMap((terms) => queryOf(terms) || []);
  if (queries.length === 0) return [];
  // A Pi without the plugin that searches never answers.
  const limited = withAbortSignal(AbortSignal.timeout(longest), ctx);
  const search = await awaitWithContext(ctx.get(SessionSearch, {}), limited);
  const shown = excerptOf(queries.flatMap((query) => query.split(" ")).map(wordsOf));
  const chats = new Map<string, SearchHit>();
  for (const query of queries)
    for (const hit of await inTurn(() => search.search({ query, limit: MESSAGES }, limited), limited)) {
      const chat = `${hit.session}.${hit.conversation}`;
      if (!chats.has(chat) && (place === undefined || hit.place.path.at(-1)?.workspace === place)) chats.set(chat, hit);
    }
  const found = await Promise.all(
    [...chats].map(async ([chat, { session, conversation, snippet }]): Promise<Found[]> => {
      try {
        // Only a subagent's conversation has a name.
        const { name, archived } = await ctx.get(ConversationChoice, { session, conversation });
        return [name.value === null ? { chat: session, snippet: shown(snippet) } : { chat, snippet: `${archived.value ? "Archived · " : ""}${shown(snippet)}` }];
      } catch (error) {
        if (lost(error)) return [];
        throw error;
      }
    }),
  );
  return found.flat();
}

/** A row of the app has two lines for a snippet. */
const SNIPPET = 140;
const BEFORE = 30;
/** The app takes `<b>` and `</b>` for marks and undoes no escape: a message's own keep their look, but for an unseen character. */
const unmarked = (text: string) => text.replace(/<(?=\/?b>)/g, "<\u200b");
/** Cuts a text to one short line around the first of `terms` in it, each found one marked as an Oppi server marks it. */
function excerptOf(terms: readonly (readonly string[])[]): (text: string) => string {
  return (text) => {
    const line = withoutData(text).replace(/\s+/g, " ").trim();
    // Cut and marked at whole characters alone: Swift finds no mark's end that something joins on to.
    const edges = edgesOf(line);
    const down = (at: number) => edges.findLast((edge) => edge <= at) ?? 0;
    const up = (at: number) => edges.find((edge) => edge >= at) ?? line.length;
    const words = [...line.matchAll(/[\p{L}\p{N}\p{M}]+/gu)].map(({ 0: word, index }) => ({ word: folded(word), index: down(index), end: up(index + word.length) }));
    /** Where each term found starts and ends: the longest at a word, none inside another. */
    const found: { readonly index: number; readonly end: number }[] = [];
    for (let at = 0; at < words.length; ) {
      const length = Math.max(0, ...terms.filter((term) => term.every((word, next) => words[at + next]?.word === word)).map((term) => term.length));
      if (length > 0) found.push({ index: words[at]!.index, end: words[at + length - 1]!.end });
      at += length || 1;
    }
    const first = found[0]?.index ?? 0;
    const from = first <= BEFORE ? 0 : up(first - BEFORE + line.slice(first - BEFORE, first).indexOf(" ") + 1);
    const to = down(from + SNIPPET);
    let shown = from > 0 ? "…" : "";
    let done = from;
    for (const { index, end } of found) {
      // Two words can share a character.
      const [start, stop] = [Math.max(index, done), Math.min(end, to)];
      if (start >= stop) continue;
      shown += `${unmarked(line.slice(done, start))}<b>${unmarked(line.slice(start, stop))}</b>`;
      done = stop;
    }
    return `${shown}${unmarked(line.slice(done, to))}${to < line.length ? "…" : ""}`;
  };
}
