// A month: each day names what makes it unlike the others, and has one line for all the rest.

import { useMessages } from "@earendil-works/pi-roam/v1/web";
import { useLayoutEffect, useRef, useState } from "react";
import { type Folded, linesOn, needsOn, RARE, type Shown, worstOf } from "./calendar-items.ts";
import { FailedMark, FoldLine, labelOf, RunMark, stateOf } from "./calendar-parts.tsx";
import type { ViewProps } from "./calendar-view.tsx";
import styles from "./calendar.module.css";
import { type Day, keyOf, pick, timeAt } from "./layout.ts";
import { messages } from "./messages.ts";
import { StateIcon, useTimes } from "./parts.tsx";

const LINE = 22;
/** What a day's number and its edges take. */
const HEAD = 36;
/** What that day's new schedule is offered for. */
const MORNING = 9 * 60;

type Props = ViewProps & { readonly month: string; readonly narrow: boolean };

export function Month({ month, days, known, now, cursor, width, narrow, open, openDay, make }: Props) {
  const { t, locale } = useMessages(messages);
  const grid = useRef<HTMLDivElement>(null);
  const [room, setRoom] = useState(3);
  const weeks = days.length / 7;
  useLayoutEffect(() => {
    const element = grid.current!;
    const measure = () => setRoom(Math.max(1, Math.floor((element.clientHeight / weeks - HEAD) / LINE)));
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [weeks]);
  return (
    // biome-ignore lint/a11y/useSemanticElements: its rows share the height, which a table's don't
    <div className={styles.month} role="grid" aria-label={t("month")}>
      <div className={styles.weekdays} role="row">
        {days.slice(0, 7).map(({ key, start }) => <span key={key} role="columnheader" aria-label={new Intl.DateTimeFormat(locale, { weekday: "long" }).format(start)}>{new Intl.DateTimeFormat(locale, { weekday: narrow ? "narrow" : "short" }).format(start)}</span>)}
      </div>
      <div className={styles.weeks} ref={grid} role="rowgroup" style={{ gridTemplateRows: `repeat(${weeks}, minmax(${narrow ? 56 : HEAD + 3 * LINE}px, 1fr))` }}>
        {Array.from({ length: weeks }, (_, week) => (
          <div key={days[week * 7]!.key} className={styles.week} role="row">
            {days.slice(week * 7, week * 7 + 7).map((day) => (
              <MonthDay
                key={day.key}
                day={day}
                outside={!day.key.startsWith(month)}
                today={day.key === keyOf(now)}
                focusable={day.key === cursor.day}
                items={linesOn(known?.items ?? [], day)}
                folds={known?.folds.filter((fold) => fold.day.key === day.key) ?? []}
                room={room}
                wide={width / 7 > 170}
                {...{ now, narrow, open, openDay, make }}
              />
            ))}
          </div>
        ))}
      </div>
    </div>
  );
}

type DayProps = Pick<Props, "now" | "narrow" | "open" | "openDay" | "make"> & {
  readonly day: Day;
  readonly outside: boolean;
  readonly today: boolean;
  /** The keys are on this day: Tab goes through what is in it, and past the other days. */
  readonly focusable: boolean;
  readonly items: readonly Shown[];
  readonly folds: readonly Folded[];
  readonly room: number;
  readonly wide: boolean;
};

function MonthDay({ day, outside, today, focusable, items, folds, room, wide, now, narrow, open, openDay, make }: DayProps) {
  const { t, locale } = useMessages(messages);
  const times = useTimes();
  const words = new Intl.DateTimeFormat(locale, { dateStyle: "full" }).format(day.start);
  const number = <span className={styles.date}>{new Date(day.start).getDate()}</span>;
  const tabIndex = focusable ? 0 : -1;
  const marked = { "data-outside": outside || undefined, "data-today": today || undefined, "data-day": day.key };
  if (narrow) {
    // A phone's day has no room for names: marks for what needs somebody, as in the week's days above.
    const needs = needsOn({ items, folds }, day);
    const runs = items.filter((item) => item.at >= day.start).length + folds.reduce((sum, { ran, coming }) => sum + ran + coming, 0);
    return (
      // biome-ignore lint/a11y/useSemanticElements: as its grid
      <div role="gridcell" className={styles.monthDay} {...marked}>
        <button type="button" className={styles.monthButton} tabIndex={tabIndex} data-cell={day.key} data-at={day.key} aria-label={[t("openDay", words), t("runsOn", runs), ...needs.map((state) => t(state))].join(", ")} onClick={() => openDay(day.key)}>
          {number}
          <span className={styles.marks}>{needs.map((state) => <i key={state} data-state={state} />)}</span>
        </button>
      </div>
    );
  }
  const { shown, left } = pick<Shown | Folded>([...items, ...folds], room, RARE);
  const routine = left.every(({ weight }) => weight < RARE);
  // Of those that run often and went well since: they count as routine.
  const failed = left.reduce((sum, each) => ("day" in each ? sum + each.failed : sum), 0);
  const rest = t(routine ? "routine" : "moreRuns", left.length);
  const worst = worstOf(left);
  // Good news that nobody needs to read stays grey.
  const quiet = left.every((each) => !("run" in each) || each.run === undefined || each.run.quiet);
  const at = timeAt(day.key, MORNING, now) ?? (today ? nextToday(day, now) : undefined);
  return (
    // biome-ignore lint/a11y/useSemanticElements: as its grid
    <div role="gridcell" className={styles.monthDay} {...marked} data-at={day.key}>
      <button type="button" className={styles.monthCell} tabIndex={tabIndex} data-cell={day.key} data-at={day.key} aria-disabled={at === undefined} aria-label={at === undefined ? words : t("newAt", times.long(at))} onClick={() => at !== undefined && make(at)} />
      <button type="button" className={styles.dayNumber} tabIndex={tabIndex} aria-label={t("openDay", words)} onClick={() => openDay(day.key)}>{number}</button>
      {shown.map((each) =>
        "day" in each ? (
          <FoldLine key={each.id} fold={each} tabIndex={tabIndex} open={open} />
        ) : (
          <button key={each.id} type="button" className={styles.line} tabIndex={tabIndex} data-item={each.id} data-state={stateOf(each.run)} aria-label={labelOf(each, t, times)} onClick={(event) => open({ kind: "item", item: each }, event.currentTarget)}>
            {each.run && <RunMark run={each.run} />}
            <span className={styles.name}>{each.schedule.name}</span>
            {(wide || each.at < day.start) && <span className={styles.time}>{times.on(each.at, day.start, false)}</span>}
          </button>
        ),
      )}
      {left.length > 0 && (
        <button type="button" className={styles.line} tabIndex={tabIndex} data-daily="" data-calendar-rest="" aria-label={[rest, worst && t(worst), failed > 0 && t("failedCount", failed), words].filter(Boolean).join(", ")} onClick={(event) => open({ kind: "list", title: new Intl.DateTimeFormat(locale, { weekday: "long", day: "numeric", month: "long" }).format(day.start), items, folds }, event.currentTarget)}>
          {failed > 0 && <FailedMark />}
          {worst && <StateIcon state={worst} quiet={worst === "done" && quiet} />}
          <span className={styles.name}>{rest}</span>
          {failed > 0 && <span className={`${styles.count} ${styles.failedCount}`}>{t("failedCount", failed)}</span>}
        </button>
      )}
    </div>
  );
}

/** Once the morning is over: the next full quarter hour that is left of today. */
function nextToday({ key, end }: Day, now: number): number | undefined {
  const next = (Math.floor(now / 900_000) + 1) * 900_000;
  return next < end && keyOf(next) === key ? next : undefined;
}
