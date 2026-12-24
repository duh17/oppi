// The calendar of all schedules: what ran, how it went, and what comes, by week, day or month. This part holds what the
// views share: what the server answers, the time, the range and its title, the keys, and the card that opens on a run.

import { Button, Heading, IconButton, SegmentedControl } from "@earendil-works/elanor-react";
import { CalendarMonthIcon, ChevronLeftIcon, ChevronRightIcon, type Command, ErrorLine, useCommand, useMessages, usePopup } from "@earendil-works/pi-roam/v1/web";
import { type FocusEvent, type KeyboardEvent, type RefObject, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { Agenda } from "./calendar-agenda.tsx";
import { CalendarCard, type Opened } from "./calendar-card.tsx";
import { Grid } from "./calendar-grid.tsx";
import { atNow, type Known } from "./calendar-items.ts";
import { Month } from "./calendar-month.tsx";
import { useCalendar } from "./calendar-read.ts";
import styles from "./calendar.module.css";
import { addDays, type CalendarView, type Day, daysOf, keyOf, minuteOf, moved, weekStart } from "./layout.ts";
import { messages } from "./messages.ts";
import { schedulePlugin } from "./plugin.ts";
import type { Place, SchedulesProps } from "./schedules-view.tsx";

export const TODAY: Command = { id: schedulePlugin.id("calendar-today"), title: messages.message("calendarToday"), icon: CalendarMonthIcon, keys: ["t"] };
export const BACK: Command = { id: schedulePlugin.id("calendar-back"), title: messages.message("calendarBack"), icon: ChevronLeftIcon, keys: ["pageUp"], repeats: true };
export const FORWARD: Command = { id: schedulePlugin.id("calendar-forward"), title: messages.message("calendarForward"), icon: ChevronRightIcon, keys: ["pageDown"], repeats: true };

/** Narrower than this, seven days side by side can't be read. */
const NARROW = 600;

/** Where the keys are: in an hour of a day, on the run with `key` there, or else the nearest to `minute`. */
export type Cursor = { readonly day: string; readonly hour: number; readonly minute: number; readonly key?: string | undefined };
const cursorAt = (day: string, minute: number): Cursor => ({ day, hour: Math.floor(minute / 60), minute });

/** What each view gets. */
export type ViewProps = {
  readonly days: readonly Day[];
  readonly known: Known | undefined;
  /** `known` is of these days. */
  readonly ready: boolean;
  readonly now: number;
  readonly cursor: Cursor;
  readonly width: number;
  readonly open: (opened: Opened, anchor: HTMLElement) => void;
  readonly openDay: (day: string) => void;
  /** For a new schedule at a time to come. */
  readonly make: (at: number) => void;
};

type Props = Pick<SchedulesProps, "held"> & {
  readonly view: CalendarView;
  readonly on: string | undefined;
  /** `instead`: in place of the address there is. */
  readonly go: (to: Place, instead?: boolean) => void;
  readonly make: (at?: number) => void;
};

export function Calendar({ held, view, on, go, make }: Props) {
  const { t, locale } = useMessages(messages);
  const root = useRef<HTMLDivElement>(null);
  const width = useWidth(root);
  const narrow = width > 0 && width < NARROW;
  const showing = narrow && view === "week" ? "day" : view;
  const [found, setFound] = useState<Known>();
  const now = useNow(found?.ahead ?? 0);
  const today = keyOf(now);
  const first = useMemo(() => weekStart(locale), [locale]);
  const day = on ?? today;
  const days = useMemo(() => daysOf(view, day, first), [view, day, first]);
  const error = useCalendar(held, narrow && view === "day" ? daysOf("week", day, first) : days, setFound);
  const ready = found !== undefined && found.from <= days[0]!.start && found.to >= days.at(-1)!.end;
  const shown = useMemo(() => found && { ...found, items: atNow(found.items, now) }, [found, now]);

  // The keys stand somewhere in the range: at now, until they went anywhere.
  const [gone, setCursor] = useState<Cursor>();
  const cursor = gone ?? cursorAt(day, minuteOf(now));
  const at = days.some(({ key }) => key === cursor.day) ? cursor : { ...cursor, day };
  /** Whether to go to where the keys stand once it is drawn: the address, or the server, may bring it a moment later. */
  const wanted = useRef<{ readonly focus: boolean; from?: Element | null }>(undefined);
  const standing = useCallback(() => root.current?.querySelector<HTMLElement>("[data-stop][tabindex='0'], [data-cell][tabindex='0']"), []);
  useEffect(() => {
    const want = wanted.current;
    const stop = standing();
    if (want === undefined || !stop || stop.dataset.at?.split("T")[0] !== cursor.day) return;
    // Somebody went on elsewhere while the runs of the new days were on their way.
    const left = "from" in want && document.activeElement !== want.from && document.activeElement !== document.body;
    if (!left) {
      if (want.focus) stop.focus({ preventScroll: true });
      stop.scrollIntoView({ block: want.focus ? "nearest" : "center" });
      want.from = document.activeElement;
    }
    if (left || ready || view === "month") wanted.current = undefined;
  });
  const repeats = useRepeats();
  /** Goes to `to` with the keys, taking the range along. */
  const stand = (to: Cursor, turn = !days.some(({ key }) => key === to.day)) => {
    wanted.current = { focus: true };
    setCursor(to);
    // One held key is one step for Back.
    if (turn) go({ view, on: to.day }, repeats.current);
  };
  const page = (by: number, instead = false) => go({ view, on: moved(showing, day, by) }, instead);
  // A month shows days of those beside it: from one of these it is still the month shown that is turned.
  const pageByKey = (by: number) => stand({ ...at, day: moved(view, view !== "month" || at.day.startsWith(day.slice(0, 7)) ? at.day : day, by), key: undefined }, true);
  const toToday = (focus: boolean) => {
    // A phone's day has no cells to go to.
    if (!narrow) wanted.current = { focus };
    if (on !== undefined) go({ view, on: undefined });
    setCursor(cursorAt(today, minuteOf(now)));
  };
  useCommand(TODAY, () => toToday(true));
  useCommand(BACK, () => (narrow ? page(-1, repeats.current) : pageByKey(-1)));
  useCommand(FORWARD, () => (narrow ? page(1, repeats.current) : pageByKey(1)));
  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const target = event.target as HTMLElement;
    // A card's keys are its own, though it is this one's child.
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey || !event.currentTarget.contains(target)) return;
    const [from, hour] = target.closest<HTMLElement>("[data-at]")?.dataset.at?.split("T") ?? [];
    const step = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[event.key];
    if (from === undefined || step === undefined) return;
    event.preventDefault();
    const [aside, down] = step as [number, number];
    if (view === "month") return stand({ ...at, day: addDays(from, aside + 7 * down) });
    // From above the hours to where the keys were in them.
    if (hour === undefined) return stand({ ...at, day: from });
    if (aside !== 0) return stand({ ...at, day: addDays(from, aside), key: undefined });
    const stops = [...event.currentTarget.querySelectorAll<HTMLElement>(`[data-stop][data-at^="${from}T"]`)];
    // An hour that a run began in may have the focus from a press.
    const next = stops.includes(target) ? stops[stops.indexOf(target) + down] : down > 0 ? stops.find((stop) => cursorOf(stop).hour >= Number(hour)) : stops.findLast((stop) => cursorOf(stop).hour <= Number(hour));
    if (next !== undefined) stand(cursorOf(next));
  };
  /** Tab and the arrows go on from what was pressed. */
  const onFocus = ({ target }: FocusEvent<HTMLElement>) => {
    if (wanted.current !== undefined || !target.matches("[data-stop], [data-day] [data-at], [data-day] > button")) return;
    const to = target.matches("[data-stop]") ? cursorOf(target) : { ...at, day: target.closest<HTMLElement>("[data-day]")!.dataset.day! };
    if (to.day !== at.day || to.hour !== at.hour || to.key !== at.key) setCursor(to);
  };

  const popup = usePopup();
  const [opened, setOpened] = useState<{ readonly what: Opened; readonly anchor: HTMLElement; readonly turn: number }>();
  const open = (what: Opened, anchor: HTMLElement) => {
    setOpened({ what, anchor, turn: (opened?.turn ?? 0) + 1 });
    popup.onOpenChange(true);
  };
  const props: ViewProps = { days, known: shown, ready, now, cursor: at, width, open, openDay: (key) => go({ view: "day", on: key }), make };
  const views: readonly CalendarView[] = narrow ? ["day", "month"] : ["week", "day", "month"];
  return (
    // biome-ignore lint/a11y/noStaticElementInteractions: arrows go between the buttons in it
    <div className={styles.calendar} ref={root} onKeyDown={onKeyDown} onFocus={onFocus} data-schedules-calendar={showing} data-narrow={narrow || undefined}>
      <div className={styles.bar}>
        <div className={styles.title}>
          <Heading level={2} size={4} aria-live="polite" data-calendar-title="">{titleOf(showing, day, days, narrow, locale)}</Heading>
          {/* An empty calendar says why it is empty. */}
          {!ready && error === undefined ? <span className={styles.loading}>{t("loading")}</span> : ready && !(narrow && showing === "day") && isEmpty(found, days) && <span className={styles.muted}>{t(({ week: "nothingThatWeek", day: "nothingThatDay", month: "nothingThatMonth" } as const)[showing])}</span>}
        </div>
        <div className={styles.controls}>
          <Button hierarchy="secondary" onClick={() => toToday(false)} data-calendar-today="">{t("today")}</Button>
          <div className={styles.steps}>
            <IconButton density="default" aria-label={t(`${showing}Before`)} onClick={() => page(-1)}><ChevronLeftIcon /></IconButton>
            <IconButton density="default" aria-label={t(`${showing}After`)} onClick={() => page(1)}><ChevronRightIcon /></IconButton>
          </div>
          <SegmentedControl.Root aria-label={t("calendar")} value={[showing]} onValueChange={([to]) => to && go({ view: to as CalendarView, on: at.day === today ? undefined : at.day })}>
            {views.map((each) => <SegmentedControl.Item key={each} value={each}>{t(each)}</SegmentedControl.Item>)}
          </SegmentedControl.Root>
        </div>
      </div>
      <ErrorLine text={error} />
      {width === 0 ? null : showing === "month" ? <Month {...props} narrow={narrow} month={day.slice(0, 7)} /> : narrow ? <Agenda {...props} days={daysOf("week", day, first)} day={day} go={(key) => go({ view, on: key === today ? undefined : key })} /> : <Grid {...props} key={view} view={showing} />}
      {opened && <CalendarCard key={opened.turn} popup={popup} held={held} known={shown} now={now} what={opened.what} anchor={opened.anchor} back={() => (opened.anchor.isConnected ? opened.anchor : standing()) ?? null} />}
    </div>
  );
}

