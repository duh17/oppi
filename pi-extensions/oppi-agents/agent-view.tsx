// One agent: a new session with it, then what it is and may do.

import { Button, ButtonLink, Collapsible, EmptyState, Heading, KeyValue, Notice, Text } from "@earendil-works/elanor-react";
import type { Context, WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ArrowBackIcon, ChevronRightIcon, ConfirmPopover, useMessages } from "@earendil-works/pi-roam/v1/web";
import { type Editing, timeOf } from "./agent-form.tsx";
import styles from "./agents.module.css";
import type { AgentsProps, LinkTo } from "./agents-view.tsx";
import type { Agent } from "./contract.ts";
import { messages } from "./messages.ts";
import { NewSession } from "./new-session.tsx";
import { Picture, type PictureOf } from "./picture.tsx";

type AgentViewProps = {
  /** None: the list doesn't have it, or not for this reader. */
  readonly agent: Agent | undefined;
  readonly agents: readonly Agent[];
  readonly held: AgentsProps["held"];
  readonly pictureOf: PictureOf;
  readonly project: WorkspaceId | undefined;
  readonly choose: (project: WorkspaceId) => void;
  readonly to: LinkTo;
  readonly edit: (what: Editing) => void;
  readonly putAway: (ctx: Context) => Promise<void>;
};

export function AgentView({ agent, agents, held, pictureOf, project, choose, to, edit, putAway }: AgentViewProps) {
  const { t, locale } = useMessages(messages);
  const kept = project && { project };
  return (
    <div className={`${styles.page} ${styles.one}`} data-agent-page={agent?.id ?? ""}>
      <div><ButtonLink hierarchy="tertiary" density="compact" iconStart={<ArrowBackIcon />} {...to({ ...kept })}>{t("agents")}</ButtonLink></div>
      {agent === undefined ? (
        <EmptyState.Root>
          <EmptyState.Body>
            <EmptyState.Copy>
              <EmptyState.Title level={1}>{t("gone")}</EmptyState.Title>
              <EmptyState.Description>{t("goneMore")}</EmptyState.Description>
            </EmptyState.Copy>
          </EmptyState.Body>
        </EmptyState.Root>
      ) : (
        <>
          <div className={styles.head}>
            <Picture picture={pictureOf(agent)} size="large" moves />
            <div className={styles.lines}>
              <Heading level={1} size={2}>{agent.name}</Heading>
              {agent.purpose !== "" && <Text>{agent.purpose}</Text>}
              {agent.mayPutAway && (
                <div className={styles.acts}>
                  {agent.mayEdit && <Button density="compact" hierarchy="secondary" onClick={() => edit({ agent: agent.id, like: null })} data-agent-edit="">{t("edit")}</Button>}
                  {agent.mayEdit && <Button density="compact" hierarchy="tertiary" onClick={() => edit({ agent: null, like: agent.id })} data-agent-duplicate="">{t("duplicate")}</Button>}
                  <ConfirmPopover trigger={<Button density="compact" hierarchy="tertiary" data-agent-put-away="">{t("putAwayAct")}</Button>} title={t("putAwayAsk", agent.name)} text={t("putAwayWhat")} act={t("putAwayAct")} onConfirm={putAway} />
                </div>
              )}
            </div>
          </div>
          {agent.cant === null ? (
            <NewSession agent={agent} held={held} project={project} choose={choose} />
          ) : (
            <Notice.Root semantic="warning" live={false} data-agent-cant="">
              <Notice.Icon />
              <Notice.Title>{t("cant", agent.cant)}</Notice.Title>
            </Notice.Root>
          )}
          <Facts agent={agent} agents={agents} pictureOf={pictureOf} link={(id) => to({ agent: id, ...kept })} />
          {agent.instructions !== null && (
            <Collapsible.Root className={styles.section}>
              <Collapsible.Trigger className={styles.fold} data-agent-instructions=""><ChevronRightIcon />{t("instructions")}</Collapsible.Trigger>
              <Collapsible.Panel><p className={styles.instructions}>{agent.instructions}</p></Collapsible.Panel>
            </Collapsible.Root>
          )}
          {agent.changed !== null && <Text className={styles.muted} data-agent-changed="">{t("changed", agent.changed.by, timeOf(agent.changed.at, locale))}</Text>}
        </>
      )}
    </div>
  );
}

type FactsProps = Pick<AgentViewProps, "agents" | "pictureOf"> & { readonly agent: Agent; readonly link: (agent: string) => ReturnType<LinkTo> };

function Facts({ agent: { worksIn, tools, limits, mayStart, model, thinking }, agents, pictureOf, link }: FactsProps) {
  const { t } = useMessages(messages);
  const list = (each: readonly string[]) => each.filter(Boolean).join(" · ");
  return (
    <KeyValue.Grid className={styles.facts}>
      {worksIn !== "" && <><KeyValue.Key>{t("worksIn")}</KeyValue.Key><KeyValue.Value>{worksIn}</KeyValue.Value></>}
      {tools.length > 0 && <><KeyValue.Key>{t("canDo")}</KeyValue.Key><KeyValue.Value className={styles.lines}><span>{list(tools)}</span>{limits !== null && <span className={styles.muted} data-agent-limits="">{limits}</span>}</KeyValue.Value></>}
      {mayStart.length > 0 && (
        <>
          <KeyValue.Key>{t("canStart")}</KeyValue.Key>
          <KeyValue.Value className={styles.others}>
            {mayStart.map(({ id, name }) => {
              const other = agents.find((each) => each.id === id);
              // One its reader may not see has no page for them.
              if (other === undefined) return <span key={id}>{name}</span>;
              return <a key={id} className={styles.other} data-agent-other={id} {...link(id)}><Picture picture={pictureOf(other)} size="small" />{name}</a>;
            })}
          </KeyValue.Value>
        </>
      )}
      {model !== "" && <><KeyValue.Key>{t("model")}</KeyValue.Key><KeyValue.Value>{list([model, thinking])}</KeyValue.Value></>}
    </KeyValue.Grid>
  );
}
