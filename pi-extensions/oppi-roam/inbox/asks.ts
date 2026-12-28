// A session's open questions in its chat on the phone, as the app's own Ask card (`extension_ui_request` and
// `extension_ui_settled` of Oppi's protocol, method `ask`): Roam's own questions and those of our kind (`ask/`). Ignoring
// the card declines the question. Any other request stands in its chat as a card of the transcript's (`phone/cards.ts`).

import { type Ctx, reportError, type RequestView } from "@earendil-works/pi-roam/v1";
import { pickedFiles } from "../ask/contract.ts";
import { asWritten } from "../ask/markdown.ts";
import { askAnswer, askCard, askOf, questionAnswer, questionCard } from "../ask/phone.ts";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { requestOf } from "../phone/cards.ts";
import { isGone } from "../phone/follow.ts";
import { type AsServer, parseChatId, sessionAt } from "../phone/session.ts";
import { isPrivate } from "./due.ts";
import { knownTo } from "./known.ts";
import { answer, askedIn, chatOfRequest, type Inbox, openInbox, questionOf, readerOf, readRequest, waitingNow } from "./requests.ts";

const cardOf = (view: RequestView, ctx: Ctx): JsonRecord[] => {
  const [question, ask] = [questionOf(view), askOf(view)];
  // The card reads Markdown, which only a session's agent writes.
  if (question) return [{ id: view.request, ...questionCard(askedIn(view) ? question : { ...question, question: asWritten(question.question) }, view.why, view.raisedAt) }];
  return ask ? [{ id: view.request, ...askCard(view.request, ask, { at: view.raisedAt }) }] : [];
};

/** An open question's card, with the session and conversation key it is from. */
export type OpenQuestion = { readonly session: string; readonly conversation?: string; readonly raisedAt: number; readonly card: JsonRecord };
/** The cards of every session now, the oldest first: the app shows one at a time. */
export const askedNow = async (inbox: Inbox, ctx: Ctx): Promise<OpenQuestion[]> =>
  (
    await Promise.all(
      (await waitingNow(inbox, ctx)).map(async (view) => {
        const cards = cardOf(view, ctx);
        const session = cards.length > 0 ? await chatOfRequest(view, ctx) : undefined;
        if (session === undefined) return [];
        return cards.map((card) => ({ session, ...(view.conversation?.key ? { conversation: view.conversation.key } : {}), raisedAt: view.raisedAt, card }));
      }),
    )
  )
    .flat()
    .reverse();
/** Those of session `session` (or one subagent `<session>.<conversation>`). */
export const cardsNow = async (session: string, ctx: Ctx, inbox?: Inbox): Promise<JsonRecord[]> => {
  const target = parseChatId(session);
  const all = await askedNow(inbox ?? (await openInbox(ctx)), ctx);
  return all.flatMap((asked) => {
    if (target.kind === "subagent") {
      return asked.session === target.session && asked.conversation === target.conversation ? [asked.card] : [];
    }
    return asked.session === target.session ? [asked.card] : [];
  });
};

/** `cards` of chat `chat` as the app gets them: with the mark of a project Pi Roam has as Private, whose words the app's own banner leaves out. */
export async function sentAs(chat: string, cards: readonly JsonRecord[], asServer: AsServer): Promise<readonly JsonRecord[]> {
  const marked = cards.length > 0 && (await asServer((root) => isPrivate(parseChatId(chat).session, root)).catch(() => true));
  return marked ? cards.map((card) => ({ ...card, isPrivate: true })) : cards;
}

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
export function cardsIn(place: string, ctx: Ctx, asServer: AsServer): Promise<JsonRecord[]> {
  const known = knownTo(ctx);
  return known.answer(async () => {
    const open = (await openIn(place, ctx)).flatMap(({ session, raisedAt, card }) => (known.has(String(card.id), raisedAt) ? [{ ...card, sessionId: session }] : []));
    // All are of sessions right in it.
    return [...(await sentAs(place, open, asServer))];
  });
}

