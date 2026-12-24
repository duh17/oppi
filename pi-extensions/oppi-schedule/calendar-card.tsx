// The card that opens on something of the calendar: a run, a time to come, a day of a schedule that runs often, or the
// runs there was no room for. From a list it goes on to one of its runs, and back.

import { Button, ButtonLink } from "@earendil-works/elanor-react";
import { RequestInbox, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ArrowBackIcon, ErrorLine, Popover, type usePopup, useAction, useHeld, useLinks, useMessages, useThing } from "@earendil-works/pi-roam/v1/web";
import { type ReactNode, useEffect, useMemo, useState } from "react";
import { type Folded, type Known, type Shown, URGENT } from "./calendar-items.ts";
import { FoldLine, labelOf, RunMark, wordOf } from "./calendar-parts.tsx";
import { useCalendar } from "./calendar-read.ts";
import { useChats } from "./chats.ts";
import styles from "./calendar.module.css";
import { type CalendarSchedule, ScheduleKind } from "./contract.ts";
import { messages, whyOf } from "./messages.ts";
import { State, useTimes } from "./parts.tsx";
import type { SchedulesProps } from "./schedules-view.tsx";

export type Opened = { readonly kind: "item"; readonly item: Shown } | { readonly kind: "fold"; readonly fold: Folded } | { readonly kind: "list"; readonly title: string; readonly items: readonly Shown[]; readonly folds: readonly Folded[] };
type Props = {
  readonly popup: ReturnType<typeof usePopup>;
  readonly held: SchedulesProps["held"];
  readonly known: Known | undefined;
  readonly now: number;
  readonly what: Opened;
  readonly anchor: HTMLElement;
  /** Where the focus goes once it closes. */
  readonly back: () => HTMLElement | null;
};

export function CalendarCard({ popup, held, known, now, what, anchor, back }: Props) {
  const { t } = useMessages(messages);
  const [path, setPath] = useState<readonly Opened[]>([what]);
  const at = path.at(-1)!;
  const go = (to: Opened) => setPath([...path, to]);
  const close = () => popup.onOpenChange(false);
  // Read here, so that it goes on for a run opened from it.
  const folded = path.find((each) => each.kind === "fold")?.fold;
  const days = useMemo(() => folded && [folded.day], [folded]);
  const [day, setDay] = useState<Known>();
  const error = useCalendar(held, days, setDay, folded?.schedule.schedule);
  const newest = (item: Shown) => [...(known?.items ?? []), ...(day?.items ?? [])].find(({ id }) => id === item.id) ?? item;
  return (
    <Popover.Root popup={popup}>
      <Popover.Portal>
        <Popover.Positioner anchor={anchor} side="right" align="start" sideOffset={6} collisionPadding={12}>
          <Popover.Popup className={styles.card} finalFocus={back} data-calendar-card={at.kind}>
            {path.length > 1 && <Button className={styles.cardBack} hierarchy="tertiary" density="compact" iconStart={<ArrowBackIcon />} onClick={() => setPath(path.slice(0, -1))}>{t("back")}</Button>}
            {at.kind === "item" ? <ItemCard item={newest(at.item)} now={now} close={close} /> : at.kind === "fold" ? <FoldCard fold={known?.folds.find(({ id }) => id === at.fold.id) ?? at.fold} items={day?.items} error={error} go={go} close={close} /> : <ListCard {...at} go={go} />}
          </Popover.Popup>
        </Popover.Positioner>
      </Popover.Portal>
    </Popover.Root>
  );
}

function Head({ schedule }: { readonly schedule: CalendarSchedule }) {
  return (
    <div>
      <Popover.Title>{schedule.name}</Popover.Title>
      <Popover.Description>{schedule.place}</Popover.Description>
    </div>
  );
}

const NOTHING = [] as const;
/** What the reader may do with `schedule`; undefined until that is known, and where it is nothing. */
function useEdit({ workspace, schedule }: CalendarSchedule) {
  const hold = useThing(ScheduleKind, workspace, schedule as never, NOTHING);
  return hold.kind === "ready" ? hold.held.can.edit : undefined;
}

