// A request as one card for the phone: which words are whose, and the print of all of it that a yes is given to.

import { createHash } from "node:crypto";
import { canonicalJson, type Json } from "../core/oppi.js";

/**
 * Names in `headline`, `source` and `facts` are others' words, an agent's too: they stand in quotes, on one line.
 * `context` and `verbatim` are the agent's own words. All else is ours.
 */
export type Card = {
  readonly request: string;
  /** Of this type's card and of what a yes to it does: raised when either changes its meaning. */
  readonly version: number;
  readonly type: string;
  readonly headline: string;
  readonly source: { readonly who: string; readonly place: string; readonly session?: string; readonly at: number };
  readonly facts: readonly { readonly label: string; readonly value: string }[];
  readonly context?: string;
  readonly verbatim?: { readonly title: string; readonly text: string };
  /** The word on the button. */
  readonly approve: string;
  /** Why it can't be approved on the phone. */
  readonly blocked?: string;
  readonly expiresAt: number;
};

/** The print of all `card` shows and of what a yes to it does (`act`): other when anything of either is. */
export const printOf = (card: Card, act: Json) => createHash("sha256").update(`oppi-card-v1\n${canonicalJson([card, act])}`).digest("base64url");
