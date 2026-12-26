// Roam's tree of places (Global, projects, other plugins' workspace kinds) as the app shows it, and one place's page.

import {
  attention,
  type ChildRow,
  type Ctx,
  compareNames,
  type NativeWatchable,
  PI_WORKSPACE,
  RolePlaces,
  SelectionList,
  type SelectionRow,
  type Static,
  ThingsList,
  until,
  Workspace,
  type WorkspaceId,
} from "@earendil-works/pi-roam/v1";
import { ThisDevice } from "@earendil-works/pi-roam/v1/environments";
import { ReadAt, type RunState, SessionDefaultsKind, type SessionSummary, SessionWorkspace, type SubagentRow } from "@earendil-works/pi-roam/v1/sessions";
import { errorLine, type JsonRecord, redactLogString } from "../core/oppi.js";
import { archivedRow } from "../archived/chat.ts";
import { orArchived } from "../archived/rights.ts";
import type { ChosenIcons } from "../icons/chosen.ts";
import type { Icon } from "../icons/contract.ts";
import { SURE_SYMBOLS } from "../icons/symbols.ts";
import { lastAgent } from "./agents.ts";
import { archivedIn, openFoot } from "./archive.ts";
import { askedIn, openInbox, sessionsAsking, waitingNow } from "../inbox/requests.ts";
import { BrowseFailure, resolveProjectRoot } from "./browse.ts";
import { lastTotals } from "./context.ts";
import { followed, Gone, isGone, keep, orRefused, type Page, picked, refused } from "./follow.ts";
import { type Item, itemOf, type Roam } from "./items.ts";
import { oppiMobile } from "../plugin.ts";
import { agentOf, allowed, parseChatId, sessionAt, subagentName } from "./session.ts";
import { lastTouched } from "./touched.ts";
import { byOrder, type Checked, viewsFor, type ViewsNow } from "./views.ts";

/** The sessions a person sees at a place and below it, and right in it: the 50 most recently used of each. */
export const Sessions = oppiMobile.selection("sessions", {
  kinds: [SessionWorkspace],
  depth: "everything",
  sort: [{ by: "touchedAt", dir: "desc" }],
});
export const SessionsHere = oppiMobile.selection("sessions-here", {
  kinds: [SessionWorkspace],
  depth: "here",
  sort: [{ by: "touchedAt", dir: "desc" }],
});
/** Those that work now, at a place and below it. */
export const SessionsWorking = oppiMobile.selection("sessions-working", {
  kinds: [SessionWorkspace],
  depth: "everything",
  where: attention("working"),
  sort: [{ by: "touchedAt", dir: "desc" }],
});

/** `here`: whether the person is let in, not only on their way to a place inside. */
export type Place = { readonly id: string; readonly parent?: string; readonly title: string; readonly path: readonly string[]; here: boolean };
type Row = { readonly workspace: string; readonly kind: string; readonly path: readonly { readonly workspace: string; readonly name: string }[] };

/** Every place among `rows`, all the workspaces a person has a role in, by id and in display order: Global, then by name. */
export function placesOf(rows: readonly Row[]): ReadonlyMap<string, Place> {
  const places = new Map<string, Place>();
  const [global] = rows[0]?.path ?? [];
  if (global) places.set(global.workspace, { id: global.workspace, title: "Global", path: [], here: false });
  for (const { workspace, kind, path } of rows) {
    // What is right in Global stands beside it, as in Roam's own list.
    const above = path.slice(1, kind === SessionWorkspace.name ? -1 : undefined);
    above.forEach((at, depth) => {
      if (places.has(at.workspace)) return;
      const parent = above[depth - 1]?.workspace;
      const titles = above.slice(0, depth).map(({ name }) => name);
      places.set(at.workspace, { id: at.workspace, ...(parent ? { parent } : {}), title: at.name, path: titles, here: false });
    });
    const place = places.get(workspace);
    if (place) place.here = true;
  }
  const order = [...places.values()].sort((a, b) =>
    a.id === global?.workspace ? -1 : b.id === global?.workspace ? 1 : compareNames(named(a), named(b)),
  );
  return new Map(order.map((place) => [place.id, place]));
}
/**
 * What an app says it draws to be told of projects' icons (`draws` of a page, or `?draws=` of `/workspaces`). One from
 * before that draws an icon in a page's row as an agent's, in the folder's place: it gets a symbol's name as the place's
 * `symbol`, which it has always drawn.
 */
