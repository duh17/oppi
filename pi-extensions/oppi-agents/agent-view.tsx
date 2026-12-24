// One agent: a new session with it, then what it is and may do.

import { ButtonLink, Collapsible, EmptyState, Heading, KeyValue, Notice, Text } from "@earendil-works/elanor-react";
import type { WorkspaceId } from "@earendil-works/pi-roam/v1";
import { ArrowBackIcon, ChevronRightIcon, useMessages } from "@earendil-works/pi-roam/v1/web";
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
};

export function AgentView({ agent, agents, held, pictureOf, project, choose, to }: AgentViewProps) {
  const { t } = useMessages(messages);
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
            </div>
          </div>
          {agent.cant === null && agent.projects.length > 0 ? (
            <NewSession agent={agent} held={held} project={project} choose={choose} />
          ) : (
            <Notice.Root semantic="warning" live={false} data-agent-cant="">
              <Notice.Icon />
              <Notice.Title>{agent.cant === null ? t("noProjects", agent.name) : t("cant", agent.cant)}</Notice.Title>
            </Notice.Root>
          )}
          <Facts agent={agent} agents={agents} pictureOf={pictureOf} link={(id) => to({ agent: id, ...kept })} />
          {agent.instructions !== null && (
            <Collapsible.Root className={styles.section}>
              <Collapsible.Trigger className={styles.fold} data-agent-instructions=""><ChevronRightIcon />{t("instructions")}</Collapsible.Trigger>
              <Collapsible.Panel><p className={styles.instructions}>{agent.instructions}</p></Collapsible.Panel>
            </Collapsible.Root>
          )}
          {agent.file !== null && (
            <div className={styles.lines}>
              <code className={styles.file}>{agent.file}</code>
              <Text className={styles.muted}>{t("change")}</Text>
            </div>
          )}
        </>
      )}
    </div>
  );
}

type FactsProps = Pick<AgentViewProps, "agents" | "pictureOf"> & { readonly agent: Agent; readonly link: (agent: string) => ReturnType<LinkTo> };

function Facts({ agent: { worksIn, tools, limits, without, mayStart, model, thinking }, agents, pictureOf, link }: FactsProps) {
  const { t } = useMessages(messages);
  const list = (each: readonly string[]) => each.filter(Boolean).join(" · ");
  return (
    <KeyValue.Grid className={styles.facts}>
      {worksIn !== "" && <><KeyValue.Key>{t("worksIn")}</KeyValue.Key><KeyValue.Value>{worksIn}</KeyValue.Value></>}
      {tools.length > 0 && <><KeyValue.Key>{t("canDo")}</KeyValue.Key><KeyValue.Value className={styles.lines}><span>{list(tools)}</span>{limits !== null && <span className={styles.muted} data-agent-limits="">{limits}</span>}</KeyValue.Value></>}
      {without.length > 0 && <><KeyValue.Key>{t("without")}</KeyValue.Key><KeyValue.Value>{list(without)}</KeyValue.Value></>}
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
