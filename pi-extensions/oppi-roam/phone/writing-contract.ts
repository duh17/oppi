// Between Pi Roam's server and a session's worker: whether the session's chat has the guide (`writing-guide.ts`). Both
// load this file, so it holds data only.

import { method, nul, obj, Server, Session, SessionId, union } from "@earendil-works/pi-roam/v1";
import { ConversationKey } from "@earendil-works/pi-roam/v1/harness";
import { oppiMobile } from "../plugin.ts";

/** On the server, for a session's own worker. `guided`: the conversation that has the guide, null while none has. */
export const ChatWriting = oppiMobile.remote("chat-writing", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  state: { guided: union([ConversationKey, nul()]) },
  methods: {},
});

/** On a session's worker, for Pi Roam's server alone. */
export const WritingHeard = oppiMobile.remote("writing-heard", {
  version: 1,
  params: { session: SessionId },
  hostAddress: ({ session }) => Session({ session }),
  admission: obj({}),
  /** Answers once the worker knows that this conversation has the guide, so that its next request says it. */
  methods: { heard: method(obj({ conversation: ConversationKey }), nul()) },
});