export const DRAWS_ICONS = "icon";
/** The icon somebody chose for `place`; none of one a person only passes through. */
const iconOf = ({ id, here }: Place, icons: ChosenIcons): Icon | undefined => (here ? icons.of.get(id) : undefined);
/** `icon` for an app that draws icons, else a symbol's name: never both. */
const asIcon = (icon: Icon | undefined, drawn: boolean): JsonRecord => (icon && drawn ? { icon } : icon?.kind === "symbol" ? { symbol: icon.name } : {});
const named = ({ id, title }: Place) => ({ workspace: id as WorkspaceId, name: title });

/**
 * Every workspace a person has a role in, sessions too: a guest of one session has no other row on its way. `activity`:
 * with when each was used last, which changes at every turn.
 */
export async function openPlaces(ctx: Ctx, activity = false) {
  try {
    return (await ctx.get(RolePlaces, { under: PI_WORKSPACE, kind: "", containers: false, makes: "", activity })).list;
  } catch (error) {
    // Someone with no role anywhere any more.
    throw refused(error) ? new Gone("You have no place in this Pi.") : error;
  }
}

const selected = (ctx: Ctx, selection: { readonly name: string }, place: string) =>
  ctx.get(SelectionList, { screen: oppiMobile.id("app"), selection: selection.name, workspace: place as WorkspaceId });
export const openSessions = async (ctx: Ctx, selection: { readonly name: string } = Sessions, place: string = PI_WORKSPACE) =>
  (await selected(ctx, selection, place)).list;

export async function placesNow(ctx: Ctx): Promise<ReadonlyMap<string, Place>> {
  return placesOf((await until(await openPlaces(ctx), () => true, ctx)).rows);
}

/** Sessions as the app lists them; `place`: only those right in it. */
export async function sessionsNow(ctx: Ctx, place?: string): Promise<JsonRecord[]> {
  const [places, needing, list] = await Promise.all([placesNow(ctx), needingNow(ctx), place ? openSessions(ctx, SessionsHere, place) : openSessions(ctx)]);
  const rows = await explained((await until(list, () => true, ctx)).rows, ctx);
  return rows.map((row) => sessionView(row, places, needing, ctx));
}

const needingNow = async (ctx: Ctx) => sessionsAsking(await openInbox(ctx), ctx);

/** Session `id` (or subagent `<session>.<conversation>`) as the app lists it. */
export const sessionNow = async (ctx: Ctx, id: string): Promise<JsonRecord> => (await sessionReader(ctx))(id);

/** Reads sessions one by one as `sessionNow` does, and what they share only once. It wakes no session's worker. */
export async function sessionReader(ctx: Ctx): Promise<(id: string) => Promise<JsonRecord>> {
  const [places, waiting, newest] = await Promise.all([
    placesNow(ctx),
    openInbox(ctx).then((inbox) => waitingNow(inbox, ctx)),
    rowsNow(ctx),
  ]);
  const needing = new Set(waiting.flatMap((view) => askedIn(view) ?? []));
  const crews = new Map<string, ReturnType<typeof readCrew>>();
  /** A session can have hundreds of subagents: their list is read once for all that are asked for. */
  const crewOf = (session: string) => {
    const crew = crews.get(session) ?? readCrew(session, ctx);
    crews.set(session, crew);
    return crew;
  };
  const lists = new Map<string, ReturnType<typeof rowsNow>>();
  const rowsIn = (place: string) => {
    const rows = lists.get(place) ?? rowsNow(ctx, SessionsHere, place);
    lists.set(place, rows);
    return rows;
  };
  return (id) =>
    readSession(id, { places, waiting, needing, newest, rowsIn, crewOf }, ctx).catch((error: unknown) =>
      orArchived(error, () => archivedRow(ctx, id, (place) => places.get(place)?.title ?? "")),
    );
}

/** A list's sessions; undefined for a place the person may not list, as Global is to someone let in to some places alone. */
const rowsNow = async (...list: Parameters<typeof openSessions>): Promise<readonly SelectionRow[] | undefined> => {
  try {
    return (await until(await openSessions(...list), () => true, list[0])).rows;
  } catch (error) {
    if (refused(error)) return undefined;
    throw error;
  }
};

