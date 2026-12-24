// Which model provider a phone's person was asked about before a new session's first message. The app asks on the phone and
// says nothing of it here: before it starts a session without a chosen model it asks about the default `GET /models`
// marks, and it sends what Quick Session took by itself as the chat opens, without asking again. So a session on another
// provider holds that message once: the app keeps it in the chat, and a tap on Send asks about the chat's own model.
//
// All of this but `sentBefore` is for an app that sends no `sharing`: a request with it is checked by `sharing.ts` instead,
// and never held.

import type { Ctx } from "@earendil-works/pi-roam/v1";
import type { Model, ModelChoice } from "./session.ts";

/** Phones and sessions remembered, the newest. Forgotten with an update of this plugin: a phone reads the models again at each new session. */
const MOST = 500;
function remember<T>(map: Map<string, T>, key: string, value: T): void {
  map.delete(key);
  map.set(key, value);
  if (map.size > MOST) map.delete(map.keys().next().value!);
}

/** The app's tries of one send, each under the same turn id. */
const TRIES = 2;
const told = new Map<string, Pick<Model, "thing" | "provider">>();
const held = new Map<string, { readonly turn: string | undefined; readonly tries: number }>();

/** A phone is its Pi Roam sign-in: what one device allowed says nothing for another. */
const phoneOf = ({ principal }: Pick<Ctx, "principal">) => {
  const { signIn, person } = principal as { signIn?: string; person?: string };
  return signIn ?? person ?? "";
};
const chatOf = (ctx: Pick<Ctx, "principal">, session: string) => `${phoneOf(ctx)} ${session}`;

/** The phone is told that `model` is the default, so the app asks about its provider. */
export function tellDefault(ctx: Ctx, model: Model | undefined): void {
  if (model) remember(told, phoneOf(ctx), model);
  else told.delete(phoneOf(ctx));
}

/** Whether the person was asked about the very login `choice` uses; with `model`, also about its provider by another login. */
export function askedAbout(ctx: Ctx, choice: ModelChoice, model?: Model): boolean {
  const asked = told.get(phoneOf(ctx));
  return asked !== undefined && (asked.thing === choice.provider || asked.provider === model?.provider);
}

export const holdFirst = (ctx: Ctx, session: string): void => remember(held, chatOf(ctx, session), { turn: undefined, tries: 0 });
export const letGo = (ctx: Ctx, session: string): boolean => held.delete(chatOf(ctx, session));

/** The newest turns phones sent. One sent again, as its answer was lost, is taken once by Roam: there is nothing to refuse. */
const sent = new Map<string, true>();
/** With the conversation: a session's main one can change, and Roam takes a turn once in each. */
const turnOf = (ctx: Ctx, session: string, conversation: string, turn: string) => `${chatOf(ctx, session)} ${conversation} ${turn}`;
export const markSent = (ctx: Ctx, session: string, conversation: string, turn: string): void => remember(sent, turnOf(ctx, session, conversation, turn), true);
export const sentBefore = (ctx: Ctx, session: string, conversation: string, turn: string | undefined): boolean => turn !== undefined && sent.has(turnOf(ctx, session, conversation, turn));

/** Whether this message, the app's `turn`, is one it sent by itself: the first, and the same once more when its answer was lost. */
export function holds(ctx: Ctx, session: string, turn: string | undefined): boolean {
  const before = held.get(chatOf(ctx, session));
  if (before === undefined) return false;
  if (before.tries > 0 && (turn === undefined || turn !== before.turn || before.tries >= TRIES)) {
    letGo(ctx, session);
    return false;
  }
  held.set(chatOf(ctx, session), { turn, tries: before.tries + 1 });
  return true;
}
