// The plugin on Roam's own page.

import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { CalendarMonthIcon, CheckRow, requestForm } from "@earendil-works/pi-roam/v1/web";
import { switchesPage } from "@earendil-works/pi-roam/v1/web/harness";
import { Ask } from "./ask/contract.ts";
import { AskForm } from "./ask/form.tsx";
import { messages } from "./phone/messages.ts";
import { PairDevice } from "./phone/pair-request.ts";
import { PHONE_SWITCHES, PhoneKind } from "./phone/tool-kind.ts";

export default defineFacet((_host, self) => {
  self.contribute(Translations, messages.translations);
  requestForm(self, PairDevice);
  switchesPage(self, PhoneKind, {
    makeRow: CheckRow,
    title: messages.message("phoneTitle"),
    icon: CalendarMonthIcon,
    switches: PHONE_SWITCHES,
    note: messages.message("phoneNote"),
    hiddenLine: messages.message("phoneHidden"),
    labels: { ask: { label: messages.message("phoneAsk"), line: messages.message("phoneAskLine") } },
  });
  // Kept while Roam reads a request anew, so what somebody types stays.
  requestForm(self, Ask, AskForm, { keepDraft: true });
});