/** Session `id`'s place, agent and subagents. */
async function readCrew(id: string, ctx: Ctx) {
  const [held, open] = await Promise.all([sessionAt(ctx, id), agentOf(ctx, id)]);
  const lists = await Promise.all([until(open.agent.subagents, () => true, ctx), until(open.agent.archivedSubagents, () => true, ctx)]);
  return { parent: (held.info.value.parent ?? "") as string, open, subagents: new Map(lists.flatMap(({ rows }) => rows).map((row) => [row.conversation, row])) };
}

type Shared = {
  readonly places: ReadonlyMap<string, Place>;
  readonly waiting: Awaited<ReturnType<typeof waitingNow>>;
  readonly needing: ReadonlySet<string>;
  /** Undefined for someone without a list of all: then `rowsIn` the session's own place has it. */
  readonly newest: Awaited<ReturnType<typeof rowsNow>>;
  rowsIn(place: string): ReturnType<typeof rowsNow>;
  crewOf(session: string): ReturnType<typeof readCrew>;
};
async function readSession(id: string, { places, waiting, needing, newest, rowsIn, crewOf }: Shared, ctx: Ctx): Promise<JsonRecord> {
  const target = parseChatId(id);
  if (target.kind === "subagent") {
    const { parent, open, subagents } = await crewOf(target.session);
    const name = await subagentName(open, target.conversation, ctx);
    const row = subagents.get(target.conversation);
    const asking = waiting.some(
      (view) => view.conversation?.session === target.session && view.conversation?.key === target.conversation,
    );
    return {
      id: target.id,
      workspaceId: parent,
      workspaceName: places.get(parent)?.title ?? "",
      parentSessionId: target.session,
      // Its session shows it (`oppi.subagents`), as in Pi Roam: no row in the app's lists. The app goes by a `mark` beside
      // `parentSessionId`; build 67 only by this.
      unlisted: true,
      name,
      ...subagentState(row, asking),
      createdAt: madeAt(target.session),
      lastActivity: row && row.lastActivityAt > 0 ? row.lastActivityAt : madeAt(target.session),
      messageCount: row && row.lastActivityAt > 0 ? 1 : 0,
      ...lastTotals(ctx, target.id),
      ...lastTouched(ctx, target.id),
      runtime: "oppi",
      engine: "durable",
    };
  }
  const held = await sessionAt(ctx, target.session);
  const { workspace, name, parent } = held.info.value;
  const activity = await until(allowed(held.activity, "read it"), () => true, ctx);
  // Only a list has what the person has read.
  const rows = newest ?? (parent ? await rowsIn(parent) : undefined);
  const marks = rows?.find(({ row }) => row === workspace)?.marks;
  const [row] = await explained([{ ...activity, marks, row: workspace, name, parent: parent as WorkspaceId }], ctx);
  return sessionView(row!, places, needing, ctx);
}

/** What a subagent's record says of its run. `asking`: something in the Inbox comes from it. */
export function subagentState(row: SubagentRow | undefined, asking: boolean): JsonRecord {
  const run = row?.run;
  const reason = run?.kind === "failed" ? failureLine(run) : undefined;
  return {
    status: run?.kind === "busy" ? "busy" : "ready",
    mark: asking ? "needs_you" : run?.kind === "failed" ? "failed" : run?.kind === "busy" ? "working" : null,
    ...(reason && !asking ? { reason } : {}),
    pendingAskCount: asking ? 1 : 0,
  };
}

/** When a session or place was made: its id is a UUIDv7, which starts with the time. */
export function madeAt(id: string): number {
  return Number.parseInt(id.replaceAll("-", "").slice(0, 12), 16);
}

type SessionRow = Pick<SelectionRow, "row" | "name" | "parent" | "touchedAt" | "attention" | "summary"> & {
  /** Undefined when they aren't known: a session past the newest, read by itself. */
  readonly marks: SelectionRow["marks"] | undefined;
  /** Why its last run failed, in its error's words (`explained`). */
  readonly failure?: string;
};
/** Durable's codes for a run that ended without an answer (`RunFailureReason`), but the ones a person caused. */
const FAILURES: Readonly<Record<string, string>> = {
  model_error: "The model's answer failed",
  no_model: "Its model isn't available",
  interrupted: "Pi Roam stopped while it was answering",
  restart_limit: "It was cut off too many times",
  turn_limit: "It reached its limit of steps",
  nothing_to_answer: "There was nothing to answer",
  faulted: "Something went wrong in Pi Roam",
  orphaned: "Pi Roam could no longer run it",
};
/** A failed run's code in plain words; undefined for one not known here. */
export const failureWords = (reason: string): string | undefined => (Object.hasOwn(FAILURES, reason) ? FAILURES[reason] : undefined);
/** The reasons whose text says more than ours: a provider's error, a fault's. */
const TELLING: ReadonlySet<string> = new Set(["model_error", "faulted"]);
/** Why a run failed, in one line: its error's first, as an Oppi server shows it, without what looks like a secret. */
export const failureLine = ({ reason, detail }: Extract<RunState, { readonly kind: "failed" }>): string | undefined =>
  (TELLING.has(reason) ? errorLine(detail, redactLogString) : undefined) ?? failureWords(reason);
