import { arr, method, obj, plugin, Session, SessionId, unknown } from "@earendil-works/pi-roam/v1";
import { ConversationKey } from "@earendil-works/pi-roam/v1/harness";

/** On a session's worker: appends `entries` to one of its conversations, as they are, in one commit. */
export const Scribe = plugin("acme.scribe").remote("scribe", {
  version: 1,
  params: { session: SessionId },
  hostAddress: ({ session }) => Session({ session }),
  admission: obj({}),
  methods: { write: method(obj({ conversation: ConversationKey, entries: arr(unknown()) })) },
  ticks: { configure: { gives: ["write"] } },
});
