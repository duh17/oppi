// The calendar on a phone: the week as seven days to choose from, and the chosen one's runs in order. An hour grid has
// no room there for a name.

import { Text } from "@earendil-works/elanor-react";
import { NO_TIME } from "@earendil-works/pi-roam/v1";
import { useMessages } from "@earendil-works/pi-roam/v1/web";
import { useLayoutEffect, useRef } from "react";
import { needsOn, onDay, type Shown } from "./calendar-items.ts";
import { FoldLine, labelOf, RunMark, stateOf, wordOf } from "./calendar-parts.tsx";
import type { ViewProps } from "./calendar-view.tsx";
import styles from "./calendar.module.css";
import { goesOn, keyOf } from "./layout.ts";
import { messages, whyOf } from "./messages.ts";
import { useTimes } from "./parts.tsx";

export function Agenda({ days, day, known, now, open, go }: ViewProps & { readonly day: string; readonly go: (day: string) => void }) {
  const { t, locale } = useMessages(messages);
  const times = useTimes();
  const today = keyOf(now);
  const chosen = days.find(({ key }) => key === day)!;
  // What went on past midnight first.
  const items = [...(known?.items.filter((item) => goesOn(item, chosen)) ?? []), ...onDay(known?.items ?? [], chosen)];
  // Where something needs somebody first, as in the week.
  const folds = known?.folds.filter((fold) => fold.day.key === day).sort((a, b) => b.weight - a.weight) ?? [];
  const next = day === today ? items.findIndex(({ at }) => at > now) : -1;
  const list = useRef<HTMLUListElement>(null);
  const opened = useRef<string>(undefined);
  // Opens today at now, not where Back or a reload brings an earlier place back.
  useLayoutEffect(() => {
    const element = list.current;
    if (known === undefined || element === null || opened.current === day) return;
    opened.current = day;
    const mark = element.querySelector<HTMLElement>("[data-calendar-now]");
    if (!element.hasAttribute("data-restoring")) element.scrollTop = mark === null ? 0 : mark.offsetTop - element.offsetTop - element.clientHeight / 3;
  });
  const line = <li key="now" data-calendar-now="" className={styles.agendaNow} aria-hidden="true"><span>{times.time(now)}</span></li>;
  const row = (item: Shown) => {
    const { schedule, run, at } = item;
    return (
      <li key={item.id}>
        <button type="button" className={styles.agendaRow} data-item={item.id} data-state={stateOf(run)} aria-label={labelOf(item, t, times)} onClick={(event) => open({ kind: "item", item }, event.currentTarget)}>
          <span className={styles.rowTime}>{times.on(at, chosen.start, run !== undefined && run.endedAt !== NO_TIME)}</span>
          <span className={styles.agendaWords}>
            <span className={styles.name}>{schedule.name}</span>
            <span className={styles.more}>{(run && (whyOf(t, run) || run.said)) || schedule.place}</span>
          </span>
          <span className={styles.agendaState}>{run && !(run.state === "done") ? wordOf(run, t) : null}<RunMark run={run} /></span>
        </button>
      </li>
    );
  };
  return (
    <>
      <div className={styles.strip}>
        {days.map(({ key, start }) => {
          const needs = known ? needsOn(known, days.find((each) => each.key === key)!) : [];
          return (
            <button key={key} type="button" className={styles.stripDay} data-today={key === today || undefined} aria-current={key === day ? "date" : undefined} aria-label={[new Intl.DateTimeFormat(locale, { dateStyle: "full" }).format(start), ...needs.map((state) => t(state))].join(", ")} onClick={() => go(key)}>
              <span>{new Intl.DateTimeFormat(locale, { weekday: "narrow" }).format(start)}</span>
              <span className={styles.date}>{new Date(start).getDate()}</span>
              <span className={styles.marks}>{needs.map((state) => <i key={state} data-state={state} />)}</span>
            </button>
          );
        })}
      </div>
      {folds.map((fold) => <FoldLine key={fold.id} fold={fold} open={open} />)}
      {known !== undefined && items.length === 0 && folds.length === 0 ? <Text className={styles.muted}>{t("nothingThatDay")}</Text> : (
        <ul className={styles.agenda} ref={list}>
          {next < 0 ? [...items.map(row), ...(day === today ? [line] : [])] : [...items.slice(0, next).map(row), line, ...items.slice(next).map(row)]}
        </ul>
      )}
    </>
  );
}