/** Why session `id`'s last run failed; undefined when none did, or it is gone. It starts no session's process. */
export async function errorOf(id: string, ctx: Ctx): Promise<string | undefined> {
  try {
    const { agent, main } = await agentOf(ctx, id);
    const run = (await until(agent.conversations, () => true, ctx)).rows.find(({ conversation }) => conversation === main)?.run;
    return run?.kind === "failed" ? failureLine(run) : undefined;
  } catch (error) {
    if (refused(error) || isGone(error)) return undefined;
    throw error;
  }
}
/** `rows` with why each failed one did: a list itself has only the reason's code. */
export const explained = <T extends SessionRow>(rows: readonly T[], ctx: Ctx): Promise<T[]> =>
  Promise.all(
    rows.map(async (row) => {
      const failure = row.attention === "failed" ? await errorOf(row.row, ctx) : undefined;
      return failure ? { ...row, failure } : row;
    }),
  );
/** Why a session's last run failed, as far as its row says. */
export const whyFailed = (summary: unknown): string | undefined => failureWords(((summary ?? {}) as Partial<SessionSummary>).reason ?? "");

/**
 * A session's one mark: Roam's (`plugins/sessions/status.ts`), after what waits for the person in the Inbox. Null says
 * none. Left out, it is not known whether the newest answer was read, and the app goes by what it knows itself.
 */
export function markOf({ row, attention, summary, marks, failure }: SessionRow, needing: ReadonlySet<string>): JsonRecord {
  const { answeredAt } = (summary ?? {}) as Partial<SessionSummary>;
  const reason = failure ?? whyFailed(summary);
  if (needing.has(row)) return { mark: "needs_you" };
  if (attention === "failed") return { mark: "failed", ...(reason ? { reason } : {}) };
  if (attention === "working") return { mark: "working" };
  if (marks === undefined) return {};
  const read = marks[ReadAt.name];
  return typeof read === "number" && answeredAt !== undefined && read < answeredAt ? { mark: "unread" } : { mark: null };
}

/** `needing`: the sessions something in the Inbox comes from (`sessionsAsking`). */
export function sessionView(row: SessionRow, places: ReadonlyMap<string, Place>, needing: ReadonlySet<string>, ctx: Ctx): JsonRecord {
  const summary = row.summary as SessionSummary | null;
  return {
    id: row.row,
    workspaceId: row.parent,
    workspaceName: places.get(row.parent)?.title ?? "",
    name: row.name,
    status: summary?.run === "busy" ? "busy" : row.attention === "failed" ? "error" : "ready",
    ...markOf(row, needing),
    // By this app builds from before `mark` show "Question" in their lists.
    pendingAskCount: needing.has(row.row) ? 1 : 0,
    createdAt: madeAt(row.row),
    lastActivity: row.touchedAt,
    ...(summary?.answeredAt ? { lastAgentReplyAt: summary.answeredAt } : {}),
    messageCount: summary?.answeredAt ? 1 : 0,
    ...lastTotals(ctx, row.row),
    ...lastTouched(ctx, row.row),
    ...lastAgent(ctx, row.row),
    runtime: "oppi",
    engine: "durable",
  };
}

/** What each place was last shown to each person as, and since when. */
const shown = new Map<string, { readonly as: string; readonly at: number }>();
/**
 * When `row` came to be shown so, by its `key`. The app keeps the row it has unless another is newer, and Roam keeps no time
 * of a rename: so it is when this run first saw it so. After a restart every row is newer, as nobody saw what changed.
 */
function shownSince(key: string, row: JsonRecord): number {
  const as = JSON.stringify(row);
  const before = shown.get(key);
  if (before?.as === as) return before.at;
  const at = Math.max(Date.now(), (before?.at ?? 0) + 1);
  shown.set(key, { as, at });
  return at;
}

