// A week or a day: the hours down, a column a day, and above them what runs too often to stand among them. For the keys
// and for screen readers they are two grids, each with one place that Tab comes to.

import { Button } from "@earendil-works/elanor-react";
import { NO_TIME } from "@earendil-works/pi-roam/v1";
import { useMessages } from "@earendil-works/pi-roam/v1/web";
import { type CSSProperties, type FocusEvent, type KeyboardEvent, type MouseEvent, type RefObject, useLayoutEffect, useMemo, useRef, useState } from "react";
import { type Folded, needsOn, onDay, type Shown, URGENT } from "./calendar-items.ts";
import { Needs, useHidden } from "./calendar-needs.tsx";
import { FoldLine, labelOf, RunMark, stateOf } from "./calendar-parts.tsx";
import type { ViewProps } from "./calendar-view.tsx";
import styles from "./calendar.module.css";
import { type Block, type Day, keyOf, layDay, minuteOf, nearest, timeAt } from "./layout.ts";
import { messages, whyOf } from "./messages.ts";
import { StateIcon, useTimes } from "./parts.tsx";

const HOUR = 56;
const GUTTER = 64;
const HOURS = Array.from({ length: 24 }, (_, hour) => hour);
/** How many schedules that run often have a line of their own before the rest is folded too. */
const LINES = 3;

/** A block with where the keys find it: under its true hour and minute, wherever there was room for it. */
type Placed = Block<Shown> & { readonly key: string; readonly hour: number; readonly minute: number };
const placed = (block: Block<Shown>, day: Day): Placed => {
  const [{ id, at }] = block.items as [Shown];
  const minute = at < day.start ? 0 : minuteOf(at);
  return { ...block, key: block.rest ? `+${id}` : id, minute, hour: Math.floor(minute / 60) };
};

export function Grid({ view, days, known, ready, now, cursor, width, open, openDay, make }: ViewProps & { readonly view: "week" | "day" }) {
  const { t, locale } = useMessages(messages);
  const times = useTimes();
  const today = keyOf(now);
  const column = (width - GUTTER) / days.length;
  const items = known?.items;
  const laid = useMemo(() => {
    const metrics = view === "day" ? { width: column - 12, hour: HOUR, block: 24, lane: 180, rest: 48 } : { width: column - 6, hour: HOUR, block: 24, lane: 62, rest: 30 };
    return days.map((day) => layDay(items ?? [], day, metrics).map((block) => placed(block, day)));
  }, [items, days, view, column]);
  const needs = useMemo(() => {
    // Each once, on the first of its days here.
    const counted = new Set<string>();
    return laid
      .flatMap((blocks, index) => blocks.flatMap(({ key, top, height, items }) => items.flatMap(({ id, weight }) => (weight < URGENT || counted.has(id) || !counted.add(id) ? [] : [{ id: key, day: days[index]!.key, top, bottom: top + height }]))))
      .sort((a, b) => a.top - b.top);
  }, [laid, days]);
  const scroller = useRef<HTMLDivElement>(null);
  const top = useRef<HTMLDivElement>(null);
  useOpening(scroller, top, days, ready, items, now);
  const { hidden, look } = useHidden(needs, scroller, top);
  const hourLabel = new Intl.DateTimeFormat(locale, { hour: "numeric" });
  const here = days.findIndex(({ key }) => key === today);
  const nowAt = (minuteOf(now) / 60) * HOUR;
  return (
    <div className={styles.scroller} ref={scroller} onScroll={look} data-calendar-scroller="" style={{ "--days": days.length } as CSSProperties}>
      <div className={styles.top} ref={top}>
        <Top {...{ view, days, today, cursor, open, openDay }} folds={known?.folds ?? []} marks={days.map((day) => (known ? needsOn(known, day) : []))} />
        <Needs needs={hidden.above} edge="above" scroller={scroller} />
      </div>
      {/* biome-ignore lint/a11y/useSemanticElements: a table's rows can't overlap as runs do */}
      <div className={styles.hours} role="grid" aria-label={t("hours")}>
        {HOURS.map((hour) => (
          <div key={hour} className={styles.hour} role="row">
            <span className={styles.hourName} role="rowheader" data-hidden={hour === 0 || (here >= 0 && Math.abs(minuteOf(now) - hour * 60) < 16) || undefined}><span>{hourLabel.format(new Date(2026, 0, 1, hour))}</span></span>
            {days.map((day, index) => (
              <Slot key={day.key} {...{ day, hour, now, cursor, make, open }} blocks={laid[index]!.filter((block) => block.hour === hour)} wide={view === "day"} tinted={view === "week" && index === here} />
            ))}
          </div>
        ))}
        {here >= 0 && (
          <>
            <span className={styles.nowTime} aria-hidden="true" style={{ insetBlockStart: nowAt }}>{times.time(now)}</span>
            <div className={styles.now} style={{ insetBlockStart: nowAt, "--column": here } as CSSProperties} data-calendar-now="" />
          </>
        )}
      </div>
      <div className={styles.bottom}><Needs needs={hidden.below} edge="below" scroller={scroller} /></div>
    </div>
  );
}

