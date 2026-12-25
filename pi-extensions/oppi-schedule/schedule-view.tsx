// One schedule: when it runs next, what it says, what to do with it, and its runs, each leading to its session.

import { Button, Heading, KeyValue, Table, Text } from "@earendil-works/elanor-react";
import { type Context, NO_TIME, type ThingId, type WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ErrorLine, type ThingViewProps, useAction, useLinks, useLocate, useMessages, useNames, useSheet } from "@earendil-works/pi-roam/v1/web";
import { useEffect, useState } from "react";
import { BookLink } from "./book-link.tsx";
import { useChats } from "./chats.ts";
import type { AgentNow, Definition, Run, RunId, ScheduleKind } from "./contract.ts";
import { ScheduleForm } from "./form.tsx";
import { messages, whyOf } from "./messages.ts";
import { State, useNarrow, useTimes } from "./parts.tsx";
import styles from "./schedule.module.css";

export const SCHEDULE_READ = ["name", "definition", "runs"] as const;

export function ScheduleView({ workspace, thing, held }: ThingViewProps<typeof ScheduleKind, typeof SCHEDULE_READ>) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const { name, definition, runs } = held.data;
  const { edit } = held.can;
  const action = useAction(held);
  const sheet = useSheet();
  const { status, next } = definition;
  const project = useProject(workspace, thing);
  const agent = useAgent(held.can.read, definition, runs[0]);
  const { page, narrow } = useNarrow();
  return (
    <div ref={page} className={styles.page} data-schedule-page="">
      <BookLink />
      <div className={styles.head}>
        <div className={styles.titles}>
          <Heading level={1} size={2}>{name}</Heading>
          <Text className={styles.muted}>{times.often(definition.trigger)}</Text>
        </div>
        <div className={styles.actions}>
          {edit && status !== "archived" && !definition.moved && <Button hierarchy="primary" pending={action.pending} onClick={() => void action.run((ctx) => edit.runNow({ request: crypto.randomUUID() }, ctx))}>{t("runNow")}</Button>}
          {edit && <Button hierarchy="secondary" onClick={() => void action.run((ctx) => edit.setStatus({ status: status === "paused" ? "active" : "paused", ...(definition.moved && project ? { movedTo: project.workspace } : {}) }, ctx))}>{t(status === "paused" ? "resume" : status === "active" ? "pause" : "restore")}</Button>}
          {edit && <Button hierarchy="secondary" onClick={() => sheet.open("edit")}>{t("edit")}</Button>}
        </div>
      </div>
      <ErrorLine text={action.error} />
      <KeyValue.Grid>
        <KeyValue.Key>{t("project")}</KeyValue.Key>
        <KeyValue.Value data-schedule-project="">{project?.name ?? "…"}</KeyValue.Value>
        {definition.agent !== null && (
          <>
            <KeyValue.Key>{t("agent")}</KeyValue.Key>
            <KeyValue.Value data-schedule-runs-as="">
              <div className={styles.cell}>
                {agent?.name ?? definition.agent.name}
                {agent !== undefined && (agent.cant === "" ? <span className={styles.muted}>{t("agentModelFrom", agent.model, agent.provider)}</span> : <span className={styles.failed}>{agent.cant}</span>)}
              </div>
            </KeyValue.Value>
          </>
        )}
        <KeyValue.Key>{t("nextRun")}</KeyValue.Key>
        <KeyValue.Value>{status === "paused" ? t(definition.waitsForOppi ? "fromOppi" : definition.moved ? "pausedMoved" : "paused") : status === "archived" ? t("archived") : next === NO_TIME ? t("never") : times.moment(next)}</KeyValue.Value>
        <KeyValue.Key>{t("late")}</KeyValue.Key>
        <KeyValue.Value>{definition.lateMs === 0 ? t("lateNever") : t("lateUpTo", definition.lateMs / 3_600_000)}</KeyValue.Value>
        <KeyValue.Key>{t("limit")}</KeyValue.Key>
        <KeyValue.Value>{times.span(definition.limitMs)}</KeyValue.Value>
      </KeyValue.Grid>
      <section className={styles.section}>
        <Heading level={2} size={4}>{t("prompt")}</Heading>
        <p className={styles.prompt}>{definition.prompt}</p>
      </section>
      <section className={styles.section}>
        <Heading level={2} size={4}>{t("history")}</Heading>
        {runs.length === 0 ? <Text className={styles.muted}>{t("noRuns")}</Text> : <History runs={runs} narrow={narrow} edit={edit} />}
      </section>
      {sheet.isOpen("edit") && edit && <ScheduleForm onClose={sheet.close} editing={{ workspace, thing, name, definition, change: edit.change }} agents={(_workspace, ctx) => edit.agents({}, ctx)} />}
    </div>
  );
}