/** How many folders a request reads again: a read takes about a millisecond, and a Pi may have hundreds of projects. */
const READ_AGAIN = 5;
/** Each place's folder as each person last read it, the one read longest ago first. */
const folders = new Map<string, string | undefined>();

/** The folder new sessions of place `id` work in when that is on this computer, `~` for `home`, as a project made on the phone has it. */
async function folderOf(ctx: Ctx, id: string, device: string | undefined, home: string): Promise<string | undefined> {
  const root = await resolveProjectRoot(ctx, id as WorkspaceId).catch((error) => (error instanceof BrowseFailure || refused(error) ? undefined : Promise.reject(error)));
  if (root === undefined || root.machine !== device) return undefined;
  const { folder } = root;
  return folder === home || folder.startsWith(`${home}/`) ? `~${folder.slice(home.length)}` : folder;
}

/** The app's workspaces: every place is one, under its own name. `home`: this computer's home folder. `icons`: for an app that draws them. */
export async function workspacesNow(ctx: Ctx, home: string, icons?: ChosenIcons): Promise<JsonRecord> {
  const [places, sessions, devices] = await Promise.all([placesNow(ctx), sessionsNow(ctx), ctx.get(ThingsList, { workspace: PI_WORKSPACE, kind: ThisDevice.name, from: "" })]);
  const device = (await until(devices.list, () => true, ctx)).rows.at(-1)?.thing;
  const { person } = ctx.principal as { readonly person?: string };
  const keyOf = (id: string) => `${person} ${id}`;
  const theirs = new Map([...places.values()].flatMap(({ id, here }) => (here ? [[keyOf(id), id] as const] : [])));
  const again = new Set([...folders.keys()].filter((key) => theirs.has(key)).slice(0, READ_AGAIN));
  await Promise.all(
    [...theirs].map(async ([key, id]) => {
      if (folders.has(key) && !again.has(key)) return;
      const folder = await folderOf(ctx, id, device, home);
      folders.delete(key);
      folders.set(key, folder);
    }),
  );
  const workspaces = [...places.values()].map((place) => {
    const { id, title, here } = place;
    const hostMount = here ? folders.get(keyOf(id)) : undefined;
    const row = { id, name: title, ...(hostMount ? { hostMount } : {}), ...(icons ? asIcon(iconOf(place, icons), true) : {}), createdAt: madeAt(id) };
    return { ...row, updatedAt: shownSince(`${keyOf(id)}${icons ? " icon" : ""}`, row) };
  });
  return {
    serverNow: Date.now(),
    workspaces,
    summaries: [...places.keys()].map((id) => {
      const here = sessions.filter(({ workspaceId }) => workspaceId === id);
      return {
        workspaceId: id,
        activeCount: here.length,
        stoppedCount: 0,
        hasAttention: false,
        hasErrorRoot: false,
        ...(here[0] ? { latestActivity: here[0].lastActivity } : {}),
      };
    }),
  };
}

/**
 * The places right inside place `id`, followed, each `+<id>` when it is Private and `-<id>` when it isn't, from what Roam
 * says of each to who is let in there; none of one they only pass through. Sessions are among a place's children too, and
 * change with every turn: only another such list is told.
 */
async function privatesIn(ctx: Ctx, id: string): Promise<NativeWatchable<string> | undefined> {
  const at = await orRefused(() => ctx.get(Workspace, { workspace: id as WorkspaceId }));
  const ids = (rows: readonly Static<typeof ChildRow>[]) => rows.flatMap(({ workspace, leaf, presence }) => (!leaf && presence.kind === "present" ? [`${presence.access.private ? "+" : "-"}${workspace}`] : []));
  return at && picked(at.children, ({ rows }) => ids(rows).join());
}
/** Global, and the places with places inside: whose children tell which places are Private. */
const holders = (live: ReadonlyMap<string, Place>): string[] => {
  const [global] = live.keys();
  return [...new Set([...live.values()].flatMap(({ id, parent }) => (id === global ? [id] : parent ? [parent] : [])))];
};

