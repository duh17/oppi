// The pages of views (`views.ts`), run while a phone shows them and at no other time. One of another plugin's runs as the
// phone's person, only where they may read what it is about, and nothing the app couldn't draw or do is sent.

import { type Context, type NativeWatchable, type PiRoamPrincipal, reportError, sleep } from "@earendil-works/pi-roam/v1";
import type { ViewLive, ViewScope } from "../contract.ts";
import { type JsonRecord, screenPageIdProblem, screenPageToSend } from "../core/oppi.js";
import { archivedAt } from "../archived/rights.ts";
import { unseenInName } from "../inbox/seen.ts";
import { Gone, isGone, type Page } from "./follow.ts";
import type { Screens } from "./screens.ts";
import { placeFor } from "./places.ts";
import { agentOf, type ChatTarget, parseChatId, subagentName } from "./session.ts";
import { version1 } from "./version-1.ts";
import type { Checked, ViewsNow } from "./views.ts";

/** `page` as the app gets it, or what is wrong with it. `left`: what version 1 doesn't take. */
function checked(page: unknown): { readonly page: JsonRecord; readonly left: readonly string[]; readonly problem?: undefined } | { readonly problem: string } {
  let copy: unknown;
  try {
    // First: what is checked is what is sent, whatever the plugin's own object says when it is read again.
    copy = JSON.parse(JSON.stringify(page));
  } catch {
    return { problem: "the page can't be read" };
  }
  const { page: kept, left } = version1(copy);
  const sent = screenPageToSend(kept, () => undefined);
  return sent.problem === undefined ? { page: sent.page as unknown as JsonRecord, left } : { problem: sent.problem };
}
/** What was told of a view's pages that they can't have, so that its author reads each once. */
const told = new WeakMap<Checked, Set<string>>();
const TOLD_MAX = 50;
function tellLeft(view: Checked, left: readonly string[]): void {
  const known = told.get(view) ?? new Set<string>();
  told.set(view, known);
  const now = left.filter((each) => !known.has(each)).slice(0, TOLD_MAX - known.size);
  if (now.length === 0) return;
  for (const each of now) known.add(each);
  reportError(`oppi.mobile: the view ${view.id}`, new Error(`Version 1 doesn't have these, so its pages go without: ${now.join("; ")}.`));
}

/** What a run is about, held as the person: `still`, read again at each change of `source`, says whether they may go on. */
type Standing = { readonly scope: ViewScope; readonly source?: NativeWatchable<unknown>; readonly still?: () => boolean };
const scopeOf = (target: ChatTarget): ViewScope => ({ session: target.session, ...(target.kind === "subagent" ? { conversation: target.conversation } : {}) });
/** Chat `id` for `ctx`'s person; throws `Gone` where Pi Roam has none for them, an archived one too. */
async function chatFor(id: string, ctx: Parameters<Page>[0]): Promise<Standing> {
  const target = parseChatId(id);
  // Refused to whoever may not read the chat: each who holds its agent may.
  const of = await agentOf(ctx, target.session);
  if (target.kind === "subagent") await subagentName(of, target.conversation, ctx);
  const { state } = of.agent;
  return { scope: scopeOf(target), source: state, still: () => state.value.kind === "live" };
}

/** Says of archived chat `id` why `title` shows nothing there, until it is restored; throws `Gone` for a chat that is none, or not theirs. */
async function tellArchived(id: string, title: string, ctx: Parameters<Page>[0], tell: (page: JsonRecord) => void): Promise<void> {
  const { follow } = await archivedAt(ctx, parseChatId(id).session);
  const left = new Promise<void>((resolve) => ctx.abortSignal?.addEventListener("abort", () => resolve(), { once: true }));
  const { promise: lost, resolve } = Promise.withResolvers<void>();
  await follow(resolve);
  tell({ title, state: { kind: "empty", title: "This chat is archived", message: `“${title}” shows only open chats. Restore this one on its project's page to see it.` }, sections: [] });
  await Promise.race([lost, left]);
}

