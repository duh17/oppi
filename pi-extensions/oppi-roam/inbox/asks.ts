// A session's open questions in its chat on the phone, as the app's own Ask card (`extension_ui_request` and
// `extension_ui_settled` of Oppi's protocol, method `ask`): Roam's own questions and those of our kind (`ask/`). Ignoring
// the card declines the question. Requests that are no questions stay in the Inbox.

import { type Ctx, reportError, type RequestView } from "@earendil-works/pi-roam/v1";
import { pickedFiles } from "../ask/contract.ts";
import { askAnswer, askCard, askOf, questionAnswer, questionCard } from "../ask/phone.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { requestOf } from "../phone/cards.ts";
import { isGone } from "../phone/follow.ts";
import { parseChatId, sessionAt } from "../phone/session.ts";
import { knownTo } from "./known.ts";
import { answer, askedIn, type Inbox, openInbox, questionOf, readRequest, waitingNow } from "./requests.ts";

/**
 * For each person, why the last answer they sent to a question of our kind wasn't taken. An app from before
 * `capabilities.askAnswers` says of any such only "Couldn't confirm response", so the card that comes again says it. By
 * person, so it never grows.
 */
const refusals = new Map<unknown, { readonly request: string; readonly words: string }>();
const personOf = (ctx: Ctx) => (ctx.principal as { readonly person?: string } | undefined)?.person;

const cardOf = (view: RequestView, ctx: Ctx): JsonRecord[] => {
  const [question, ask] = [questionOf(view), askOf(view)];
  if (question) return [{ id: view.request, ...questionCard(question, view.why, view.raisedAt) }];
  const refusal = refusals.get(personOf(ctx));
  return ask ? [{ id: view.request, ...askCard(view.request, ask, { at: view.raisedAt, ...(refusal?.request === view.request ? { trouble: refusal.words } : {}) }) }] : [];
};

/** An open question's card, with the session and conversation key it is from. */
export type OpenQuestion = { readonly session: string; readonly conversation?: string; readonly raisedAt: number; readonly card: JsonRecord };
/** The cards of every session now, the oldest first: the app shows one at a time. */
export const askedNow = async (inbox: Inbox, ctx: Ctx): Promise<OpenQuestion[]> =>
  (await waitingNow(inbox, ctx))
    .flatMap((view) =>
      cardOf(view, ctx).flatMap((card) => ({
        session: askedIn(view) ?? "",
        ...(view.conversation?.key ? { conversation: view.conversation.key } : {}),
        raisedAt: view.raisedAt,
        card,
      })),
    )
    .filter(({ session }) => session !== "")
    .reverse();
/** Those of session `session` (or one subagent `<session>.<conversation>`). */
export const cardsNow = async (session: string, ctx: Ctx): Promise<JsonRecord[]> => {
  const target = parseChatId(session);
  const all = await askedNow(await openInbox(ctx), ctx);
  return all.flatMap((asked) => {
    if (target.kind === "subagent") {
      return asked.session === target.session && asked.conversation === target.conversation ? [asked.card] : [];
    }
    return asked.session === target.session ? [asked.card] : [];
  });
};

/** The open questions of the sessions right in place `place`. */
async function openIn(place: string, ctx: Ctx): Promise<OpenQuestion[]> {
  const all = await askedNow(await openInbox(ctx), ctx);
  const here = new Set<string>();
  await Promise.all(
    [...new Set(all.map(({ session }) => session))].map(async (session) => {
      try {
        if ((await sessionAt(ctx, session)).info.value.parent === place) here.add(session);
      } catch (error) {
        // Deleted since its question was read.
        if (!isGone(error)) throw error;
      }
    }),
  );
  return all.filter(({ session }) => here.has(session));
}
/** What `/attention` tells the app of place `place`: the cards of those it knows, each with its session. */
export function cardsIn(place: string, ctx: Ctx): Promise<JsonRecord[]> {
  const known = knownTo(ctx);
  return known.answer(async () => (await openIn(place, ctx)).flatMap(({ session, raisedAt, card }) => (known.has(String(card.id), raisedAt) ? [{ ...card, sessionId: session }] : [])));
}