const dayWords = (at: number, locale: string | undefined) => new Intl.DateTimeFormat(locale, { weekday: "long", day: "numeric", month: "long" }).format(at);

/** An hour of a day with the runs that began in it. The keys stand on those, and on the hour itself only where there is none. */
function Slot({ day, hour, blocks, now, cursor, wide, tinted, make, open }: { readonly day: Day; readonly hour: number; readonly blocks: readonly Placed[]; readonly wide: boolean; readonly tinted: boolean } & Pick<ViewProps, "now" | "cursor" | "make" | "open">) {
  const stands = cursor.day === day.key && cursor.hour === hour;
  const same = blocks.find(({ key }) => key === cursor.key);
  const on = stands ? (same ?? blocks[nearest(blocks.map(({ minute }) => minute), cursor.minute)]) : undefined;
  return (
    // biome-ignore lint/a11y/useSemanticElements: as its grid
    <div className={styles.slot} role="gridcell" data-tinted={tinted || undefined}>
      <Cell {...{ day, hour, now, make }} stop={blocks.length === 0} focusable={stands && blocks.length === 0} />
      {blocks.map((block) => <Run key={block.key} {...{ block, day, wide, open }} focusable={block === on} />)}
    </div>
  );
}

/** What a press on an empty time makes. */
function Cell({ day, hour, now, stop, focusable, make }: { readonly day: Day; readonly hour: number; readonly now: number; readonly stop: boolean; readonly focusable: boolean } & Pick<ViewProps, "make">) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const [quarter, setQuarter] = useState<number>();
  const first = timeAt(day.key, hour * 60, now);
  const at = first === undefined || quarter === undefined ? first : timeAt(day.key, hour * 60 + quarter * 15, now);
  const quarterOf = ({ nativeEvent, currentTarget }: MouseEvent<HTMLButtonElement>) => Math.min(3, Math.max(0, Math.floor((nativeEvent.offsetY / currentTarget.clientHeight) * 4)));
  const cell = `${day.key}T${hour}`;
  const time = new Date(day.start);
  time.setHours(hour);
  return (
    <button
      type="button"
      className={styles.cell}
      tabIndex={focusable ? 0 : -1}
      data-cell={cell}
      data-at={cell}
      data-minute={hour * 60}
      data-stop={stop || undefined}
      aria-disabled={first === undefined}
      aria-label={first === undefined ? times.long(time.getTime()) : t("newAt", times.long(first))}
      onMouseMove={first === undefined ? undefined : (event) => setQuarter(quarterOf(event))}
      onMouseLeave={() => setQuarter(undefined)}
      onClick={(event) => {
        // From the keyboard it is the hour itself.
        const chosen = event.detail === 0 ? first : timeAt(day.key, hour * 60 + quarterOf(event) * 15, now);
        if (chosen !== undefined) make(chosen);
      }}
    >
      {quarter !== undefined && at !== undefined && <span className={styles.ghost} style={{ insetBlockStart: (new Date(at).getMinutes() / 60) * HOUR }}>+ {times.time(at)}</span>}
    </button>
  );
}

