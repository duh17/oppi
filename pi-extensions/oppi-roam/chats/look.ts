// The chats of a person by time and by words, for other plugins (`../contract.ts`): which there are, as Pi Roam's own lists
// give them to that person, and what was said from its files, in the process that reads them.

import { type Context, type Ctx, foldName, PI_WORKSPACE, until, withAbortSignal, Workspace } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import type { Newest } from "../archived/files.ts";
import { askLate, CantRead, ReadFailed } from "../archived/reader.ts";
import { owns } from "../archived/rights.ts";
import type { Found, List, Listed, Result, Search } from "../contract.ts";
import { archivedIn } from "../phone/archive.ts";
import { openPlaces } from "../phone/places.ts";
import { closest, WAYS, waysOf } from "../phone/search.ts";
import { cut } from "../phone/text.ts";
import { markOf } from "./messages.ts";
import { mayRead, ownOf, refusal, type Roots } from "./rights.ts";

const LIMIT = 20;
/** SQLite looks for each word by itself, and in a phrase for each place it stands at. */
const WORDS_MAX = 12;
const TEXT = 400;
/** Chats asked about at once. */
const AT_ONCE = 50;

type Row = { readonly workspace: string; readonly name: string; readonly place: string; readonly at: number; readonly archived: boolean; readonly state: Listed["state"] };

const stateOf = (attention: string | undefined): Listed["state"] => (attention === "working" || attention === "needs-you" || attention === "failed" ? attention : "idle");
const titled = (name: string) => name.trim() || "New session";

/** Every open chat the person has a role in, and the names of the places. */
async function openChats({ root, as }: Roots): Promise<{ rows: Row[]; names: ReadonlyMap<string, string> }> {
  const { rows } = await until(await openPlaces(as, true), () => true, as);
  const names = new Map(rows.flatMap(({ path }) => path.map(({ workspace, name }) => [workspace as string, name] as const)));
  const { info } = await root.get(Workspace, { workspace: PI_WORKSPACE });
  if (info.value.present) names.set(info.value.workspace, "Global");
  return {
    names,
    rows: rows.flatMap(({ workspace, kind, name, path, activity }) => (kind === SessionWorkspace.name ? [{ workspace, name, place: path.at(-2)?.workspace ?? "", at: activity?.touchedAt ?? 0, archived: false, state: stateOf(activity?.attention) }] : [])),
  };
}

/** The archived chats, for an owner of the Pi; none for anybody else. */
async function oldChats(as: Ctx): Promise<Row[]> {
  if (!(await owns(as))) return [];
  const { rows } = (await archivedIn(as, PI_WORKSPACE)).value;
  return rows.flatMap(({ workspace, kind, name, parent, archivedAt }) => (kind === SessionWorkspace.name ? [{ workspace, name, place: parent, at: archivedAt, archived: true, state: "archived" as const }] : []));
}

/** The first `limit` of `rows` that the person may read. An owner of the Pi may read them all, and an archived one is told to nobody else. */
async function readable(rows: readonly Row[], limit: number, roots: Roots): Promise<Row[]> {
  if (await owns(roots.as)) return rows.slice(0, limit);
  const found: Row[] = [];
  for (let from = 0; from < rows.length && found.length < limit; from += AT_ONCE) {
    const some = rows.slice(from, from + AT_ONCE);
    const may = await Promise.all(some.map(({ workspace }) => mayRead(workspace, roots)));
    found.push(...some.filter((_, at) => may[at]));
  }
  return found.slice(0, limit);
}

