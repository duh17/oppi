import { invalid, isChordError, type MessageData, thingsMessages } from "@earendil-works/pi-roam/v1";
import { messages } from "./messages.ts";

/** A refusal in words for whoever asked, a person on the page or an agent. */
export const refusal = (words: string) => invalid("args", words, { message: messages.message("refused", words) });
/** Roam and its parts refuse with the same code, where trying again may help. */
export const isRefusal = (error: unknown): boolean => isChordError(error) && (error.details as { message?: MessageData } | undefined)?.message?.namespace === messages.namespace;
/** What a person is told in `error`, by us or by Roam's things; undefined: it has no words for them. */
export function wordsOf(error: unknown): string | undefined {
  const { message } = ((isChordError(error) && error.details) || {}) as { message?: MessageData };
  const texts = message && [messages, thingsMessages].find(({ namespace }) => namespace === message.namespace);
  return texts?.in(undefined).render(message as never);
}
export const AWAY = "Agents is just being switched on or off. Try again.";
/** Also said of an agent the asker may not see. */
export const NOT_OFFERED = "That agent isn't offered any more. Nothing was started.";
