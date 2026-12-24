// Every schedule its reader may see: when each runs, its next run and how the last one went. Opened at a place below
// Global, only those of that place.

import { Button, EmptyState, Heading, IconButton, Table, Text } from "@earendil-works/elanor-react";
import { NO_TIME } from "@earendil-works/pi-roam/v1";
import { ActionRow, AddIcon, CalendarMonthIcon, ChoiceRow, ErrorLine, MoreHorizIcon, RowList, RowSheet, type ThingViewProps, useAction, useLinks, useMessages, useSheet, useThing } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useMemo, useState } from "react";
import { type Entry, ScheduleKind, type SchedulesKind } from "./contract.ts";
import { ScheduleForm } from "./form.tsx";
import { messages } from "./messages.ts";
import { State, useNarrow, useTimes } from "./parts.tsx";
import styles from "./schedule.module.css";

export const LIST_READ = ["revision"] as const;

export function ListView({ held }: ThingViewProps<typeof SchedulesKind, typeof LIST_READ>) {
  const { t } = useMessages(messages);
  const { revision } = held.data;
  const read = held.can.read;
  const [entries, setEntries] = useState<readonly Entry[]>();
  const loading = useAction(held);
  const sheet = useSheet();
  const [chosen, choose] = useState<Entry>();
  const [showArchived, setShowArchived] = useState(false);
  const { page, narrow } = useNarrow();
  // biome-ignore lint/correctness/useExhaustiveDependencies: the revision says when to read again
  useEffect(() => {
    if (read === undefined) return;
    let current = true;
    void loading.overlap((ctx) => read.entries({}, ctx)).then((result) => {
      if (current && result.kind === "done") setEntries(result.value);
    });
    return () => {
      current = false;
    };
  }, [revision, read]);
  const { live, archived } = useMemo(() => {
    const sorted = [...(entries ?? [])].sort((a, b) => (a.definition.next || Number.MAX_VALUE) - (b.definition.next || Number.MAX_VALUE) || a.name.localeCompare(b.name));
    return { live: sorted.filter(({ definition }) => definition.status !== "archived"), archived: sorted.filter(({ definition }) => definition.status === "archived") };
  }, [entries]);
  const more = (entry: Entry) => {
    choose(entry);
    sheet.open("actions");
  };
  const Rows = narrow ? PhoneRows : TableRows;
  return (
    <div ref={page} className={styles.page} data-schedules="">
      <div className={styles.head}>
        <div className={styles.titles}>
          <Heading level={1} size={2}>{t("schedules")}</Heading>
          <Text className={styles.muted}>{t("subtitle")}</Text>
        </div>
        <Button hierarchy="primary" iconStart={<AddIcon />} onClick={() => sheet.open("new")} data-schedules-new="">{t("new")}</Button>
      </div>
      {entries === undefined ? (
        loading.error === undefined ? <Text>{t("loading")}</Text> : null
      ) : live.length === 0 ? (
        <EmptyState.Root>
          <EmptyState.Body>
            <EmptyState.Illustration><CalendarMonthIcon /></EmptyState.Illustration>
            <EmptyState.Copy>
              <EmptyState.Title level={2}>{t("none")}</EmptyState.Title>
              <EmptyState.Description>{t("noneMore")}</EmptyState.Description>
            </EmptyState.Copy>
          </EmptyState.Body>
        </EmptyState.Root>
      ) : (
        <Rows entries={live} more={more} />
      )}
      {archived.length > 0 && (
        <div className={styles.section}>
          <Button className={styles.start} hierarchy="tertiary" aria-expanded={showArchived} onClick={() => setShowArchived(!showArchived)}>{t("archivedCount", archived.length)}</Button>
          {showArchived && <Rows entries={archived} more={more} />}
        </div>
      )}
      <ErrorLine text={loading.error} />
      {sheet.isOpen("new") && <ScheduleForm onClose={sheet.close} />}
      {sheet.isOpen("actions") && chosen && <Actions entry={chosen} onClose={sheet.close} />}
    </div>
  );
}

type RowsProps = { readonly entries: readonly Entry[]; readonly more: (entry: Entry) => void };

function useNext() {
  const { t } = useMessages(messages);
  const times = useTimes();
  return ({ definition: { status, moved, waitsForOppi, next } }: Entry) => (status === "paused" ? t(waitsForOppi ? "fromOppiShort" : moved ? "movedShort" : "paused") : status === "archived" ? t("archived") : next === NO_TIME ? t("never") : times.moment(next));
}

