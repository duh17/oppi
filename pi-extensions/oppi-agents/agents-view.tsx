// The page of the agents: all of them as a list, or one.

import { Button, EmptyState, Heading, Notice, Text } from "@earendil-works/elanor-react";
import { PI_WORKSPACE } from "@earendil-works/pi-roam/v1";
import { SessionWorkspace } from "@earendil-works/pi-roam/v1/sessions";
import { ErrorLine, FolderIcon, type ThingViewProps, useAction, useLinks, useMessages, useRolePlaces, WarningIcon } from "@earendil-works/pi-roam/v1/web";
import { type MouseEvent, useEffect, useMemo, useState } from "react";
import { AgentView } from "./agent-view.tsx";
import styles from "./agents.module.css";
import type { Agent, Agents, AgentsKind } from "./contract.ts";
import { messages } from "./messages.ts";
import { Picture, type PictureOf, usePictures } from "./picture.tsx";
import { PLACE, type Place } from "./place.ts";
import { useWork, WorkingNow } from "./working-now.tsx";

export const AGENTS_READ = ["revision"] as const;
export type AgentsProps = ThingViewProps<typeof AgentsKind, typeof AGENTS_READ, Place>;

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
  if (agent !== undefined && found !== undefined)
    return <AgentView key={agent} agent={found.agents.find(({ id }) => id === agent)} agents={found.agents} held={held} pictureOf={pictureOf} project={project} choose={(chosen) => route.replace({ agent, project: chosen })} to={to} />;
  const subtitle = found?.agents.length !== 0 && <Text className={styles.muted}>{t("subtitle")}</Text>;
  return (
    <div className={styles.page} data-agents-page="">
      <div className={styles.lines}>
        <Heading level={1} size={2}>{t("agents")}</Heading>
        {work.length === 0 && subtitle}
      </div>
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
      {found === undefined ? !failed && <Text role="status">{t("loading")}</Text> : <List found={found} pictureOf={pictureOf} project={project} to={to} />}
    </div>
  );
}

type ListProps = Pick<Place, "project"> & { readonly found: Agents; readonly pictureOf: PictureOf; readonly to: LinkTo };

function List({ found: { agents, problem }, pictureOf, project, to }: ListProps) {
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
                <EmptyState.Description>{t("noneMore")}</EmptyState.Description>
              </EmptyState.Copy>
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
