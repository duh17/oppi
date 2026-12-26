// A new session asked for twice under one key, as the share sheet does when the first answer was lost on its way: one
// session, its message sent once, and the same answer again. The work goes on when the phone that asked is gone, and a
// try after one that failed goes on in the session made then.

import { BACKGROUND_CONTEXT, type Ctx, type Host, type PiRoamPrincipal, uuidv7, withAbortSignal } from "@earendil-works/pi-roam/v1";
import { phoneKeyOf } from "./browse.ts";
import { isGone } from "./follow.ts";

/** Tries kept, the newest: for repeats minutes apart, not over an update of this plugin. */
const MOST = 200;
/** How long one try may take. The app gives up long before. */
const TRY_MS = 60_000;

/** What stays between tries: the session `made`, and the id its message is sent under, which Pi Roam takes once. */
export type Kept<M> = { made?: M; readonly requestId: string };
type Try = { readonly kept: Kept<unknown>; answer?: Promise<unknown> | undefined };
const tries = new Map<string, Try>();

/** What `make` answers as `ctx`'s person, or answered this phone for the same `key` and `asked`. */
export function once<T, M>(host: Pick<Host<PiRoamPrincipal>, "root">, ctx: Ctx, key: unknown, asked: readonly unknown[], make: (ctx: Ctx, kept: Kept<M>) => Promise<T>): Promise<T> {
  if (typeof key !== "string" || key === "") return make(ctx, { requestId: uuidv7() });
  const name = JSON.stringify([phoneKeyOf(ctx), key, ...asked]);
  const found: Try = tries.get(name) ?? { kept: { requestId: uuidv7() } };
  if (found.answer) return found.answer as Promise<T>;
  const answer = host.root((own) => make(own as Ctx, found.kept as Kept<M>), withAbortSignal(AbortSignal.timeout(TRY_MS), BACKGROUND_CONTEXT), { principal: ctx.principal as PiRoamPrincipal });
  found.answer = answer;
  tries.set(name, found);
  if (tries.size > MOST) tries.delete(tries.keys().next().value!);
  answer.catch((error: unknown) => {
    found.answer = undefined;
    // The session made then is archived or closed to the person by now: the next try makes another.
    if (isGone(error)) delete found.kept.made;
  });
  return answer;
}

/** Frees the key under which this phone had session `id` made here, so that the next try makes another; undefined: it had none. */
export function madeHere(ctx: Ctx, id: string): (() => void) | undefined {
  for (const [name, { kept }] of tries)
    if ((kept.made as { readonly id?: string } | undefined)?.id === id && (JSON.parse(name) as unknown[])[0] === phoneKeyOf(ctx)) return () => void tries.delete(name);
  return undefined;
}
