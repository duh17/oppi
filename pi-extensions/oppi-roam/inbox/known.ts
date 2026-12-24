// Which open questions the app on a phone knows. It alerts to one only when a stream brings it, not when `/attention` does;
// and at each refresh of a project's page it drops those of the project that `/attention` doesn't name, alert and all. So
// that names what a stream has brought, no more and no less, and while such an answer is on its way no stream brings one.

import type { Ctx } from "@earendil-works/pi-roam/v1";
import { phoneKeyOf } from "../phone/browse.ts";

const STARTED = Date.now();
/** By then the app has taken in an answer of `/attention`: it waits for two more that it asks for with it. */
const TAKEN_IN_MS = 1_000;

export class Known {
  #ids: ReadonlySet<string> = new Set();
  /** Whether a stream told it everything since this plugin started, at `#started`: until then it may know older ones from before. */
  #all = false;
  readonly #started: number;
  #line: Promise<unknown> = Promise.resolve();
  constructor(started = STARTED) {
    this.#started = started;
  }
  has(id: string, raisedAt: number): boolean {
    return this.#ids.has(id) || (!this.#all && raisedAt < this.#started);
  }
  /** A stream told it that `ids` are open, and no others. */
  learn(ids: Iterable<string>): void {
    this.#ids = new Set(ids);
    this.#all = true;
  }
  /** It was shown `ids` too, by a chat of its own. */
  add(ids: Iterable<string>): void {
    this.#ids = new Set([...this.#ids, ...ids]);
  }
  /** Runs `work` once all is told or answered that came before it. */
  next<T>(work: () => Promise<T>): Promise<T> {
    const done = this.#line.then(work);
    this.#line = done.catch(() => {});
    return done;
  }
  /** The same for an answer of `/attention`. */
  answer<T>(work: () => Promise<T>): Promise<T> {
    const done = this.next(work);
    void this.next(() => new Promise<void>((resolve) => setTimeout(resolve, TAKEN_IN_MS)));
    return done;
  }
}

const phones = new Map<string, Known>();
/** What the phone knows that `ctx` is signed in by. */
export function knownTo(ctx: Ctx): Known {
  const phone = phoneKeyOf(ctx);
  const known = phones.get(phone) ?? new Known();
  phones.set(phone, known);
  return known;
}