/** The questions that were settled lately: a phone that was away may still show them as open. */
export const settledLately = async (inbox: Inbox, ctx: Ctx): Promise<{ id: string; session: string }[]> =>
  (await inbox.page({ closed: true, limit: 100 }, ctx)).rows.flatMap((view) => {
    const session = askedIn(view);
    return session !== undefined && (questionOf(view) ?? askOf(view)) !== undefined ? [{ id: view.request, session }] : [];
  });

/** What the requests a chat's entries tell of were about, each read once: a settled one changes no more. */
export class Settled {
  readonly #views = new Map<string, RequestView | undefined>();
  readonly about = (request: string): RequestView | undefined => this.#views.get(request);
  /** Reads those `entries` tell of that aren't known yet. One that can't be read keeps the words of its entry. */
  async learn(entries: readonly Entry[], ctx: Ctx): Promise<void> {
    const unknown = new Set(entries.flatMap((entry) => requestOf(entry) ?? []).filter((id) => !this.#views.has(id)));
    await Promise.all([...unknown].map(async (id) => void this.#views.set(id, await readRequest(id, ctx).catch(() => undefined))));
  }
}

/** `again` sends every open card once more: the app drops its cards when a run is stopped, or once it sent an answer. */
export type Cards = { again(): void; stop(): void };
/** Keeps a chat's cards by `send`. A failure costs the chat its cards, no more. */
export async function followCards(session: string, send: (frame: JsonRecord) => void, ctx: Ctx): Promise<Cards> {
  const failed = (error: unknown) => {
    if (!ctx.abortSignal?.aborted) reportError("oppi.mobile: a chat's questions", error, ctx);
  };
  try {
    const inbox = await openInbox(ctx);
    const watch = await inbox.revision.watch(ctx);
    let shown = new Set<string>();
    const known = knownTo(ctx);
    // One after another: each compares with what the one before showed.
    const tell = (anew = false) => known.next(() => compare(anew)).catch(failed);
    const compare = async (anew: boolean) => {
      const cards = await cardsNow(session, ctx);
      const open = new Set(cards.map(({ id }) => String(id)));
      for (const id of shown) if (!open.has(id)) send({ type: "extension_ui_settled", id });
      for (const card of cards) if (anew || !shown.has(String(card.id))) send({ type: "extension_ui_request", ...card });
      shown = open;
      known.add(open);
    };
    watch.start(async (call) => {
      if (call.kind === "value") await tell();
    });
    await tell();
    return {
      again: () => void tell(true),
      stop: () => void watch.stop(),
    };
  } catch (error) {
    failed(error);
    return { again: () => {}, stop: () => {} };
  }
}

/**
 * The app's `extension_ui_response`: the card's answer, or that it was ignored. `slow` is called before picked files are
 * read again, which may take a while. An app that sends a `requestId` waits for the result and says itself why it failed.
 */
export async function answerCard(session: string, { id, value, cancelled, requestId }: JsonRecord, ctx: Ctx, slow: () => void = () => {}): Promise<void> {
  const request = String(id);
  if (!(await cardsNow(session, ctx)).some((card) => card.id === request)) throw new Error("This question no longer waits for you.");
  if (cancelled === true || typeof value !== "string") return answer(request, undefined, "decline", ctx);
  const view = await readRequest(request, ctx);
  const ask = view && askOf(view);
  if (!ask) {
    const text = questionAnswer(value);
    return answer(request, undefined, text === undefined ? "decline" : { text }, ctx);
  }
  const reply = askAnswer(ask, value) ?? "decline";
  if (reply !== "decline" && pickedFiles(ask, reply).length > 0) slow();
  try {
    await answer(request, undefined, reply, ctx);
    refusals.delete(personOf(ctx));
  } catch (error) {
    // Not when the phone left meanwhile: that says nothing of the answer.
    if (requestId === undefined && error instanceof Error && !ctx.abortSignal?.aborted) refusals.set(personOf(ctx), { request, words: error.message });
    throw error;
  }
}
