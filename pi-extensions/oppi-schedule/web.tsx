// The plugin on the page: all schedules, as a list or a calendar, and one.

import { defineFacet, Translations } from "@earendil-works/pi-roam/v1";
import { CalendarMonthIcon, command, thingPage } from "@earendil-works/pi-roam/v1/web";
import { ScheduleKind, SchedulesKind, SchedulesView, ScheduleView as ScheduleViewId } from "./contract.ts";
import { BACK, FORWARD, TODAY } from "./calendar-view.tsx";
import { messages } from "./messages.ts";
import { SCHEDULE_READ, ScheduleView } from "./schedule-view.tsx";
import { PLACE, SCHEDULES_READ, SchedulesPage } from "./schedules-view.tsx";

export default defineFacet((_host, self) => {
  thingPage(self, SchedulesKind, {
    title: messages.message("schedules"),
    icon: CalendarMonthIcon,
    views: [{ id: SchedulesView, title: messages.message("schedules"), area: "main", component: SchedulesPage, read: SCHEDULES_READ, route: PLACE }],
  });
  thingPage(self, ScheduleKind, {
    title: messages.message("schedule"),
    icon: CalendarMonthIcon,
    views: [{ id: ScheduleViewId, title: messages.message("schedule"), area: "main", component: ScheduleView, read: SCHEDULE_READ }],
  });
  for (const each of [TODAY, BACK, FORWARD]) command(self, each);
  self.contribute(Translations, messages.translations);
});
