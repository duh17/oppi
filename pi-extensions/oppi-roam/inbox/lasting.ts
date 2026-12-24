// Work that lasts as long as its object, and ends with it: Roam's one process runs every plugin, so a loop that went on
// would freeze all of it.

import { type Ctx, reportError, sleep } from "@earendil-works/pi-roam/v1";

const AGAIN_MS = 1_000;
const RARELY_MS = 60_000;
/** Runs that failed at once before it is reported. */
const FAILED_TRIES = 3;

/** Whether `ctx`'s object has ended. From then on every call and every wait rejects at once. */
export const over = (ctx: Ctx) => ctx.abortSignal?.aborted === true;

/** Runs `work` until `ctx` ends, again when it ends or fails before that: soon, then less and less often. */
export async function lasting(what: string, ctx: Ctx, work: () => Promise<void>): Promise<void> {
  for (let tries = 0; !over(ctx); tries += 1) {
    const began = Date.now();
    try {
      await work();
    } catch (error) {
      if (over(ctx)) return;
      if (tries === FAILED_TRIES) reportError(`oppi.mobile: ${what}`, error, ctx);
    }
    if (Date.now() - began > RARELY_MS) tries = 0;
    await sleep(Math.min(RARELY_MS, AGAIN_MS * 2 ** tries), ctx).catch(() => {});
  }
}