/** Entry `oppi.places`: every place a person sees, then the archived ones, the newest first. */
export const treePage = ({ icons }: Pick<Roam, "icons">, draws: readonly unknown[]): Page => async (ctx, tell) => {
  const drawn = draws.includes(DRAWS_ICONS);
  // First, for its refusal: someone without any role is refused the others too.
  const places = await openPlaces(ctx);
  const asked = new Set(holders(placesOf((await until(places, () => true, ctx)).rows)));
  const [archive, inbox, held] = await Promise.all([archivedIn(ctx, PI_WORKSPACE), openInbox(ctx), Promise.all([...asked].map((id) => privatesIn(ctx, id)))]);
  const privates = held.filter((each) => each !== undefined);
  await keep([places, archive, inbox.revision, icons, ...privates], ctx, async () => {
    const { rows } = places.value;
    const live = placesOf(rows);
    // The first place inside another: that one is asked too.
    if (holders(live).some((id) => !asked.has(id))) return undefined;
    const isPrivate = new Map(privates.flatMap(({ value }) => value.split(",")).map((each) => [each.slice(1), each.startsWith("+")]));
    const [global] = live.keys();
    const waiting = new Map<string, number>();
    // What a session asks waits at the session's place.
    for (const { workspace } of await waitingNow(inbox, ctx)) {
      const path = rows.find((row) => row.workspace === workspace)?.path ?? [];
      const at = path.findLast((each) => live.has(each.workspace))?.workspace;
      if (at) waiting.set(at, (waiting.get(at) ?? 0) + 1);
    }
    return {
      places: [
        ...[...live.values()].map((place) => ({
          id: place.id,
          ...(place.parent ? { parent: place.parent } : {}),
          title: place.title,
          ...(place.id === global ? { symbol: "globe" } : {}),
          ...asIcon(iconOf(place, icons.value), drawn),
          ...(waiting.has(place.id) ? { waiting: waiting.get(place.id) } : {}),
          ...(isPrivate.has(place.id) ? { private: isPrivate.get(place.id) } : {}),
        })),
        ...archive.value.rows
          .filter(({ kind }) => kind !== SessionWorkspace.name)
          .map(({ workspace, name, parent }) => ({
            id: workspace,
            ...(parent === global ? {} : { parent }),
            title: name,
            archived: true,
          })),
      ],
    };
  }, tell);
};

/** How many of a place's sessions `oppi.place` has: this many pages of 50 of Roam's. All are sent again at each change. */
const SESSION_PAGES = 4;

/** The sessions of `selection` at `place`, followed: at most `pages` of Roam's pages. */
export async function sessionsIn(ctx: Ctx, selection: { readonly name: string }, place: string, pages: number) {
  const held = await selected(ctx, selection, place);
  (await held.list.watch(ctx)).start(async () => {});
  for (let had = 1; held.list.value.moreAfter && had < pages; had += 1) await held.more(ctx);
  return held.list;
}

/** What is right in a place, for its page. */
type Held = {
  readonly place: Place;
  readonly places: ReadonlyMap<string, Place>;
  readonly items: readonly Item[];
  /** How many settings live here, besides its Session defaults, which its page shows itself. */
  readonly settings: number;
  readonly sessions: readonly SelectionRow[];
  /** It has more sessions than these. */
  readonly older: boolean;
  /** The sessions something in the Inbox comes from. */
  readonly needing: ReadonlySet<string>;
  /** The places such a session is in, right or further down. */
  readonly waiting: ReadonlySet<string>;
  readonly icons: ChosenIcons;
  /** The app draws icons. */
  readonly drawn: boolean;
  /** The sessions that work now, here and in the places inside; none told to someone only on their way. */
  readonly working: readonly SelectionRow[];
  /** Other plugins' views of a project. */
  readonly views: readonly Checked[];
  /** The page's last rows: its Archive, its name. */
  readonly foot: readonly JsonRecord[];
};

/** Place `id` as `ctx`'s person is let in there now, and what tells when they aren't any more; throws `Gone` for one they aren't. */
export async function placeFor(id: string, ctx: Ctx): Promise<{ readonly source: NativeWatchable<unknown>; readonly still: () => boolean }> {
  const list = await followed(await openPlaces(ctx), ctx);
  await until(list, () => true, ctx);
  const still = () => placesOf(list.value.rows).get(id)?.here === true;
  if (!still()) throw new Gone();
  return { source: list, still };
}

