// Who works now, on top of the agents: each session under whoever started it, its subagents indented below it.

import { Heading } from "@earendil-works/elanor-react";
import { useAction, useLinks, useMessages } from "@earendil-works/pi-roam/v1/web";
import { TimeAgo } from "@earendil-works/pi-roam/v1/web/sessions";
import { useEffect, useMemo, useState } from "react";
import styles from "./agents.module.css";
import type { AgentsProps } from "./agents-view.tsx";
import type { Agent, Work } from "./contract.ts";
import { messages } from "./messages.ts";
import { Picture, type PictureOf } from "./picture.tsx";
import { State } from "./state.tsx";

const AGAIN_MS = 3_000;

/** The work as it is now, asked for again while the page is looked at. Undefined until it was read once. */
export function useWork(held: AgentsProps["held"]): readonly Work[] | undefined {
  const { see } = held.can;
  const { overlap } = useAction(held);
  const [work, setWork] = useState<readonly Work[]>();
  useEffect(() => {
    if (see === undefined) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let current = true;
    const read = async () => {
      if (!document.hidden) {
        const result = await overlap((ctx) => see.working({}, ctx));
        if (current && result.kind === "done") setWork(result.value);
      }
      if (current) timer = setTimeout(read, AGAIN_MS);
    };
    void read();
    return () => {
      current = false;
      clearTimeout(timer);
    };
  }, [see, overlap]);
  return work;
}

type Row = { readonly work: Work; readonly depth: number };
/** Each under whoever started it, in the order the server gave. */
function treeOf(work: readonly Work[]): Row[] {
  const below = (starter: string | null, depth: number): Row[] => work.filter((each) => each.starter === starter).flatMap((each) => [{ work: each, depth }, ...below(each.session, depth + 1)]);
  return below(null, 0);
}

type WorkingNowProps = { readonly work: readonly Work[]; readonly agents: readonly Agent[]; readonly pictureOf: PictureOf };
export function WorkingNow({ work, agents, pictureOf }: WorkingNowProps) {
  const { t } = useMessages(messages);
  const rows = useMemo(() => treeOf(work), [work]);
  const picture = (id: string | null) => pictureOf(agents.find((each) => each.id === id));
  return (
    <section className={styles.section} data-agents-working="">
      <Heading level={2} size={4}>{t("workingNow")}</Heading>
      <ul className={styles.list}>
        {rows.map(({ work: each, depth }) => (
          <li key={each.session} style={{ paddingInlineStart: `calc(${Math.min(depth, 3)} * var(--semantic-dimension-space-gap-x-large))` }}>
            <WorkRow work={each} picture={picture} />
          </li>
        ))}
      </ul>
    </section>
  );
}

function WorkRow({ work: { session, name, agent, project, state, at, note, subagents }, picture }: { readonly work: Work; readonly picture: (agent: string | null) => ReturnType<PictureOf> }) {
  const links = useLinks();
  return (
    <>
      <a className={styles.row} href={links.href({ kind: "workspace", workspace: session })} data-agents-work={state}>
        <Picture picture={picture(agent)} size="medium" />
        <span className={styles.what}>
          <span className={styles.name}>{name}</span>
          <span className={styles.muted}>{project} · <TimeAgo at={at} /></span>
          {note !== null && <span className={styles.muted} data-agents-note="">{note}</span>}
        </span>
        <State state={state} />
      </a>
      {subagents.length > 0 && (
        <ul className={styles.subagents}>
          {subagents.map((each) => (
            <li key={each.conversation} className={styles.subagent} data-agents-subagent={each.state}>
              <Picture picture={picture(each.agent)} size="small" />
              <span className={styles.name}>{each.name}</span>
              <State state={each.state} />
            </li>
          ))}
        </ul>
      )}
    </>
  );
}
