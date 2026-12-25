// What other plugins may use of this one, on Pi Roam's server: the chats of the person they act for (README, "For other
// plugins"). Another plugin declares `Chats` again by name, to the letter. Data only.

import { arr, bool, EpochMs, int, method, obj, oneOf, opt, PersonId, Server, type Static, str } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "./plugin.ts";

/** Made here and only passed back: a message of one chat, or where a part of one ended. */
const Mark = str({ min: 1, max: 300 });

export const Search = obj({
  /** Whole words, all of them in one message or in the chat's name; a phrase in quotes; one thing `OR` another. Twelve words at most. */
  words: str({ min: 1, max: 200 }),
  /** The sessions to look in, by the `id` a list gave: these and no others, open or archived. One the person may not read is left out. */
  chats: arr(str({ min: 1, max: 100 }), { max: 10_000 }),
  /** Default 20. */
  limit: opt(int({ min: 1, max: 100 })),
});
export type Search = Static<typeof Search>;
export const List = obj({
  /** A place by its id or its name: only the chats right in it. */
  place: opt(str({ min: 1, max: 200 })),
  /** By when a chat was last active, or archived, as the list is sorted: no earlier than `since`, and before `before`. */
  since: opt(EpochMs),
  before: opt(EpochMs),
  /** The archived chats instead of the open ones. */
  archived: opt(bool()),
  /** Default 20. */
  limit: opt(int({ min: 1, max: 1_000 })),
});
export type List = Static<typeof List>;
export const Read = obj({
  chat: str({ min: 1, max: 100 }),
  /** The messages before and after one, by the `message` of a search or of a part. */
  around: opt(Mark),
  /** `earlier` or `later` of a part of this chat. Without either, the last messages. */
  cursor: opt(Mark),
  /** How many messages. Default 20. */
  last: opt(int({ min: 1, max: 100 })),
  /** With tool calls and what they gave, each cut. */
  tools: opt(bool()),
});
export type Read = Static<typeof Read>;

const CHAT = {
  /** The session's id; for a subagent's chat `<session>.<conversation>`. */
  id: str(),
  name: str(),
  /** The project it is right in, or Global; for an archived one the place a restore brings it back to. */
  place: str(),
  placeName: str(),
  archived: bool(),
  /**
   * Whether Private is set on the chat itself. What is set on the places above it, Pi Roam says. `unknown`: something else on
   * it closes it to agents, as an Agent to agent of its own, or this can't be read.
   */
  private: oneOf("yes", "no", "unknown"),
};
export const Chat = obj(CHAT);
export type Chat = Static<typeof Chat>;
/** `message` and `text`: the newest message that has the words, and `at` its time. One found by its name alone has neither, and `at` is when it was last active, or archived. */
export const Found = obj({ ...CHAT, at: EpochMs, message: opt(Mark), text: opt(str()) });
export type Found = Static<typeof Found>;
/** `said`: whether what was said was searched. Not while Pi Roam's index can't be read, or when it took too long: then only names were. */
export const Result = obj({ found: arr(Found), said: bool() });
export type Result = Static<typeof Result>;
export const Listed = obj({ ...CHAT, at: EpochMs, state: oneOf("idle", "working", "needs-you", "failed", "archived") });
export type Listed = Static<typeof Listed>;
export const Message = obj({ message: Mark, by: str(), at: EpochMs, text: str() });
export type Message = Static<typeof Message>;
/** `by`: who said it, in words. `earlier` and `later`: there is more on that side. The text is as it was stored, whatever a tool gave included. */
export const Part = obj({ chat: Chat, messages: arr(Message), earlier: opt(Mark), later: opt(Mark) });
export type Part = Static<typeof Part>;

/**
 * For people only: whoever holds it reads as themselves, and gets what they may read at that moment, asked of Pi Roam before
 * the read and again after it. A chat that isn't there and one that may not be read are refused alike. It wakes no session.
 * Archived chats come only to an owner of the Pi; anybody else gets the open ones, and no word of others. A search goes by
 * the chats it was given and nothing else, in what it finds, how many and in which order. Bounded: one call of a person's at
 * a time, half a minute at most, and none holds up Pi Roam or the phone; it ends when its caller is gone.
 */
export const Chats = oppiMobile.remote("chats", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ person: PersonId }),
  methods: { search: method(Search, Result), list: method(List, arr(Listed)), read: method(Read, Part) },
});
