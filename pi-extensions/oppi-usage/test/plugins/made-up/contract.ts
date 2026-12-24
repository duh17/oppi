import { editor, obj, str } from "@earendil-works/pi-roam/v1";
import { ModelProvider, ProviderConfigView } from "@earendil-works/pi-roam/v1/providers";
import { madeUp } from "./plugin.ts";

export const label = madeUp.messages({ en: { configure: "Configure", provider: "Made-up provider" } });
export const MadeUpProvider = madeUp.thing("provider", {
  implements: ModelProvider,
  version: 1,
  make: { atLeast: editor, for: "people" },
  state: { config: ProviderConfigView },
  ticks: { configure: { label: label.message("configure"), gives: ["config"] } },
  input: obj({ is: str() }),
});
/** One that tells nothing of an address, as Pi Roam's own Radius. */
export const BareProvider = madeUp.thing("bare", { implements: ModelProvider, version: 1, make: { atLeast: editor, for: "people" }, ticks: {}, input: obj({ is: str() }) });