function TableRows({ entries, more }: RowsProps) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const nextOf = useNext();
  const links = useLinks();
  return (
    <Table.Container className={styles.table}>
      <Table.Root>
        <Table.Head>
          <Table.Row>
            <Table.HeaderCell>{t("name")}</Table.HeaderCell>
            <Table.HeaderCell>{t("when")}</Table.HeaderCell>
            <Table.HeaderCell>{t("nextRun")}</Table.HeaderCell>
            <Table.HeaderCell>{t("lastRun")}</Table.HeaderCell>
            <Table.HeaderCell />
          </Table.Row>
        </Table.Head>
        <Table.Body>
          {entries.map((entry) => (
            <Table.Row key={entry.schedule} data-schedule={entry.name}>
              <Table.Cell measure={12}>
                <div className={styles.cell}>
                  <a className={styles.name} href={links.href({ kind: "thing", workspace: entry.workspace, thing: entry.schedule })}>{entry.name}</a>
                  <span className={styles.muted}>{entry.place}</span>
                </div>
              </Table.Cell>
              <Table.Cell measure={12}>{times.often(entry.definition.trigger)}</Table.Cell>
              <Table.Cell measure={10} className={styles.whole}>{nextOf(entry)}</Table.Cell>
              <Table.Cell measure={10} className={styles.whole}>
                {entry.last === null ? <span className={styles.muted}>{t("neverRan")}</span> : (
                  <div className={styles.cell}>
                    <State run={entry.last} />
                    <span className={styles.muted}>{times.moment(entry.last.at)}</span>
                  </div>
                )}
              </Table.Cell>
              <Table.Cell align="end">
                <IconButton aria-label={t("actionsFor", entry.name)} onClick={() => more(entry)}><MoreHorizIcon /></IconButton>
              </Table.Cell>
            </Table.Row>
          ))}
        </Table.Body>
      </Table.Root>
    </Table.Container>
  );
}

function PhoneRows({ entries, more }: RowsProps) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const nextOf = useNext();
  const links = useLinks();
  return (
    <RowList>
      {entries.map((entry) => (
        <ChoiceRow
          key={entry.schedule}
          Icon={CalendarMonthIcon}
          name={entry.name}
          description={<span className={styles.cell}><span>{times.often(entry.definition.trigger)}</span><span>{nextOf(entry)}</span>{entry.last && <State run={entry.last} />}</span>}
          href={links.href({ kind: "thing", workspace: entry.workspace, thing: entry.schedule })}
          more={{ label: t("actionsFor", entry.name), onChoose: () => more(entry) }}
        />
      ))}
    </RowList>
  );
}

const NOTHING = [] as const;

function Actions({ entry, onClose }: { readonly entry: Entry; readonly onClose: () => void }) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const links = useLinks();
  const hold = useThing(ScheduleKind, entry.workspace, entry.schedule as never, NOTHING);
  const action = useAction();
  const can = hold.kind === "ready" ? hold.held.can : undefined;
  const { status, moved } = entry.definition;
  const run = (work: Parameters<typeof action.run>[0]) => void action.run(work).then(({ kind }) => kind === "done" && onClose());
  return (
    <RowSheet Icon={CalendarMonthIcon} title={entry.name} line={times.often(entry.definition.trigger)} onClose={onClose}>
      {() => (
        <>
          <RowList>
            <ActionRow label={t("open")} plain href={links.href({ kind: "thing", workspace: entry.workspace, thing: entry.schedule })} />
            {can?.edit && status !== "archived" && !moved && <ActionRow label={t("runNow")} plain onChoose={() => run((ctx) => can.edit!.runNow({ request: crypto.randomUUID() }, ctx))} />}
            {can?.edit && status === "active" && <ActionRow label={t("pause")} plain onChoose={() => run((ctx) => can.edit!.setStatus({ status: "paused" }, ctx))} />}
            {can?.edit && status === "paused" && <ActionRow label={t("resume")} plain onChoose={() => run((ctx) => can.edit!.setStatus({ status: "active" }, ctx))} />}
            {can?.edit && <ActionRow label={t(status === "archived" ? "restore" : "archive")} plain onChoose={() => run((ctx) => can.edit!.setStatus({ status: status === "archived" ? "paused" : "archived" }, ctx))} />}
          </RowList>
          <ErrorLine text={action.error} />
        </>
      )}
    </RowSheet>
  );
}
