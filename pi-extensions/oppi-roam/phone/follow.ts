// A page of the app, kept as what it shows changes in Roam.

import { type Ctx, isChordError, type NativeWatchable, sleep } from "@earendil-works/pi-roam/v1";
import type { JsonRecord } from "../core/oppi.js";

/** Changes closer together than `quiet` milliseconds are told as one; while they go on, one every `most`. */
export type Pace = { readonly quiet: number; readonly most: number };
const LISTS: Pace = { quiet: 50, most: 250 };

const GONE = Symbol.for("oppi.mobile.gone");

/** There is nothing to show under this id, for this person, and won't be. */
export class Gone extends Error {
  readonly [GONE] = true;
}

/** Matches `Gone` across bundled plugin boundaries too. */
export const isGone = (error: unknown): boolean => error instanceof Gone || (typeof error === "object" && error !== null && GONE in error);

/** Whether Roam refused with `error`: not there, or not this person's. A kind catching up with a change refuses for now only. */
export function refused(error: unknown): boolean {
  const details = isChordError(error, "forbidden") ? (error.details as { message?: { key?: string } } | undefined) : null;
  return details !== null && details?.message?.key !== "catchingUp";
}

/** What `work` holds; undefined where the person may not. */
export const orRefused = async <T>(work: () => Promise<T>): Promise<T | undefined> => {
  try {
    return await work();
  } catch (error) {
    if (refused(error)) return undefined;
    throw error;
  }
};

/** `source`, followed as long as `ctx` lasts: Roam's lists have a value only while something follows them. */
export async function followed<S extends NativeWatchable<unknown>>(source: S, ctx: Ctx): Promise<S> {
  (await source.watch(ctx)).start(async () => {});
  return source;
}

/**
 * A page of the app: tells its value now and at every change. It holds what it reads as `ctx`'s person and ends when it
 * must hold something else; `tries` counts the runs before this one that told nothing.
 */
export type Page = (ctx: Ctx, tell: (value: JsonRecord) => void, tries: number) => Promise<void>;

/** `source` as `pick` puts it in a text, told only when that is another: a list that changes often for its other fields costs no more than the pick. */
export const picked = <T>(source: NativeWatchable<T>, pick: (value: T) => string): NativeWatchable<string> => ({
  get value() {
    return pick(source.value);
  },
  watch: async (ctx) => {
    const watch = await source.watch(ctx);
    let last = pick(watch.value);
    return {
      get value() {
        return last;
      },
      start: (listener) =>
        watch.start(async (call, context) => {
          if (call.kind === "failed") return listener(call, context);
          const now = pick(call.value);
          if (now === last) return;
          last = now;
          await listener({ kind: "value", value: now }, context);
        }),
      stop: () => watch.stop(),
      closed: watch.closed,
    };
  },
});

/** The longest a timer runs. */
const TIMER_MAX = 2 ** 31 - 1;
/** Tells `draw`'s value now, after each change of `sources` and at the time `next` names, until `draw` gives none; throws when a source fails or ends. */
export async function keep(
  sources: readonly NativeWatchable<unknown>[],
  ctx: Ctx,
  draw: () => Promise<JsonRecord | undefined> | JsonRecord | undefined,
  tell: (value: JsonRecord) => void,
  { quiet, most }: Pace = LISTS,
  next: () => number | undefined = () => undefined,
): Promise<void> {
  let changed = false;
  let trouble: { readonly error: unknown } | undefined;
  let wake = () => {};
  const note = () => {
    changed = true;
    wake();
  };
  /** Whether something changed since the last `draw`, now or within `ms`. */
  const change = async (ms?: number) => {
    if (!changed)
      await new Promise<void>((resolve) => {
        const timer = ms === undefined ? undefined : setTimeout(resolve, ms);
        wake = () => {
          clearTimeout(timer);
          resolve();
        };
      });
    return changed;
  };
  for (const watch of await Promise.all(sources.map((source) => source.watch(ctx)))) {
    watch.start(async (call) => {
      if (call.kind === "failed") trouble ??= call;
      note();
    });
    void watch.closed.then(() => {
      trouble ??= { error: new Error("What this page follows ended.") };
      note();
    });
  }
  const check = () => {
    if (trouble) throw trouble.error;
  };
  for (;;) {
    changed = false;
    const value = await draw();
    if (value === undefined) return;
    tell(value);
    const told = Date.now();
    const at = next();
    await change(at === undefined ? undefined : Math.min(Math.max(1, at - told + 1), TIMER_MAX));
    check();
    const first = Date.now();
    do changed = false;
    while (!trouble && Date.now() - first < most && (await change(quiet)));
    check();
    const wait = Math.max(0, told + most - Date.now());
    if (wait > 0) await sleep(wait, ctx).catch(() => {});
    check();
  }
}