/** How its agent stands now, asked again after a change and after each run; undefined: not known yet, or it has none. */
function useAgent(read: { readonly agentNow: (args: object, ctx: Context) => Promise<AgentNow | null> } | undefined, { agent, version }: Definition, last: Run | undefined): AgentNow | undefined {
  const { overlap } = useAction();
  const [now, setNow] = useState<AgentNow>();
  // biome-ignore lint/correctness/useExhaustiveDependencies: what of the schedule and its runs says when to ask again
  useEffect(() => {
    if (read === undefined || agent === null) return setNow(undefined);
    let wanted = true;
    void overlap((ctx) => read.agentNow({}, ctx)).then((answer) => {
      if (wanted && answer.kind === "done") setNow(answer.value ?? undefined);
    });
    return () => {
      wanted = false;
    };
  }, [read === undefined, agent?.id, version, `${last?.run} ${last?.state}`]);
  return now;
}

/** The project it lives in, also when it is opened from a place below; undefined until that is known. */
function useProject(workspace: WorkspaceId, thing: ThingId): { readonly workspace: WorkspaceId; readonly name: string } | undefined {
  const names = useNames();
  const at = useLocate({ kind: "thing", workspace, thing });
  if (at.kind !== "ready" || !("row" in at)) return undefined;
  const { path, row } = at;
  const home = path.find((each) => "from" in row && each.workspace === row.from) ?? path.at(-1);
  return home && { workspace: home.workspace, name: names.place(home.kind, home.name) };
}

type HistoryProps = {
  readonly runs: readonly Run[];
  /** There is no room for a table. */
  readonly narrow: boolean;
  readonly edit: ThingViewProps<typeof ScheduleKind, typeof SCHEDULE_READ>["held"]["can"]["edit"];
};

function History({ runs, narrow, edit }: HistoryProps) {
  const { t } = useMessages(messages);
  const times = useTimes();
  const links = useLinks();
  const action = useAction();
  const chatOf = useChats(edit, runs);
  const bringBack = async (run: RunId) => {
    const done = await action.run((ctx) => edit!.restoreChat({ run }, ctx));
    if (done.kind === "done") links.open({ kind: "workspace", workspace: done.value });
  };
  const parts = (run: Run) => ({
    when: (
      <div className={styles.cell}>
        {times.moment(run.at)}
        {run.kind === "manual" && <span className={styles.muted}>{t("byHand")}</span>}
      </div>
    ),
    said: whyOf(t, run) || run.said,
    session: {
      away: edit && <Button density="compact" hierarchy="tertiary" onClick={() => void bringBack(run.run)}>{t("restore")}</Button>,
      open: <a className={styles.link} href={links.href({ kind: "workspace", workspace: run.session! })}>{t("openSession")}</a>,
      none: null,
    }[chatOf(run) ?? "none"],
  });
  if (narrow)
    return (
      <>
        <ErrorLine text={action.error} />
        <ul className={styles.runs}>
          {runs.map((run) => {
            const { when, said, session } = parts(run);
            return (
              <li key={run.run} data-run={run.state}>
                <div className={styles.run}>{when}<State run={run} /></div>
                {said && <span className={styles.said}>{said}</span>}
                {session}
              </li>
            );
          })}
        </ul>
      </>
    );
  return (
    <>
      <ErrorLine text={action.error} />
      <Table.Container className={styles.table}>
        <Table.Root>
          <Table.Body>
            {runs.map((run) => {
              const { when, said, session } = parts(run);
              return (
                <Table.Row key={run.run} data-run={run.state}>
                  <Table.Cell measure={12} className={styles.whole}>{when}</Table.Cell>
                  <Table.Cell measure={10} className={styles.whole}><State run={run} /></Table.Cell>
                  <Table.Cell measure={16}><span className={styles.said}>{said}</span></Table.Cell>
                  <Table.Cell measure="nowrap" align="end">{session}</Table.Cell>
                </Table.Row>
              );
            })}
          </Table.Body>
        </Table.Root>
      </Table.Container>
    </>
  );
}
