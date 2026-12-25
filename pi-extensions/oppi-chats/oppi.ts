// The object of the Oppi plugin (`oppi-roam`) that reads a person's chats: its `Chats`, declared again to the letter, as its
// README says ("Read a person's chats"). That plugin may be missing, switched off, older or reloaded at any moment.

import { arr, bool, EpochMs, int, method, obj, oneOf, opt, PersonId, plugin, Server, type Static, str } from "@earendil-works/pi-roam/v1";

const Mark = str({ min: 1, max: 300 });
const CHAT = { id: str(), name: str(), place: str(), placeName: str(), archived: bool(), private: oneOf("yes", "no", "unknown") };
const Found = obj({ ...CHAT, at: EpochMs, message: opt(Mark), text: opt(str()) });
const Result = obj({ found: arr(Found), said: bool() });
const Listed = obj({ ...CHAT, at: EpochMs, state: oneOf("idle", "working", "needs-you", "failed", "archived") });
const Part = obj({ chat: obj(CHAT), messages: arr(obj({ message: Mark, by: str(), at: EpochMs, text: str() })), earlier: opt(Mark), later: opt(Mark) });
export type Result = Static<typeof Result>;
export type Listed = Static<typeof Listed>;
export type Part = Static<typeof Part>;

export const Chats = plugin("oppi.mobile").remote("chats", {
  version: 1,
  params: {},
  hostAddress: () => Server(),
  admission: obj({ person: PersonId }),
  methods: {
    search: method(obj({ words: str({ min: 1, max: 200 }), chats: arr(str({ min: 1, max: 100 }), { max: 10_000 }), limit: opt(int({ min: 1, max: 100 })) }), Result),
    list: method(obj({ place: opt(str({ min: 1, max: 200 })), since: opt(EpochMs), before: opt(EpochMs), archived: opt(bool()), limit: opt(int({ min: 1, max: 1_000 })) }), arr(Listed)),
    read: method(obj({ chat: str({ min: 1, max: 100 }), around: opt(Mark), cursor: opt(Mark), last: opt(int({ min: 1, max: 100 })), tools: opt(bool()) }), Part),
  },
});