/** Where something the keys can stand on in the hours is. */
function cursorOf({ dataset }: HTMLElement): Cursor {
  const [day, hour] = dataset.at!.split("T") as [string, string];
  return { day, hour: Number(hour), minute: Number(dataset.minute), key: dataset.key };
}

/** Whether the last key that went down is held, and repeats: a command isn't told. */
function useRepeats(): RefObject<boolean> {
  const repeats = useRef(false);
  useEffect(() => {
    const listen = (event: globalThis.KeyboardEvent) => void (repeats.current = event.repeat);
    window.addEventListener("keydown", listen, true);
    return () => window.removeEventListener("keydown", listen, true);
  }, []);
  return repeats;
}

const isEmpty = ({ items, folds }: Known, days: readonly Day[]) => items.length === 0 && !folds.some((fold) => days.some(({ key }) => key === fold.day.key));

function titleOf(view: CalendarView, day: string, days: readonly Day[], narrow: boolean, locale: string | undefined): string {
  const [from, to] = [days[0]!.start, days.at(-1)!.start];
  const noon = days.find(({ key }) => key === day)!.start + 12 * 3_600_000;
  if (view === "day") return new Intl.DateTimeFormat(locale, { weekday: narrow ? "short" : "long", day: "numeric", month: narrow ? "short" : "long", year: "numeric" }).format(noon);
  if (view === "month") return new Intl.DateTimeFormat(locale, { month: "long", year: "numeric" }).format(noon);
  return new Intl.DateTimeFormat(locale, { day: "numeric", month: "long", year: "numeric" }).formatRange(from, to);
}

/** The server's time, by the minute. */
function useNow(ahead: number): number {
  const [here, setHere] = useState(Date.now);
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout>;
    const tick = () => {
      setHere(Date.now());
      timer = setTimeout(tick, 60_000 - ((Date.now() + ahead) % 60_000));
    };
    tick();
    return () => clearTimeout(timer);
  }, [ahead]);
  return here + ahead;
}

function useWidth(of: RefObject<HTMLElement | null>): number {
  const [width, setWidth] = useState(0);
  useLayoutEffect(() => {
    const element = of.current!;
    const measure = () => setWidth(Math.floor(element.clientWidth));
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [of]);
  return width;
}
