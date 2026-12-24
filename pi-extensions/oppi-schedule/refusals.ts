// What a person is told when something they asked for is refused or fails.

import { isChordError, type MessageData, thingsMessages } from "@earendil-works/pi-roam/v1";
import { messages } from "./messages.ts";

/** A refusal in words written for whoever reads it. */
export class Refusal extends Error {}

/** The words for a person in `error`, ours or Roam's own. Undefined: it has none, and a person is not to read it. */
export function wordsOf(error: unknown): string | undefined {
  if (error instanceof Refusal) return error.message;
  const { message } = ((isChordError(error) && error.details) || {}) as { message?: MessageData };
  const texts = message && [messages, thingsMessages].find(({ namespace }) => namespace === message.namespace);
  return texts?.in(undefined).render(message as never);
}
