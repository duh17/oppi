// The page of all schedules: a list, or a calendar of their runs. Which one, and what the calendar shows, is in the
// address, so Back and a reload keep it; an address that doesn't say shows what its person saw last.

import { Button, Heading, SegmentedControl, Text } from "@earendil-works/elanor-react";
import { bool, obj, oneOf } from "@earendil-works/pi-roam/v1";
import { AddIcon, plugin, type RouteShape, type ThingViewProps, useMessages, usePageSlot, useSheet } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useState } from "react";
import { Calendar } from "./calendar-view.tsx";
import type { SchedulesKind } from "./contract.ts";
import { ScheduleForm } from "./form.tsx";
import { type CalendarView, isDay } from "./layout.ts";
import { List } from "./list-view.tsx";
import { messages } from "./messages.ts";
import { useNarrow } from "./parts.tsx";
import styles from "./schedule.module.css";

export const SCHEDULES_READ = ["revision"] as const;

/** `on`: a day the calendar shows; none: today, whichever that is. */
export type Place = { readonly view: "list" } | { readonly view: CalendarView; readonly on: string | undefined };
export type SchedulesProps = ThingViewProps<typeof SchedulesKind, typeof SCHEDULES_READ, Place | undefined>;

export const PLACE: RouteShape<Place | undefined> = {
  parse: ([view, on, ...inner]) => {
    if (view === undefined) return { value: undefined, inner: [] };
    if (view === "list" && on === undefined) return { value: { view }, inner: [] };
    return (view === "week" || view === "day" || view === "month") && (on === undefined || isDay(on)) ? { value: { view, on }, inner } : undefined;
  },
  format: (place) => (place === undefined ? [] : place.view === "list" || place.on === undefined ? [place.view] : [place.view, place.on]),
};

const LastSeen = plugin("oppi.schedule").pageSlot("last-seen", {
  initial: { calendar: false, view: "week" as CalendarView },
  stored: { version: 1, schema: obj({ calendar: bool(), view: oneOf("week", "day", "month") }) },
});

export function SchedulesPage({ held, route }: SchedulesProps) {
  const { t } = useMessages(messages);
  const [last, setLast] = usePageSlot(LastSeen);
  const sheet = useSheet();
  const { page, narrow } = useNarrow();
  const [at, setAt] = useState<number>();
  const place: Place = route.value ?? (last.calendar ? { view: last.view, on: undefined } : { view: "list" });
  // Said in the address, so that Back comes to it also after the switch was used.
  useEffect(() => {
    if (route.value === undefined) route.replace(place);
  });
  const go = (to: Place, instead = false) => {
    setLast(to.view === "list" ? { ...last, calendar: false } : { calendar: true, view: to.view });
    if (instead) route.replace(to);
    else route.go(to);
  };
  const make = (time?: number) => {
    setAt(time);
    sheet.open("new");
  };
  return (
    <div ref={page} className={styles.page} data-schedules={place.view}>
      <div className={styles.head}>
        <div className={styles.titles}>
          <Heading level={1} size={2}>{t("schedules")}</Heading>
          {place.view === "list" && <Text className={styles.muted}>{t("subtitle")}</Text>}
        </div>
        <div className={styles.actions}>
          <SegmentedControl.Root aria-label={t("show")} value={[place.view === "list" ? "list" : "calendar"]} onValueChange={([to]) => to && go(to === "list" ? { view: "list" } : { view: last.view, on: undefined })}>
            <SegmentedControl.Item value="list">{t("list")}</SegmentedControl.Item>
            <SegmentedControl.Item value="calendar">{t("calendar")}</SegmentedControl.Item>
          </SegmentedControl.Root>
          <Button hierarchy="primary" iconStart={<AddIcon />} onClick={() => make()} data-main="" data-schedules-new="">{t("new")}</Button>
        </div>
      </div>
      {place.view === "list" ? <List held={held} narrow={narrow} /> : <Calendar held={held} view={place.view} on={place.on} go={go} make={make} />}
      {sheet.isOpen("new") && <ScheduleForm at={at} agents={async (workspace, ctx) => (await held.can.read?.agents({ workspace }, ctx)) ?? []} onClose={sheet.close} />}
    </div>
  );
}