function ItemCard({ item: { run, schedule, at }, now, close }: { readonly item: Shown; readonly now: number; readonly close: () => void }) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const links = useLinks();
  const action = useAction();
  const edit = useEdit(schedule);
  const chatOf = useChats(edit, run === undefined ? [] : [run]);
  if (run === undefined)
    return (
      <>
        <Head schedule={schedule} />
        <div className={styles.facts}>
          <span>{times.moment(at)}</span>
          <span className={styles.muted}>{times.often(schedule.trigger)}</span>
        </div>
        <Foot schedule={schedule} edit={edit} close={close} />
      </>
    );
  const why = whyOf(t, run);
  const facts = [
    ...(run.startedAt > at + 60_000 ? [t("startedLate", times.moment(run.startedAt))] : []),
    ...(run.state === "working" ? [t("runningFor", times.lasted(now - run.workFrom))] : run.startedAt > 0 && run.endedAt > run.startedAt ? [run.workFrom - run.startedAt < 60_000 ? t("took", times.lasted(run.endedAt - run.startedAt)) : t("workedOf", times.lasted(run.endedAt - run.workFrom), times.lasted(run.endedAt - run.startedAt))] : []),
    ...(run.kind === "manual" ? [t("byHand")] : []),
  ];
  // As on the schedule's page: one that was put away runs no more, but for one that was put away by its only run.
  const again = edit && !schedule.moved && (schedule.status !== "archived" || schedule.trigger.type === "at") && run.state !== "starting" && run.state !== "working" && run.state !== "waiting";
  const chat = chatOf(run);
  return (
    <>
      <Head schedule={schedule} />
      <div className={styles.facts}>
        <State run={run} />
        <span>{times.moment(at)}</span>
        {facts.length > 0 && <span className={styles.muted}>{facts.join(" · ")}</span>}
      </div>
      {why && <p className={styles.words}>{why}</p>}
      {run.state === "waiting" && run.session && <Question session={run.session} />}
      {run.said && run.said !== why && run.reason !== "rights" && <p className={styles.words}>{run.said}</p>}
      <ErrorLine text={action.error} />
      <div className={styles.actions}>
        {chat === "open" && <ButtonLink hierarchy="primary" href={links.href({ kind: "workspace", workspace: run.session! })}>{t(run.state === "waiting" ? "answer" : "openSession")}</ButtonLink>}
        {chat === "away" && edit && (
          <Button hierarchy="primary" pending={action.pending} onClick={() => void action.run((ctx) => edit.restoreChat({ run: run.run }, ctx)).then((done) => done.kind === "done" && links.open({ kind: "workspace", workspace: done.value }))}>{t("restore")}</Button>
        )}
        {again && <Button hierarchy="secondary" pending={action.pending} onClick={() => void action.run((ctx) => edit.runNow({ request: crypto.randomUUID() }, ctx)).then(({ kind }) => kind === "done" && close())}>{t("runAgain")}</Button>}
        <ShowSchedule schedule={schedule} />
      </div>
    </>
  );
}

/** What the run in `session` asks, as the reader's own Inbox has it; nothing where it isn't in there. */
function Question({ session }: { readonly session: WorkspaceId }) {
  const inbox = useHeld(RequestInbox, {}, ["revision"]);
  const held = inbox.kind === "ready" ? inbox.held : undefined;
  const { overlap } = useAction(held);
  const [question, setQuestion] = useState("");
  // biome-ignore lint/correctness/useExhaustiveDependencies: the revision says when to read again
  useEffect(() => {
    if (held === undefined) return;
    let wanted = true;
    void overlap((ctx) => held.plain.actionablePage({ limit: 100 }, ctx)).then((page) => {
      // An older answer may come last.
      if (!wanted || page.kind !== "done") return;
      const input = page.value.rows.find(({ workspace }) => workspace === session)?.input as { readonly question?: string } | null | undefined;
      setQuestion(input?.question?.trim().split("\n")[0] ?? "");
    });
    return () => {
      wanted = false;
    };
  }, [held?.data.revision, session]);
  return question && <p className={styles.words}>{question}</p>;
}

