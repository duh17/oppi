// The tools with which a session's agents find, list and read other chats of this Pi: their kind, a switch at each place
// among Roam's other agent tools, off until a person turns it on; and what the tools' two halves say to each other. Data
// only: Roam's server, a session's worker and Roam's page load it.

import { admin, arr, bool, described, EpochMs, int, method, obj, opt, PersonId, Server, SessionId, type Static, str } from "@earendil-works/pi-roam/v1";
import { MANAGE, toolSwitches } from "@earendil-works/pi-roam/v1/harness";
import { chatsPlugin } from "./plugin.ts";

/** One for the three tools: a person decides once whether agents read other chats. */
export const CHATS_SWITCHES = ["read"] as const;
/** The switches that are off before anybody chose: all of them. */
export const ALL_OFF: ((typeof CHATS_SWITCHES)[number] | typeof MANAGE)[] = [...CHATS_SWITCHES, MANAGE];
export const CHATS_NAME = "Other chats";

const switches = toolSwitches(CHATS_SWITCHES, CHATS_NAME);
/** Turned only by who is Admin at the place: it decides for everybody's sessions there. So does taking a nearer one away. */
export const ChatsKind = chatsPlugin.thing("tools", {
  ...switches,
  make: { atLeast: admin },
  placeAtLeast: admin,
  ticks: { ...switches.ticks, edit: { ...switches.ticks.edit, atLeast: admin } },
  seed: { name: CHATS_NAME, input: { disabled: ALL_OFF } },
});

const Project = opt(described(str({ min: 1, max: 200 }), "Only chats right in this project: its name or its id."));
const Limit = opt(described(int({ min: 1, max: 50 }), "Default 20."));
const Mark = str({ min: 1, max: 300 });
export const Find = obj({
  words: described(str({ min: 1, max: 200 }), 'Whole words, twelve at most, all of them in one message or in the chat\'s name; "a phrase" in quotes; one thing OR another.'),
  project: Project,
  archived: opt(described(bool(), "Archived chats too. Default true.")),
  limit: Limit,
});
export type Find = Static<typeof Find>;
export const List = obj({
  project: Project,
  since: opt(described(str({ min: 1, max: 40 }), "Only chats last active since then: a date or time, ISO 8601.")),
  archived: opt(described(bool(), "The archived chats instead. Default false.")),
  limit: Limit,
});
export type List = Static<typeof List>;
export const Read = obj({
  chat: described(str({ min: 1, max: 100 }), "`id` of a chat from find or list."),
  around: opt(described(Mark, "`message` of something found or read: that one with those before and after it.")),
  cursor: opt(described(Mark, "`earlier` or `later` of the part before, for the next one.")),
  last: opt(described(int({ min: 1, max: 100 }), "How many messages. Default 20. Without `around` and `cursor`, the last ones.")),
  tools: opt(described(bool(), "With tool calls and what they gave, each cut to a few thousand characters. Default false.")),
});
export type Read = Static<typeof Read>;

/** `at`: when it was last active, or archived; of one found by what was said, when that was. */
const CHAT = { id: str(), name: str(), project: str(), archived: bool() };
/** `message` and `text`: the newest message with the words; none for one found by its name alone. */
export const FindAnswer = obj({ note: str(), chats: arr(obj({ ...CHAT, at: EpochMs, message: opt(Mark), text: opt(str()) })) });
export const ListAnswer = obj({ note: str(), chats: arr(obj({ ...CHAT, at: EpochMs, state: str() })) });
export const ReadAnswer = obj({ note: str(), chat: obj(CHAT), messages: arr(obj({ message: Mark, by: str(), at: EpochMs, text: str() })), earlier: opt(Mark), later: opt(Mark) });
export type FindAnswer = Static<typeof FindAnswer>;
export type ListAnswer = Static<typeof ListAnswer>;
export type ReadAnswer = Static<typeof ReadAnswer>;

/** Who wrote what led to a call, as Roam keeps it with each message: people, other sessions' agents, and whether a plugin did. */
export const Senders = obj({ people: arr(PersonId), sessions: arr(SessionId), plugins: bool() });
export type Senders = Static<typeof Senders>;

/** On Roam's server, for sessions' workers alone, which say what Roam's harness knows and no agent does: `senders`. A refusal carries words for the agent. */
export const ChatsAsk = chatsPlugin.remote("ask", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ session: SessionId }),
  methods: {
    find: method(obj({ request: Find, senders: Senders }), FindAnswer),
    list: method(obj({ request: List, senders: Senders }), ListAnswer),
    read: method(obj({ request: Read, senders: Senders }), ReadAnswer),
  },
});
