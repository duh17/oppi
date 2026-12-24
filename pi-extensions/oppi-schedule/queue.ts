// A line for work that would hold up Pi Roam if all of it was done at once.

import { type Ctx, sleep } from "@earendil-works/pi-roam/v1";
import { within } from "./session.ts";

/**
 * Does what it is given one after the other, and lets Roam do something else in between. What takes longer than `ms` is
 * given up, so that it holds up nobody else's. The work keeps its own context: a limited one would lose its person.
 */
export function queue(ms: number): <T>(work: () => Promise<T>, ctx: Ctx) => Promise<T> {
  let last: Promise<unknown> = Promise.resolve();
  return (work, ctx) => {
    const mine = last.then(() => sleep(0, ctx)).then(() => within(ms, work, ctx));
    last = mine.catch(() => {});
    return mine;
  };
}
