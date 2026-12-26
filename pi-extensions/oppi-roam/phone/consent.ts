// The newest turns phones sent, so that one sent again, as its answer was lost, is taken for the same.

import type { Ctx } from "@earendil-works/pi-roam/v1";

/** Forgotten with an update of this plugin. */
const MOST = 500;
const sent = new Set<string>();

/** A phone is its Pi Roam sign-in. With the conversation: a session's main one can change, and Roam takes a turn once in each. */
const turnOf = ({ principal }: Pick<Ctx, "principal">, session: string, conversation: string, turn: string) => {
  const { signIn, person } = principal as { signIn?: string; person?: string };
  return `${signIn ?? person ?? ""} ${session} ${conversation} ${turn}`;
};

export function markSent(ctx: Ctx, session: string, conversation: string, turn: string): void {
  const name = turnOf(ctx, session, conversation, turn);
  sent.delete(name);
  sent.add(name);
  if (sent.size > MOST) sent.delete(sent.values().next().value!);
}
export const sentBefore = (ctx: Ctx, session: string, conversation: string, turn: string | undefined): boolean => turn !== undefined && sent.has(turnOf(ctx, session, conversation, turn));