function ShowSchedule({ schedule: { workspace, schedule } }: { readonly schedule: CalendarSchedule }) {
  const { t } = useMessages(messages);
  const links = useLinks();
  return <ButtonLink hierarchy="tertiary" href={links.href({ kind: "thing", workspace, thing: schedule })}>{t("showSchedule")}</ButtonLink>;
}

/** Of what is to come: its schedule, and to pause it. */
function Foot({ schedule, edit, close }: { readonly schedule: CalendarSchedule; readonly edit: ReturnType<typeof useEdit>; readonly close: () => void }) {
  const { t } = useMessages(messages);
  const action = useAction();
  return (
    <>
      <ErrorLine text={action.error} />
      <div className={styles.actions}>
        <ShowSchedule schedule={schedule} />
        {edit && schedule.status === "active" && <Button hierarchy="secondary" pending={action.pending} onClick={() => void action.run((ctx) => edit.setStatus({ status: "paused" }, ctx)).then(({ kind }) => kind === "done" && close())}>{t("pause")}</Button>}
      </div>
    </>
  );
}

function FoldCard({ fold, items, error, go, close }: { readonly fold: Folded; readonly items: readonly Shown[] | undefined; readonly error: string | undefined; readonly go: (to: Opened) => void; readonly close: () => void }) {
  const { t, locale } = useMessages(messages);
  const times = useTimes();
  const { schedule, day } = fold;
  const edit = useEdit(schedule);
  const coming = items?.filter(({ run }) => run === undefined) ?? [];
  return (
    <>
      <Head schedule={schedule} />
      <div className={styles.facts}>
        <span>{new Intl.DateTimeFormat(locale, { weekday: "long", day: "numeric", month: "long" }).format(day.start)}</span>
        <span className={styles.muted}>{times.often(schedule.trigger)}</span>
      </div>
      {coming.length > 0 && <span className={styles.muted}>{t("comingNext", coming.length, times.time(coming[0]!.at))}</span>}
      {/* As many as its line counts: one that waits stands by itself. */}
      {items === undefined ? <ErrorLine text={error} /> : <Rows items={items.filter(({ run }) => run !== undefined && run.state !== "waiting")} go={go} plain />}
      {fold.cut && <span className={styles.muted}>{t("historyCut")}</span>}
      <Foot schedule={schedule} edit={edit} close={close} />
    </>
  );
}

function ListCard({ title, items, folds, go }: Extract<Opened, { kind: "list" }> & { readonly go: (to: Opened) => void }) {
  return (
    <>
      <Popover.Title>{title}</Popover.Title>
      <Rows items={items} go={go}>
        {folds.map((fold) => <FoldLine key={fold.id} fold={fold} open={go} />)}
      </Rows>
    </>
  );
}

/** Runs to choose from: first those that need somebody. `plain`: all of one schedule, whose name is above them, the newest first. */
function Rows({ items, go, plain, children }: { readonly items: readonly Shown[]; readonly go: (to: Opened) => void; readonly plain?: boolean; readonly children?: ReactNode }) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const heavy = (item: Shown) => (item.weight >= URGENT ? 0 : 1);
  return (
    <div className={styles.rows}>
      {[...items].sort((a, b) => heavy(a) - heavy(b) || (plain ? b.at - a.at : a.at - b.at)).map((item) => (
        <button key={item.id} type="button" className={styles.rowItem} aria-label={labelOf(item, t, times)} data-item={item.id} onClick={() => go({ kind: "item", item })}>
          <span className={styles.rowTime}>{times.time(item.at)}</span>
          <RunMark run={item.run} />
          <span className={styles.name}>{plain ? wordOf(item.run, t) : item.schedule.name}</span>
          {!plain && <span className={styles.more}>{wordOf(item.run, t)}</span>}
        </button>
      ))}
      {children}
    </div>
  );
}
