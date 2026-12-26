// The page of the agents: all of them as a list, or one.

import { Button, Collapsible, EmptyState, Heading, Notice, Text } from "@earendil-works/elanor-react";
import { PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { AddIcon, ChevronRightIcon, ErrorLine, FolderIcon, type ThingViewProps, useAction, useLinks, useMessages, useRolePlaces, useSheet, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { type MouseEvent, useEffect, useMemo, useState } from "react";
import { AgentForm, type Editing } from "./agent-form.tsx";
import { AgentView } from "./agent-view.tsx";
import styles from "./agents.module.css";
import type { Agent, Agents, AgentsKind } from "./contract.ts";
import { EXAMPLES } from "./examples.ts";
import { messages } from "./messages.ts";
import { Picture, type PictureOf, usePictures } from "./picture.tsx";
import { PLACE, type Place } from "./place.ts";
import { useWork, WorkingNow } from "./working-now.tsx";

export const AGENTS_READ = ["revision"] as const;
export type AgentsProps = ThingViewProps<typeof AgentsKind, typeof AGENTS_READ, Place>;

const FORM = "agent";
const MAKES_SESSION = { makes: SessionWorkspace } as const;

/** What a link to another place of this page takes. */
export type LinkTo = (place: Place) => { readonly href: string; readonly onClick: (event: MouseEvent) => void };

export function AgentsPage({ workspace, thing, held, route }: AgentsProps) {
  const { t } = useMessages(messages);
  const links = useLinks();
  const { agent, project } = route.value;
  const { revision } = held.data;
  const { see } = held.can;
  const loading = useAction(held);
  const { overlap } = loading;
  const [found, setFound] = useState<Agents>();
  const [again, setAgain] = useState(0);
  /** Where its reader may start sessions, live: another one there, such as a project just made, and the list is asked for anew. */
  const places = useRolePlaces(PI_WORKSPACE, MAKES_SESSION);
  const where = places.kind === "ready" ? places.rows.map(({ workspace }) => workspace).join() : "";
  // Other roles and names change without the revision, so each page that opens asks anew too.
  // biome-ignore lint/correctness/useExhaustiveDependencies: they say when to ask again
  useEffect(() => {
    if (see === undefined) return;
    let current = true;
    void overlap((ctx) => see.list({}, ctx)).then((result) => {
      if (current && result.kind === "done") setFound(result.value);
    });
    return () => {
      current = false;
    };
  }, [see, overlap, revision, where, agent, again]);
  const pictureOf = usePictures(held, found?.agents);
  const sheet = useSheet();
  const [editing, setEditing] = useState<Editing>({ agent: null, like: null });
  const change = held.can.edit;
  const act = useAction(held);
  const edit = (what: Editing) => {
    setEditing(what);
    sheet.open(FORM);
  };
  /** What is shown is asked for anew once `work` is done: an answer from before it no longer counts. */
  const doing = (work: Parameters<typeof act.run>[0]) => act.run(work).then(() => setAgain((now) => now + 1));
  const addExamples = () =>
    doing(async (ctx) => {
      const { models } = await change!.options({}, ctx);
      const ids: string[] = [];
      for (const { starts, ...fields } of EXAMPLES) ids.push((await change!.make({ request: `example:${fields.name}`, fields: { ...fields, model: models[0]?.id ?? "a/a", ...(starts ? { mayStart: starts.map((at) => ids[at]!) } : {}) } }, ctx)).agent);
    });
  const work = useWork(held) ?? [];
  const to: LinkTo = (place) => ({
    href: links.href({ kind: "thing", workspace, thing }, { kind: "piece", piece: PLACE.format(place) }),
    onClick: (event) => {
      // Any other press is the browser's: a new tab, a new window.
      if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      route.go(place);
    },
  });
  const failed = loading.error !== undefined && (
    <div className={styles.lines} data-agents-failed="">
      <ErrorLine text={loading.error} />
      <Button className={styles.start} hierarchy="secondary" onClick={() => setAgain(again + 1)}>{t("tryAgain")}</Button>
    </div>
  );
  const form = sheet.isOpen(FORM) && change !== undefined && found !== undefined && (
    <AgentForm
      workspace={workspace} editing={editing} can={change} agents={found.agents} picture={editing.agent === null ? null : pictureOf(found.agents.find(({ id }) => id === editing.agent))}
      onClose={(saved) => {
        sheet.close();
        setAgain((now) => now + 1);
        if (saved !== undefined && saved !== agent) route.go({ agent: saved, ...(project && { project }) });
      }}
    />
  );
  if (agent !== undefined && found !== undefined)
    return <>{form}<AgentView key={agent} agent={found.agents.find(({ id }) => id === agent)} agents={found.agents} held={held} pictureOf={pictureOf} project={project} choose={(chosen) => route.replace({ agent, project: chosen })} to={to} edit={edit} putAway={async (ctx) => { await change!.putAway({ agent, away: true }, ctx); setAgain(again + 1); }} /></>;
  const subtitle = found?.agents.length !== 0 && <Text className={styles.muted}>{t("subtitle")}</Text>;
  return (
    <div className={styles.page} data-agents-page="">
      {form}
      <div className={styles.lines}>
        <div className={styles.top}>
          <Heading level={1} size={2}>{t("agents")}</Heading>
          {found?.mayMake && <Button hierarchy={found.agents.length === 0 ? "primary" : "secondary"} iconStart={<AddIcon />} onClick={() => edit({ agent: null, like: null })} data-agent-make="">{t("newAgent")}</Button>}
        </div>
        {work.length === 0 && subtitle}
      </div>
      {found?.taken != null && (
        <Notice.Root semantic="information" live={false} data-agents-taken="">
          <Notice.Icon />
          <Notice.Title>{found.taken}</Notice.Title>
          <Notice.Actions><Notice.Action onClick={() => void doing((ctx) => change!.seen({}, ctx))}>{t("ok")}</Notice.Action></Notice.Actions>
        </Notice.Root>
      )}
      <ErrorLine text={act.error} />
      {failed}
      {work.length > 0 && (
        <>
          <WorkingNow work={work} agents={found?.agents ?? []} pictureOf={pictureOf} />
          {subtitle && (
            <div className={styles.lines} data-agents-all="">
              <Heading level={2} size={4}>{t("allAgents")}</Heading>
              {subtitle}
            </div>
          )}
        </>
      )}
      {found === undefined ? !failed && <Text role="status">{t("loading")}</Text> : <List found={found} pictureOf={pictureOf} project={project} to={to} addExamples={() => void addExamples()} adding={act.pending} />}
      {found !== undefined && found.away.length > 0 && (
        <Collapsible.Root className={styles.section}>
          <Collapsible.Trigger className={styles.fold} data-agents-away=""><ChevronRightIcon />{t("awayOnes", found.away.length)}</Collapsible.Trigger>
          <Collapsible.Panel>
            <ul className={styles.list}>
              {found.away.map(({ id, name }) => (
                <li key={id} className={styles.awayOne}>
                  <span className={styles.name}>{name}</span>
                  <Button density="compact" hierarchy="secondary" onClick={() => void doing((ctx) => change!.putAway({ agent: id, away: false }, ctx))} data-agent-back={id}>{t("bringBack")}</Button>
                </li>
              ))}
            </ul>
          </Collapsible.Panel>
        </Collapsible.Root>
      )}
    </div>
  );
}

type ListProps = Pick<Place, "project"> & { readonly found: Agents; readonly pictureOf: PictureOf; readonly to: LinkTo; readonly addExamples: () => void; readonly adding: boolean };

function List({ found: { agents, away, problem, mayMake }, pictureOf, project, to, addExamples, adding }: ListProps) {
  const { t } = useMessages(messages);
  return (
    <>
      {problem !== null && (
        <Notice.Root semantic="warning" live={false} data-agents-problem="">
          <Notice.Icon />
          <Notice.Title>{problem}</Notice.Title>
        </Notice.Root>
      )}
      {agents.length > 0 ? (
        <ul className={styles.list}>
          {agents.map((agent) => (
            <Row key={agent.id} agent={agent} picture={pictureOf(agent)} link={to({ agent: agent.id, ...(project && { project }) })} />
          ))}
        </ul>
      ) : (
        problem === null && (
          <EmptyState.Root data-agents-none="">
            <EmptyState.Body>
              <EmptyState.Copy>
                <EmptyState.Title level={2}>{t("none")}</EmptyState.Title>
                <EmptyState.Description>{t(mayMake ? "first" : "noneMore")}</EmptyState.Description>
              </EmptyState.Copy>
              {mayMake && away.length === 0 && <Button className={styles.start} hierarchy="secondary" pending={adding} onClick={addExamples} data-agents-examples="">{t("examples")}</Button>}
            </EmptyState.Body>
          </EmptyState.Root>
        )
      )}
    </>
  );
}

function Row({ agent, picture, link }: { readonly agent: Agent; readonly picture: Blob | null | undefined; readonly link: ReturnType<LinkTo> }) {
  const { t } = useMessages(messages);
  return (
    <li>
      <a className={styles.row} data-agent={agent.id} {...link}>
        <Picture picture={picture} size="medium" />
        <span className={styles.what}>
          <span className={styles.name}>{agent.name}</span>
          <span className={styles.purpose}>{agent.purpose}</span>
        </span>
        {agent.worksIn !== "" && (
          <span className={styles.where}>
            <FolderIcon aria-hidden="true" />
            <span><span className={styles.unseen}>{t("worksIn")}: </span>{agent.worksIn}</span>
          </span>
        )}
        {agent.cant !== null && <span className={styles.cant}><WarningIcon aria-hidden="true" /><span>{t("cant", agent.cant)}</span></span>}
      </a>
    </li>
  );
}
