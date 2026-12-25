// What an agent that helps to set up Oppi may ask of the server: how far it is, and whether it may open the card. Never a
// code, a device's name or an answer to a device: those are the owner's, in the card. Data only: a session's worker, the
// server and the page load it.

import { arr, bool, method, obj, oneOf, opt, Server, SessionId, type Static, str } from "@earendil-works/pi-roam/v1";
import { Senders } from "../phone/tool-kind.ts";
import { oppiMobile } from "../plugin.ts";

export const SETUP_TOOLS = "oppi__setup";
export const STATUS_TOOL = `${SETUP_TOOLS}__status`;
export const OPEN_TOOL = `${SETUP_TOOLS}__open`;

/** `words` say what is there and what to do; `command` is to run once on this computer. */
export const Step = obj({ step: oneOf("address", "phone", "alerts"), state: oneOf("done", "next", "later"), words: str(), command: opt(str()), link: opt(str()) });
export type Step = Static<typeof Step>;
export const SetupStatus = obj({ steps: arr(Step), next: str() });

/** For a session's own worker. `senders`: who wrote what led to the call, as Roam keeps it. */
export const SetupHelp = oppiMobile.remote("setup-help", {
  version: 1,
  params: { session: SessionId },
  hostAddress: () => Server(),
  admission: obj({}),
  /** Whether the session is the machine owner's: nobody else's agents are told of these tools. */
  state: { on: bool() },
  methods: {
    status: method(obj({ senders: Senders }), SetupStatus),
    /** What the person sees in the card now. The card itself is the page's. */
    open: method(obj({ senders: Senders }), obj({ sees: str() })),
  },
});
