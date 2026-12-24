// What the calendar's views share: a run's mark, its words for a screen reader, and the line of one that runs often.

import { useMessages } from "@earendil-works/pi-roam/v1/web";
import type { Folded, Shown } from "./calendar-items.ts";
import styles from "./calendar.module.css";
import type { Run } from "./contract.ts";
import { messages, type Texts } from "./messages.ts";
import { StateIcon, useTimes } from "./parts.tsx";

type Times = ReturnType<typeof useTimes>;
export const wordOf = (run: Run | undefined, t: Texts) => t(run === undefined ? "upcoming" : run.quiet ? "quiet" : run.state);
/** "Vent check, Orchard › Greenhouse, Wednesday, December 23, 2026 at 7:45 AM, Done". */
export const labelOf = ({ schedule, at, run }: Shown, t: Texts, times: Times) => [schedule.name, schedule.place, times.long(at), wordOf(run, t)].join(", ");
/** How many runs a day of it has, as far as is known. */
const countOf = ({ ran, failed, coming, cut }: Folded, t: Texts) => t("ranComingLong", cut ? 0 : ran, failed, coming);
export const foldLabel = (fold: Folded, t: Texts, locale: string | undefined) => {
  const { schedule, day, state } = fold;
  return [schedule.name, schedule.place, new Intl.DateTimeFormat(locale, { dateStyle: "full" }).format(day.start), countOf(fold, t), state !== null && state !== "done" && t(state)].filter(Boolean).join(", ");
};

/** What came of a run; an empty ring for one to come. */
export const RunMark = ({ run }: { readonly run: Run | undefined }) => (run === undefined ? <i className={styles.ring} /> : <StateIcon state={run.state} quiet={run.quiet} />);
export const stateOf = (run: Run | undefined) => (run === undefined ? "coming" : run.quiet ? "quiet" : run.state);

/** That some failed, though it goes well again: where there is no room for how many. */
export const FailedMark = () => <span className={styles.failedMark}><StateIcon state="failed" quiet={false} /></span>;

type FoldLineProps = { readonly fold: Folded; readonly long?: boolean; readonly tabIndex?: number; readonly open: (what: { readonly kind: "fold"; readonly fold: Folded }, anchor: HTMLElement) => void };
export function FoldLine({ fold, long, tabIndex, open }: FoldLineProps) {
  const { t, locale } = useMessages(messages);
  const times = useTimes();
  const { schedule, ran, coming, state, failed, cut } = fold;
  // Red says that the last one failed; of others that did, only how many.
  const others = failed - (state === "failed" ? 1 : 0);
  return (
    <button type="button" className={styles.fold} tabIndex={tabIndex} data-state={state ?? "coming"} data-long={long || undefined} data-fold={fold.id} data-at={fold.day.key} aria-label={foldLabel(fold, t, locale)} onClick={(event) => open({ kind: "fold", fold }, event.currentTarget)}>
      {state !== null && (long || others === 0 || state !== "done" ? <StateIcon state={state} quiet={false} /> : <FailedMark />)}
      <span className={styles.name}>{schedule.name}</span>
      {long && <span className={styles.more}>{times.often(schedule.trigger)}</span>}
      {!long && others > 0 && <span className={`${styles.count} ${styles.failedCount}`}>{t("failedCount", failed)}</span>}
      {(long || !cut) && <span className={styles.count}>{long ? countOf(fold, t) : t("timesADay", ran || coming)}</span>}
    </button>
  );
}
