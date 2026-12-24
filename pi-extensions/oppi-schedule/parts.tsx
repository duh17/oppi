// What the list and a schedule's page share: a run's state, times in words, and the actions.

import { ErrorIcon, HistoryIcon, InboxIcon, PublishedWithChangesIcon, StopCircleIcon, TaskAltIcon, useMessages, useNarrowViewport } from "@earendil-works/pi-roam/v1/web";
import { useLayoutEffect, useMemo, useRef, useState } from "react";
import type { Run, Trigger } from "./contract.ts";
import { messages } from "./messages.ts";
import styles from "./schedule.module.css";
import { lasted, moment, often, span } from "./words.ts";

export function useTimes() {
  const { t, locale } = useMessages(messages);
  return useMemo(() => {
    return {
      often: (trigger: Trigger) => often(trigger, Date.now(), t, locale),
      // Where it wraps, it does so before the time, not before its AM.
      moment: (at: number) => moment(at, Date.now(), locale).replace(/ (?=[AP]M$)/, "\u00A0"),
      span: (ms: number) => span(ms, locale),
      lasted: (ms: number) => lasted(ms, locale),
      /** When what began `at` did, on a day that begins at `day`: "8:00 AM", of a day before "since Mon" or "since 2 Dec" while it goes on, and "Mon 8:00 AM" once it has `ended`. */
      on: (at: number, day: number, ended: boolean) => {
        const before = day - at < 5 * 86_400_000 ? ({ weekday: "short" } as const) : ({ day: "numeric", month: "short" } as const);
        const words = (options: Intl.DateTimeFormatOptions) => new Intl.DateTimeFormat(locale, options).format(at);
        return at >= day ? words({ timeStyle: "short" }) : ended ? words({ ...before, hour: "numeric", minute: "2-digit" }) : t("since", words(before));
      },
      time: (at: number) => new Intl.DateTimeFormat(locale, { timeStyle: "short" }).format(at),
      long: (at: number) => new Intl.DateTimeFormat(locale, { dateStyle: "full", timeStyle: "short" }).format(at),
    };
  }, [t, locale]);
}

/** Below this a page has no room for its table: 40rem, its padding included. */
const TABLE_PX = 640;
/** Whether the page in `page` has no room for a table. The sidebar beside it may take what the viewport has. */
export function useNarrow() {
  const viewport = useNarrowViewport();
  const page = useRef<HTMLDivElement>(null);
  const [narrow, setNarrow] = useState(false);
  useLayoutEffect(() => {
    const element = page.current;
    if (element === null) return;
    const measure = () => setNarrow(element.clientWidth < TABLE_PX);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, []);
  return { page, narrow: viewport || narrow };
}

const ICONS = { starting: PublishedWithChangesIcon, working: PublishedWithChangesIcon, waiting: InboxIcon, done: TaskAltIcon, failed: ErrorIcon, skipped: StopCircleIcon } as const;
/** The app's colours for the same meanings; the icon and the word say it too. */
const COLOURS = { starting: styles.working, working: styles.working, waiting: styles.waiting, done: styles.done, failed: styles.failed, skipped: styles.quiet } as const;

export function StateIcon({ state, quiet }: Pick<Run, "state" | "quiet">) {
  const Icon = ICONS[state] ?? HistoryIcon;
  return <span className={`${styles.state} ${quiet ? styles.quiet : COLOURS[state]}`}><Icon /></span>;
}

export function State({ run }: { readonly run: Run }) {
  const { t } = useMessages(messages);
  const Icon = ICONS[run.state] ?? HistoryIcon;
  return (
    <span className={`${styles.state} ${run.quiet ? styles.quiet : COLOURS[run.state]}`} data-schedule-state={run.state}>
      <Icon />
      {t(run.quiet ? "quiet" : run.state)}
    </span>
  );
}