/** What was settled lately, a chat's question with its session: a phone that was away may still show it as open. */
export const settledLately = async (inbox: Inbox, ctx: Ctx): Promise<{ id: string; session: string | undefined }[]> =>
  Promise.all((await inbox.page({ closed: true, limit: 100 }, ctx)).rows.map(async (view) => ({ id: view.request, session: questionOf(view) ?? askOf(view) ? await chatOfRequest(view, ctx) : undefined })));

/** What the requests a chat's entries tell of are about, each read once and, while it is open, again as it changes (`renew`). */
export class Settled {
  readonly #views = new Map<string, RequestView | undefined>();
  /** Of the open ones. */
  readonly #readers = new Map<string, () => Promise<RequestView | undefined>>();
  readonly about = (request: string): RequestView | undefined => this.#views.get(request);
  /** Reads those `entries` tell of that aren't known yet. One that can't be read keeps the words of its entry. */
  async learn(entries: readonly Entry[], ctx: Ctx): Promise<void> {
    const unknown = new Set(entries.flatMap((entry) => requestOf(entry) ?? []).filter((id) => !this.#views.has(id)));
    await Promise.all(
      [...unknown].map(async (id) => {
        const read = readerOf(id, ctx);
        const view = await read().catch(() => undefined);
        this.#views.set(id, view);
        if (view?.outcome === null) this.#readers.set(id, read);
      }),
    );
  }
  /** Reads the open ones again; answers those that stand otherwise now. */
  async renew(): Promise<ReadonlySet<string>> {
    const changed = new Set<string>();
    await Promise.all(
      [...this.#readers].map(async ([id, read]) => {
        const before = this.#views.get(id);
        // Not answered now: it may be the next time.
        const now = await read().catch(() => before);
        if (now?.outcome === null && now.youAnswered === before?.youAnswered && now.canAnswer === before?.canAnswer) return;
        // Gone, or not theirs to read any more: its card goes too.
        if (now?.outcome !== null) this.#readers.delete(id);
        this.#views.set(id, now);
        changed.add(id);
      }),
    );
    return changed;
  }
}

/** `again` sends every open card once more: the app drops its cards when a run is stopped, or once it sent an answer. */
export type Cards = { again(): void; stop(): void };
/** Keeps a chat's cards by `send`. A failure costs the chat its cards, no more. `changed`: told when any request is another. */
export async function followCards(session: string, send: (frame: JsonRecord) => void, ctx: Ctx, asServer: AsServer, changed: () => void = () => {}): Promise<Cards> {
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
      const cards = await cardsNow(session, ctx, inbox);
      const open = new Set(cards.map(({ id }) => String(id)));
      for (const id of shown) if (!open.has(id)) send({ type: "extension_ui_settled", id });
      for (const card of await sentAs(session, cards.filter(({ id }) => anew || !shown.has(String(id))), asServer)) send({ type: "extension_ui_request", ...card });
      shown = open;
      known.add(open);
    };
    watch.start(async (call) => {
      if (call.kind !== "value") return;
      changed();
      await tell();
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
 * The app's `extension_ui_response`: the card's answer, or that it was ignored, which declines any request of the chat. `slow` is called before picked files are
 * read again, which may take a while.
 */
export async function answerCard(session: string, { id, value, cancelled }: JsonRecord, ctx: Ctx, slow: () => void = () => {}): Promise<void> {
  const request = String(id);
  const isAsked = async () => (await cardsNow(session, ctx)).some((card) => card.id === request);
  const waits = async () => (await waitingNow(await openInbox(ctx), ctx)).some((view) => view.request === request && askedIn(view) === parseChatId(session).session);
  if (!(cancelled === true ? await waits() : false) && !(await isAsked())) throw new Error("This question no longer waits for you.");
  if (cancelled === true || typeof value !== "string") return answer(request, undefined, "decline", ctx);
  const view = await readRequest(request, ctx);
  const ask = view && askOf(view);
  if (!ask) {
    const text = questionAnswer(value);
    return answer(request, undefined, text === undefined ? "decline" : { text }, ctx);
  }
  const reply = askAnswer(ask, value) ?? "decline";
  if (reply !== "decline" && pickedFiles(ask, reply).length > 0) slow();
  await answer(request, undefined, reply, ctx);
}