/** Ends a run once `view` is another or gone, or what `standing` says is over: the next one looks anew. */
async function attend(view: Checked, { source, still }: Standing, views: ViewsNow, ctx: Parameters<Page>[0]) {
  const over = new AbortController();
  const signal = AbortSignal.any([over.signal, ...(ctx.abortSignal ? [ctx.abortSignal] : [])]);
  const ended = new Promise<void>((resolve) => (signal.aborted ? resolve() : signal.addEventListener("abort", () => resolve(), { once: true })));
  const follow = async (followed: NativeWatchable<unknown>, goesOn: () => boolean) => {
    const watch = await followed.watch(ctx);
    watch.start(async () => {
      if (!goesOn()) over.abort();
    });
    void watch.closed.then(() => over.abort());
    if (!goesOn()) over.abort();
  };
  /** Also once it isn't for them any more: by the last answer, which is asked for again as it gets old. */
  const isForThem = () => void views.has(view, ctx).then((is) => is || over.abort(), () => over.abort());
  await Promise.all([
    follow(views, () => {
      if (view.isFor) isForThem();
      return views.value.get(view.id) === view;
    }),
    ...(source && still ? [follow(source, still)] : []),
  ]);
  if (view.isFor && !signal.aborted) {
    const asking = setInterval(isForThem, views.askedEvery);
    signal.addEventListener("abort", () => clearInterval(asking), { once: true });
  }
  return { signal, ended, end: () => over.abort() };
}

/** By the app's ids. */
export type About = { readonly chat?: string; readonly project?: string };

/** The least time between two pages one phone gets, and between two runs of a page that failed, twice as long after each. */
const PACE_MS = 250;
const AGAIN_MS = 1_000;
const RARELY_MS = 60_000;

/** Page `name` of view `id`, opened in a chat, for a project or for neither; undefined where there is no such view, or none could have such a page. */
export function viewPage(id: string, name: string, draws: readonly unknown[], views: ViewsNow, { chat, project }: About = {}): Page | undefined {
  const known = views.value.get(id);
  if (known === undefined) return undefined;
  const words = draws.filter((each) => typeof each === "string");
  if (known.own) return ownPage(known, name, words, chat);
  if (screenPageIdProblem(name) !== undefined) return undefined;
  let failures = 0;
  return async (ctx, tell) => {
    const view = views.value.get(id);
    if (view === undefined || !(await views.hasNow(view, ctx))) throw new Gone();
    let standing: Standing = { scope: {} };
    if (chat !== undefined)
      try {
        standing = await chatFor(chat, ctx);
      } catch (error) {
        if (!isGone(error)) throw error;
        return tellArchived(chat, view.title, ctx, tell);
      }
    if (project !== undefined) standing = { scope: { project }, ...(await placeFor(project, ctx)) };

    const { signal, ended, end } = await attend(view, standing, views, ctx);
    let isShown = false;
    let wrong: string | undefined;
    let waiting: { page: JsonRecord } | undefined;
    let last = 0;
    const send = async (page: JsonRecord) => {
      if (waiting) return void (waiting.page = page);
      const next = (waiting = { page });
      const wait = last + PACE_MS - Date.now();
      if (wait > 0) await sleep(wait, ctx).catch(() => {});
      waiting = undefined;
      last = Date.now();
      if (!signal.aborted) tell(next.page);
    };
    let refuse: (error: Error) => void;
    const refused = new Promise<never>((_, reject) => (refuse = reject));
    refused.catch(() => {});
    const show = (value: object) => {
      if (signal.aborted) return;
      const { page, problem, left } = checked(value) as { page?: JsonRecord; problem?: string; left?: readonly string[] };
      if (page) {
        tellLeft(view, left ?? []);
        isShown = true;
        wrong = undefined;
        void send(page);
      } else if (!isShown) refuse(new Error(`the view ${id}: ${problem}`));
      else if (problem !== wrong) {
        // The app keeps the page it has.
        wrong = problem;
        reportError(`oppi.mobile: the view ${id}`, new Error(problem), ctx);
      }
    };
    // In this run's own root, which acts as the person: what the plugin holds goes, and its `ctx` ends, when the run is over.
    const running = (async () => view.page({ ...standing.scope, page: name, draws: words, anyFile: true }, show, ctx))();
    running.catch(() => {});
    try {
      await Promise.race([running, refused, ended]);
      if (signal.aborted) return;
      if (!isShown) throw new Gone();
      failures = 0;
      // Nothing more to come: the page stays as it is.
      await Promise.race([refused, ended]);
    } catch (error) {
      if (signal.aborted || !isShown) throw error;
      reportError(`oppi.mobile: the view ${id}`, error, ctx);
      failures += 1;
      await Promise.race([sleep(Math.min(RARELY_MS, AGAIN_MS * 2 ** failures), ctx).catch(() => {}), ended]);
    } finally {
      end();
    }
  };
}

