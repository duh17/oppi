import { invalid, isChordError, type MessageData } from "@earendil-works/pi-roam/v1";
import { messages } from "./messages.ts";

/** A refusal in words for whoever asked, a person on the page or an agent. */
export const refusal = (words: string) => invalid("args", words, { message: messages.message("refused", words) });
/** Roam and its parts refuse with the same code, where trying again may help. */
export const isRefusal = (error: unknown): boolean => isChordError(error) && (error.details as { message?: MessageData } | undefined)?.message?.namespace === messages.namespace;