function Run({ block, day, wide, focusable, open }: { readonly block: Placed; readonly day: Day; readonly wide: boolean; readonly focusable: boolean } & Pick<ViewProps, "open">) {
  const { t, locale } = useMessages(messages);
  const times = useTimes();
  const { items, rest, top, height, left, width, key, hour, minute } = block;
  const item = items[0]!;
  const at = {
    style: { insetBlockStart: top - hour * HOUR, blockSize: height - 2, insetInlineStart: left, inlineSize: width - 2 },
    tabIndex: focusable ? 0 : -1,
    "data-key": key,
    "data-at": `${day.key}T${hour}`,
    "data-minute": minute,
    "data-stop": true,
  };
  if (rest) {
    const heaviest = items.reduce((one, other) => (other.weight > one.weight ? other : one));
    return (
      <button type="button" className={styles.rest} {...at} data-state={heaviest.weight >= URGENT ? heaviest.run?.state : items.every(({ run }) => run === undefined) ? "coming" : undefined} data-calendar-rest="" aria-label={`${t("moreRuns", items.length)}: ${items.map((each) => labelOf(each, t, times)).join("; ")}`} onClick={(event) => open({ kind: "list", title: dayWords(day.start, locale), items, folds: [] }, event.currentTarget)}>
        +{items.length}
      </button>
    );
  }
  const { run, schedule } = item;
  const words = run && (whyOf(t, run) || run.said);
  return (
    <button type="button" className={styles.run} {...at} data-item={item.id} data-state={stateOf(run)} data-wide={wide || undefined} data-slim={width < 104 || undefined} aria-label={labelOf(item, t, times)} onClick={(event) => open({ kind: "item", item }, event.currentTarget)}>
      {(run || wide) && <RunMark run={run} />}
      <span className={styles.name}>{schedule.name}</span>
      {wide && width > 300 && <span className={styles.more}>{[schedule.place, words].filter(Boolean).join(" · ")}</span>}
      <span className={styles.time}>{times.on(item.at, day.start, run !== undefined && run.endedAt !== NO_TIME)}</span>
    </button>
  );
}