/** Place `id`, kept as what is right in it changes; `draw` makes the page of it, with sessions from `pages` of Roam's. `drawn`: for an app that draws icons. */
const holding =
  (id: string, kinds: Roam & { readonly views?: ViewsNow }, pages: number, draw: (held: Held, ctx: Ctx) => JsonRecord, drawn = false): Page =>
  async (ctx, tell) => {
    const list = await openPlaces(ctx);
    const held = placesOf((await until(list, () => true, ctx)).rows).get(id);
    if (held === undefined) throw new Gone();
    const [things, sessions, busy] = held.here
      ? await Promise.all([
          ctx.get(ThingsList, { workspace: id as WorkspaceId, kind: "" as never, from: "here" }).then((ref) => ref.list),
          pages > 0 ? sessionsIn(ctx, SessionsHere, id, pages) : undefined,
          openSessions(ctx, SessionsWorking, id),
        ])
      : [];
    const [inbox, foot] = await Promise.all([openInbox(ctx), draw === pageOf ? openFoot(ctx, id) : undefined]);
    const { views } = draw === pageOf && held.here ? kinds : {};
    const viewsHere = async () => (views ? (await viewsFor(views, [...views.value.values()].filter(({ places }) => places.has("project")), ctx)).sort(byOrder) : []);
    await keep([list, inbox.revision, ...(views ? [views] : []), ...(foot ? [foot.list] : []), kinds.kinds, kinds.displays, kinds.settings, kinds.icons, ...(things ? [things] : []), ...(sessions ? [sessions] : []), ...(busy ? [busy] : [])], ctx, async () => {
      const needing = await sessionsAsking(inbox, ctx);
      const places = placesOf(list.value.rows);
      const place = places.get(id);
      if (place?.here !== held.here) return undefined;
      const here = [...(things?.value.rows ?? [])].sort(compareNames);
      const items = here.flatMap((row) => itemOf(row, kinds) ?? []);
      const settings = here.filter((row) => row.kind !== SessionDefaultsKind.name && itemOf(row, kinds, true)).length;
      const waiting = new Set(list.value.rows.filter(({ workspace }) => needing.has(workspace)).flatMap(({ path }) => path.map((each) => each.workspace as string)));
      return draw({ place, places, items, settings, sessions: await explained(sessions?.value.rows ?? [], ctx), older: Boolean(sessions?.value.moreAfter), needing, waiting, icons: kinds.icons.value, drawn, working: busy?.value.rows ?? [], views: await viewsHere(), foot: (await foot?.rows()) ?? [] }, ctx);
    }, tell);
  };

const inside = ({ place, places }: Held) => [...places.values()].filter(({ parent }) => parent === place.id);

/** Entry `oppi.place`, for an app from before `oppi.place.page`. `olderSessions`: it has more than it lists. */
export const placePage = (id: string, kinds: Roam): Page =>
  holding(id, kinds, SESSION_PAGES, (held, ctx) => ({
    title: held.place.title,
    path: held.place.path,
    items: held.items,
    sessions: held.sessions.map((row) => sessionView(row, held.places, held.needing, ctx)),
    ...(held.older ? { olderSessions: true } : {}),
    places: inside(held).map((each) => each.id),
  }));

/** Shown before a tap shows more: things, and sessions without a mark. */
const FIRST_THINGS = 4;
const FIRST_SESSIONS = 5;
/** Rows of a list on the place's page, and on each part after it: `server/src/shared/plugin-screens.ts` allows 200 and 64 KB a page. */
const FIRST_PART = 50;
const PART = 100;
/** Roam's selection page size, and the most session pages `oppi.place.page` loads. */
const ROAM_PAGE = 50;
const MAX_SESSION_PAGES = 20;
const MAX_SESSIONS = MAX_SESSION_PAGES * ROAM_PAGE;

/**
 * Entry `oppi.place.page`: the same in Oppi's page vocabulary (`server/src/shared/types/screens.ts`). `page` is the place's id,
 * `<id>/things/<from>` or `<id>/sessions/<from>`: the part of that list from there on.
 */
export function placeRows(page: string, kinds: Roam & { readonly views?: ViewsNow }, draws: readonly unknown[] = []): Page | undefined {
  const [id = "", list, from] = page.split("/");
  if (list === undefined) return holding(id, kinds, Math.ceil(FIRST_PART / ROAM_PAGE), pageOf, draws.includes(DRAWS_ICONS));
  const at = Number(from);
  if (!Object.hasOwn(LISTS, list) || !Number.isInteger(at) || at < 0) return undefined;
  if (list === "sessions" && at >= MAX_SESSIONS) return undefined;
  const pages = list === "sessions" ? Math.min(MAX_SESSION_PAGES, Math.ceil((at + PART) / ROAM_PAGE)) : 0;
  return holding(id, kinds, pages, (held) => {
    const { rows, next } = partOf(held, list as keyof typeof LISTS, at, PART);
    return { title: held.place.title, sections: [{ id: list, rows, ...(next ? { more: { title: "Load more", page: next } } : {}) }] };
  });
}

