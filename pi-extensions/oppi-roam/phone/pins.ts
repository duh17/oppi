// The person's pins as the app has them (`server/src/types/pins.ts`): chats and things, in one order. A chat's pin is Roam's
// own mark on the session, so a chat pinned on the phone is pinned on the computer and the other way round. A thing's is
// kept here (`pin-store.ts`): Roam pins none. Pins of anything else there are none.

import { createHmac, randomBytes } from "node:crypto";
import { type Ctx, MyMarks, type NativeWatchable, num, type PersonId, type PiRoamPrincipal, PI_WORKSPACE, type SelectionRow, TargetNames, type TargetThing, type ThingId, until, withAbortSignal, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import { refused } from "./follow.ts";
import { named } from "./items.ts";
import { NOT_THERE } from "./links.ts";
import { PinStore, THINGS_MAX } from "./pin-store.ts";
import { madeAt, sessionsIn } from "./places.ts";
import { sessionAt } from "./session.ts";

/** Roam's Coding app marks a pinned session so and lists the pinned ones by this Selection. By name: its contract has neither. */
const PINNED = "pi.coding.pinned";
const PINNED_SESSIONS = { name: "pi.coding.pinned-sessions" };
/** Where the person dragged a pinned chat to in the app, from 1, among all their pins. Roam has no order of its own. */
export const PinPlace = oppiMobile.mark("pin-place", num(), 0);
/**
 * The app's pins, and the only targets it can pin here. Below version 3, which stands for pins of everything: an app from
 * before `targets` looks for that, and would offer Pin on files, folders and links too, which is refused here.
 */
export const PINS = { version: 0, targets: ["session", "thing"] } as const;
/** What an app says in `?draws=` of `/pins` when it knows pins of things. No other is sent one: it could read none of its pins then. */
const DRAWS_THINGS = "thing";
const drawsThings = ({ query }: Pick<HttpRequest, "query">) => query.get("draws")?.split(",").includes(DRAWS_THINGS) === true;

/** How many pinned chats there are at most: this many pages of 50 of Roam's. Those past them are never touched. */
const PIN_PAGES = 4;
type Names = NativeWatchable<{ readonly rows: readonly TargetThing[] }>;
/** What the person's pins are read from. */
async function openPins(ctx: Ctx) {
  const [chats, store] = await Promise.all([sessionsIn(ctx, PINNED_SESSIONS, PI_WORKSPACE, PIN_PAGES), ctx.get(PinStore, {})]);
  await until(store.pins, () => true, ctx);
  const { person } = ctx.principal as Extract<PiRoamPrincipal, { kind: "person" }>;
  return { person, chats, store, names: { of: "", list: undefined } as { of: string; list: Names | undefined } };
}
type Pins = Awaited<ReturnType<typeof openPins>>;

const placeOf = ({ marks }: SelectionRow) => Number(marks[PinPlace.name] ?? 0);
const thingsOf = ({ store, person }: Pins) => store.pins.value.filter((each) => each.person === person).toSorted((a, b) => a.pinnedAt - b.pinnedAt);
/** Roam's list of the pinned things the person may see, the same one while the same things are pinned; none without a pinned thing. */
async function namesOf(pins: Pins, ctx: Ctx) {
  const ids = thingsOf(pins).map(({ thing }) => thing).toSorted().join();
  if (pins.names.of !== ids) pins.names = { of: ids, list: ids ? (await ctx.get(TargetNames, { workspaces: "", things: ids, at: "" as WorkspaceId })).things : undefined };
  return pins.names.list;
}

type Pin = { readonly id: string; readonly kind: "session" | "thing"; readonly place: number; readonly createdAt: number; readonly missing: boolean; readonly rev?: string };
/** A thing's `rev`: another once it is renamed or moved. By a secret of this run's, so that nobody finds a name by guessing. */
const SECRET = randomBytes(32);
const revOf = ({ workspace, name }: TargetThing) => createHmac("sha256", SECRET).update(JSON.stringify([workspace, name])).digest("base64url").slice(0, 12);
/** In the person's order, then what they never dragged: chats in Roam's, the newest activity first, then things as they were pinned. */
async function pinsNow(pins: Pins, ctx: Ctx): Promise<Pin[]> {
  const names = await namesOf(pins, ctx);
  const there = new Map((names && (await until(names, () => true, ctx)).rows)?.map((row) => [row.thing, row]));
  // Roam keeps no time of a chat's pin; its session's stands in.
  const chats = pins.chats.value.rows.map((row) => ({ id: row.row, kind: "session" as const, place: placeOf(row), createdAt: madeAt(row.row), missing: false }));
  const things = thingsOf(pins).map(({ thing, place, pinnedAt }) => {
    const row = there.get(thing);
    return { id: thing, kind: "thing" as const, place, createdAt: pinnedAt, missing: row === undefined, ...(row ? { rev: revOf(row) } : {}) };
  });
  return [...chats, ...things].toSorted((a, b) => (a.place || Number.MAX_SAFE_INTEGER) - (b.place || Number.MAX_SAFE_INTEGER));
}

/** Each person's pins as last seen. A revision is a time, so that those of a later run are higher. */
const seen = new Map<string, { readonly pins: string; readonly revision: number }>();
/** `draws`: for an app that knows pins of things. Any other has the same revision, and is told of a change it doesn't see. */
async function answerOf(pins: Pins, draws: boolean, ctx: Ctx) {
  const now = await pinsNow(pins, ctx);
  // A thing renamed or moved is news too: the app then asks for its name and its lock again.
  const as = JSON.stringify(now.map(({ id, missing, rev }) => [id, missing, rev]));
  const before = seen.get(pins.person);
  const last = before?.pins === as ? before : { pins: as, revision: Math.max(Date.now(), (before?.revision ?? 0) + 1) };
  seen.set(pins.person, last);
  const shown = now.filter(({ kind }) => draws || kind === "session");
  return { revision: last.revision, pins: shown.map(({ id, kind, createdAt, missing, rev }) => ({ id, target: { kind, id }, createdAt, status: missing ? "missing" : "ok", ...(rev === undefined ? {} : { rev }) })) };
}

/** How long a change may take to show; another one meanwhile may keep it from ever looking as asked. */
const SHOWN_MS = 2_000;
/** Until `source` looks as `is` says, or `SHOWN_MS` are over. */
async function shown<T>(source: NativeWatchable<T>, is: (value: T) => boolean, ctx: Ctx): Promise<void> {
  const limit = AbortSignal.timeout(SHOWN_MS);
  await until(source, is, withAbortSignal(limit, ctx)).catch((error: unknown) => {
    if (!limit.aborted) throw error;
  });
}
/** Sets `marks` on chats as the person, until Roam's list looks as `is` says. */
async function mark({ chats }: Pins, marks: readonly (readonly [id: string, mark: string, value: boolean | number])[], is: (rows: readonly SelectionRow[]) => boolean, ctx: Ctx) {
  const mine = await ctx.get(MyMarks, {});
  await Promise.all(marks.map(([id, mark, value]) => mine.set({ workspace: id as WorkspaceId, row: id as WorkspaceId, mark, value }, ctx)));
  await shown(chats, ({ rows }) => is(rows), ctx);
}

/** The last `PUT` of each person that still runs. */
const putting = new Map<string, Promise<unknown>>();
/** One person's one at a time, so that of two by the same list the second finds it changed. */
async function inTurn<T>(person: string, work: () => Promise<T>): Promise<T> {
  const before = putting.get(person);
  const mine = (async () => {
    await before?.catch(() => {});
    return work();
  })();
  putting.set(person, mine);
  try {
    return await mine;
  } finally {
    if (putting.get(person) === mine) putting.delete(person);
  }
}

/** `GET`, `POST` and `PUT /pins`, as the app asks an Oppi server. */
export const pinRoutes: Readonly<Record<string, (request: HttpRequest, ctx: Ctx) => Promise<HttpResponse | JsonRecord>>> = {
  "GET /pins": async (request, ctx) => answerOf(await openPins(ctx), drawsThings(request), ctx),
  "POST /pins": async (request, ctx) => {
    const draws = drawsThings(request);
    const { target } = ((await request.json()) ?? {}) as { target?: { kind?: unknown; id?: unknown } };
    const isThing = draws && target?.kind === "thing";
    if ((!isThing && target?.kind !== "session") || typeof target?.id !== "string" || target.id.includes(".")) throw new Error("Only chats and things can be pinned in Pi Roam.");
    const { id } = target;
    if (isThing) {
      if ((await named(id, ctx)) === undefined) return { kind: "json", status: 404, value: { error: NOT_THERE } };
      const pins = await openPins(ctx);
      const { person, store } = pins;
      if (!(await store.add({ person, thing: id as ThingId }, ctx))) throw new Error(`Pi Roam keeps up to ${THINGS_MAX} pinned things.`);
      await shown(store.pins, (rows) => rows.some((each) => each.person === person && each.thing === id), ctx);
      return { ...(await answerOf(pins, draws, ctx)), pinId: id };
    }
    await sessionAt(ctx, id);
    const pins = await openPins(ctx);
    // It goes last: one unpinned on the computer still has the place it was dragged to.
    if (!pins.chats.value.rows.some(({ row }) => row === id))
      await mark(pins, [[id, PinPlace.name, 0], [id, PINNED, true]], (rows) => rows.some((each) => each.row === id && !placeOf(each)), ctx);
    return { ...(await answerOf(pins, draws, ctx)), pinId: id };
  },
  /** The pins named, in that order; the others the phone was shown go. One it wasn't shown stays where it is. */
  "PUT /pins": (request, ctx) => inTurn((ctx.principal as { person?: string }).person ?? "", async () => {
    const draws = drawsThings(request);
    const { baseRevision, pins: asked } = ((await request.json()) ?? {}) as { baseRevision?: unknown; pins?: unknown };
    if (!Number.isInteger(baseRevision) || !Array.isArray(asked)) throw new Error("Expected baseRevision and pins.");
    const pins = await openPins(ctx);
    const current = await answerOf(pins, draws, ctx);
    if (baseRevision !== current.revision) return { kind: "json", status: 409, value: { error: "Pins changed", code: "revision_conflict", current } as never };
    const had = current.pins.map(({ id }) => id);
    const wanted = new Set(asked.map((pin) => String((pin as { id?: unknown } | null)?.id)));
    const next = [...wanted].filter((id) => had.includes(id));
    const stayed = had.filter((id) => wanted.has(id));
    const gone = new Set(had.filter((id) => !wanted.has(id)));
    const all = (await pinsNow(pins, ctx)).filter(({ id }) => !gone.has(id));
    // The order it had holds until the person drags one: then every pin gets a place, those the phone knows by turns.
    const turns = [...next];
    const places = new Map(next.join() === stayed.join() ? [] : all.map(({ id }, at) => [had.includes(id) ? turns.shift()! : id, at + 1] as const));
    const isThing = new Set<string>(thingsOf(pins).map(({ thing }) => thing));
    const [goneThings, goneChats] = [[...gone].filter((id) => isThing.has(id)), [...gone].filter((id) => !isThing.has(id))];
    const [thingPlaces, chatPlaces] = [[...places].filter(([id]) => isThing.has(id)), [...places].filter(([id]) => !isThing.has(id))];
    const { person, store } = pins;
    if (goneThings.length + thingPlaces.length > 0) {
      await store.arrange({ person, gone: goneThings as ThingId[], places: thingPlaces.map(([thing, place]) => ({ thing: thing as ThingId, place })) }, ctx);
      await shown(store.pins, (rows) => rows.every((each) => each.person !== person || (!gone.has(each.thing) && each.place === (places.get(each.thing) ?? each.place))), ctx);
    }
    if (goneChats.length + chatPlaces.length > 0) {
      const removed = goneChats.flatMap((id) => [[id, PINNED, false], [id, PinPlace.name, 0]] as const);
      await mark(pins, [...removed, ...chatPlaces.map(([id, place]) => [id, PinPlace.name, place] as const)], (rows) => rows.every((each) => !gone.has(each.row) && placeOf(each) === (places.get(each.row) ?? placeOf(each))), ctx);
    }
    return answerOf(pins, draws, ctx);
  }),
};

/** Tells an open app `pins_changed`, wherever the change was made. Without Roam's Coding app there are no pins to tell of. */
export async function tellPins(socket: WebSocketHandle, send: (event: JsonRecord) => void, ctx: Ctx): Promise<void> {
  const pins = await openPins(ctx).catch((error: unknown) => {
    if (refused(error)) return undefined;
    throw error;
  });
  if (pins === undefined) return;
  const isOpen = () => socket.readyState === socket.OPEN;
  let [checking, again] = [false, false];
  /** Those that come while one is on its way are in the next. */
  const changed = async () => {
    again = true;
    if (checking) return;
    checking = true;
    try {
      while (again && isOpen()) {
        again = false;
        await check();
      }
    } catch {
      if (isOpen()) socket.close(1011, "watch_ended");
    } finally {
      checking = false;
    }
  };
  const followed = new Set<() => void>();
  socket.once("close", () => followed.forEach((stop) => stop()));
  const follow = async (source: NativeWatchable<unknown>) => {
    const watch = await source.watch(ctx);
    const stop = () => {
      followed.delete(stop);
      void watch.stop();
    };
    if (!isOpen()) {
      stop();
      return stop;
    }
    followed.add(stop);
    watch.start(changed);
    void watch.closed.then(({ kind }) => {
      followed.delete(stop);
      if (kind !== "stopped" && kind !== "aborted" && isOpen()) socket.close(1011, "watch_ended");
    });
    return stop;
  };
  let names: Names | undefined;
  let stopNames = () => {};
  // First: a change while the lists begin to be followed is told too.
  let { revision } = await answerOf(pins, true, ctx);
  const check = async () => {
    const next = await namesOf(pins, ctx);
    if (next !== names) {
      names = next;
      stopNames();
      stopNames = next ? await follow(next) : () => {};
    }
    const now = (await answerOf(pins, true, ctx)).revision;
    if (now !== revision) send({ type: "pins_changed", revision: now, emittedAt: Date.now() });
    revision = now;
  };
  await Promise.all([follow(pins.chats), follow(pins.store.pins)]);
  await changed();
}