/** A page of ours, which looks after itself: what it holds, whose it is, and how often it tells. */
export const ownPage = (view: Checked, name: string, draws: readonly string[], chat?: string): Page =>
  async (ctx, tell) => {
    let isShown = false;
    await view.page({ ...(chat === undefined ? {} : scopeOf(parseChatId(chat))), page: name, draws }, (page) => {
      isShown = true;
      tell(page as JsonRecord);
    }, ctx);
    if (!isShown && !ctx.abortSignal?.aborted) throw new Gone();
  };

/** What stands beside a view's title, as an item of the app's index has it. */
export type Live = { readonly status?: JsonRecord; readonly tallies?: readonly JsonRecord[] };
const TONES: ReadonlySet<unknown> = new Set(["secondary", "accent", "success", "warning", "danger"]);
const LIVE_MAX = 40;
/** `given` as an index has it, null for nothing, or what is wrong with it. */
function liveOf(given: unknown): Live | null | { readonly problem: string } {
  if (given === null) return null;
  if (typeof given !== "object" || given === undefined) return { problem: "is no object" };
  const { count, text, tone } = given as ViewLive;
  if (count !== undefined && !(Number.isSafeInteger(count) && count >= 0)) return { problem: "has a count that is no number of things" };
  if (text !== undefined && (typeof text !== "string" || text.length > LIVE_MAX || unseenInName(text) !== undefined)) return { problem: `has a text that isn't one line of at most ${LIVE_MAX} characters, all to be seen` };
  if (tone !== undefined && !TONES.has(tone)) return { problem: `has the tone ${JSON.stringify(tone)}, which there isn't` };
  const words = text?.trim();
  const colored = tone === undefined ? {} : { tone };
  if (count && words) return { tallies: [{ title: words, value: count, ...colored }] };
  return count || words ? { status: { text: words || String(count), ...colored } } : {};
}

/** The least time between two things a view's `live` tells one phone. */
const LIVE_PACE_MS = 1_000;

/**
 * Tells what is live of another plugin's `view` in chat `chat`, or in the sidebar, until `ctx` ends or the view is another;
 * null once there is nothing. Each run has a root of its own, as `principal`: one that fails, or is slow, is no other's trouble.
 */
export async function followLive(view: Checked, chat: string | undefined, { views, host }: Pick<Screens, "views" | "host">, principal: PiRoamPrincipal, ctx: Context, tell: (live: Live | null) => void): Promise<void> {
  const { live } = view;
  if (live === undefined) return;
  let wrong: string | undefined;
  const refuse = (words: string, error: unknown) => {
    if (words !== wrong) reportError(`oppi.mobile: what is live of the view ${view.id}`, error, ctx);
    wrong = words;
  };
  let last = 0;
  let waiting: { live: Live | null } | undefined;
  const send = async (now: Live | null, signal: AbortSignal) => {
    if (waiting) return void (waiting.live = now);
    const next = (waiting = { live: now });
    const wait = last + LIVE_PACE_MS - Date.now();
    if (wait > 0) await sleep(wait, ctx).catch(() => {});
    waiting = undefined;
    last = Date.now();
    if (!signal.aborted) tell(next.live);
  };
  for (let [failures, runs] = [0, 0]; ctx.abortSignal?.aborted !== true && views.value.get(view.id) === view; runs += 1) {
    try {
      // Each run after the first: one may end the moment it began, as with an agent that isn't there yet.
      if (runs > 0) await sleep(AGAIN_MS, ctx);
      await host.root(async (own) => {
        if (!(await views.hasNow(view, own))) throw new Gone();
        const standing = chat === undefined ? { scope: {} } : await chatFor(chat, own);
        const { signal, ended, end } = await attend(view, standing, views, own);
        try {
          const show = (given: ViewLive | null) => {
            if (signal.aborted) return;
            const now = liveOf(given);
            if (now !== null && "problem" in now) return refuse(now.problem, new Error(`It ${now.problem}.`));
            void send(now, signal);
          };
          await Promise.race([(async () => live(standing.scope, show, own))(), ended]);
          failures = 0;
          await ended;
        } finally {
          end();
        }
      }, ctx, { principal });
    } catch (error) {
      if (ctx.abortSignal?.aborted) return;
      if (isGone(error)) return tell(null);
      failures += 1;
      refuse(String(error), error);
      await sleep(Math.min(RARELY_MS, AGAIN_MS * 2 ** failures) - AGAIN_MS, ctx).catch(() => {});
    }
  }
}
