// The question at the desktop: may this device pair? Data only: the server raises it, Roam's page draws it. Roam gives a
// request to signed-in people alone, so an agent's Roam tools can't answer it, and there is no command for it.

import { admin, obj, str } from "@earendil-works/pi-roam/v1";
import { oppiMobile } from "../plugin.ts";
import { inTwo, messages } from "./messages.ts";

export const PairDevice = oppiMobile.request("pair-device", {
  version: 1,
  /** `from`: the words of the app's own sheet about it, address and code. */
  input: obj({ device: str(), from: str() }),
  answer: obj({}),
  answeredBy: { atLeast: admin },
  title: messages.message("pairTitle"),
  // What the Pi says first: the name is the device's own words, and could look like the rest.
  describe: ({ device, from }) => `${from}: pair “${device}” with this Pi?`,
  // As long as the device itself waits.
  lasts: 2 * 60_000,
});

/** The number in a waiting device's `from`. */
export const codeIn = (from: string | undefined): string => /Code (\d{6})$/.exec(from ?? "")?.[1] ?? "";
/** When to say yes, by whether the waiting device shows its code itself: one that doesn't must not look as if it had been compared. */
export const sayYesOnly = (from: string | undefined, showsCode: boolean): string =>
  showsCode
    ? `Allow it only if your new device shows ${inTwo(codeIn(from))}.`
    : "Allow it only if your new device says it is waiting for approval. This device shows no code.";
