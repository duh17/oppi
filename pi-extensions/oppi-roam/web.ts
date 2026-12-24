// The plugin on Roam's own page.

import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { requestForm } from "@earendil-works/pi-roam/v1/web";
import { Ask } from "./ask/contract.ts";
import { AskForm } from "./ask/form.tsx";
import { messages } from "./phone/messages.ts";
import { PairDevice } from "./phone/pair-request.ts";

export default defineFacet((_host, self) => {
  self.contribute(Translations, messages.translations);
  requestForm(self, PairDevice);
  // Kept while Roam reads a request anew, so what somebody types stays.
  requestForm(self, Ask, AskForm, { keepDraft: true });
});
