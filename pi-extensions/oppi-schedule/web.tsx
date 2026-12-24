// The plugin on the page: the list and a schedule.

import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { CalendarMonthIcon, thingPage } from "@earendil-works/pi-roam/v1/web";
import { ScheduleKind, SchedulesKind, SchedulesView, ScheduleView as ScheduleViewId } from "./contract.ts";
import { LIST_READ, ListView } from "./list-view.tsx";
import { messages } from "./messages.ts";
import { SCHEDULE_READ, ScheduleView } from "./schedule-view.tsx";

export default defineFacet((_host, self) => {
  thingPage(self, SchedulesKind, {
    title: messages.message("schedules"),
    icon: CalendarMonthIcon,
    views: [{ id: SchedulesView, title: messages.message("schedules"), area: "main", component: ListView, read: LIST_READ }],
  });
  thingPage(self, ScheduleKind, {
    title: messages.message("schedule"),
    icon: CalendarMonthIcon,
    views: [{ id: ScheduleViewId, title: messages.message("schedule"), area: "main", component: ScheduleView, read: SCHEDULE_READ }],
  });
  self.contribute(Translations, messages.translations);
});
