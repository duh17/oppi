// The plugin on Roam's own page.

import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { CalendarMonthIcon, CheckRow, InboxIcon, requestForm } from "@earendil-works/pi-roam/v1/web";
import { switchesPage } from "@earendil-works/pi-roam/v1/web/harness";
import { Ask } from "./ask/contract.ts";
import { AskForm } from "./ask/form.tsx";
import { canvasPart } from "./canvas/web.tsx";
import { iconsPage } from "./icons/web.tsx";
import { SessionFailed } from "./inbox/failed-request.ts";
import { NOTICE_SWITCHES, NoticesKind } from "./inbox/notice-kind.ts";
import { messages } from "./phone/messages.ts";
import { thingPage } from "./page/web.tsx";
import { NoticeForm } from "./pairing/notice-form.tsx";
import { DevicePaired } from "./pairing/paired-request.ts";
import { openInOppi } from "./pairing/open-in.tsx";
import { pairingPage } from "./pairing/web.tsx";
import { PairDevice } from "./phone/pair-request.ts";
import { PHONE_SWITCHES, PhoneKind } from "./phone/tool-kind.ts";

export default defineFacet((host, self) => {
  self.contribute(Translations, messages.translations);
  requestForm(self, PairDevice);
  requestForm(self, DevicePaired, NoticeForm);
  requestForm(self, SessionFailed);
  switchesPage(self, PhoneKind, {
    makeRow: CheckRow,
    title: messages.message("phoneTitle"),
    icon: CalendarMonthIcon,
    switches: PHONE_SWITCHES,
    note: messages.message("phoneNote"),
    hiddenLine: messages.message("phoneHidden"),
    labels: { ask: { label: messages.message("phoneAsk"), line: messages.message("phoneAskLine") } },
  });
  switchesPage(self, NoticesKind, {
    makeRow: CheckRow,
    title: messages.message("noticesTitle"),
    icon: InboxIcon,
    switches: NOTICE_SWITCHES,
    note: messages.message("noticesNote"),
    hiddenLine: messages.message("noticesHidden"),
    labels: { send: { label: messages.message("noticesSend"), line: messages.message("noticesSendLine") } },
  });
  iconsPage(host, self);
  pairingPage(self);
  openInOppi(host, self);
  thingPage(host, self, canvasPart(host));
  // Kept while Roam reads a request anew, so what somebody types stays.
  requestForm(self, Ask, AskForm, { keepDraft: true });
});
