// Whom another plugin's view is for (`isFor`), asked of the plugin as the person. Nobody waits long for an answer: the last
// one is kept, and asked for again beside it; open apps are told once it is another.

import { BACKGROUND_CONTEXT as BACKGROUND, type Ctx, type Host, type PiRoamPrincipal, reportError, withAbortSignal } from "@earendil-works/pi-roam/v1";
import type { Checked } from "./views.ts";

/** How long a list of views waits for a first answer, and how long the plugin may take at all, for which a page waits. */
const LIST_MS = 300;
const LONGEST_MS = 10_000;
/** How long an answer is as good as new, and how long one that failed or never came is a no. */
export const KEPT_MS = 30_000;
const FAILED_MS = 5 * 60_000;

type Kept = { readonly is: boolean; readonly until: number; readonly failed?: true };
type Person = { kept?: Kept; asking?: Promise<boolean>; /** What was said of them last. */ said?: boolean };

export class Audience {
  readonly #of = new WeakMap<Checked, Map<string, Person>>();
  readonly #host: () => Pick<Host<PiRoamPrincipal>, "root">;
  readonly #changed: () => void;
  readonly #kept: number;

  /** `changed`: somebody was told otherwise than it is now. */
  constructor(host: () => Pick<Host<PiRoamPrincipal>, "root">, changed: () => void, kept = KEPT_MS) {
    this.#kept = kept;
    this.#host = host;
    this.#changed = changed;
  }

  /** Whether `ctx`'s person has `view`, for a list of what there is: soon, by the last answer. */
  async has(view: Checked, ctx: Ctx): Promise<boolean> {
    if (view.isFor === undefined) return true;
    // Ours answer at once, and are to be right the moment something changed.
    if (view.own) return view.isFor(ctx);
    const person = this.#person(view, ctx);
    if (person.kept && Date.now() < person.kept.until) return (person.said = person.kept.is);
    const asking = this.#ask(view, person, ctx);
    return (person.said = person.kept ? person.kept.is : await soon(asking, LIST_MS));
  }

  /** The same for a page that is to show: as it is now. */
  async hasNow(view: Checked, ctx: Ctx): Promise<boolean> {
    if (view.isFor === undefined || view.own) return true;
    const person = this.#person(view, ctx);
    if (person.kept?.failed && Date.now() < person.kept.until) return false;
    return this.#ask(view, person, ctx);
  }

  #person(view: Checked, { principal }: Ctx): Person {
    const { person = "", signIn = "" } = (principal ?? {}) as { readonly person?: string; readonly signIn?: string };
    const people = this.#of.get(view) ?? new Map<string, Person>();
    this.#of.set(view, people);
    const key = `${person}\n${signIn}`;
    const found = people.get(key) ?? {};
    people.set(key, found);
    return found;
  }

  #ask(view: Checked, person: Person, { principal }: Ctx): Promise<boolean> {
    return (person.asking ??= (async () => {
      const limit = AbortSignal.timeout(LONGEST_MS);
      const late = new Promise<never>((_, reject) => limit.addEventListener("abort", () => reject(new Error("It took too long.")), { once: true }));
      try {
        // A root of its own, as the same person: the request that asked may be over long before the answer.
        const asked = this.#host().root(async (ctx) => (await view.isFor!(ctx as Ctx)) === true, withAbortSignal(limit, BACKGROUND), { principal: principal as PiRoamPrincipal });
        const is = await Promise.race([asked, late]);
        person.kept = { is, until: Date.now() + this.#kept };
      } catch (error) {
        reportError(`oppi.mobile: whether the view ${view.id} is for someone`, error);
        person.kept = { is: false, until: Date.now() + FAILED_MS, failed: true };
      }
      delete person.asking;
      const { is } = person.kept;
      if (person.said !== undefined && person.said !== is) this.#changed();
      return is;
    })());
  }
}

/** What `asking` gives, or no after `ms`. */
async function soon(asking: Promise<boolean>, ms: number): Promise<boolean> {
  let timer: NodeJS.Timeout | undefined;
  const late = new Promise<boolean>((resolve) => (timer = setTimeout(() => resolve(false), ms)));
  try {
    return await Promise.race([asking, late]);
  } finally {
    clearTimeout(timer);
  }
}
