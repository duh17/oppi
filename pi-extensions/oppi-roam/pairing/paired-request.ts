// "New device" in Roam's Inbox: a phone or an iPad was paired with this Pi. Data only: `notices.ts` raises it for each one,
// the first too, which no phone could tell of, and does what is answered. Never shown on a phone (`onPhone`).

import { admin, obj, oneOf, str } from "@earendil-works/pi-roam/v1";
import { messages } from "../phone/messages.ts";
import { oppiMobile } from "../plugin.ts";

export const DevicePaired = oppiMobile.request("device-paired", {
  version: 1,
  /** `device`: its own word for itself. `at`: when, in words. */
  input: obj({ device: str(), at: str() }),
  // Roam's page draws a button for each, with these words.
  answer: obj({ done: oneOf("It's mine", "Unpair") }),
  answeredBy: { atLeast: admin },
  title: messages.message("pairedTitle"),
  // Our words first: the name could look like the rest.
  describe: ({ device, at }) => `Paired ${at}: “${device}”. Not you? Open this and press Unpair.`,
  // As long as a phone that isn't used stays paired (`UNUSED_MS`), and then some.
  lasts: 90 * 24 * 60 * 60_000,
});
