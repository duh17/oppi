// "Failed" in the Inbox, on the phone and on Roam's page: a session of the person's that failed. Data only: the server
// raises it (`failures.ts`) and closes it when the session works again or the person opened it.

import { obj, oneOf, str, viewer } from "@earendil-works/pi-roam/v1";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";

export const SessionFailed = oppiMobile.request("session-failed", {
  version: 1,
  /** `session`: its name, in quotes that nothing in it closes. `error`: its first line. */
  input: obj({ session: str(), error: str() }),
  // Roam's page draws one button of it, with these words.
  answer: obj({ done: oneOf("Seen") }),
  answeredBy: { atLeast: viewer },
  title: messages.message("failedTitle"),
  // Our word first: a session's name is anybody's words.
  describe: ({ session, error }) => `Failed: ${session}. ${error}`,
  lasts: 30 * 24 * 60 * 60_000,
});
