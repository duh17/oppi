// The person's pinned chats as the app's pins (`server/src/types/pins.ts`): Roam's own mark on a session, so a chat pinned
// on the phone is pinned on the computer and the other way round. Pins of anything else Roam doesn't have.

import { type Ctx, MyMarks, num, type PiRoamPrincipal, PI_WORKSPACE, type SelectionRow, until, withAbortSignal, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import type { HttpRequest, HttpResponse, WebSocketHandle } from "@earendil-works/pi-roam/v1/server";
import type { JsonRecord } from "../core/oppi.js";
import { oppiMobile } from "../plugin.ts";
import { refused } from "./follow.ts";
import { madeAt, sessionsIn } from "./places.ts";
import { sessionAt } from "./session.ts";

/** Roam's Coding app marks a pinned session so and lists the pinned ones by this Selection. By name: its contract has neither. */
const PINNED = "pi.coding.pinned";
const PINNED_SESSIONS = { name: "pi.coding.pinned-sessions" };
/** Where the person dragged a pinned chat to in the app, from 1. Roam has no order of its own. */
export const PinPlace = oppiMobile.mark("pin-place", num(), 0);
/**
 * The app's pins, and the only targets it can pin here. Below version 3, which stands for pins of everything: an app from
 * before `targets` looks for that, and would offer Pin on files, folders and links too, which is refused here.
 */
export const PINS = { version: 0, targets: ["session"] } as const;

/** How many pins there are at most: this many pages of 50 of Roam's. Those past them are never touched. */
const PIN_PAGES = 4;
const pinned = (ctx: Ctx) => sessionsIn(ctx, PINNED_SESSIONS, PI_WORKSPACE, PIN_PAGES);
type Pinned = Awaited<ReturnType<typeof pinned>>;

const placeOf = ({ marks }: SelectionRow) => Number(marks[PinPlace.name] ?? 0);
/** In the person's order, then those they never dragged, in Roam's: the newest activity first. */
const ordered = (rows: readonly SelectionRow[]): string[] =>
  rows.toSorted((a, b) => (placeOf(a) || Number.MAX_SAFE_INTEGER) - (placeOf(b) || Number.MAX_SAFE_INTEGER)).map(({ row }) => row);

/** Each person's pins as last seen. A revision is a time, so that those of a later run are higher. */
const seen = new Map<string, { readonly pins: string; readonly revision: number }>();
function answerOf(list: Pinned, ctx: Ctx) {
  const ids = ordered(list.value.rows);
  const { person } = ctx.principal as Extract<PiRoamPrincipal, { kind: "person" }>;
  const pins = ids.join();
  const before = seen.get(person);
  const now = before?.pins === pins ? before : { pins, revision: Math.max(Date.now(), (before?.revision ?? 0) + 1) };
  seen.set(person, now);
  // Roam keeps no time of a pin; its session's stands in.
  return { revision: now.revision, pins: ids.map((id) => ({ id, target: { kind: "session", id }, createdAt: madeAt(id), status: "ok" })) };
}

/** How long a change may take to show in Roam's list; another one meanwhile may keep it from ever looking as asked. */
const SHOWN_MS = 2_000;
/** Sets `marks` as the person, then answers the pins, once they look as `is` says. */
async function change(list: Pinned, marks: readonly (readonly [id: string, mark: string, value: boolean | number])[], is: (rows: readonly SelectionRow[]) => boolean, ctx: Ctx) {
  const mine = await ctx.get(MyMarks, {});
  await Promise.all(marks.map(([id, mark, value]) => mine.set({ workspace: id as WorkspaceId, row: id as WorkspaceId, mark, value }, ctx)));
  const limit = AbortSignal.timeout(SHOWN_MS);
  await until(list, ({ rows }) => is(rows), withAbortSignal(limit, ctx)).catch((error: unknown) => {
    if (!limit.aborted) throw error;
  });
  return answerOf(list, ctx);
}

/** `GET`, `POST` and `PUT /pins`, as the app asks an Oppi server. */
export const pinRoutes: Readonly<Record<string, (request: HttpRequest, ctx: Ctx) => Promise<HttpResponse | JsonRecord>>> = {
  "GET /pins": async (_request, ctx) => answerOf(await pinned(ctx), ctx),
  "POST /pins": async (request, ctx) => {
    const { target } = ((await request.json()) ?? {}) as { target?: { kind?: unknown; id?: unknown } };
    if (target?.kind !== "session" || typeof target.id !== "string" || target.id.includes(".")) throw new Error("Only chats can be pinned in Pi Roam.");
    const { id } = target;
    await sessionAt(ctx, id);
    const list = await pinned(ctx);
    if (list.value.rows.some(({ row }) => row === id)) return { ...answerOf(list, ctx), pinId: id };
    // It goes last: one unpinned on the computer still has the place it was dragged to.
    const marks = [[id, PinPlace.name, 0], [id, PINNED, true]] as const;
    return { ...(await change(list, marks, (rows) => rows.some((each) => each.row === id && !placeOf(each)), ctx)), pinId: id };
  },
  /** The pins named, in that order; the others the phone was shown go. */
  "PUT /pins": async (request, ctx) => {
    const { baseRevision, pins } = ((await request.json()) ?? {}) as { baseRevision?: unknown; pins?: unknown };
    if (!Number.isInteger(baseRevision) || !Array.isArray(pins)) throw new Error("Expected baseRevision and pins.");
    const list = await pinned(ctx);
    const current = answerOf(list, ctx);
    if (baseRevision !== current.revision) return { kind: "json", status: 409, value: { error: "Pins changed", code: "revision_conflict", current } as never };
    const had = current.pins.map(({ id }) => id);
    const wanted = new Set(pins.map((pin) => String((pin as { id?: unknown } | null)?.id)));
    const next = [...wanted].filter((id) => had.includes(id));
    const stayed = had.filter((id) => wanted.has(id));
    const gone = had.filter((id) => !wanted.has(id));
    // Roam's order holds until the person drags one.
    const places = next.join() === stayed.join() ? [] : next.map((id, at) => [id, PinPlace.name, at + 1] as const);
    const removed = gone.flatMap((id) => [[id, PINNED, false], [id, PinPlace.name, 0]] as const);
    return change(list, [...removed, ...places], (rows) => ordered(rows).join() === next.join(), ctx);
  },
};

/** Tells an open app `pins_changed`, wherever the change was made. Without Roam's Coding app there are no pins to tell of. */
export async function tellPins(socket: WebSocketHandle, send: (event: JsonRecord) => void, ctx: Ctx): Promise<void> {
  const list = await pinned(ctx).catch((error: unknown) => {
    if (refused(error)) return undefined;
    throw error;
  });
  if (list === undefined) return;
  const watch = await list.watch(ctx);
  let { revision } = answerOf(list, ctx);
  watch.start(async () => {
    const now = answerOf(list, ctx).revision;
    if (now === revision) return;
    revision = now;
    send({ type: "pins_changed", revision, emittedAt: Date.now() });
  });
  const stop = () => void watch.stop();
  if (socket.readyState !== socket.OPEN) return stop();
  socket.once("close", stop);
  void watch.closed.then(({ kind }) => {
    if (kind !== "stopped" && kind !== "aborted" && socket.readyState === socket.OPEN) socket.close(1011, "watch_ended");
  });
}
