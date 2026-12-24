// A session's open questions in its chat on the phone, as the app's own Ask card (`extension_ui_request` and
// `extension_ui_settled` of Oppi's protocol): a `select` for offered choices, an `input` for a written answer. Ignoring
// the card declines the question. Requests that are no questions stay in the Inbox.

import { type Ctx, reportError, type RequestView } from "@earendil-works/pi-roam/v1";
import type { Entry, JsonRecord } from "../core/oppi.js";
import { requestOf } from "../phone/cards.ts";
import { parseChatId } from "../phone/session.ts";
import { answer, askedIn, type Inbox, openInbox, questionOf, readRequest, waitingNow } from "./requests.ts";

const cardOf = (view: RequestView): JsonRecord[] => {
  const asked = questionOf(view);
  if (asked === undefined) return [];
  return [
    {
      id: view.request,
      title: asked.question,
      ...(view.why ? { message: view.why } : {}),
      ...(asked.choices ? { method: "select", options: asked.choices } : { method: "input", placeholder: "Your answer" }),
    },
  ];
};

/** An open question's card, with the session and conversation key it is from. */
export type OpenQuestion = { readonly session: string; readonly conversation?: string; readonly card: JsonRecord };
/** The cards of every session now, the oldest first: the app shows one at a time. */
export const askedNow = async (inbox: Inbox, ctx: Ctx): Promise<OpenQuestion[]> =>
  (await waitingNow(inbox, ctx))
    .flatMap((view) =>
      cardOf(view).flatMap((card) => ({
        session: askedIn(view) ?? "",
        ...(view.conversation?.key ? { conversation: view.conversation.key } : {}),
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

/** The questions that were settled lately: a phone that was away may still show them as open. */
export const settledLately = async (inbox: Inbox, ctx: Ctx): Promise<{ id: string; session: string }[]> =>
  (await inbox.page({ closed: true, limit: 100 }, ctx)).rows.flatMap((view) => {
    const session = askedIn(view);
    return session !== undefined && questionOf(view) !== undefined ? [{ id: view.request, session }] : [];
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
    // One after another: each compares with what the one before showed.
    let line: Promise<void> = Promise.resolve();
    const tell = (anew = false) => (line = line.then(() => compare(anew)).catch(failed));
    const compare = async (anew: boolean) => {
      const cards = await cardsNow(session, ctx);
      const open = new Set(cards.map(({ id }) => String(id)));
      for (const id of shown) if (!open.has(id)) send({ type: "extension_ui_settled", id });
      for (const card of cards) if (anew || !shown.has(String(card.id))) send({ type: "extension_ui_request", ...card });
      shown = open;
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

/** The app's `extension_ui_response`: the card's answer, or that it was ignored. */
export async function answerCard(session: string, { id, value, cancelled }: JsonRecord, ctx: Ctx): Promise<void> {
  const request = String(id);
  if (!(await cardsNow(session, ctx)).some((card) => card.id === request)) throw new Error("This question no longer waits for you.");
  await answer(request, undefined, cancelled === true || typeof value !== "string" ? "decline" : { text: value }, ctx);
}