type TopProps = Pick<ViewProps, "days" | "cursor" | "open" | "openDay"> & { readonly view: "week" | "day"; readonly today: string; readonly folds: readonly Folded[]; readonly marks: readonly ReturnType<typeof needsOn>[] };
/** The days' names, and the schedules that run often, a line each across the days. */
function Top({ view, days, today, cursor, folds, marks, open, openDay }: TopProps) {
  const { t, locale } = useMessages(messages);
  const [all, setAll] = useState(false);
  const [place, setPlace] = useState<{ readonly line: string; readonly day: string }>();
  const lines = useMemo(() => {
    const by = new Map<string, Folded[]>();
    for (const fold of folds) if (days.some(({ key }) => key === fold.day.key)) by.set(fold.schedule.schedule, [...(by.get(fold.schedule.schedule) ?? []), fold]);
    // Where something needs somebody first.
    return [...by.values()].sort((a, b) => Math.max(...b.map(({ weight }) => weight)) - Math.max(...a.map(({ weight }) => weight)));
  }, [folds, days]);
  const more = lines.length > LINES + 1;
  const shown = all || !more ? lines : lines.slice(0, LINES);
  const rows = [
    ...(view === "week" ? [{ line: "days", on: days.map(({ key }) => key) }] : []),
    ...shown.map((folds) => ({ line: folds[0]!.schedule.schedule as string, on: folds.map(({ day }) => day.key) })),
    ...(more ? [{ line: "more", on: [cursor.day] }] : []),
  ];
  if (rows.length === 0) return null;
  // Where Tab comes to: where the keys were last, or the day they are on in the hours.
  const at = rows.some(({ line, on }) => line === place?.line && on.includes(place.day)) ? place! : { line: rows[0]!.line, day: rows[0]!.on.includes(cursor.day) ? cursor.day : rows[0]!.on[0]! };
  const tab = (line: string, day: string) => (at.line === line && at.day === day ? 0 : -1);
  const onFocus = ({ target }: FocusEvent<HTMLElement>) => {
    const line = target.closest<HTMLElement>("[data-line]")?.dataset.line;
    if (line !== undefined) setPlace({ line, day: target.dataset.at! });
  };
  const onKeyDown = (event: KeyboardEvent<HTMLElement>) => {
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
    const target = event.target as HTMLElement;
    const table = [...event.currentTarget.querySelectorAll<HTMLElement>("[data-line]")].map((row) => [...row.querySelectorAll<HTMLElement>("button")]);
    const line = table.findIndex((row) => row.includes(target));
    const column = table[line]?.indexOf(target) ?? -1;
    const step = { ArrowLeft: [0, -1], ArrowRight: [0, 1], ArrowUp: [-1, 0], ArrowDown: [1, 0] }[event.key];
    if (step === undefined || column < 0) return;
    const day = (button: HTMLElement) => days.findIndex(({ key }) => key === button.dataset.at);
    const row = table[line + step[0]!];
    // Below its last line are the hours, which the calendar goes to.
    if (row === undefined && step[0] === 1) return;
    event.preventDefault();
    event.stopPropagation();
    (step[0] === 0 ? row![column + step[1]!] : row?.[nearest(row.map(day), day(target))])?.focus();
  };
  return (
    // biome-ignore lint/a11y/useSemanticElements: as the hours below it
    <div role="grid" aria-label={t("daysAndOften")} onFocus={onFocus} onKeyDown={onKeyDown}>
      {view === "week" && (
        <div className={styles.row} role="row" data-line="days">
          <span role="gridcell" />
          {days.map(({ key, start }, index) => (
            <div key={key} role="columnheader">
              <button type="button" className={styles.dayName} tabIndex={tab("days", key)} data-at={key} data-today={key === today || undefined} aria-label={[t("openDay", dayWords(start, locale)), ...marks[index]!.map((state) => t(state))].join(", ")} onClick={() => openDay(key)}>
                <span>{new Intl.DateTimeFormat(locale, { weekday: "short" }).format(start)}</span>
                <span className={styles.date}>{new Date(start).getDate()}</span>
                {marks[index]!.map((state) => <StateIcon key={state} state={state} quiet={false} />)}
              </button>
            </div>
          ))}
        </div>
      )}
      {shown.map((folds) => {
        const { schedule, name } = folds[0]!.schedule;
        return (
          <div key={schedule} className={styles.row} role="row" data-line={schedule} data-calendar-often={name}>
            <span role="rowheader" aria-label={name} />
            {days.map(({ key }) => {
              const fold = folds.find((each) => each.day.key === key);
              return <div key={key} role="gridcell">{fold && <FoldLine fold={fold} long={view === "day"} tabIndex={tab(schedule, key)} open={open} />}</div>;
            })}
          </div>
        );
      })}
      {more && (
        <div className={styles.row} role="row" data-line="more">
          <span role="gridcell" />
          <div className={styles.oftenMore} role="gridcell">
            <Button hierarchy="tertiary" density="compact" tabIndex={tab("more", cursor.day)} data-at={cursor.day} aria-expanded={all} onClick={() => setAll(!all)}>{all ? t("fewer") : t("moreOften", lines.length - LINES)}</Button>
          </div>
        </div>
      )}
    </div>
  );
}

/**
 * Opens the hours with now in the middle, or at the first run of another range. Going on from there keeps them where
 * they are, and where Back or a reload brings an earlier place back, that stays.
 */
function useOpening(scroller: RefObject<HTMLDivElement | null>, top: RefObject<HTMLDivElement | null>, days: readonly Day[], ready: boolean, items: readonly Shown[] | undefined, now: number) {
  /** Whether it has, or where it stands until the runs are here: the server's now comes with them. */
  const opened = useRef<true | number>(undefined);
  useLayoutEffect(() => {
    const element = scroller.current;
    const today = days.some(({ key }) => key === keyOf(now));
    if (element === null || opened.current === true || (!ready && (!today || opened.current !== undefined))) return;
    const moved = element.hasAttribute("data-restoring") || (opened.current !== undefined && element.scrollTop !== opened.current);
    if (moved) return void (opened.current = true);
    const earliest = Math.min(...days.flatMap((day) => onDay(items ?? [], day)).map(({ at }) => minuteOf(at)));
    const minute = today ? minuteOf(now) : Number.isFinite(earliest) ? earliest : 8 * 60;
    const seen = element.clientHeight - top.current!.offsetHeight;
    // Never past midnight: there the line of now sticks out below the hours, and once it goes the browser scrolls back, which would look like somebody had.
    element.scrollTop = Math.max(0, Math.min((minute / 60) * HOUR - (today ? seen / 2 : HOUR / 2), HOURS.length * HOUR - seen));
    opened.current = ready || element.scrollTop;
  });
}