const rowsOf = (place: Place, items: readonly Item[]): JsonRecord[] =>
  items.map(({ id, title, symbol, type }) => ({ kind: "item", id, title, subtitle: type, symbol, place: place.id, placeItem: id }));

/** The lists that go on in parts, whole. */
const LISTS = {
  things: ({ place, items }: Held): JsonRecord[] => rowsOf(place, items),
  /** Those with a mark stand above the rest, each group by what was used last. */
  sessions: ({ place, sessions, needing }: Held): JsonRecord[] => {
    const rows = sessions.map((row) => {
      const { mark, reason } = markOf(row, needing) as { mark?: string | null; reason?: string };
      return {
        kind: "session",
        id: row.row,
        title: row.name.trim() || "New session",
        at: row.touchedAt,
        place: place.id,
        ...(mark ? { mark } : {}),
        ...(reason ? { reason } : {}),
      };
    });
    return [...rows.filter(({ mark }) => mark), ...rows.filter(({ mark }) => !mark)];
  },
};

/** `count` rows of `list` from `from` on, how many it has, and the page of the ones after these. */
function partOf(held: Held, list: keyof typeof LISTS, from: number, count: number) {
  const all = LISTS[list](held);
  const end = from + count;
  const hasMore = all.length > end || (list === "sessions" && held.older && end < MAX_SESSIONS);
  return { all, rows: all.slice(from, end), next: hasMore ? `${held.place.id}/${list}/${end}` : undefined };
}

/** The page's last section: the way to what agents here get (`project-settings.ts`). */
export const SETTINGS = "settings";

function pageOf(held: Held): JsonRecord {
  const things = partOf(held, "things", 0, FIRST_PART);
  const sessions = partOf(held, "sessions", 0, FIRST_PART);
  const more = (after: number, title: string, page?: string) => ({ after, title, ...(page ? { page } : {}) });
  const none = { kind: "text", id: "none", text: things.all.length ? "None yet. Start one below: it can use the things here." : "None yet. Start one below.", tone: "secondary" };
  const projects = inside(held).map((place) => {
    const { id, title } = place;
    const icon = iconOf(place, held.icons);
    const count = [...held.places.values()].filter(({ parent }) => parent === id).length;
    const working = held.working.filter(({ row, parent }) => parent === id && !held.needing.has(row)).length;
    const about = [...(working ? [`${working} working`] : []), ...(count ? [count === 1 ? "1 project inside" : `${count} projects inside`] : [])];
    return {
      kind: "item",
      id,
      title,
      ...(about.length ? { subtitle: about.join(" · ") } : {}),
      symbol: "folder",
      ...(held.drawn || (icon?.kind === "symbol" && SURE_SYMBOLS.has(icon.name)) ? asIcon(icon, held.drawn) : {}),
      ...(held.waiting.has(id) ? { status: { text: "Needs you", tone: "warning" } } : {}),
      place: id,
    };
  });
  return {
    title: held.place.title,
    sections: [
      ...(things.all.length
        ? [{ id: "things", header: "Things", rows: things.rows, more: more(FIRST_THINGS, things.next ? "Load more" : `All ${things.all.length}`, things.next) }]
        : []),
      {
        id: "sessions",
        header: "Sessions",
        rows: sessions.all.length ? sessions.rows : [none],
        more: more(sessions.all.filter(({ mark }) => mark).length + FIRST_SESSIONS, "Load more", sessions.next),
      },
      ...(projects.length ? [{ id: "projects", header: "Projects", rows: projects }] : []),
      ...(held.views.length
        ? [{ id: "views", rows: held.views.map(({ id, title, icon }) => ({ kind: "item", id: `view:${id}`, title, symbol: icon, link: `oppi://panel?workspace=${encodeURIComponent(held.place.id)}&id=${encodeURIComponent(id)}` })) }]
        : []),
      ...(held.foot.length ? [{ id: "foot", rows: held.foot }] : []),
      ...(held.place.here
        ? [{ id: SETTINGS, rows: [{ kind: "item", id: SETTINGS, title: "Settings", subtitle: ["What agents here get", ...(held.settings ? [`${held.settings} set here`] : [])].join(" · "), symbol: "list.bullet", push: `${held.place.id}/settings` }] }]
        : []),
    ],
  };
}