/** Chats by when they were last active, the newest first. */
export async function list({ place, since, before, archived = false, limit = LIMIT }: List, roots: Roots): Promise<Listed[]> {
  const { as } = roots;
  const { rows, names } = await openChats(roots);
  const is = (at: string) => place === undefined || at === place || foldName(names.get(at) ?? "") === foldName(place);
  const all = (archived ? await oldChats(as) : rows)
    .filter((row) => (since === undefined || row.at >= since) && (before === undefined || row.at < before) && is(row.place))
    .sort((a, b) => b.at - a.at || (a.workspace < b.workspace ? -1 : 1));
  const chats = await readable(all, limit, roots);
  const own = await ownOf(chats.map(({ workspace }) => workspace), as);
  return chats.map(({ workspace, name, place, archived, at, state }) => ({ id: workspace, name: titled(name), place, placeName: names.get(place) ?? "", archived, private: own(workspace), at: at as Listed["at"], state }));
}

/** Those of `chats` that the person may still read, each as it stands now. */
export async function listedNow(chats: readonly Listed[], roots: Roots): Promise<Listed[]> {
  const { as } = roots;
  const { rows, names } = await openChats(roots);
  const asked = new Set<string>(chats.map(({ id }) => id));
  const now = new Map((await readable([...(await oldChats(as)), ...rows].filter(({ workspace }) => asked.has(workspace)), chats.length, roots)).map((row) => [row.workspace, row]));
  const own = await ownOf(chats.map(({ id }) => id), as);
  return chats.flatMap((chat) => {
    const row = now.get(chat.id);
    return row === undefined ? [] : [{ ...chat, place: row.place, placeName: names.get(row.place) ?? "", archived: row.archived, private: own(chat.id) }];
  });
}

/** What was said in `sessions`, the newest first; undefined when that can't be searched, or not in time. */
async function saidIn(ways: readonly (readonly string[])[], sessions: readonly string[], limit: number, ms: number, context: Context): Promise<Newest[] | undefined> {
  const limited = withAbortSignal(AbortSignal.timeout(ms), context);
  try {
    return await askLate("said", { ways, sessions, limit }, limited);
  } catch (error) {
    context.abortSignal?.throwIfAborted();
    if (limited.abortSignal?.aborted || error instanceof CantRead || error instanceof ReadFailed) return undefined;
    throw error;
  }
}

/** Of the chats asked for: by name first, the closest one first, then by what was said, the newest first. */
export async function search({ words, chats, limit = LIMIT }: Search, roots: Roots, saidMs: number): Promise<Result> {
  const ways = waysOf(words);
  if (ways.length === 0) throw refusal("Write a word to look for.");
  if (ways.length > WAYS || ways.flat().flatMap((term) => term.split(" ")).length > WORDS_MAX) throw refusal(`Look for at most ${WORDS_MAX} words at once, and ${WAYS} things with OR between them.`);
  const { as } = roots;
  const { rows, names } = await openChats(roots);
  // What was asked for is a wish: only what the person has now is looked in.
  const asked = new Set(chats);
  const theirs = new Map([...rows, ...(await oldChats(as))].flatMap((row) => (asked.has(row.workspace) ? [[row.workspace, row] as const] : [])));
  const said = await saidIn(ways, [...theirs.keys()], limit, saidMs, as);
  const found = new Map<string, Found>();
  const add = (id: string, { name, place, archived, at }: Row, mate: string | undefined, hit?: Newest) => {
    const text = hit && { message: markOf(hit.entry, hit.at), text: cut(hit.snippet.replace(/\s+/g, " ").trim(), TEXT) };
    // `private` is told as it is once all is read.
    found.set(id, { id, name: mate === undefined ? titled(name) : `${mate} (subagent in ${titled(name)})`, place, placeName: names.get(place) ?? "", archived, private: "unknown", at: (hit?.at ?? at) as Found["at"], ...text });
  };
  for (const session of closest(words, [...theirs.values()])) add(session, theirs.get(session)!, undefined);
  for (const hit of said ?? []) add(hit.mate === undefined ? hit.session : `${hit.session}.${hit.conversation}`, theirs.get(hit.session)!, hit.mate, hit);
  return { found: [...found.values()].slice(0, limit), said: said !== undefined };
}
